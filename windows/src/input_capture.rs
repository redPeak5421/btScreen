use crate::protocol::{DisplayDescriptor, KeyboardReport, ScreenEdge};
use crate::scancode::scancode_to_hid;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

/// Default corner deadzone size (pixels) preventing accidental edge switches near monitor corners.
pub const DEFAULT_CORNER_DEADZONE_PX: i32 = 36;

/// Default outward push distance (pixels) required within the rolling window to trigger an edge crossing.
pub const DEFAULT_PUSH_THRESHOLD_PX: i32 = 14;

/// Default rolling time window (milliseconds) for accumulating outward edge push samples.
pub const DEFAULT_PUSH_WINDOW_MS: u64 = 450;

/// Maximum distance (pixels) from a monitor boundary considered "at the edge".
const EDGE_PROXIMITY_PX: i32 = 3;

/// Triple-Escape emergency exit rolling window (milliseconds).
#[cfg_attr(not(windows), allow(dead_code))]
const TRIPLE_ESC_WINDOW_MS: u64 = 2_000;

/// Events produced by the Windows low-level capture & edge-return engine.
#[derive(Debug, Clone, PartialEq)]
pub enum CapturedWinEvent {
    EdgeTriggered {
        edge: ScreenEdge,
        normalized_ratio: f32,
        display_index: u8,
    },
    RelativeMove {
        dx: i16,
        dy: i16,
    },
    MouseButton {
        buttons: u8,
    },
    Wheel {
        v: i16,
        h: i16,
    },
    Keyboard(KeyboardReport),
    ToggleHotkey {
        was_capturing: bool,
    },
    EmergencyExit,
}

#[derive(Debug, Clone, Copy)]
struct PushSample {
    timestamp_ms: u64,
    amount: i32,
}

/// Pure, deterministic state machine detecting intentional outward pushes across configured
/// outer screen edges while filtering corner deadzones (`36px`) and transient bumps (`14px`
/// within a `450ms` rolling window).
#[derive(Debug, Clone)]
pub struct EdgeReturnDetector {
    displays: Vec<DisplayDescriptor>,
    active_edges: Vec<ScreenEdge>,
    corner_deadzone_px: i32,
    push_threshold_px: i32,
    push_window_ms: u64,
    samples: VecDeque<PushSample>,
    target_display_index: Option<u8>,
    target_edge: Option<ScreenEdge>,
}

impl EdgeReturnDetector {
    /// Creates an `EdgeReturnDetector` with default btScreen thresholds (`36px` corner deadzone,
    /// `14px` outward push within `450ms`).
    pub fn new(displays: Vec<DisplayDescriptor>, active_edges: Vec<ScreenEdge>) -> Self {
        Self::with_config(
            displays,
            active_edges,
            DEFAULT_CORNER_DEADZONE_PX,
            DEFAULT_PUSH_THRESHOLD_PX,
            DEFAULT_PUSH_WINDOW_MS,
        )
    }

    /// Creates an `EdgeReturnDetector` with explicit deadzone, threshold, and window settings.
    pub fn with_config(
        displays: Vec<DisplayDescriptor>,
        active_edges: Vec<ScreenEdge>,
        corner_deadzone_px: i32,
        push_threshold_px: i32,
        push_window_ms: u64,
    ) -> Self {
        Self {
            displays,
            active_edges,
            corner_deadzone_px: corner_deadzone_px.max(0),
            push_threshold_px: push_threshold_px.max(1),
            push_window_ms: push_window_ms.max(1),
            samples: VecDeque::new(),
            target_display_index: None,
            target_edge: None,
        }
    }

    /// Replaces the known Windows display topology and active edges, resetting accumulators.
    pub fn update_topology(
        &mut self,
        displays: Vec<DisplayDescriptor>,
        active_edges: Vec<ScreenEdge>,
    ) {
        self.displays = displays;
        self.active_edges = active_edges;
        self.reset();
    }

    /// Clears all accumulated outward push samples and active edge tracking.
    pub fn reset(&mut self) {
        self.samples.clear();
        self.target_display_index = None;
        self.target_edge = None;
    }

    /// Evaluates cursor position `(x, y)` and relative movement `(dx, dy)` at monotonic
    /// timestamp `now_ms`.
    ///
    /// Returns `Some((edge, normalized_ratio, display_index))` when accumulated outward push
    /// reaches `push_threshold_px` within `push_window_ms` outside the corner deadzone.
    pub fn evaluate_cursor(
        &mut self,
        x: i32,
        y: i32,
        dx: i32,
        dy: i32,
        now_ms: u64,
    ) -> Option<(ScreenEdge, f32, u8)> {
        if self.displays.is_empty() || self.active_edges.is_empty() {
            self.reset();
            return None;
        }

        let display_idx = self.locate_display(x, y)?;
        let display = &self.displays[display_idx];

        let min_x = display.x;
        let max_x = display.x.saturating_add(display.width.max(1) as i32 - 1);
        let min_y = display.y;
        let max_y = display.y.saturating_add(display.height.max(1) as i32 - 1);

        // 1. Corner deadzone rejection (36px from both an H and V corner).
        if self.is_in_corner_deadzone(x, y, min_x, max_x, min_y, max_y) {
            self.reset();
            return None;
        }

        // 2. Identify whether cursor is near an active outer edge of this display.
        let hit_edge = self.matching_outer_edge(display_idx, x, y, dx, dy, min_x, max_x, min_y, max_y);
        let Some(edge) = hit_edge else {
            self.reset();
            return None;
        };

        // 3. Prune expired or non-monotonic samples outside the 450ms rolling window.
        while let Some(front) = self.samples.front() {
            if now_ms < front.timestamp_ms
                || now_ms.saturating_sub(front.timestamp_ms) > self.push_window_ms
            {
                self.samples.pop_front();
            } else {
                break;
            }
        }

        let display_index_u8 = display_idx.min(u8::MAX as usize) as u8;
        if self.target_display_index != Some(display_index_u8) || self.target_edge != Some(edge) {
            self.samples.clear();
            self.target_display_index = Some(display_index_u8);
            self.target_edge = Some(edge);
        }

        let outward = Self::outward_delta(edge, x, y, dx, dy, min_x, max_x, min_y, max_y);
        if outward > 0 {
            self.samples.push_back(PushSample {
                timestamp_ms: now_ms,
                amount: outward,
            });
        } else if outward < 0 {
            self.reduce_samples(-outward);
            return None;
        } else {
            return None;
        }

        let total_push: i32 = self
            .samples
            .iter()
            .fold(0i32, |acc, s| acc.saturating_add(s.amount));

        if total_push < self.push_threshold_px {
            return None;
        }

        let ratio = match edge {
            ScreenEdge::Left | ScreenEdge::Right => {
                let span = (max_y - min_y).max(1) as f32;
                ((y.clamp(min_y, max_y) - min_y) as f32 / span).clamp(0.0, 1.0)
            }
            ScreenEdge::Top | ScreenEdge::Bottom => {
                let span = (max_x - min_x).max(1) as f32;
                ((x.clamp(min_x, max_x) - min_x) as f32 / span).clamp(0.0, 1.0)
            }
        };

        self.reset();
        Some((edge, ratio, display_index_u8))
    }

