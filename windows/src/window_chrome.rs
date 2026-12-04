#![deny(unused_must_use)]

//! Native Win32 DWM window chrome synchronization, Windows dark-mode detection,
//! and background-safe local cursor hiding (`CursorHideShield`).
//!
//! - Aligns the Win32 non-client titlebar color & caption text color seamlessly with
//!   `Theme.window-bg` / `Theme.text-primary` (`#F4F6FA` light / `#161922` dark) and
//!   sets the embedded resource ID `1` icon via `WM_SETICON`.
//! - Never calls `SetSystemCursor` or mutates global OS cursor schemes; `CursorHideShield`
//!   hides the anchored local cursor during remote capture using a tiny 5×5 topmost
//!   non-activating layered window whose `WM_SETCURSOR` clears the cursor cleanly.

/// Converts RGB `(r, g, b)` to Win32 `COLORREF` (`0x00BBGGRR`).
pub const fn rgb_to_colorref(r: u8, g: u8, b: u8) -> u32 {
    ((b as u32) << 16) | ((g as u32) << 8) | (r as u32)
}

/// `Theme.window-bg` light (`#F4F6FA`) encoded as Win32 `COLORREF` (`0x00BBGGRR`).
pub const LIGHT_WINDOW_BG_COLORREF: u32 = rgb_to_colorref(0xF4, 0xF6, 0xFA);

/// `Theme.window-bg` dark (`#161922`) encoded as Win32 `COLORREF` (`0x00BBGGRR`).
pub const DARK_WINDOW_BG_COLORREF: u32 = rgb_to_colorref(0x16, 0x19, 0x22);

/// `Theme.text-primary` light (`#0F172A`) encoded as Win32 `COLORREF` (`0x00BBGGRR`).
pub const LIGHT_TEXT_COLORREF: u32 = rgb_to_colorref(0x0F, 0x17, 0x2A);

/// `Theme.text-primary` dark (`#F1F5F9`) encoded as Win32 `COLORREF` (`0x00BBGGRR`).
pub const DARK_TEXT_COLORREF: u32 = rgb_to_colorref(0xF1, 0xF5, 0xF9);

/// Returns `(caption_colorref, text_colorref)` matching the active theme.
pub const fn theme_chrome_colors(is_dark: bool) -> (u32, u32) {
    if is_dark {
        (DARK_WINDOW_BG_COLORREF, DARK_TEXT_COLORREF)
    } else {
        (LIGHT_WINDOW_BG_COLORREF, LIGHT_TEXT_COLORREF)
    }
}

/// Synchronizes DWM dark mode, caption background color, caption text color, and
/// embedded small/big titlebar icons across top-level visible app windows of this process.
pub fn sync_main_window_chrome(is_dark: bool) {
    #[cfg(windows)]
    {
        win32::sync_main_window_chrome_impl(is_dark);
    }
    #[cfg(not(windows))]
    {
        let _ = is_dark;
    }
}

/// Detects whether Windows Apps are configured to Dark Mode by reading
/// `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize\AppsUseLightTheme`.
pub fn detect_system_dark_mode() -> bool {
    #[cfg(windows)]
    {
        win32::detect_system_dark_mode_impl()
    }
    #[cfg(not(windows))]
    {
        false
    }
}

/// Returns the current physical cursor position `(x, y)` on Windows.
pub fn current_cursor_pos() -> Option<(i32, i32)> {
    #[cfg(windows)]
    {
        use windows_sys::Win32::Foundation::POINT;
        use windows_sys::Win32::UI::WindowsAndMessaging::GetCursorPos;

        let mut pt = POINT { x: 0, y: 0 };
        if unsafe { GetCursorPos(&mut pt) } != 0 {
            Some((pt.x, pt.y))
        } else {
            None
        }
    }
    #[cfg(not(windows))]
    {
        None
    }
}

/// Manages a dedicated tiny 5×5 topmost non-activating layered Win32 window positioned
/// under the anchored local cursor during capture, hiding the cursor via `WM_SETCURSOR`
/// without ever mutating global system cursors.
pub struct CursorHideShield {
    #[cfg(windows)]
    inner: Option<win32::ShieldHandle>,
}

impl CursorHideShield {
    /// Spawns the lightweight background shield window thread (initially hidden).
    pub fn new() -> Self {
        #[cfg(windows)]
        {
            Self {
                inner: win32::ShieldHandle::spawn(),
            }
        }
        #[cfg(not(windows))]
        {
            Self {}
        }
    }

    /// Shows the 5×5 invisible cursor-hiding shield centered at physical coordinates `(x, y)`.
    pub fn show_at(&self, x: i32, y: i32) {
        #[cfg(windows)]
        if let Some(ref handle) = self.inner {
            handle.show_at(x, y);
        }
        #[cfg(not(windows))]
        {
            let _ = (x, y);
        }
    }

