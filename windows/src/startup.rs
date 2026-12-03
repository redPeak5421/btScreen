//! Windows startup (Launch-at-Login via `HKCU\...\Run`), CLI launch flags (`--minimized`),
//! and single-instance mutex + window activation signaling (used both to prevent duplicate
//! tray instances and by Inno Setup `AppMutex` during upgrades/uninstall).

use std::path::Path;

use anyhow::Result;

/// Named Win32 mutex shared with Inno Setup (`AppMutex=btScreen_WinAgent_SingleInstance`)
/// so installers/uninstallers reliably detect a running tray instance.
pub const APP_MUTEX_NAME: &str = "btScreen_WinAgent_SingleInstance";

/// Custom broadcast window message sent when a second instance is launched, asking the
/// already-running instance (even if hidden in the system tray) to surface its main window.
pub const SHOW_EXISTING_WINDOW_MSG_NAME: &str = "btScreen_ShowMainWindow_v1";

/// Registry value name under `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`.
pub const AUTOSTART_VALUE_NAME: &str = "btScreen";

/// Returns `true` if command-line arguments request silent tray startup (`--minimized` / `--tray`).
pub fn should_start_minimized<I, S>(args: I) -> bool
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    args.into_iter().skip(1).any(|arg| {
        let lower = arg.as_ref().trim().to_ascii_lowercase();
        lower == "--minimized" || lower == "-m" || lower == "--tray" || lower == "/minimized"
    })
}

/// Formats the `HKCU\...\Run` command line used to launch btScreen silently in the tray on login.
pub fn format_startup_command(exe_path: &Path) -> String {
    format!("\"{}\" --minimized", exe_path.display())
}

/// Guard holding the process-wide Win32 single-instance mutex until shutdown.
pub struct SingleInstanceGuard {
    #[cfg(windows)]
    handle: windows_sys::Win32::Foundation::HANDLE,
}

#[cfg(windows)]
impl Drop for SingleInstanceGuard {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                let _ = windows_sys::Win32::Foundation::CloseHandle(self.handle);
            }
            self.handle = std::ptr::null_mut();
        }
    }
}

/// Result of attempting to acquire the single-instance lock.
pub enum SingleInstanceOutcome {
    /// This process is the sole active instance. Keep the guard alive until process exit.
    Primary(SingleInstanceGuard),
    /// Another instance is already running; a wake-up signal has been broadcast to show its UI.
    AlreadyRunning,
}

/// Acquires the named Win32 single-instance mutex. If another instance already owns it,
/// broadcasts `SHOW_EXISTING_WINDOW_MSG_NAME` so the running instance surfaces its window.
pub fn acquire_single_instance() -> SingleInstanceOutcome {
    #[cfg(windows)]
    {
        use std::ptr;
        use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, ERROR_ALREADY_EXISTS};
        use windows_sys::Win32::System::Threading::CreateMutexW;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            PostMessageW, RegisterWindowMessageW, HWND_BROADCAST,
        };

        let name_w: Vec<u16> = APP_MUTEX_NAME
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();
        let handle = unsafe { CreateMutexW(ptr::null(), 0, name_w.as_ptr()) };
        if handle.is_null() {
            // Do not block startup if mutex creation unexpectedly fails in a restricted sandbox.
            return SingleInstanceOutcome::Primary(SingleInstanceGuard {
                handle: ptr::null_mut(),
            });
        }
        let last_err = unsafe { GetLastError() };
        if last_err == ERROR_ALREADY_EXISTS {
            unsafe {
                let _ = CloseHandle(handle);
                let msg_w: Vec<u16> = SHOW_EXISTING_WINDOW_MSG_NAME
                    .encode_utf16()
                    .chain(std::iter::once(0))
                    .collect();
                let msg_id = RegisterWindowMessageW(msg_w.as_ptr());
                if msg_id != 0 {
                    let _ = PostMessageW(HWND_BROADCAST, msg_id, 0, 0);
                }
            }
            return SingleInstanceOutcome::AlreadyRunning;
        }
        SingleInstanceOutcome::Primary(SingleInstanceGuard { handle })
    }

    #[cfg(not(windows))]
    {
        SingleInstanceOutcome::Primary(SingleInstanceGuard {})
    }
}