    fn locate_display(&self, x: i32, y: i32) -> Option<usize> {
        // Exact hit first.
        for (i, d) in self.displays.iter().enumerate() {
            let max_x = d.x.saturating_add(d.width.max(1) as i32 - 1);
            let max_y = d.y.saturating_add(d.height.max(1) as i32 - 1);
            if x >= d.x && x <= max_x && y >= d.y && y <= max_y {
                return Some(i);
            }
        }

        // Nearest display fallback (handles pre-clamped WH_MOUSE_LL coordinates slightly outside bounds).
        self.displays
            .iter()
            .enumerate()
            .min_by_key(|(_, d)| {
                let max_x = d.x.saturating_add(d.width.max(1) as i32 - 1);
                let max_y = d.y.saturating_add(d.height.max(1) as i32 - 1);
                let dx = if x < d.x {
                    (d.x - x) as i64
                } else if x > max_x {
                    (x - max_x) as i64
                } else {
                    0
                };
                let dy = if y < d.y {
                    (d.y - y) as i64
                } else if y > max_y {
                    (y - max_y) as i64
                } else {
                    0
                };
                dx * dx + dy * dy
            })
            .map(|(i, _)| i)
    }

    fn is_in_corner_deadzone(
        &self,
        x: i32,
        y: i32,
        min_x: i32,
        max_x: i32,
        min_y: i32,
        max_y: i32,
    ) -> bool {
        if self.corner_deadzone_px <= 0 {
            return false;
        }
        let near_left = x < min_x.saturating_add(self.corner_deadzone_px);
        let near_right = x > max_x.saturating_sub(self.corner_deadzone_px);
        let near_top = y < min_y.saturating_add(self.corner_deadzone_px);
        let near_bottom = y > max_y.saturating_sub(self.corner_deadzone_px);
        (near_left || near_right) && (near_top || near_bottom)
    }

    fn has_adjacent_display(&self, self_idx: usize, probe_x: i32, probe_y: i32) -> bool {
        for (i, d) in self.displays.iter().enumerate() {
            if i == self_idx {
                continue;
            }
            let max_x = d.x.saturating_add(d.width.max(1) as i32 - 1);
            let max_y = d.y.saturating_add(d.height.max(1) as i32 - 1);
            if probe_x >= d.x && probe_x <= max_x && probe_y >= d.y && probe_y <= max_y {
                return true;
            }
        }
        false
    }

    #[allow(clippy::too_many_arguments)]
    fn matching_outer_edge(
        &self,
        display_idx: usize,
        x: i32,
        y: i32,
        dx: i32,
        dy: i32,
        min_x: i32,
        max_x: i32,
        min_y: i32,
        max_y: i32,
    ) -> Option<ScreenEdge> {
        let mut fallback: Option<ScreenEdge> = None;

        for &edge in &self.active_edges {
            let (near, probe_x, probe_y) = match edge {
                ScreenEdge::Left => (
                    x <= min_x.saturating_add(EDGE_PROXIMITY_PX),
                    min_x.saturating_sub(2),
                    y.clamp(min_y, max_y),
                ),
                ScreenEdge::Right => (
                    x >= max_x.saturating_sub(EDGE_PROXIMITY_PX),
                    max_x.saturating_add(2),
                    y.clamp(min_y, max_y),
                ),
                ScreenEdge::Top => (
                    y <= min_y.saturating_add(EDGE_PROXIMITY_PX),
                    x.clamp(min_x, max_x),
                    min_y.saturating_sub(2),
                ),
                ScreenEdge::Bottom => (
                    y >= max_y.saturating_sub(EDGE_PROXIMITY_PX),
                    x.clamp(min_x, max_x),
                    max_y.saturating_add(2),
                ),
            };

            if !near || self.has_adjacent_display(display_idx, probe_x, probe_y) {
                continue;
            }

            if Self::outward_delta(edge, x, y, dx, dy, min_x, max_x, min_y, max_y) > 0 {
                return Some(edge);
            }
            if fallback.is_none() {
                fallback = Some(edge);
            }
        }

        fallback
    }

