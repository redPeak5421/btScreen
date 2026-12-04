#![deny(unused_must_use)]

//! Top-center floating capture HUD pill window mirroring macOS `CaptureHUDWindow.swift`.
//!
//! Runs a lightweight dedicated Win32 thread hosting a topmost, non-activating,
//! click-through (`WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`)
//! rounded dark capsule (`#111827`, alpha 228) with an emerald live status dot and
//! crisp `Microsoft YaHei UI` shortcut hint text.

/// Truncates overly long device names for compact pill display (matching macOS `CaptureHUDWindow`).
pub fn truncate_device_name(device_name: &str) -> String {
    let trimmed = device_name.trim();
    if trimmed.is_empty() {
        return "远端设备".to_string();
    }
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() > 22 {
        format!("{}…", chars[..20].iter().collect::<String>())
    } else {
        trimmed.to_string()
    }
}

/// Formats the floating capture HUD capsule text.
pub fn format_hud_text(device_name: &str) -> String {
    let display_name = truncate_device_name(device_name);
    format!("正在控制 {display_name}  ·  Ctrl+Alt+Tab 切换设备  ·  Esc×3 返回")
}

/// Controller for the topmost non-activating floating capture HUD pill.
pub struct CaptureHudController {
    #[cfg(windows)]
    inner: Option<win32::HudHandle>,
}

impl CaptureHudController {
    /// Spawns the lightweight background HUD window thread (initially hidden).
    pub fn spawn() -> Self {
        #[cfg(windows)]
        {
            Self {
                inner: win32::HudHandle::spawn(),
            }
        }
        #[cfg(not(windows))]
        {
            Self {}
        }
    }

    /// Shows or updates the top-center capture HUD capsule for `device_name`.
    pub fn show(&self, device_name: &str) {
        let text = format_hud_text(device_name);
        #[cfg(windows)]
        if let Some(ref handle) = self.inner {
            handle.show(text);
        }
        #[cfg(not(windows))]
        {
            let _ = text;
        }
    }

    /// Hides the HUD capsule immediately.
    pub fn hide(&self) {
        #[cfg(windows)]
        if let Some(ref handle) = self.inner {
            handle.hide();
        }
    }

    /// Cleanly destroys the HUD window, releases GDI resources, and joins its worker thread.
    pub fn shutdown(&mut self) {
        #[cfg(windows)]
        if let Some(mut handle) = self.inner.take() {
            handle.shutdown();
        }
    }
}

impl Drop for CaptureHudController {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(windows)]
mod win32 {
    use std::cell::RefCell;
    use std::mem::zeroed;
    use std::ptr;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::mpsc::sync_channel;
    use std::sync::{Arc, Mutex};
    use std::thread::{self, JoinHandle};

