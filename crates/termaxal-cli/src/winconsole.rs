//! Windows console plumbing for `shell attach` and password prompts.
//!
//! The Windows console only speaks VT sequences when asked: input needs
//! `ENABLE_VIRTUAL_TERMINAL_INPUT` (so arrows, Home, F-keys … arrive as escape
//! sequences the remote/ConPTY shell understands) and output needs
//! `ENABLE_VIRTUAL_TERMINAL_PROCESSING` (legacy conhost; Windows Terminal has
//! it on already).

use std::io;

use windows_sys::Win32::Foundation::{HANDLE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::System::Console::{
    CONSOLE_MODE, ENABLE_ECHO_INPUT, ENABLE_VIRTUAL_TERMINAL_INPUT,
    ENABLE_VIRTUAL_TERMINAL_PROCESSING, GetConsoleMode, GetStdHandle, STD_INPUT_HANDLE,
    STD_OUTPUT_HANDLE, SetConsoleMode,
};

fn std_handle(which: u32) -> Option<HANDLE> {
    // SAFETY: plain FFI call; failure values are checked.
    let h = unsafe { GetStdHandle(which) };
    (!h.is_null() && h != INVALID_HANDLE_VALUE).then_some(h)
}

fn get_mode(h: HANDLE) -> Option<CONSOLE_MODE> {
    let mut mode: CONSOLE_MODE = 0;
    // SAFETY: `h` is a std handle; `mode` is a valid out-pointer.
    (unsafe { GetConsoleMode(h, &mut mode) } != 0).then_some(mode)
}

fn set_mode(h: HANDLE, mode: CONSOLE_MODE) -> bool {
    // SAFETY: `h` is a console handle (GetConsoleMode succeeded on it).
    unsafe { SetConsoleMode(h, mode) != 0 }
}

/// Turns on VT input/output for the lifetime of the guard (call after
/// crossterm's `enable_raw_mode`); restores the previous modes on drop.
/// A no-op when stdin/stdout are not consoles (pipes, redirection).
pub struct VtModeGuard {
    saved: Vec<(HANDLE, CONSOLE_MODE)>,
}

impl VtModeGuard {
    pub fn enable() -> Self {
        let mut saved = Vec::new();
        for (which, flag) in [
            (STD_INPUT_HANDLE, ENABLE_VIRTUAL_TERMINAL_INPUT),
            (STD_OUTPUT_HANDLE, ENABLE_VIRTUAL_TERMINAL_PROCESSING),
        ] {
            if let Some(h) = std_handle(which)
                && let Some(mode) = get_mode(h)
                && set_mode(h, mode | flag)
            {
                saved.push((h, mode));
            }
        }
        Self { saved }
    }
}

impl Drop for VtModeGuard {
    fn drop(&mut self) {
        for &(h, mode) in self.saved.iter().rev() {
            set_mode(h, mode);
        }
    }
}

/// Read one line from the console without echoing it. `None` when stdin is
/// not a console (the caller then falls back to a plain read).
pub fn read_line_no_echo() -> Option<io::Result<String>> {
    let h = std_handle(STD_INPUT_HANDLE)?;
    let mode = get_mode(h)?;
    if !set_mode(h, mode & !ENABLE_ECHO_INPUT) {
        return None;
    }
    let mut line = String::new();
    let res = io::stdin().read_line(&mut line);
    set_mode(h, mode);
    eprintln!(); // the Enter keypress was not echoed either
    Some(res.map(|_| line))
}