    #[allow(clippy::too_many_arguments)]
    fn outward_delta(
        edge: ScreenEdge,
        x: i32,
        y: i32,
        dx: i32,
        dy: i32,
        min_x: i32,
        max_x: i32,
        min_y: i32,
        max_y: i32,
    ) -> i32 {
        let motion = match edge {
            ScreenEdge::Left => -dx,
            ScreenEdge::Right => dx,
            ScreenEdge::Top => -dy,
            ScreenEdge::Bottom => dy,
        };
        if motion != 0 {
            return motion;
        }

        // If cursor position overshot outside display bounds with dx==0/dy==0, count the overshoot.
        let overshoot = match edge {
            ScreenEdge::Left => (min_x - x).max(0),
            ScreenEdge::Right => (x - max_x).max(0),
            ScreenEdge::Top => (min_y - y).max(0),
            ScreenEdge::Bottom => (y - max_y).max(0),
        };
        if overshoot > 0 {
            return overshoot;
        }

        // Windows Precision Touchpads often clamp MSLLHOOKSTRUCT.pt right onto the screen
        // boundary (dx == 0) while the finger continues gliding outward. Count a small outward
        // nudge when pinned within 1px of the outer edge with minimal perpendicular drift.
        let (pinned, perp) = match edge {
            ScreenEdge::Left => (x <= min_x.saturating_add(1), dy.abs()),
            ScreenEdge::Right => (x >= max_x.saturating_sub(1), dy.abs()),
            ScreenEdge::Top => (y <= min_y.saturating_add(1), dx.abs()),
            ScreenEdge::Bottom => (y >= max_y.saturating_sub(1), dx.abs()),
        };
        if pinned && perp <= 3 {
            4
        } else {
            0
        }
    }

    /// Clamps a screen point to the owning display bounds so unclamped `WH_MOUSE_LL`
    /// edge overshoots do not invert the next outward push delta.
    pub fn clamp_point_to_displays(&self, x: i32, y: i32) -> (i32, i32) {
        if let Some(idx) = self.locate_display(x, y) {
            let d = &self.displays[idx];
            let max_x = d.x.saturating_add(d.width.max(1) as i32 - 1);
            let max_y = d.y.saturating_add(d.height.max(1) as i32 - 1);
            (x.clamp(d.x, max_x), y.clamp(d.y, max_y))
        } else {
            (x, y)
        }
    }

    fn reduce_samples(&mut self, mut amount: i32) {
        while amount > 0 {
            let Some(back) = self.samples.back_mut() else {
                break;
            };
            if back.amount <= amount {
                amount -= back.amount;
                self.samples.pop_back();
            } else {
                back.amount -= amount;
                amount = 0;
            }
        }
    }
}

/// Pure detector for triple-Escape emergency capture release (3 distinct Escape presses
/// within `1200ms`, ignoring key auto-repeat).
#[cfg_attr(not(windows), allow(dead_code))]
#[derive(Debug, Default)]
pub(crate) struct TripleEscDetector {
    press_timestamps: VecDeque<u64>,
    esc_held: bool,
}

#[cfg_attr(not(windows), allow(dead_code))]
impl TripleEscDetector {
    pub(crate) fn on_escape(&mut self, is_down: bool, now_ms: u64) -> bool {
        if !is_down {
            self.esc_held = false;
            return false;
        }
        if self.esc_held {
            // Ignore OS auto-repeat while Escape stays held down.
            return false;
        }
        self.esc_held = true;

        while let Some(&front) = self.press_timestamps.front() {
            if now_ms < front || now_ms.saturating_sub(front) > TRIPLE_ESC_WINDOW_MS {
                self.press_timestamps.pop_front();
            } else {
                break;
            }
        }

        self.press_timestamps.push_back(now_ms);
        if self.press_timestamps.len() >= 3 {
            self.press_timestamps.clear();
            true
        } else {
            false
        }
    }

    pub(crate) fn reset(&mut self) {
        self.press_timestamps.clear();
        self.esc_held = false;
    }
}

/// Pure stateful HID 6-Key-Rollover keyboard report tracker translating Windows PS/2 Set-1
/// scancodes (plus `extended` flag) into wire `KeyboardReport`s.
#[cfg_attr(not(windows), allow(dead_code))]
#[derive(Debug, Default)]
pub(crate) struct HidKeyboardTracker {
    modifiers: u8,
    pressed_keys: Vec<u8>,
}

#[cfg_attr(not(windows), allow(dead_code))]
impl HidKeyboardTracker {
    pub(crate) fn update(&mut self, scancode: u16, extended: bool, is_down: bool) -> Option<KeyboardReport> {
        let usage = scancode_to_hid(scancode, extended)?;
        let prev_modifiers = self.modifiers;
        let prev_keys = self.pressed_keys.clone();

        if (0xE0..=0xE7).contains(&usage) {
            let bit = 1u8 << (usage - 0xE0);
            if is_down {
                self.modifiers |= bit;
            } else {
                self.modifiers &= !bit;
            }
        } else if is_down {
            if !self.pressed_keys.contains(&usage) && self.pressed_keys.len() < 6 {
                self.pressed_keys.push(usage);
            }
        } else {
            self.pressed_keys.retain(|&k| k != usage);
        }

        if self.modifiers == prev_modifiers && self.pressed_keys == prev_keys {
            return None;
        }

        let mut keys = [0u8; 6];
        for (i, &k) in self.pressed_keys.iter().take(6).enumerate() {
            keys[i] = k;
        }
        Some(KeyboardReport {
            modifiers: self.modifiers,
            reserved: 0,
            keys,
        })
    }

    pub(crate) fn reset(&mut self) {
        self.modifiers = 0;
        self.pressed_keys.clear();
    }
}

type SharedTopology = Arc<Mutex<Option<(Vec<DisplayDescriptor>, Vec<ScreenEdge>)>>>;

/// Callback invoked for each captured Windows input or edge-crossing event.
pub type CaptureEventCallback = Box<dyn Fn(CapturedWinEvent) + Send + 'static>;

