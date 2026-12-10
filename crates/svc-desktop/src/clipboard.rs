//! Cross-platform bidirectional clipboard service with BLAKE3 loop-suppression.
//!
//! Zero heavy native/C dependencies (works on macOS, Windows, Linux X11/Wayland, and LoongArch64).

use std::io::Write;
use std::process::{Command, Stdio};

#[cfg(not(target_os = "linux"))]
use anyhow::Context;
use anyhow::{Result, bail};
use parking_lot::Mutex;

/// Maximum clipboard text payload synced automatically (2 MiB).
pub const MAX_CLIPBOARD_BYTES: usize = 2 * 1024 * 1024;

/// Stateful clipboard tracker that prevents echo loops when syncing bidirectionally:
/// applying remote text records its BLAKE3 hash so the local poller won't push it right back.
#[derive(Default)]
pub struct ClipboardTracker {
    last_hash: Mutex<Option<[u8; 32]>>,
}

impl ClipboardTracker {
    pub fn new() -> Self {
        Self::default()
    }

    /// Record text applied from the remote peer; returns `false` if already identical.
    pub fn mark_remote_applied(&self, text: &str) -> bool {
        let h = *blake3::hash(text.as_bytes()).as_bytes();
        let mut guard = self.last_hash.lock();
        if *guard == Some(h) {
            return false;
        }
        *guard = Some(h);
        true
    }

    /// Check if newly polled local clipboard text differs from last known/applied text.
    /// If changed, updates internal hash and returns `true` (caller should push to peer).
    pub fn poll_changed(&self, local_text: &str) -> bool {
        if local_text.is_empty() || local_text.len() > MAX_CLIPBOARD_BYTES {
            return false;
        }
        let h = *blake3::hash(local_text.as_bytes()).as_bytes();
        let mut guard = self.last_hash.lock();
        if *guard == Some(h) {
            return false;
        }
        *guard = Some(h);
        true
    }
}

/// Read current UTF-8 text from the OS clipboard.
pub fn read_os_clipboard() -> Result<String> {
    #[cfg(target_os = "macos")]
    {
        let out = Command::new("pbpaste")
            .output()
            .context("run macOS pbpaste")?;
        if !out.status.success() {
            bail!("pbpaste exited with {}", out.status);
        }
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    }

    #[cfg(target_os = "linux")]
    {
        for (bin, args) in [
            ("wl-paste", &["--no-newline"][..]),
            ("xclip", &["-selection", "clipboard", "-o"][..]),
            ("xsel", &["--clipboard", "--output"][..]),
        ] {
            if let Ok(out) = Command::new(bin).args(args).output() {
                if out.status.success() {
                    return Ok(String::from_utf8_lossy(&out.stdout).into_owned());
                }
            }
        }
        bail!("Linux clipboard read requires wl-paste (Wayland) or xclip/xsel (X11)")
    }

    #[cfg(target_os = "windows")]
    {
        if let Ok(text) = crate::platform_win::read_clipboard_win() {
            return Ok(text);
        }
        let out = Command::new("powershell")
            .args([
                "-NoProfile",
                "-Command",
                "[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-Clipboard -Raw",
            ])
            .output()
            .context("run PowerShell Get-Clipboard")?;
        if !out.status.success() {
            bail!("Get-Clipboard failed with {}", out.status);
        }
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        bail!("clipboard read is unsupported on this OS")
    }
}

/// Write UTF-8 text into the OS clipboard.
pub fn write_os_clipboard(text: &str) -> Result<()> {
    if text.len() > MAX_CLIPBOARD_BYTES {
        bail!("clipboard text exceeds {} bytes limit", MAX_CLIPBOARD_BYTES);
    }

    #[cfg(target_os = "macos")]
    {
        let mut child = Command::new("pbcopy")
            .stdin(Stdio::piped())
            .spawn()
            .context("spawn macOS pbcopy")?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(text.as_bytes())?;
        }
        let status = child.wait()?;
        if !status.success() {
            bail!("pbcopy exited with {status}");
        }
        Ok(())
    }

    #[cfg(target_os = "linux")]
    {
        for (bin, args) in [
            ("wl-copy", &[][..]),
            ("xclip", &["-selection", "clipboard", "-i"][..]),
            ("xsel", &["--clipboard", "--input"][..]),
        ] {
            if let Ok(mut child) = Command::new(bin).args(args).stdin(Stdio::piped()).spawn() {
                if let Some(mut stdin) = child.stdin.take() {
                    let _ = stdin.write_all(text.as_bytes());
                }
                if let Ok(st) = child.wait() {
                    if st.success() {
                        return Ok(());
                    }
                }
            }
        }
        bail!("Linux clipboard write requires wl-copy (Wayland) or xclip/xsel (X11)")
    }

    #[cfg(target_os = "windows")]
    {
        if crate::platform_win::write_clipboard_win(text).is_ok() {
            return Ok(());
        }
        let mut child = Command::new("powershell")
            .args([
                "-NoProfile",
                "-Command",
                "[Console]::InputEncoding=[Text.Encoding]::UTF8; $input | Out-String | Set-Clipboard",
            ])
            .stdin(Stdio::piped())
            .spawn()
            .context("spawn PowerShell Set-Clipboard")?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(text.as_bytes())?;
        }
        let status = child.wait()?;
        if !status.success() {
            bail!("Set-Clipboard exited with {status}");
        }
        Ok(())
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        let _ = text;
        bail!("clipboard write is unsupported on this OS")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tracker_prevents_echo_loop() {
        let t = ClipboardTracker::new();
        assert!(t.mark_remote_applied("hello from remote"));
        // Same text polled locally must NOT trigger a bounce back!
        assert!(!t.poll_changed("hello from remote"));
        // New text typed/copied locally DOES trigger outbound sync!
        assert!(t.poll_changed("copied locally"));
        assert!(!t.poll_changed("copied locally"));
    }
}
