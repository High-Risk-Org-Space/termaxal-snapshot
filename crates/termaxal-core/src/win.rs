//! Windows-only helpers backing the named-pipe IPC: the current user's SID, a
//! security descriptor that admits only that user, and named-pipe peer
//! identification. This is the Windows counterpart of the Unix 0700 runtime
//! dir + 0600 socket + `peer_cred` uid check.

use std::ffi::c_void;
use std::io;
use std::os::windows::io::RawHandle;
use std::ptr::null_mut;
use std::sync::OnceLock;

use windows_sys::Win32::Foundation::{CloseHandle, HANDLE, LocalFree};
use windows_sys::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows_sys::Win32::Security::{
    GetTokenInformation, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER, TokenUser,
};
use windows_sys::Win32::System::Pipes::{GetNamedPipeClientProcessId, GetNamedPipeServerProcessId};
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION,
};

struct OwnedHandle(HANDLE);

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        // SAFETY: we own the handle and close it exactly once.
        unsafe { CloseHandle(self.0) };
    }
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

/// SID string (`S-1-5-21-…`) of the user owning `process`'s primary token.
fn token_user_sid(process: HANDLE) -> io::Result<String> {
    let mut token: HANDLE = null_mut();
    // SAFETY: `process` is a valid process handle; `token` is a valid out-pointer.
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let token = OwnedHandle(token);

    let mut len = 0u32;
    // SAFETY: size query; a null buffer with length 0 is the documented idiom.
    unsafe { GetTokenInformation(token.0, TokenUser, null_mut(), 0, &mut len) };
    if len == 0 {
        return Err(io::Error::last_os_error());
    }
    // u64 backing keeps TOKEN_USER (which holds a pointer) correctly aligned.
    let mut buf = vec![0u64; (len as usize).div_ceil(8)];
    // SAFETY: `buf` holds at least `len` bytes.
    if unsafe {
        GetTokenInformation(
            token.0,
            TokenUser,
            buf.as_mut_ptr() as *mut c_void,
            len,
            &mut len,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: GetTokenInformation(TokenUser) filled `buf` with a TOKEN_USER.
    let sid = unsafe { (*(buf.as_ptr() as *const TOKEN_USER)).User.Sid };

    let mut s: *mut u16 = null_mut();
    // SAFETY: `sid` points into `buf`, which outlives this call.
    if unsafe { ConvertSidToStringSidW(sid, &mut s) } == 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: on success `s` is a NUL-terminated wide string allocated with LocalAlloc.
    let out = unsafe {
        let mut n = 0usize;
        while *s.add(n) != 0 {
            n += 1;
        }
        let v = String::from_utf16_lossy(std::slice::from_raw_parts(s, n));
        LocalFree(s as *mut c_void);
        v
    };
    Ok(out)
}

/// SID of the user running this process (cached).
pub fn current_user_sid() -> io::Result<String> {
    static SID: OnceLock<String> = OnceLock::new();
    if let Some(s) = SID.get() {
        return Ok(s.clone());
    }
    // SAFETY: GetCurrentProcess returns a pseudo-handle that must not be closed.
    let sid = token_user_sid(unsafe { GetCurrentProcess() })?;
    Ok(SID.get_or_init(|| sid).clone())
}

/// SID of the user running process `pid`.
pub fn process_user_sid(pid: u32) -> io::Result<String> {
    // SAFETY: plain FFI call; a null return is checked below.
    let h = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if h.is_null() {
        return Err(io::Error::last_os_error());
    }
    let h = OwnedHandle(h);
    token_user_sid(h.0)
}

/// PID of the process on the client end of a connected pipe (server side).
pub fn pipe_client_pid(pipe: RawHandle) -> io::Result<u32> {
    let mut pid = 0u32;
    // SAFETY: `pipe` is a live named-pipe handle owned by the caller.
    if unsafe { GetNamedPipeClientProcessId(pipe as HANDLE, &mut pid) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(pid)
}

/// PID of the process that created the pipe server end (client side).
pub fn pipe_server_pid(pipe: RawHandle) -> io::Result<u32> {
    let mut pid = 0u32;
    // SAFETY: `pipe` is a live named-pipe handle owned by the caller.
    if unsafe { GetNamedPipeServerProcessId(pipe as HANDLE, &mut pid) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(pid)
}

/// Is the process on the far end of `pipe` running as the current user?
/// `server_side` selects which end we are.
pub fn pipe_peer_is_current_user(pipe: RawHandle, server_side: bool) -> io::Result<bool> {
    let pid = if server_side {
        pipe_client_pid(pipe)?
    } else {
        pipe_server_pid(pipe)?
    };
    Ok(process_user_sid(pid)? == current_user_sid()?)
}

/// `SECURITY_ATTRIBUTES` whose DACL grants access to the current user only.
///
/// The default named-pipe DACL also grants read access to Everyone and the
/// anonymous account, so a custom one is mandatory. `D:P` = protected DACL
/// (no inherited ACEs); `GA` = generic all for this user's SID; nothing else.
pub struct PrivateSecurity {
    attrs: SECURITY_ATTRIBUTES,
}

// SAFETY: the descriptor is immutable after construction and only read by the OS.
unsafe impl Send for PrivateSecurity {}
unsafe impl Sync for PrivateSecurity {}

impl PrivateSecurity {
    pub fn current_user() -> io::Result<Box<Self>> {
        let sddl = wide(&format!("D:P(A;;GA;;;{})", current_user_sid()?));
        let mut sd: *mut c_void = null_mut();
        // SAFETY: `sddl` is NUL-terminated; `sd` is a valid out-pointer.
        if unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                sddl.as_ptr(),
                SDDL_REVISION_1,
                &mut sd,
                null_mut(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(Box::new(Self {
            attrs: SECURITY_ATTRIBUTES {
                nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: sd,
                bInheritHandle: 0,
            },
        }))
    }

    /// Pointer for APIs such as `ServerOptions::create_with_security_attributes_raw`.
    /// Valid for as long as `self` is alive.
    pub fn as_ptr(&self) -> *mut c_void {
        &self.attrs as *const SECURITY_ATTRIBUTES as *mut c_void
    }
}

impl Drop for PrivateSecurity {
    fn drop(&mut self) {
        // SAFETY: allocated by ConvertStringSecurityDescriptorToSecurityDescriptorW.
        unsafe { LocalFree(self.attrs.lpSecurityDescriptor) };
    }
}