/// Handle owning a dedicated Win32 low-level mouse & keyboard hook thread (`WH_MOUSE_LL` +
/// `WH_KEYBOARD_LL`).
///
/// Never modifies system cursors (`SetSystemCursor` is strictly avoided). Cleanly posts
/// `WM_QUIT`, unhooks both hooks, and joins the pump thread on `stop()` or `Drop`.
pub struct Win32CaptureHandle {
    capturing: Arc<AtomicBool>,
    triple_esc_enabled: Arc<AtomicBool>,
    pending_topology: SharedTopology,
    #[cfg(windows)]
    thread_id: u32,
    join_handle: Option<JoinHandle<()>>,
}

impl Win32CaptureHandle {
    /// Spawns the dedicated capture message-pump thread and installs `WH_MOUSE_LL` &
    /// `WH_KEYBOARD_LL` hooks monitoring `return_edge` across `displays`.
    pub fn start(
        displays: Vec<DisplayDescriptor>,
        return_edge: ScreenEdge,
        on_event: CaptureEventCallback,
    ) -> anyhow::Result<Self> {
        Self::start_with_edges(displays, vec![return_edge], on_event)
    }

    /// Spawns the dedicated capture message-pump thread monitoring multiple active edges.
    pub fn start_with_edges(
        displays: Vec<DisplayDescriptor>,
        active_edges: Vec<ScreenEdge>,
        on_event: CaptureEventCallback,
    ) -> anyhow::Result<Self> {
        let capturing = Arc::new(AtomicBool::new(false));
        let triple_esc_enabled = Arc::new(AtomicBool::new(true));
        let pending_topology: SharedTopology = Arc::new(Mutex::new(None));

        #[cfg(windows)]
        {
            win32::start_capture_thread(
                displays,
                active_edges,
                on_event,
                capturing,
                triple_esc_enabled,
                pending_topology,
            )
        }

        #[cfg(not(windows))]
        {
            let _ = (displays, active_edges, on_event);
            Ok(Self {
                capturing,
                triple_esc_enabled,
                pending_topology,
                join_handle: None,
            })
        }
    }

    /// Enables or disables the triple-Escape (`Esc × 3`) emergency capture exit.
    pub fn set_triple_esc_enabled(&self, enabled: bool) {
        self.triple_esc_enabled.store(enabled, Ordering::SeqCst);
    }

    /// Returns whether triple-Escape (`Esc × 3`) emergency exit is currently enabled.
    pub fn is_triple_esc_enabled(&self) -> bool {
        self.triple_esc_enabled.load(Ordering::SeqCst)
    }

    /// Switches between passive edge-monitoring mode (`false`) and active input capture mode (`true`).
    pub fn set_capturing(&self, capturing: bool) {
        self.capturing.store(capturing, Ordering::SeqCst);
    }

    /// Returns whether the capture engine is currently swallowing local input for remote control.
    pub fn is_capturing(&self) -> bool {
        self.capturing.load(Ordering::SeqCst)
    }

    /// Asynchronously updates the display topology and active edge list used by the hook thread.
    pub fn update_displays(
        &self,
        displays: Vec<DisplayDescriptor>,
        active_edges: Vec<ScreenEdge>,
    ) {
        if let Ok(mut guard) = self.pending_topology.lock() {
            *guard = Some((displays, active_edges));
        }
    }

    /// Stops the Win32 message-pump thread cleanly by posting `WM_QUIT`, unhooking both low-level
    /// hooks, and joining the worker thread.
    pub fn stop(&mut self) {
        self.capturing.store(false, Ordering::SeqCst);

        #[cfg(windows)]
        {
            if self.thread_id != 0 {
                unsafe {
                    let _ = windows_sys::Win32::UI::WindowsAndMessaging::PostThreadMessageW(
                        self.thread_id,
                        windows_sys::Win32::UI::WindowsAndMessaging::WM_QUIT,
                        0,
                        0,
                    );
                }
                self.thread_id = 0;
            }
        }

        if let Some(handle) = self.join_handle.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for Win32CaptureHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(windows)]
mod win32 {
    use super::*;
    use crate::input_inject::BTSCREEN_INJECTED_EXTRA_INFO;
    use anyhow::Context;
    use std::cell::RefCell;
    use std::mem::zeroed;
    use std::ptr;
    use std::sync::mpsc::sync_channel;
    use std::time::Instant;
    use windows_sys::Win32::Foundation::{LPARAM, LRESULT, POINT, WPARAM};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Threading::GetCurrentThreadId;
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        GetAsyncKeyState, VK_CONTROL, VK_ESCAPE, VK_MENU, VK_TAB,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, DispatchMessageW, GetCursorPos, GetMessageW, PeekMessageW,
        SetWindowsHookExW, TranslateMessage, UnhookWindowsHookEx, HHOOK, KBDLLHOOKSTRUCT,
        LLKHF_EXTENDED, LLKHF_INJECTED, LLMHF_INJECTED, MSG, MSLLHOOKSTRUCT, PM_NOREMOVE,
        WHEEL_DELTA, WH_KEYBOARD_LL, WH_MOUSE_LL, WM_KEYDOWN, WM_KEYUP, WM_LBUTTONDOWN,
        WM_LBUTTONUP, WM_MBUTTONDOWN, WM_MBUTTONUP, WM_MOUSEHWHEEL, WM_MOUSEMOVE, WM_MOUSEWHEEL,
        WM_RBUTTONDOWN, WM_RBUTTONUP, WM_SYSKEYDOWN, WM_SYSKEYUP, WM_XBUTTONDOWN, WM_XBUTTONUP,
    };

