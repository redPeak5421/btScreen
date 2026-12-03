use std::path::Path;
use std::sync::mpsc::{Receiver, Sender};

/// Commands emitted by the Windows system tray context menu to the main agent controller.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrayCommand {
    ShowWindow,
    ShowStatus,
    TriggerReconnect,
    OpenDownloads,
    Quit,
}

/// Live connection/status snapshot displayed in the tray tooltip and disabled menu header.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrayState {
    pub status_text: String,
    pub peer_name: Option<String>,
    pub is_connected: bool,
    pub displays_summary: String,
}

impl Default for TrayState {
    fn default() -> Self {
        Self {
            status_text: "服务就绪".to_string(),
            peer_name: None,
            is_connected: false,
            displays_summary: String::new(),
        }
    }
}

impl TrayState {
    /// Formats a tray tooltip string suitable for `NOTIFYICONDATAW.szTip`.
    pub fn format_tooltip(&self) -> String {
        if self.status_text.trim().is_empty() {
            "btScreen".to_string()
        } else {
            format!("btScreen — {}", self.status_text.trim())
        }
    }

    /// Formats the disabled status menu entry label.
    pub fn format_menu_status(&self) -> String {
        if let Some(peer) = self.peer_name.as_deref().filter(|s| !s.trim().is_empty()) {
            if self.is_connected {
                return format!("状态：已连接 {peer}");
            }
        }
        format!("状态：{}", self.status_text)
    }
}

/// Encodes a UTF-8 string into a fixed-size null-terminated UTF-16 buffer (e.g. `szTip: [u16; 128]`).
pub fn write_wide_truncated<const N: usize>(dest: &mut [u16; N], text: &str) {
    dest.fill(0);
    if N <= 1 {
        return;
    }
    let mut idx = 0usize;
    for ch in text.chars() {
        let mut units = [0u16; 2];
        let encoded = ch.encode_utf16(&mut units);
        if idx + encoded.len() >= N {
            break;
        }
        for &u in encoded.iter() {
            dest[idx] = u;
            idx += 1;
        }
    }
    dest[idx] = 0;
}

/// Opens a folder path in Windows Explorer (no-op on non-Windows targets).
pub fn open_folder_in_explorer(path: &Path) {
    #[cfg(windows)]
    {
        use std::ptr;
        use windows_sys::Win32::UI::Shell::ShellExecuteW;
        use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

        let op: Vec<u16> = "open\0".encode_utf16().collect();
        let target: Vec<u16> = path
            .to_string_lossy()
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();
        unsafe {
            let _ = ShellExecuteW(
                ptr::null_mut(),
                op.as_ptr(),
                target.as_ptr(),
                ptr::null(),
                ptr::null(),
                SW_SHOWNORMAL,
            );
        }
    }

    #[cfg(not(windows))]
    {
        let _ = path;
    }
}

/// Runs the native Win32 system tray icon (`Shell_NotifyIconW`) and context menu loop.
pub struct Win32TrayRunner;

impl Win32TrayRunner {
    /// Starts the tray message loop on the current thread.
    ///
    /// - Registers a hidden window class, installs the system tray icon via `Shell_NotifyIconW(NIM_ADD, ...)`,
    ///   polls `state_rx` every `250ms` via `SetTimer` to update `szTip` (`NIM_MODIFY`), and shows a
    ///   right-click context menu (`Status`, `Reconnect`, `Open Downloads Folder`, `Quit`).
    /// - If `auto_exit_after_ms` is `Some(ms)`, schedules a timer that cleanly removes the tray icon
    ///   (`NIM_DELETE`) and posts `WM_QUIT` after `ms` milliseconds for deterministic automated tests.
    pub fn run(
        initial: TrayState,
        state_rx: Receiver<TrayState>,
        cmd_tx: Sender<TrayCommand>,
        auto_exit_after_ms: Option<u64>,
    ) -> anyhow::Result<()> {
        #[cfg(windows)]
        {
            win32::run_tray_loop(initial, state_rx, cmd_tx, auto_exit_after_ms)
        }

        #[cfg(not(windows))]
        {
            let _ = (initial, state_rx, cmd_tx);
            if let Some(ms) = auto_exit_after_ms {
                std::thread::sleep(std::time::Duration::from_millis(ms));
            }
            Ok(())
        }
    }
}

