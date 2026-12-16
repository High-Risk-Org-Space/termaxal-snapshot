//! Subprocess construction for helper tools (git, tailscale, …).
//!
//! On Windows the daemon runs detached with no console, so every console-mode
//! child would otherwise get its own visible console window that flashes up.
//! `CREATE_NO_WINDOW` suppresses that; elsewhere these are plain `Command::new`.

use std::ffi::OsStr;

#[cfg(windows)]
pub const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// `std::process::Command` that never opens a console window.
pub fn std_command(program: impl AsRef<OsStr>) -> std::process::Command {
    #[allow(unused_mut)]
    let mut cmd = std::process::Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd
}

/// `tokio::process::Command` that never opens a console window.
pub fn tokio_command(program: impl AsRef<OsStr>) -> tokio::process::Command {
    #[allow(unused_mut)]
    let mut cmd = tokio::process::Command::new(program);
    #[cfg(windows)]
    cmd.creation_flags(CREATE_NO_WINDOW);
    cmd
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn std_command_runs_program_and_captures_output() {
        let out = std_command("echo").arg("hi").output().unwrap();
        assert!(out.status.success());
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "hi");
    }

    #[tokio::test]
    async fn tokio_command_runs_program_and_captures_output() {
        let out = tokio_command("echo").arg("yo").output().await.unwrap();
        assert!(out.status.success());
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "yo");
    }

    #[test]
    fn missing_program_is_an_error() {
        assert!(std_command("termaxal-no-such-binary-xyz").output().is_err());
    }
}