    struct HookContext {
        mouse_hook: HHOOK,
        kbd_hook: HHOOK,
        capturing: Arc<AtomicBool>,
        triple_esc_enabled: Arc<AtomicBool>,
        pending_topology: SharedTopology,
        was_capturing: bool,
        on_event: CaptureEventCallback,
        edge_detector: EdgeReturnDetector,
        triple_esc: TripleEscDetector,
        kbd_tracker: HidKeyboardTracker,
        held_buttons: u8,
        last_pt: Option<POINT>,
        anchor_pt: Option<POINT>,
        wheel_v_rem: i32,
        wheel_h_rem: i32,
        epoch: Instant,
    }

    impl HookContext {
        fn now_ms(&self) -> u64 {
            self.epoch.elapsed().as_millis() as u64
        }

        fn sync_state(&mut self) -> bool {
            // Apply any pending display topology updates without ever blocking the hook thread.
            if let Ok(mut guard) = self.pending_topology.try_lock() {
                if let Some((displays, edges)) = guard.take() {
                    self.edge_detector.update_topology(displays, edges);
                }
            }

            let is_capturing = self.capturing.load(Ordering::Acquire);
            if is_capturing != self.was_capturing {
                self.was_capturing = is_capturing;
                self.edge_detector.reset();
                self.wheel_v_rem = 0;
                self.wheel_h_rem = 0;
                if is_capturing {
                    let mut pt = POINT { x: 0, y: 0 };
                    if unsafe { GetCursorPos(&mut pt) } != 0 {
                        self.anchor_pt = Some(pt);
                    } else {
                        self.anchor_pt = self.last_pt;
                    }
                    self.held_buttons = 0;
                    self.kbd_tracker.reset();
                    self.triple_esc.reset();
                } else {
                    self.anchor_pt = None;
                    self.held_buttons = 0;
                    self.kbd_tracker.reset();
                    self.triple_esc.reset();
                }
            }
            is_capturing
        }
    }

    thread_local! {
        static HOOK_CTX: RefCell<Option<HookContext>> = const { RefCell::new(None) };
    }

    unsafe extern "system" fn mouse_hook_proc(
        code: i32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        if code < 0 {
            return CallNextHookEx(ptr::null_mut(), code, wparam, lparam);
        }

        let info = &*(lparam as *const MSLLHOOKSTRUCT);

        // Ignore injected events (including our own Win32InputInjector output).
        if (info.flags & LLMHF_INJECTED) != 0 || info.dwExtraInfo == BTSCREEN_INJECTED_EXTRA_INFO {
            return CallNextHookEx(ptr::null_mut(), code, wparam, lparam);
        }

        let mut swallow = false;
        let msg = wparam as u32;

        HOOK_CTX.with(|cell| {
            let Ok(mut opt) = cell.try_borrow_mut() else {
                return;
            };
            let Some(ctx) = opt.as_mut() else {
                return;
            };

            let capturing = ctx.sync_state();
            let now_ms = ctx.now_ms();

            if !capturing {
                if msg == WM_MOUSEMOVE {
                    let (dx, dy) = match ctx.last_pt {
                        Some(prev) => (info.pt.x - prev.x, info.pt.y - prev.y),
                        None => (0, 0),
                    };
                    // Clamp saved previous point to display bounds so unclamped overshoot frames
                    // from Windows do not produce a negative delta on the next outward push!
                    let (cx, cy) = ctx
                        .edge_detector
                        .clamp_point_to_displays(info.pt.x, info.pt.y);
                    ctx.last_pt = Some(POINT { x: cx, y: cy });

                    if let Some((edge, normalized_ratio, display_index)) =
                        ctx.edge_detector
                            .evaluate_cursor(info.pt.x, info.pt.y, dx, dy, now_ms)
                    {
                        (ctx.on_event)(CapturedWinEvent::EdgeTriggered {
                            edge,
                            normalized_ratio,
                            display_index,
                        });
                    }
                }
                return;
            }

            // Active capture mode: swallow real hardware mouse events and stream relative deltas.
            swallow = true;

            match msg {
                WM_MOUSEMOVE => {
                    let anchor = *ctx.anchor_pt.get_or_insert(info.pt);
                    let dx = (info.pt.x - anchor.x).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                    let dy = (info.pt.y - anchor.y).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                    if dx != 0 || dy != 0 {
                        (ctx.on_event)(CapturedWinEvent::RelativeMove { dx, dy });
                    }
                }
                WM_LBUTTONDOWN | WM_LBUTTONUP | WM_RBUTTONDOWN | WM_RBUTTONUP | WM_MBUTTONDOWN
                | WM_MBUTTONUP | WM_XBUTTONDOWN | WM_XBUTTONUP => {
                    let (mask, down) = match msg {
                        WM_LBUTTONDOWN => (1u8 << 0, true),
                        WM_LBUTTONUP => (1u8 << 0, false),
                        WM_RBUTTONDOWN => (1u8 << 1, true),
                        WM_RBUTTONUP => (1u8 << 1, false),
                        WM_MBUTTONDOWN => (1u8 << 2, true),
                        WM_MBUTTONUP => (1u8 << 2, false),
                        WM_XBUTTONDOWN | WM_XBUTTONUP => {
                            let xbtn = ((info.mouseData >> 16) & 0xFFFF) as u16;
                            let bit = match xbtn {
                                1 => 1u8 << 3,
                                2 => 1u8 << 4,
                                _ => 0,
                            };
                            (bit, msg == WM_XBUTTONDOWN)
                        }
                        _ => (0, false),
                    };

                    if mask != 0 {
                        let next = if down {
                            ctx.held_buttons | mask
                        } else {
                            ctx.held_buttons & !mask
                        };
                        if next != ctx.held_buttons {
                            ctx.held_buttons = next;
                            (ctx.on_event)(CapturedWinEvent::MouseButton { buttons: next });
                        }
                    }
                }
                WM_MOUSEWHEEL => {
                    let raw = ((info.mouseData >> 16) as u16) as i16 as i32;
                    ctx.wheel_v_rem = ctx.wheel_v_rem.saturating_add(raw);
                    let notches = ctx.wheel_v_rem / (WHEEL_DELTA as i32);
                    if notches != 0 {
                        ctx.wheel_v_rem %= WHEEL_DELTA as i32;
                        let v = notches.clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                        (ctx.on_event)(CapturedWinEvent::Wheel { v, h: 0 });
                    }
                }
                WM_MOUSEHWHEEL => {
                    let raw = ((info.mouseData >> 16) as u16) as i16 as i32;
                    ctx.wheel_h_rem = ctx.wheel_h_rem.saturating_add(raw);
                    let notches = ctx.wheel_h_rem / (WHEEL_DELTA as i32);
                    if notches != 0 {
                        ctx.wheel_h_rem %= WHEEL_DELTA as i32;
                        let h = notches.clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                        (ctx.on_event)(CapturedWinEvent::Wheel { v: 0, h });
                    }
                }
                _ => {
                    swallow = false;
                }
            }
        });

        if swallow {
            1
        } else {
            CallNextHookEx(ptr::null_mut(), code, wparam, lparam)
        }
    }