#[cfg(windows)]
mod win32 {
    use super::*;
    use anyhow::bail;
    use std::cell::RefCell;
    use std::mem::{size_of, zeroed};
    use std::ptr;
    use std::sync::atomic::{AtomicU32, Ordering};
    use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::UI::Shell::{
        Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY,
        NOTIFYICONDATAW,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
        DispatchMessageW, GetCursorPos, GetMessageW, KillTimer, LoadIconW, PostMessageW,
        PostQuitMessage, RegisterClassW, RegisterWindowMessageW, SetForegroundWindow, SetTimer,
        TrackPopupMenu, TranslateMessage, UnregisterClassW, IDI_APPLICATION, MF_GRAYED,
        MF_SEPARATOR, MF_STRING, MSG, TPM_NONOTIFY, TPM_RETURNCMD, TPM_RIGHTBUTTON, WM_CLOSE,
        WM_CONTEXTMENU, WM_DESTROY, WM_ENDSESSION, WM_LBUTTONUP, WM_NULL, WM_QUERYENDSESSION,
        WM_RBUTTONUP, WM_TIMER, WM_USER, WNDCLASSW, WS_OVERLAPPEDWINDOW,
    };

    const WM_TRAY_ICON: u32 = WM_USER + 1;
    const TRAY_ICON_UID: u32 = 1;
    const EMBEDDED_APP_ICON_ID: usize = 1;

    static SHOW_WINDOW_MSG_ID: AtomicU32 = AtomicU32::new(0);

    const TIMER_POLL_STATE: usize = 1;
    const TIMER_AUTO_EXIT: usize = 2;
    const POLL_INTERVAL_MS: u32 = 250;

    const ID_MENU_STATUS: usize = 1001;
    const ID_MENU_DISPLAYS: usize = 1002;
    const ID_MENU_REFRESH_STATUS: usize = 1003;
    const ID_MENU_RECONNECT: usize = 1004;
    const ID_MENU_OPEN_DOWNLOADS: usize = 1005;
    const ID_MENU_QUIT: usize = 1006;
    const ID_MENU_OPEN_WINDOW: usize = 1007;

    static CLASS_COUNTER: AtomicU32 = AtomicU32::new(1);

    struct TrayContext {
        hwnd: HWND,
        nid: NOTIFYICONDATAW,
        icon_added: bool,
        state: TrayState,
        state_rx: Receiver<TrayState>,
        cmd_tx: Sender<TrayCommand>,
    }

    impl TrayContext {
        fn remove_icon(&mut self) {
            if self.icon_added {
                unsafe {
                    let _ = Shell_NotifyIconW(NIM_DELETE, &self.nid);
                }
                self.icon_added = false;
            }
        }

        fn update_tooltip(&mut self) {
            let tip = self.state.format_tooltip();
            write_wide_truncated(&mut self.nid.szTip, &tip);
            self.nid.uFlags = NIF_TIP;
            if self.icon_added {
                unsafe {
                    let _ = Shell_NotifyIconW(NIM_MODIFY, &self.nid);
                }
            }
        }