/// Checks whether btScreen is configured to start automatically at Windows user login.
pub fn is_launch_at_login_enabled() -> bool {
    #[cfg(windows)]
    {
        use std::ptr;
        use windows_sys::Win32::Foundation::ERROR_SUCCESS;
        use windows_sys::Win32::System::Registry::{
            RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER, KEY_READ,
        };

        let subkey = to_wide_null(r"Software\Microsoft\Windows\CurrentVersion\Run");
        let val_name = to_wide_null(AUTOSTART_VALUE_NAME);
        let mut hkey: HKEY = ptr::null_mut();
        let status = unsafe {
            RegOpenKeyExW(
                HKEY_CURRENT_USER,
                subkey.as_ptr(),
                0,
                KEY_READ,
                &mut hkey,
            )
        };
        if status != ERROR_SUCCESS {
            return false;
        }
        let mut data_type: u32 = 0;
        let mut data_len: u32 = 0;
        let query_status = unsafe {
            RegQueryValueExW(
                hkey,
                val_name.as_ptr(),
                ptr::null(),
                &mut data_type,
                ptr::null_mut(),
                &mut data_len,
            )
        };
        unsafe {
            let _ = RegCloseKey(hkey);
        }
        query_status == ERROR_SUCCESS && data_len > 2
    }

    #[cfg(not(windows))]
    {
        false
    }
}

/// Enables or disables automatic silent startup at Windows login (`HKCU\...\Run\btScreen`).
pub fn set_launch_at_login(enabled: bool) -> Result<()> {
    #[cfg(windows)]
    {
        use anyhow::{bail, Context};
        use std::ptr;
        use windows_sys::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS};
        use windows_sys::Win32::System::Registry::{
            RegCloseKey, RegCreateKeyExW, RegDeleteValueW, RegSetValueExW, HKEY,
            HKEY_CURRENT_USER, KEY_SET_VALUE, REG_OPTION_NON_VOLATILE, REG_SZ,
        };

        let subkey = to_wide_null(r"Software\Microsoft\Windows\CurrentVersion\Run");
        let val_name = to_wide_null(AUTOSTART_VALUE_NAME);
        let mut hkey: HKEY = ptr::null_mut();
        let status = unsafe {
            RegCreateKeyExW(
                HKEY_CURRENT_USER,
                subkey.as_ptr(),
                0,
                ptr::null(),
                REG_OPTION_NON_VOLATILE,
                KEY_SET_VALUE,
                ptr::null(),
                &mut hkey,
                ptr::null_mut(),
            )
        };
        if status != ERROR_SUCCESS {
            bail!("打开 Windows 启动项注册表失败 (error {status})");
        }

        let op_result = if enabled {
            let exe_path = std::env::current_exe().context("无法获取当前程序路径")?;
            let cmd = format_startup_command(&exe_path);
            let cmd_w = to_wide_null(&cmd);
            let byte_len = (cmd_w.len() * std::mem::size_of::<u16>()) as u32;
            let set_status = unsafe {
                RegSetValueExW(
                    hkey,
                    val_name.as_ptr(),
                    0,
                    REG_SZ,
                    cmd_w.as_ptr() as *const u8,
                    byte_len,
                )
            };
            if set_status != ERROR_SUCCESS {
                Err(anyhow::anyhow!(
                    "写入 Windows 开机自启注册表失败 (error {set_status})"
                ))
            } else {
                Ok(())
            }
        } else {
            let del_status = unsafe { RegDeleteValueW(hkey, val_name.as_ptr()) };
            if del_status == ERROR_SUCCESS || del_status == ERROR_FILE_NOT_FOUND {
                Ok(())
            } else {
                Err(anyhow::anyhow!(
                    "移除 Windows 开机自启注册表失败 (error {del_status})"
                ))
            }
        };

        unsafe {
            let _ = RegCloseKey(hkey);
        }
        op_result
    }

    #[cfg(not(windows))]
    {
        let _ = enabled;
        Ok(())
    }
}

#[cfg(windows)]
fn to_wide_null(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn startup_flag_detection_handles_supported_aliases() {
        assert!(!should_start_minimized(["btScreen.exe"]));
        assert!(should_start_minimized(["btScreen.exe", "--minimized"]));
        assert!(should_start_minimized(["btScreen.exe", "--tray"]));
        assert!(should_start_minimized(["btScreen.exe", "-m"]));
        assert!(should_start_minimized(["btScreen.exe", "/MINIMIZED"]));
        assert!(!should_start_minimized(["--minimized"])); // argv[0] is program path
    }

    #[test]
    fn startup_command_quotes_paths_with_spaces() {
        let p = PathBuf::from(r"C:\Program Files\btScreen\btScreen.exe");
        assert_eq!(
            format_startup_command(&p),
            r#""C:\Program Files\btScreen\btScreen.exe" --minimized"#
        );
    }
}