    unsafe extern "system" fn keyboard_hook_proc(
        code: i32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        if code < 0 {
            return CallNextHookEx(ptr::null_mut(), code, wparam, lparam);
        }

        let info = &*(lparam as *const KBDLLHOOKSTRUCT);

        // Ignore injected events (including our own Win32InputInjector output).
        if (info.flags & LLKHF_INJECTED) != 0 || info.dwExtraInfo == BTSCREEN_INJECTED_EXTRA_INFO {
            return CallNextHookEx(ptr::null_mut(), code, wparam, lparam);
        }

        let mut swallow = false;
        let msg = wparam as u32;
        let is_down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
        let is_up = msg == WM_KEYUP || msg == WM_SYSKEYUP;

        if is_down || is_up {
            HOOK_CTX.with(|cell| {
                let Ok(mut opt) = cell.try_borrow_mut() else {
                    return;
                };
                let Some(ctx) = opt.as_mut() else {
                    return;
                };

                let capturing = ctx.sync_state();
                let now_ms = ctx.now_ms();
                let extended = (info.flags & LLKHF_EXTENDED) != 0;
                let scancode = (info.scanCode & 0xFFFF) as u16;

                // Instant 1-press toggle hotkey: Ctrl + Alt + Tab (matches macOS toggleHotkey)
                if is_down && info.vkCode == VK_TAB as u32 {
                    let ctrl_down = (unsafe { GetAsyncKeyState(VK_CONTROL as i32) } as u16 & 0x8000) != 0
                        || (ctx.kbd_tracker.modifiers & 0x11) != 0;
                    let alt_down = (unsafe { GetAsyncKeyState(VK_MENU as i32) } as u16 & 0x8000) != 0
                        || (ctx.kbd_tracker.modifiers & 0x44) != 0;
                    if ctrl_down && alt_down {
                        if capturing {
                            ctx.capturing.store(false, Ordering::SeqCst);
                            ctx.was_capturing = false;
                            ctx.kbd_tracker.reset();
                            ctx.held_buttons = 0;
                            ctx.anchor_pt = None;
                        }
                        (ctx.on_event)(CapturedWinEvent::ToggleHotkey {
                            was_capturing: capturing,
                        });
                        swallow = true;
                        return;
                    }
                }

                // Triple-Escape emergency release (2000ms window, matches VK_ESCAPE or HW scancode 0x01).
                let is_esc = info.vkCode == VK_ESCAPE as u32 || (scancode == 0x01 && !extended);
                if is_esc {
                    if ctx.triple_esc_enabled.load(Ordering::Relaxed) {
                        if ctx.triple_esc.on_escape(is_down, now_ms) {
                            ctx.capturing.store(false, Ordering::SeqCst);
                            ctx.was_capturing = false;
                            ctx.kbd_tracker.reset();
                            ctx.held_buttons = 0;
                            ctx.anchor_pt = None;
                            (ctx.on_event)(CapturedWinEvent::EmergencyExit);
                            swallow = true;
                            return;
                        }
                    } else {
                        ctx.triple_esc.reset();
                    }
                }

                if !capturing {
                    return;
                }

                swallow = true;
                if let Some(report) = ctx.kbd_tracker.update(scancode, extended, is_down) {
                    (ctx.on_event)(CapturedWinEvent::Keyboard(report));
                }
            });
        }

        if swallow {
            1
        } else {
            CallNextHookEx(ptr::null_mut(), code, wparam, lparam)
        }
    }