        fn show_context_menu(&mut self) {
            unsafe {
                let hmenu = CreatePopupMenu();
                if hmenu.is_null() {
                    return;
                }

                let status_w = to_wide_null(&self.state.format_menu_status());
                let displays_w = if self.state.displays_summary.trim().is_empty() {
                    None
                } else {
                    Some(to_wide_null(&format!(
                        "Displays: {}",
                        self.state.displays_summary.trim()
                    )))
                };
                let open_window_w = to_wide_null("打开主界面");
                let reconnect_w = to_wide_null("重新连接");
                let downloads_w = to_wide_null("打开下载目录");
                let quit_w = to_wide_null("退出 btScreen");

                let _ = AppendMenuW(hmenu, MF_STRING | MF_GRAYED, ID_MENU_STATUS, status_w.as_ptr());
                if let Some(ref disp) = displays_w {
                    let _ =
                        AppendMenuW(hmenu, MF_STRING | MF_GRAYED, ID_MENU_DISPLAYS, disp.as_ptr());
                }
                let _ = AppendMenuW(hmenu, MF_SEPARATOR, 0, ptr::null());
                let _ = AppendMenuW(
                    hmenu,
                    MF_STRING,
                    ID_MENU_OPEN_WINDOW,
                    open_window_w.as_ptr(),
                );
                let _ = AppendMenuW(hmenu, MF_STRING, ID_MENU_RECONNECT, reconnect_w.as_ptr());
                let _ = AppendMenuW(
                    hmenu,
                    MF_STRING,
                    ID_MENU_OPEN_DOWNLOADS,
                    downloads_w.as_ptr(),
                );
                let _ = AppendMenuW(hmenu, MF_SEPARATOR, 0, ptr::null());
                let _ = AppendMenuW(hmenu, MF_STRING, ID_MENU_QUIT, quit_w.as_ptr());

                let mut pt = POINT { x: 0, y: 0 };
                let _ = GetCursorPos(&mut pt);
                let _ = SetForegroundWindow(self.hwnd);

                let selected = TrackPopupMenu(
                    hmenu,
                    TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
                    pt.x,
                    pt.y,
                    0,
                    self.hwnd,
                    ptr::null(),
                );
                let _ = DestroyMenu(hmenu);
                // Per MSDN KB135788, post WM_NULL so the next menu invocation tracks properly.
                let _ = PostMessageW(self.hwnd, WM_NULL, 0, 0);

                match selected as usize {
                    ID_MENU_OPEN_WINDOW => {
                        let _ = self.cmd_tx.send(TrayCommand::ShowWindow);
                    }
                    ID_MENU_REFRESH_STATUS => {
                        let _ = self.cmd_tx.send(TrayCommand::ShowStatus);
                    }
                    ID_MENU_RECONNECT => {
                        let _ = self.cmd_tx.send(TrayCommand::TriggerReconnect);
                    }
                    ID_MENU_OPEN_DOWNLOADS => {
                        let _ = self.cmd_tx.send(TrayCommand::OpenDownloads);
                    }
                    ID_MENU_QUIT => {
                        let _ = self.cmd_tx.send(TrayCommand::Quit);
                        self.remove_icon();
                        PostQuitMessage(0);
                    }
                    _ => {}
                }
            }
        }
    }

    thread_local! {
        static TRAY_CTX: RefCell<Option<TrayContext>> = const { RefCell::new(None) };
    }