    /// Hides the shield immediately so the local cursor reappears cleanly.
    pub fn hide(&self) {
        #[cfg(windows)]
        if let Some(ref handle) = self.inner {
            handle.hide();
        }
    }

    /// Cleanly destroys the shield window and joins its worker thread.
    pub fn shutdown(&mut self) {
        #[cfg(windows)]
        if let Some(mut handle) = self.inner.take() {
            handle.shutdown();
        }
    }
}

impl Default for CursorHideShield {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for CursorHideShield {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(windows)]
mod win32 {
    use super::*;
    use std::ffi::c_void;
    use std::mem::{size_of, zeroed};
    use std::ptr;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::mpsc::sync_channel;
    use std::thread::{self, JoinHandle};

    use windows_sys::Win32::Foundation::{
        FreeLibrary, BOOL, ERROR_SUCCESS, HWND, LPARAM, LRESULT, WPARAM,
    };
    use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress, LoadLibraryW};
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER, KEY_READ, REG_DWORD,
    };
    use windows_sys::Win32::System::Threading::GetCurrentProcessId;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, EnumWindows,
        GetClassNameW, GetMessageW, GetSystemMetrics, GetWindowLongW, GetWindowThreadProcessId,
        IsWindowVisible, LoadImageW, PostMessageW, PostQuitMessage, RegisterClassW, SendMessageW,
        SetCursor, SetLayeredWindowAttributes, SetWindowPos, ShowWindow, TranslateMessage,
        UnregisterClassW, GWL_EXSTYLE, GWL_STYLE, HWND_TOPMOST, ICON_BIG, ICON_SMALL, IMAGE_ICON,
        LR_DEFAULTCOLOR, LR_SHARED, LWA_ALPHA, MA_NOACTIVATE, MSG, SM_CXICON, SM_CXSMICON,
        SM_CYICON, SM_CYSMICON, SWP_FRAMECHANGED, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE,
        SWP_NOZORDER, SWP_SHOWWINDOW, SW_HIDE, WM_APP, WM_DESTROY, WM_MOUSEACTIVATE, WM_SETCURSOR,
        WM_SETICON, WNDCLASSW, WS_CAPTION, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW,
        WS_EX_TOPMOST, WS_POPUP,
    };

    const DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1: u32 = 19;
    const DWMWA_USE_IMMERSIVE_DARK_MODE: u32 = 20;
    const DWMWA_CAPTION_COLOR: u32 = 35;
    const DWMWA_TEXT_COLOR: u32 = 36;
    const EMBEDDED_APP_ICON_ID: usize = 1;

    const WM_SHIELD_SHOW: u32 = WM_APP + 1;
    const WM_SHIELD_HIDE: u32 = WM_APP + 2;
    const WM_SHIELD_SHUTDOWN: u32 = WM_APP + 3;

    static SHIELD_CLASS_COUNTER: AtomicU32 = AtomicU32::new(1);

    type FnDwmSetWindowAttribute =
        unsafe extern "system" fn(HWND, u32, *const c_void, u32) -> i32;

    fn to_wide_null(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    struct EnumContext {
        pid: u32,
        is_dark: bool,
        dwm_set_attr: Option<FnDwmSetWindowAttribute>,
        icon_small: isize,
        icon_big: isize,
    }

    fn is_internal_helper_window(hwnd: HWND) -> bool {
        let mut buf = [0u16; 128];
        let len = unsafe { GetClassNameW(hwnd, buf.as_mut_ptr(), buf.len() as i32) };
        if len <= 0 {
            return false;
        }
        let class_name = String::from_utf16_lossy(&buf[..len as usize]);
        class_name.starts_with("btScreenTrayWindowClass")
            || class_name.starts_with("btScreenCaptureHudClass")
            || class_name.starts_with("btScreenCursorShieldClass")
    }

    unsafe extern "system" fn enum_windows_proc(hwnd: HWND, lparam: LPARAM) -> BOOL {
        let ctx = &*(lparam as *const EnumContext);

        let mut win_pid: u32 = 0;
        let _ = GetWindowThreadProcessId(hwnd, &mut win_pid);
        if win_pid != ctx.pid {
            return 1;
        }

        if IsWindowVisible(hwnd) == 0 {
            return 1;
        }

        let style = GetWindowLongW(hwnd, GWL_STYLE) as u32;
        if (style & WS_CAPTION) != WS_CAPTION {
            return 1;
        }

        let ex_style = GetWindowLongW(hwnd, GWL_EXSTYLE) as u32;
        if (ex_style & WS_EX_TOOLWINDOW) != 0 {
            return 1;
        }

        if is_internal_helper_window(hwnd) {
            return 1;
        }

        if let Some(dwm_set) = ctx.dwm_set_attr {
            let dark_val: u32 = if ctx.is_dark { 1 } else { 0 };
            let hr = dwm_set(
                hwnd,
                DWMWA_USE_IMMERSIVE_DARK_MODE,
                &dark_val as *const u32 as *const c_void,
                size_of::<u32>() as u32,
            );
            if hr != 0 {
                let _ = dwm_set(
                    hwnd,
                    DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1,
                    &dark_val as *const u32 as *const c_void,
                    size_of::<u32>() as u32,
                );
            }

            let (caption_color, text_color) = theme_chrome_colors(ctx.is_dark);
            let _ = dwm_set(
                hwnd,
                DWMWA_CAPTION_COLOR,
                &caption_color as *const u32 as *const c_void,
                size_of::<u32>() as u32,
            );
            let _ = dwm_set(
                hwnd,
                DWMWA_TEXT_COLOR,
                &text_color as *const u32 as *const c_void,
                size_of::<u32>() as u32,
            );
        }

        if ctx.icon_small != 0 {
            let _ = SendMessageW(hwnd, WM_SETICON, ICON_SMALL as usize, ctx.icon_small);
        }
        if ctx.icon_big != 0 {
            let _ = SendMessageW(hwnd, WM_SETICON, ICON_BIG as usize, ctx.icon_big);
        }

        let _ = SetWindowPos(
            hwnd,
            ptr::null_mut(),
            0,
            0,
            0,
            0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
        );

        1
    }

    pub(super) fn sync_main_window_chrome_impl(is_dark: bool) {
        let dwm_dll = to_wide_null("dwmapi.dll");
        let dwm_mod = unsafe { LoadLibraryW(dwm_dll.as_ptr()) };
        let dwm_set_attr = if !dwm_mod.is_null() {
            unsafe {
                GetProcAddress(dwm_mod, b"DwmSetWindowAttribute\0".as_ptr())
                    .map(|f| std::mem::transmute::<_, FnDwmSetWindowAttribute>(f))
            }
        } else {
            None
        };

        let hinstance = unsafe { GetModuleHandleW(ptr::null()) };
        let sm_cx = unsafe { GetSystemMetrics(SM_CXSMICON) }.max(16);
        let sm_cy = unsafe { GetSystemMetrics(SM_CYSMICON) }.max(16);
        let big_cx = unsafe { GetSystemMetrics(SM_CXICON) }.max(32);
        let big_cy = unsafe { GetSystemMetrics(SM_CYICON) }.max(32);

        let icon_small = unsafe {
            LoadImageW(
                hinstance,
                EMBEDDED_APP_ICON_ID as *const u16,
                IMAGE_ICON,
                sm_cx,
                sm_cy,
                LR_DEFAULTCOLOR | LR_SHARED,
            )
        } as isize;
        let icon_big = unsafe {
            LoadImageW(
                hinstance,
                EMBEDDED_APP_ICON_ID as *const u16,
                IMAGE_ICON,
                big_cx,
                big_cy,
                LR_DEFAULTCOLOR | LR_SHARED,
            )
        } as isize;

        let ctx = EnumContext {
            pid: unsafe { GetCurrentProcessId() },
            is_dark,
            dwm_set_attr,
            icon_small,
            icon_big,
        };

        unsafe {
            let _ = EnumWindows(
                Some(enum_windows_proc),
                &ctx as *const EnumContext as LPARAM,
            );
            if !dwm_mod.is_null() {
                let _ = FreeLibrary(dwm_mod);
            }
        }
    }

    pub(super) fn detect_system_dark_mode_impl() -> bool {
        let subkey =
            to_wide_null(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
        let val_name = to_wide_null("AppsUseLightTheme");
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
        let mut value: u32 = 1;
        let mut data_len: u32 = size_of::<u32>() as u32;
        let query_status = unsafe {
            RegQueryValueExW(
                hkey,
                val_name.as_ptr(),
                ptr::null(),
                &mut data_type,
                &mut value as *mut u32 as *mut u8,
                &mut data_len,
            )
        };
        unsafe {
            let _ = RegCloseKey(hkey);
        }

        query_status == ERROR_SUCCESS && data_type == REG_DWORD && value == 0
    }

    pub(super) struct ShieldHandle {
        hwnd_raw: usize,
        thread: Option<JoinHandle<()>>,
    }

    unsafe extern "system" fn shield_wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        match msg {
            WM_SETCURSOR => {
                let _ = SetCursor(ptr::null_mut());
                1
            }
            WM_MOUSEACTIVATE => MA_NOACTIVATE as isize,
            WM_SHIELD_SHOW => {
                let x = (wparam as isize) as i32;
                let y = lparam as i32;
                let _ = SetWindowPos(
                    hwnd,
                    HWND_TOPMOST,
                    x.saturating_sub(2),
                    y.saturating_sub(2),
                    5,
                    5,
                    SWP_NOACTIVATE | SWP_SHOWWINDOW,
                );
                let _ = SetCursor(ptr::null_mut());
                0
            }
            WM_SHIELD_HIDE => {
                let _ = ShowWindow(hwnd, SW_HIDE);
                0
            }
            WM_SHIELD_SHUTDOWN => {
                let _ = DestroyWindow(hwnd);
                0
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }

    impl ShieldHandle {
        pub(super) fn spawn() -> Option<Self> {
            let (ready_tx, ready_rx) = sync_channel::<Option<usize>>(1);

            let thread = thread::Builder::new()
                .name("btscreen-cursor-shield".to_string())
                .spawn(move || {
                    let hinstance = unsafe { GetModuleHandleW(ptr::null()) };
                    let seq = SHIELD_CLASS_COUNTER.fetch_add(1, Ordering::Relaxed);
                    let class_name = to_wide_null(&format!("btScreenCursorShieldClass_{seq}"));

                    let wc = WNDCLASSW {
                        style: 0,
                        lpfnWndProc: Some(shield_wnd_proc),
                        cbClsExtra: 0,
                        cbWndExtra: 0,
                        hInstance: hinstance,
                        hIcon: ptr::null_mut(),
                        hCursor: ptr::null_mut(),
                        hbrBackground: ptr::null_mut(),
                        lpszMenuName: ptr::null(),
                        lpszClassName: class_name.as_ptr(),
                    };

                    if unsafe { RegisterClassW(&wc) } == 0 {
                        let _ = ready_tx.send(None);
                        return;
                    }

                    let hwnd = unsafe {
                        CreateWindowExW(
                            WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                            class_name.as_ptr(),
                            ptr::null(),
                            WS_POPUP,
                            0,
                            0,
                            5,
                            5,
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
                        let _ = ready_tx.send(None);
                        return;
                    }

                    // Alpha=1: visually imperceptible while still hit-testing WM_SETCURSOR at the 5x5 anchor.
                    unsafe {
                        let _ = SetLayeredWindowAttributes(hwnd, 0, 1, LWA_ALPHA);
                    }

                    let _ = ready_tx.send(Some(hwnd as usize));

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

                    unsafe {
                        let _ = UnregisterClassW(class_name.as_ptr(), hinstance);
                    }
                })
                .ok()?;

            match ready_rx.recv().ok().flatten() {
                Some(hwnd_raw) => Some(Self {
                    hwnd_raw,
                    thread: Some(thread),
                }),
                None => {
                    let _ = thread.join();
                    None
                }
            }
        }

        pub(super) fn show_at(&self, x: i32, y: i32) {
            if self.hwnd_raw != 0 {
                unsafe {
                    let _ = PostMessageW(
                        self.hwnd_raw as HWND,
                        WM_SHIELD_SHOW,
                        (x as isize) as usize,
                        y as isize,
                    );
                }
            }
        }

        pub(super) fn hide(&self) {
            if self.hwnd_raw != 0 {
                unsafe {
                    let _ = PostMessageW(self.hwnd_raw as HWND, WM_SHIELD_HIDE, 0, 0);
                }
            }
        }

        pub(super) fn shutdown(&mut self) {
            if self.hwnd_raw != 0 {
                unsafe {
                    let _ = PostMessageW(self.hwnd_raw as HWND, WM_SHIELD_SHUTDOWN, 0, 0);
                }
                self.hwnd_raw = 0;
            }
            if let Some(handle) = self.thread.take() {
                let _ = handle.join();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colorref_constants_match_theme_window_bg_and_text_primary() {
        assert_eq!(LIGHT_WINDOW_BG_COLORREF, 0x00FA_F6F4);
        assert_eq!(DARK_WINDOW_BG_COLORREF, 0x0022_1916);
        assert_eq!(LIGHT_TEXT_COLORREF, 0x002A_170F);
        assert_eq!(DARK_TEXT_COLORREF, 0x00F9_F5F1);
        assert_eq!(
            theme_chrome_colors(false),
            (0x00FA_F6F4, 0x002A_170F)
        );
        assert_eq!(
            theme_chrome_colors(true),
            (0x0022_1916, 0x00F9_F5F1)
        );
    }

    #[test]
    fn sync_chrome_and_detect_dark_mode_do_not_panic() {
        let is_dark = detect_system_dark_mode();
        sync_main_window_chrome(is_dark);
    }

    #[test]
    fn cursor_hide_shield_lifecycle_runs_cleanly() {
        let mut shield = CursorHideShield::new();
        shield.show_at(100, 100);
        shield.hide();
        shield.shutdown();
    }
}