    pub fn start_capture_thread(
        displays: Vec<DisplayDescriptor>,
        active_edges: Vec<ScreenEdge>,
        on_event: CaptureEventCallback,
        capturing: Arc<AtomicBool>,
        triple_esc_enabled: Arc<AtomicBool>,
        pending_topology: SharedTopology,
    ) -> anyhow::Result<Win32CaptureHandle> {
        let (ready_tx, ready_rx) = sync_channel::<anyhow::Result<u32>>(1);
        let thread_capturing = Arc::clone(&capturing);
        let thread_triple_esc = Arc::clone(&triple_esc_enabled);
        let thread_topology = Arc::clone(&pending_topology);

        let join_handle = std::thread::Builder::new()
            .name("btscreen-win32-hooks".to_string())
            .spawn(move || {
                // Guarantee Per-Monitor V2 DPI awareness on the WH_MOUSE_LL hook thread so
                // MSLLHOOKSTRUCT.pt always matches physical display pixels on 150%/175%/200% laptops.
                crate::display_edid::ensure_per_monitor_dpi_awareness();

                // Force creation of the thread message queue before reporting our thread ID
                // so PostThreadMessageW(WM_QUIT) from stop() can never race with startup.
                let mut init_msg: MSG = unsafe { zeroed() };
                unsafe {
                    PeekMessageW(&mut init_msg, ptr::null_mut(), 0, 0, PM_NOREMOVE);
                }

                let hmod = unsafe { GetModuleHandleW(ptr::null()) };
                let mouse_hook = unsafe {
                    SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_hook_proc), hmod, 0)
                };
                if mouse_hook.is_null() {
                    let _ = ready_tx.send(Err(anyhow::anyhow!(
                        "SetWindowsHookExW(WH_MOUSE_LL) failed"
                    )));
                    return;
                }

                let kbd_hook = unsafe {
                    SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard_hook_proc), hmod, 0)
                };
                if kbd_hook.is_null() {
                    unsafe {
                        let _ = UnhookWindowsHookEx(mouse_hook);
                    }
                    let _ = ready_tx.send(Err(anyhow::anyhow!(
                        "SetWindowsHookExW(WH_KEYBOARD_LL) failed"
                    )));
                    return;
                }

                let tid = unsafe { GetCurrentThreadId() };

                HOOK_CTX.with(|cell| {
                    *cell.borrow_mut() = Some(HookContext {
                        mouse_hook,
                        kbd_hook,
                        capturing: thread_capturing,
                        triple_esc_enabled: thread_triple_esc,
                        pending_topology: thread_topology,
                        was_capturing: false,
                        on_event,
                        edge_detector: EdgeReturnDetector::new(displays, active_edges),
                        triple_esc: TripleEscDetector::default(),
                        kbd_tracker: HidKeyboardTracker::default(),
                        held_buttons: 0,
                        last_pt: None,
                        anchor_pt: None,
                        wheel_v_rem: 0,
                        wheel_h_rem: 0,
                        epoch: Instant::now(),
                    });
                });

                let _ = ready_tx.send(Ok(tid));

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

                HOOK_CTX.with(|cell| {
                    if let Some(ctx) = cell.borrow_mut().take() {
                        unsafe {
                            let _ = UnhookWindowsHookEx(ctx.mouse_hook);
                            let _ = UnhookWindowsHookEx(ctx.kbd_hook);
                        }
                    }
                });
            })
            .context("failed to spawn Win32 input capture thread")?;

        let thread_id = ready_rx
            .recv()
            .context("Win32 capture thread terminated before initialization")??;

        Ok(Win32CaptureHandle {
            capturing,
            triple_esc_enabled,
            pending_topology,
            thread_id,
            join_handle: Some(join_handle),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_primary_display() -> DisplayDescriptor {
        DisplayDescriptor {
            id: "DISPLAY1".into(),
            name: "Primary".into(),
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
            width_mm: 527.0,
            height_mm: 296.0,
            dpi_scale: 1.0,
            is_primary: true,
        }
    }

    #[test]
    fn edge_detector_triggers_after_14px_outward_push_within_450ms() {
        let mut det = EdgeReturnDetector::new(vec![sample_primary_display()], vec![ScreenEdge::Left]);

        // Below threshold: 5 + 8 = 13px -> None
        assert_eq!(det.evaluate_cursor(0, 540, -5, 0, 1000), None);
        assert_eq!(det.evaluate_cursor(0, 540, -8, 0, 1100), None);

        // +1px -> reaches 14px within 450ms window -> triggers!
        let triggered = det.evaluate_cursor(0, 540, -1, 0, 1200);
        let Some((edge, ratio, idx)) = triggered else {
            panic!("expected left edge trigger");
        };
        assert_eq!(edge, ScreenEdge::Left);
        assert_eq!(idx, 0);
        assert!((ratio - (540.0 / 1079.0)).abs() < 1e-4);

        // Accumulator reset after trigger: small follow-up push does not immediately double-fire
        assert_eq!(det.evaluate_cursor(0, 540, -5, 0, 1210), None);
    }

    #[test]
    fn edge_detector_blocks_36px_corner_deadzone() {
        let mut det = EdgeReturnDetector::new(
            vec![sample_primary_display()],
            vec![ScreenEdge::Left, ScreenEdge::Right, ScreenEdge::Top, ScreenEdge::Bottom],
        );

        // Top-left corner (y = 20 < 36)
        assert_eq!(det.evaluate_cursor(0, 20, -30, 0, 100), None);
        // Bottom-left corner (y = 1060 > 1079 - 36)
        assert_eq!(det.evaluate_cursor(0, 1060, -30, 0, 120), None);
        // Top-right corner (x = 1919, y = 35)
        assert_eq!(det.evaluate_cursor(1919, 35, 30, 0, 140), None);
        // Bottom-right corner (x = 1900, y = 1079)
        assert_eq!(det.evaluate_cursor(1900, 1079, 0, 30, 160), None);

        // Just outside top-left deadzone (y = 36) -> allowed to trigger!
        assert!(det.evaluate_cursor(0, 36, -20, 0, 200).is_some());
    }

    #[test]
    fn edge_detector_expires_samples_after_450ms_window() {
        let mut det =
            EdgeReturnDetector::new(vec![sample_primary_display()], vec![ScreenEdge::Right]);

        assert_eq!(det.evaluate_cursor(1919, 500, 10, 0, 1000), None);
        // 451ms later -> first sample expired; 10px alone is < 14px
        assert_eq!(det.evaluate_cursor(1919, 500, 10, 0, 1451), None);
        // 100ms later -> 10 + 4 = 14px -> triggers
        assert!(det.evaluate_cursor(1919, 500, 4, 0, 1551).is_some());
    }

    #[test]
    fn edge_detector_damps_pullback_and_ignores_interior_edges_between_monitors() {
        let left_mon = sample_primary_display();
        let right_mon = DisplayDescriptor {
            id: "DISPLAY2".into(),
            name: "Right".into(),
            x: 1920,
            y: 0,
            width: 1920,
            height: 1080,
            width_mm: 527.0,
            height_mm: 296.0,
            dpi_scale: 1.0,
            is_primary: false,
        };
        let mut det = EdgeReturnDetector::new(
            vec![left_mon, right_mon],
            vec![ScreenEdge::Left, ScreenEdge::Right],
        );

        // Interior seam at x=1919 (right edge of monitor 0 touches monitor 1) must NOT trigger!
        assert_eq!(det.evaluate_cursor(1919, 500, 30, 0, 100), None);
        // Interior seam at x=1920 (left edge of monitor 1 touches monitor 0) must NOT trigger!
        assert_eq!(det.evaluate_cursor(1920, 500, -30, 0, 120), None);

        // Outer right edge of monitor 1 (x=3839) with pullback damping:
        assert_eq!(det.evaluate_cursor(3839, 500, 10, 0, 200), None);
        // Pull back 6px -> remaining accumulated push is 4px
        assert_eq!(det.evaluate_cursor(3839, 500, -6, 0, 220), None);
        // Push 8px -> total 12px < 14px -> still None
        assert_eq!(det.evaluate_cursor(3839, 500, 8, 0, 240), None);
        // Push 2px -> total 14px -> triggers on display_index = 1!
        let hit = det.evaluate_cursor(3839, 500, 2, 0, 260);
        assert!(matches!(hit, Some((ScreenEdge::Right, _, 1))));
    }

    #[test]
    fn edge_detector_reset_clears_accumulated_push() {
        let mut det = EdgeReturnDetector::new(vec![sample_primary_display()], vec![ScreenEdge::Top]);
        assert_eq!(det.evaluate_cursor(960, 0, 0, -12, 100), None);
        det.reset();
        // After reset, 4px should NOT combine with prior 12px
        assert_eq!(det.evaluate_cursor(960, 0, 0, -4, 150), None);
    }

    #[test]
    fn triple_escape_detector_ignores_repeat_and_triggers_on_third_tap() {
        let mut esc = TripleEscDetector::default();
        assert!(!esc.on_escape(true, 100));
        // Auto-repeat while still held must not count
        assert!(!esc.on_escape(true, 150));
        assert!(!esc.on_escape(true, 200));
        assert!(!esc.on_escape(false, 220));

        assert!(!esc.on_escape(true, 400));
        assert!(!esc.on_escape(false, 450));

        // Third distinct press within 1200ms -> triggers!
        assert!(esc.on_escape(true, 800));
        assert!(!esc.on_escape(false, 850));

        // After triggering, state resets cleanly
        assert!(!esc.on_escape(true, 900));
    }

    #[test]
    fn hid_keyboard_tracker_tracks_modifiers_and_6kro() {
        let mut tracker = HidKeyboardTracker::default();
        // Left Ctrl scancode 0x1D (non-extended) -> HID 0xE0 -> modifier bit 0
        let r1 = tracker.update(0x1D, false, true).expect("ctrl down");
        assert_eq!(r1.modifiers, 0x01);
        assert_eq!(r1.keys, [0; 6]);

        // 'A' scancode 0x1E -> HID 0x04
        let r2 = tracker.update(0x1E, false, true).expect("a down");
        assert_eq!(r2.modifiers, 0x01);
        assert_eq!(r2.keys[0], 0x04);

        // Key repeat of 'A' produces None (deduplicated)
        assert_eq!(tracker.update(0x1E, false, true), None);

        // Release 'A'
        let r3 = tracker.update(0x1E, false, false).expect("a up");
        assert_eq!(r3.modifiers, 0x01);
        assert_eq!(r3.keys, [0; 6]);
    }

    #[test]
    fn edge_detector_handles_clamped_touchpad_push_and_clamp_point() {
        let mut det = EdgeReturnDetector::new(vec![sample_primary_display()], vec![ScreenEdge::Right]);
        // Clamping overshoot point back to display edge (1919)
        assert_eq!(det.clamp_point_to_displays(1930, 500), (1919, 500));

        // Precision Touchpad pinned at right edge (x = 1919, dx = 0, dy = 0): 4 ticks * 4px = 16px >= 14px
        assert_eq!(det.evaluate_cursor(1919, 500, 0, 0, 100), None);
        assert_eq!(det.evaluate_cursor(1919, 500, 0, 0, 120), None);
        assert_eq!(det.evaluate_cursor(1919, 500, 0, 0, 140), None);
        assert!(det.evaluate_cursor(1919, 500, 0, 0, 160).is_some());
    }

    #[test]
    fn triple_escape_triggers_within_two_second_window() {
        let mut esc = TripleEscDetector::default();
        assert!(!esc.on_escape(true, 100));
        assert!(!esc.on_escape(false, 180));
        assert!(!esc.on_escape(true, 900));
        assert!(!esc.on_escape(false, 980));
        // 1700ms after first press (< 2000ms) -> triggers cleanly!
        assert!(esc.on_escape(true, 1800));
    }

    #[test]
    fn capture_handle_toggles_triple_esc_flag_cleanly() {
        let mut handle = Win32CaptureHandle::start(
            vec![sample_primary_display()],
            ScreenEdge::Right,
            Box::new(|_| {}),
        )
        .expect("start capture handle");
        assert!(handle.is_triple_esc_enabled());
        handle.set_triple_esc_enabled(false);
        assert!(!handle.is_triple_esc_enabled());
        handle.set_triple_esc_enabled(true);
        assert!(handle.is_triple_esc_enabled());
        handle.stop();
    }
}