    fn to_wide_null(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    unsafe extern "system" fn tray_wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        match msg {
            WM_TIMER => {
                TRAY_CTX.with(|cell| {
                    let Ok(mut opt) = cell.try_borrow_mut() else {
                        return;
                    };
                    let Some(ctx) = opt.as_mut() else {
                        return;
                    };

                    if wparam == TIMER_POLL_STATE {
                        let mut latest: Option<TrayState> = None;
                        let mut disconnected = false;
                        loop {
                            match ctx.state_rx.try_recv() {
                                Ok(next) => latest = Some(next),
                                Err(std::sync::mpsc::TryRecvError::Empty) => break,
                                Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                                    disconnected = true;
                                    break;
                                }
                            }
                        }
                        if disconnected {
                            ctx.remove_icon();
                            PostQuitMessage(0);
                        } else if let Some(new_state) = latest {
                            if new_state != ctx.state {
                                ctx.state = new_state;
                                ctx.update_tooltip();
                            }
                        }
                    } else if wparam == TIMER_AUTO_EXIT {
                        let _ = KillTimer(hwnd, TIMER_AUTO_EXIT);
                        ctx.remove_icon();
                        PostQuitMessage(0);
                    }
                });
                0
            }
            WM_TRAY_ICON => {
                let event = (lparam & 0xFFFF) as u32;
                if event == WM_RBUTTONUP || event == WM_CONTEXTMENU {
                    TRAY_CTX.with(|cell| {
                        if let Ok(mut opt) = cell.try_borrow_mut() {
                            if let Some(ctx) = opt.as_mut() {
                                ctx.show_context_menu();
                            }
                        }
                    });
                } else if event == WM_LBUTTONUP {
                    TRAY_CTX.with(|cell| {
                        if let Ok(opt) = cell.try_borrow() {
                            if let Some(ctx) = opt.as_ref() {
                                let _ = ctx.cmd_tx.send(TrayCommand::ShowWindow);
                            }
                        }
                    });
                }
                0
            }
            WM_QUERYENDSESSION => 1,
            WM_CLOSE | WM_ENDSESSION => {
                // Gracefully quit when Windows Restart Manager / Inno Setup installer requests
                // application closure during an upgrade or uninstall.
                TRAY_CTX.with(|cell| {
                    if let Ok(mut opt) = cell.try_borrow_mut() {
                        if let Some(ctx) = opt.as_mut() {
                            let _ = ctx.cmd_tx.send(TrayCommand::Quit);
                            ctx.remove_icon();
                        }
                    }
                });
                PostQuitMessage(0);
                0
            }
            WM_DESTROY => {
                TRAY_CTX.with(|cell| {
                    if let Ok(mut opt) = cell.try_borrow_mut() {
                        if let Some(ctx) = opt.as_mut() {
                            ctx.remove_icon();
                        }
                    }
                });
                PostQuitMessage(0);
                0
            }
            _ => {
                let show_msg = SHOW_WINDOW_MSG_ID.load(Ordering::Relaxed);
                if show_msg != 0 && msg == show_msg {
                    TRAY_CTX.with(|cell| {
                        if let Ok(opt) = cell.try_borrow() {
                            if let Some(ctx) = opt.as_ref() {
                                let _ = ctx.cmd_tx.send(TrayCommand::ShowWindow);
                            }
                        }
                    });
                    return 0;
                }
                DefWindowProcW(hwnd, msg, wparam, lparam)
            }
        }
    }

    pub fn run_tray_loop(
        initial: TrayState,
        state_rx: Receiver<TrayState>,
        cmd_tx: Sender<TrayCommand>,
        auto_exit_after_ms: Option<u64>,
    ) -> anyhow::Result<()> {
        let hinstance = unsafe { GetModuleHandleW(ptr::null()) };
        let seq = CLASS_COUNTER.fetch_add(1, Ordering::Relaxed);
        let class_name = to_wide_null(&format!("btScreenTrayWindowClass_{seq}"));
        let window_title = to_wide_null("btScreen");

        let show_msg_w = to_wide_null(crate::startup::SHOW_EXISTING_WINDOW_MSG_NAME);
        let registered_show_msg = unsafe { RegisterWindowMessageW(show_msg_w.as_ptr()) };
        if registered_show_msg != 0 {
            SHOW_WINDOW_MSG_ID.store(registered_show_msg, Ordering::Relaxed);
        }

        let embedded_icon = unsafe { LoadIconW(hinstance, EMBEDDED_APP_ICON_ID as *const u16) };
        let icon = if !embedded_icon.is_null() {
            embedded_icon
        } else {
            unsafe { LoadIconW(ptr::null_mut(), IDI_APPLICATION) }
        };

        let wc = WNDCLASSW {
            style: 0,
            lpfnWndProc: Some(tray_wnd_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: hinstance,
            hIcon: icon,
            hCursor: ptr::null_mut(),
            hbrBackground: ptr::null_mut(),
            lpszMenuName: ptr::null(),
            lpszClassName: class_name.as_ptr(),
        };

        let atom = unsafe { RegisterClassW(&wc) };
        if atom == 0 {
            bail!("RegisterClassW failed for btScreen tray window");
        }

        let hwnd = unsafe {
            CreateWindowExW(
                0,
                class_name.as_ptr(),
                window_title.as_ptr(),
                WS_OVERLAPPEDWINDOW,
                0,
                0,
                0,
                0,
                ptr::null_mut(),
                ptr::null_mut(),
                hinstance,
                ptr::null(),
            )
        };
        if hwnd.is_null() {
            unsafe {
                let _ = UnregisterClassW(class_name.as_ptr(), hinstance);
            }
            bail!("CreateWindowExW failed for btScreen tray window");
        }

        let mut nid: NOTIFYICONDATAW = unsafe { zeroed() };
        nid.cbSize = size_of::<NOTIFYICONDATAW>() as u32;
        nid.hWnd = hwnd;
        nid.uID = TRAY_ICON_UID;
        nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        nid.uCallbackMessage = WM_TRAY_ICON;
        nid.hIcon = icon;
        let initial_tip = initial.format_tooltip();
        write_wide_truncated(&mut nid.szTip, &initial_tip);

        let added = unsafe { Shell_NotifyIconW(NIM_ADD, &nid) } != 0;
        if !added {
            // In non-interactive / session-0 environments Shell_NotifyIconW may return FALSE.
            // Log clearly but still allow message loop & auto-exit lifecycle to complete cleanly.
            tracing::warn!("Shell_NotifyIconW(NIM_ADD) returned FALSE (headless or no Explorer shell)");
        }

        TRAY_CTX.with(|cell| {
            *cell.borrow_mut() = Some(TrayContext {
                hwnd,
                nid,
                icon_added: added,
                state: initial,
                state_rx,
                cmd_tx,
            });
        });

        unsafe {
            let _ = SetTimer(hwnd, TIMER_POLL_STATE, POLL_INTERVAL_MS, None);
            if let Some(ms) = auto_exit_after_ms {
                let delay = ms.clamp(10, u32::MAX as u64) as u32;
                let _ = SetTimer(hwnd, TIMER_AUTO_EXIT, delay, None);
            }
        }

        let mut msg: MSG = unsafe { zeroed() };
        loop {
            let ret = unsafe { GetMessageW(&mut msg, ptr::null_mut(), 0, 0) };
            if ret <= 0 {
                break;
            }
            unsafe {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }

        // Guarantee cleanup on every exit path: remove tray icon, kill timers, destroy window.
        TRAY_CTX.with(|cell| {
            if let Some(mut ctx) = cell.borrow_mut().take() {
                ctx.remove_icon();
            }
        });

        unsafe {
            let _ = KillTimer(hwnd, TIMER_POLL_STATE);
            let _ = KillTimer(hwnd, TIMER_AUTO_EXIT);
            let _ = DestroyWindow(hwnd);
            let _ = UnregisterClassW(class_name.as_ptr(), hinstance);
        }

        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[test]
    fn tray_tooltip_truncation_is_utf16_safe_and_null_terminated() {
        let mut buf = [0xFFFFu16; 16];
        // Include multi-unit UTF-16 emoji + CJK text to verify no torn surrogate pairs
        let long = "btScreen 🖥️ 超长状态提示信息测试字符串";
        write_wide_truncated(&mut buf, long);

        // Must be null-terminated within buffer
        let nul_pos = buf.iter().position(|&u| u == 0).expect("null terminator");
        assert!(nul_pos < buf.len());
        // Must decode cleanly without invalid surrogates
        let decoded = String::from_utf16(&buf[..nul_pos]).expect("valid UTF-16");
        assert!(decoded.starts_with("btScreen "));
    }

    #[test]
    fn tray_state_formats_tooltip_and_menu_status() {
        let idle = TrayState::default();
        assert!(idle.format_tooltip().starts_with("btScreen"));
        assert_eq!(idle.format_menu_status(), "状态：服务就绪");

        let connected = TrayState {
            status_text: "已连接".to_string(),
            peer_name: Some("Workstation-02".to_string()),
            is_connected: true,
            displays_summary: "Primary* 2560x1440 (597x336mm @100%)".to_string(),
        };
        assert_eq!(connected.format_menu_status(), "状态：已连接 Workstation-02");
    }

    #[test]
    fn tray_runner_starts_updates_and_auto_exits_cleanly() {
        let (state_tx, state_rx) = mpsc::channel();
        let (cmd_tx, _cmd_rx) = mpsc::channel();

        let _ = state_tx.send(TrayState {
            status_text: "Connected to Mac".to_string(),
            peer_name: Some("Test Mac".to_string()),
            is_connected: true,
            displays_summary: "Display1 1920x1080".to_string(),
        });

        Win32TrayRunner::run(TrayState::default(), state_rx, cmd_tx, Some(120))
            .expect("tray runner should start and exit cleanly");
    }
}