    use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, SIZE, WPARAM};
    use windows_sys::Win32::Graphics::Gdi::{
        BeginPaint, CreateFontW, CreatePen, CreateRoundRectRgn, CreateSolidBrush, DeleteObject,
        DrawTextW, Ellipse, EndPaint, GetDC, GetTextExtentPoint32W, InvalidateRect, ReleaseDC,
        RoundRect, SelectObject, SetBkMode, SetTextColor, SetWindowRgn, CLEARTYPE_QUALITY,
        CLIP_DEFAULT_PRECIS, DEFAULT_CHARSET, DEFAULT_PITCH, DT_END_ELLIPSIS, DT_LEFT,
        DT_NOPREFIX, DT_SINGLELINE, DT_VCENTER, FF_SWISS, FW_SEMIBOLD, HFONT, OUT_DEFAULT_PRECIS,
        PAINTSTRUCT, PS_SOLID, TRANSPARENT,
    };
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GetClientRect,
        GetMessageW, GetSystemMetrics, PostMessageW, PostQuitMessage, RegisterClassW,
        SetLayeredWindowAttributes, SetWindowPos, ShowWindow, TranslateMessage, UnregisterClassW,
        HWND_TOPMOST, LWA_ALPHA, MA_NOACTIVATE, MSG, SM_CXSCREEN, SWP_NOACTIVATE, SWP_SHOWWINDOW,
        SW_HIDE, WM_APP, WM_DESTROY, WM_ERASEBKGND, WM_MOUSEACTIVATE, WM_PAINT, WNDCLASSW,
        WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT,
        WS_POPUP,
    };

    const WM_HUD_SHOW: u32 = WM_APP + 10;
    const WM_HUD_HIDE: u32 = WM_APP + 11;
    const WM_HUD_SHUTDOWN: u32 = WM_APP + 12;

    const HUD_HEIGHT_PX: i32 = 38;
    const HUD_TOP_MARGIN_PX: i32 = 18;
    const HUD_ALPHA: u8 = 228;

    // COLORREF is 0x00BBGGRR
    const CAPSULE_BG_COLOR: u32 = 0x0027_1811; // #111827
    const EMERALD_COLOR: u32 = 0x0081_B910; // #10B981
    const TEXT_WHITE_COLOR: u32 = 0x00FC_FAF8; // #F8FAFC

    static HUD_CLASS_COUNTER: AtomicU32 = AtomicU32::new(1);

    fn to_wide_null(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    struct HudState {
        shared_text: Arc<Mutex<String>>,
        font: HFONT,
    }

    thread_local! {
        static HUD_STATE: RefCell<Option<HudState>> = const { RefCell::new(None) };
    }

    fn measure_and_position(hwnd: HWND, text: &str, font: HFONT) {
        let wide: Vec<u16> = text.encode_utf16().collect();
        let screen_w = unsafe { GetSystemMetrics(SM_CXSCREEN) }.max(640);
        let max_w = (screen_w - 48).max(320);

        let mut text_w: i32 = 380;
        unsafe {
            let hdc = GetDC(hwnd);
            if !hdc.is_null() {
                let prev = if !font.is_null() {
                    SelectObject(hdc, font)
                } else {
                    ptr::null_mut()
                };
                let mut sz = SIZE { cx: 0, cy: 0 };
                if !wide.is_empty()
                    && GetTextExtentPoint32W(hdc, wide.as_ptr(), wide.len() as i32, &mut sz) != 0
                {
                    text_w = sz.cx;
                }
                if !prev.is_null() {
                    let _ = SelectObject(hdc, prev);
                }
                let _ = ReleaseDC(hwnd, hdc);
            }
        }

        // Left padding (16) + emerald dot (8) + gap (10) + text + right padding (18)
        let width = (text_w + 52).clamp(300, max_w);
        let height = HUD_HEIGHT_PX;
        let x = ((screen_w - width) / 2).max(16);

        unsafe {
            let rgn = CreateRoundRectRgn(0, 0, width + 1, height + 1, height, height);
            if !rgn.is_null() {
                // On success, Windows owns the region handle; only delete on failure.
                if SetWindowRgn(hwnd, rgn, 1) == 0 {
                    let _ = DeleteObject(rgn);
                }
            }
            let _ = SetWindowPos(
                hwnd,
                HWND_TOPMOST,
                x,
                HUD_TOP_MARGIN_PX,
                width,
                height,
                SWP_NOACTIVATE | SWP_SHOWWINDOW,
            );
            let _ = InvalidateRect(hwnd, ptr::null(), 1);
        }
    }

    unsafe fn paint_hud(hwnd: HWND, text: &str, font: HFONT) {
        let mut ps: PAINTSTRUCT = zeroed();
        let hdc = BeginPaint(hwnd, &mut ps);
        if hdc.is_null() {
            return;
        }

        let mut rc: RECT = zeroed();
        let _ = GetClientRect(hwnd, &mut rc);
        let w = rc.right - rc.left;
        let h = rc.bottom - rc.top;

        // 1. Dark rounded capsule background (#111827) with subtle emerald outline (#10B981)
        let bg_brush = CreateSolidBrush(CAPSULE_BG_COLOR);
        let border_pen = CreatePen(PS_SOLID, 1, EMERALD_COLOR);
        let old_brush = SelectObject(hdc, bg_brush);
        let old_pen = SelectObject(hdc, border_pen);
        let _ = RoundRect(hdc, 0, 0, w, h, h, h);

        // 2. Emerald live status dot (8x8 centered vertically on left)
        let dot_brush = CreateSolidBrush(EMERALD_COLOR);
        let _ = SelectObject(hdc, dot_brush);
        let dot_size = 8;
        let dot_x = 16;
        let dot_y = (h - dot_size) / 2;
        let _ = Ellipse(hdc, dot_x, dot_y, dot_x + dot_size, dot_y + dot_size);

        let _ = SelectObject(hdc, old_brush);
        let _ = SelectObject(hdc, old_pen);
        let _ = DeleteObject(dot_brush);
        let _ = DeleteObject(bg_brush);
        let _ = DeleteObject(border_pen);

        // 3. White crisp text (`Microsoft YaHei UI`)
        let old_font = if !font.is_null() {
            SelectObject(hdc, font)
        } else {
            ptr::null_mut()
        };
        let _ = SetBkMode(hdc, TRANSPARENT as i32);
        let _ = SetTextColor(hdc, TEXT_WHITE_COLOR);

        let mut text_rc = RECT {
            left: dot_x + dot_size + 10,
            top: 0,
            right: (w - 16).max(dot_x + dot_size + 12),
            bottom: h,
        };
        let mut wide: Vec<u16> = text.encode_utf16().collect();
        if !wide.is_empty() {
            let _ = DrawTextW(
                hdc,
                wide.as_mut_ptr(),
                wide.len() as i32,
                &mut text_rc,
                DT_SINGLELINE | DT_VCENTER | DT_LEFT | DT_NOPREFIX | DT_END_ELLIPSIS,
            );
        }

        if !old_font.is_null() {
            let _ = SelectObject(hdc, old_font);
        }

        let _ = EndPaint(hwnd, &ps);
    }

    unsafe extern "system" fn hud_wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        match msg {
            WM_MOUSEACTIVATE => MA_NOACTIVATE as isize,
            WM_ERASEBKGND => 1,
            WM_HUD_SHOW => {
                HUD_STATE.with(|cell| {
                    if let Ok(opt) = cell.try_borrow() {
                        if let Some(state) = opt.as_ref() {
                            let text = state
                                .shared_text
                                .lock()
                                .map(|g| g.clone())
                                .unwrap_or_default();
                            measure_and_position(hwnd, &text, state.font);
                        }
                    }
                });
                0
            }
            WM_HUD_HIDE => {
                let _ = ShowWindow(hwnd, SW_HIDE);
                0
            }
            WM_HUD_SHUTDOWN => {
                let _ = DestroyWindow(hwnd);
                0
            }
            WM_PAINT => {
                HUD_STATE.with(|cell| {
                    if let Ok(opt) = cell.try_borrow() {
                        if let Some(state) = opt.as_ref() {
                            let text = state
                                .shared_text
                                .lock()
                                .map(|g| g.clone())
                                .unwrap_or_default();
                            paint_hud(hwnd, &text, state.font);
                        }
                    }
                });
                0
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }

    pub(super) struct HudHandle {
        hwnd_raw: usize,
        shared_text: Arc<Mutex<String>>,
        thread: Option<JoinHandle<()>>,
    }

    impl HudHandle {
        pub(super) fn spawn() -> Option<Self> {
            let shared_text = Arc::new(Mutex::new(String::new()));
            let thread_text = Arc::clone(&shared_text);
            let (ready_tx, ready_rx) = sync_channel::<Option<usize>>(1);

            let thread = thread::Builder::new()
                .name("btscreen-capture-hud".to_string())
                .spawn(move || {
                    let hinstance = unsafe { GetModuleHandleW(ptr::null()) };
                    let seq = HUD_CLASS_COUNTER.fetch_add(1, Ordering::Relaxed);
                    let class_name = to_wide_null(&format!("btScreenCaptureHudClass_{seq}"));

                    let wc = WNDCLASSW {
                        style: 0,
                        lpfnWndProc: Some(hud_wnd_proc),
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
                            WS_EX_LAYERED
                                | WS_EX_TRANSPARENT
                                | WS_EX_TOPMOST
                                | WS_EX_TOOLWINDOW
                                | WS_EX_NOACTIVATE,
                            class_name.as_ptr(),
                            ptr::null(),
                            WS_POPUP,
                            0,
                            HUD_TOP_MARGIN_PX,
                            380,
                            HUD_HEIGHT_PX,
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

                    unsafe {
                        let _ = SetLayeredWindowAttributes(hwnd, 0, HUD_ALPHA, LWA_ALPHA);
                    }

                    let face = to_wide_null("Microsoft YaHei UI");
                    let font = unsafe {
                        CreateFontW(
                            -14,
                            0,
                            0,
                            0,
                            FW_SEMIBOLD as i32,
                            0,
                            0,
                            0,
                            DEFAULT_CHARSET as u32,
                            OUT_DEFAULT_PRECIS as u32,
                            CLIP_DEFAULT_PRECIS as u32,
                            CLEARTYPE_QUALITY as u32,
                            (DEFAULT_PITCH | FF_SWISS) as u32,
                            face.as_ptr(),
                        )
                    };

                    HUD_STATE.with(|cell| {
                        *cell.borrow_mut() = Some(HudState {
                            shared_text: thread_text,
                            font,
                        });
                    });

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

                    HUD_STATE.with(|cell| {
                        if let Some(state) = cell.borrow_mut().take() {
                            if !state.font.is_null() {
                                unsafe {
                                    let _ = DeleteObject(state.font);
                                }
                            }
                        }
                    });

                    unsafe {
                        let _ = UnregisterClassW(class_name.as_ptr(), hinstance);
                    }
                })
                .ok()?;

            match ready_rx.recv().ok().flatten() {
                Some(hwnd_raw) => Some(Self {
                    hwnd_raw,
                    shared_text,
                    thread: Some(thread),
                }),
                None => {
                    let _ = thread.join();
                    None
                }
            }
        }

        pub(super) fn show(&self, text: String) {
            if let Ok(mut guard) = self.shared_text.lock() {
                *guard = text;
            }
            if self.hwnd_raw != 0 {
                unsafe {
                    let _ = PostMessageW(self.hwnd_raw as HWND, WM_HUD_SHOW, 0, 0);
                }
            }
        }

        pub(super) fn hide(&self) {
            if self.hwnd_raw != 0 {
                unsafe {
                    let _ = PostMessageW(self.hwnd_raw as HWND, WM_HUD_HIDE, 0, 0);
                }
            }
        }

        pub(super) fn shutdown(&mut self) {
            if self.hwnd_raw != 0 {
                unsafe {
                    let _ = PostMessageW(self.hwnd_raw as HWND, WM_HUD_SHUTDOWN, 0, 0);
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
    fn hud_text_formats_and_truncates_long_device_names() {
        assert_eq!(
            format_hud_text("iPhone 16 Pro"),
            "正在控制 iPhone 16 Pro  ·  Ctrl+Alt+Tab 切换设备  ·  Esc×3 返回"
        );
        assert_eq!(truncate_device_name("   "), "远端设备");

        let long = "VeryLongRemoteWorkstationDisplayName2026";
        let truncated = truncate_device_name(long);
        assert!(truncated.ends_with('…'));
        assert_eq!(truncated.chars().count(), 21);
    }

    #[test]
    fn capture_hud_controller_lifecycle_runs_cleanly() {
        let mut hud = CaptureHudController::spawn();
        hud.show("iPhone 16 Pro");
        hud.hide();
        hud.shutdown();
    }
}
