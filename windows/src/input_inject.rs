use crate::protocol::{ConsumerReport, KeyboardReport, PointerHighResReport, PointerReport};
use crate::scancode::{hid_to_scancode, KeyTransition, KeyboardStateDiffer, WinScancode};

/// Magic `dwExtraInfo` marker tagged onto all btScreen-synthesized Win32 input events
/// so our low-level hooks in `input_capture` can unambiguously recognize self-injected events.
pub const BTSCREEN_INJECTED_EXTRA_INFO: usize = 0x4254_5343; // "BTSC"

/// Standard Windows wheel notch increment (`WHEEL_DELTA`).
const WIN_WHEEL_DELTA: i32 = 120;

// USB HID Consumer Control bitmask positions matching `macos/Sources/BTScreenCore/Contracts.swift`
// and `HIDDescriptor.swift`.
const CONSUMER_BIT_PLAY_PAUSE: u16 = 1 << 7; // 0x00CD Play/Pause
const CONSUMER_BIT_NEXT_TRACK: u16 = 1 << 8; // 0x00B5 Scan Next Track
const CONSUMER_BIT_PREV_TRACK: u16 = 1 << 9; // 0x00B6 Scan Previous Track
const CONSUMER_BIT_VOLUME_UP: u16 = 1 << 10; // 0x00E9 Volume Increment
const CONSUMER_BIT_VOLUME_DOWN: u16 = 1 << 11; // 0x00EA Volume Decrement
const CONSUMER_BIT_MUTE: u16 = 1 << 12; // 0x00E2 Mute
#[allow(dead_code)]
const CONSUMER_BIT_POWER: u16 = 1 << 13; // 0x0030 Power — EXPLICITLY IGNORED on Windows!

/// Bitmask of safe media-only Consumer Control keys permitted on Windows.
/// Bit 13 (`0x0030 Power`) and iOS-specific system bits are deliberately excluded.
const SAFE_CONSUMER_MEDIA_MASK: u16 = CONSUMER_BIT_PLAY_PAUSE
    | CONSUMER_BIT_NEXT_TRACK
    | CONSUMER_BIT_PREV_TRACK
    | CONSUMER_BIT_VOLUME_UP
    | CONSUMER_BIT_VOLUME_DOWN
    | CONSUMER_BIT_MUTE;

/// Platform-agnostic trait for injecting remote HID input reports into the local OS.
pub trait InputInjector: Send {
    fn apply_keyboard(&mut self, report: &KeyboardReport);
    fn apply_pointer(&mut self, report: &PointerReport);
    fn apply_pointer_high_res(&mut self, report: &PointerHighResReport);
    fn apply_consumer(&mut self, report: &ConsumerReport);
    fn warp_cursor(&mut self, x: i32, y: i32);
    fn release_all(&mut self);
}

#[derive(Debug, Clone, Copy)]
enum PendingMouseEvent {
    Move { dx: i32, dy: i32 },
    Button { bit: u8, down: bool },
    WheelV(i32),
    WheelH(i32),
}

/// Real Win32 `SendInput` + `SetCursorPos` HID injector with an optional side-effect-free
/// dry-run mode for deterministic automated tests.
pub struct Win32InputInjector {
    dry_run: bool,
    kbd_differ: KeyboardStateDiffer,
    held_buttons: u8,
    held_consumer_mask: u16,
    injected_events: u64,
    last_warped: Option<(i32, i32)>,
}

impl Default for Win32InputInjector {
    fn default() -> Self {
        Self::new()
    }
}

impl Win32InputInjector {
    /// Creates a real Win32 input injector that invokes `SendInput` and `SetCursorPos`.
    pub fn new() -> Self {
        Self {
            dry_run: false,
            kbd_differ: KeyboardStateDiffer::new(),
            held_buttons: 0,
            held_consumer_mask: 0,
            injected_events: 0,
            last_warped: None,
        }
    }

    /// Creates a dry-run injector that tracks full keyboard/pointer/consumer state and
    /// event counters without calling `SendInput` or moving the real OS cursor.
    pub fn new_dry_run() -> Self {
        Self {
            dry_run: true,
            kbd_differ: KeyboardStateDiffer::new(),
            held_buttons: 0,
            held_consumer_mask: 0,
            injected_events: 0,
            last_warped: None,
        }
    }

    /// Total number of discrete input events (key transitions, mouse events, media key events,
    /// and cursor warps) emitted by this injector.
    pub fn injected_events_count(&self) -> u64 {
        self.injected_events
    }

    /// Last screen pixel coordinate passed to `warp_cursor`, if any.
    pub fn last_warped_pos(&self) -> Option<(i32, i32)> {
        self.last_warped
    }

    fn emit_key_transitions(&mut self, transitions: &[KeyTransition]) {
        if transitions.is_empty() {
            return;
        }
        let mapped: Vec<(WinScancode, bool)> = transitions
            .iter()
            .filter_map(|&t| match t {
                KeyTransition::Down(usage) => hid_to_scancode(usage).map(|sc| (sc, false)),
                KeyTransition::Up(usage) => hid_to_scancode(usage).map(|sc| (sc, true)),
            })
            .collect();
        if mapped.is_empty() {
            return;
        }
        self.injected_events = self.injected_events.saturating_add(mapped.len() as u64);

        if self.dry_run {
            return;
        }

        #[cfg(windows)]
        win32::send_scancode_transitions(&mapped);
    }

    fn apply_pointer_common(
        &mut self,
        buttons: u8,
        dx: i32,
        dy: i32,
        wheel_v_delta: i32,
        wheel_h_delta: i32,
    ) {
        let masked_buttons = buttons & 0x1F;
        let mut events: Vec<PendingMouseEvent> = Vec::with_capacity(8);

        if dx != 0 || dy != 0 {
            events.push(PendingMouseEvent::Move { dx, dy });
        }

        let changed = self.held_buttons ^ masked_buttons;
        if changed != 0 {
            for bit in 0u8..5 {
                let mask = 1u8 << bit;
                if (changed & mask) != 0 {
                    events.push(PendingMouseEvent::Button {
                        bit,
                        down: (masked_buttons & mask) != 0,
                    });
                }
            }
            self.held_buttons = masked_buttons;
        }

        if wheel_v_delta != 0 {
            events.push(PendingMouseEvent::WheelV(wheel_v_delta));
        }

        if wheel_h_delta != 0 {
            events.push(PendingMouseEvent::WheelH(wheel_h_delta));
        }

        if events.is_empty() {
            return;
        }

        self.injected_events = self.injected_events.saturating_add(events.len() as u64);
        if self.dry_run {
            return;
        }

        #[cfg(windows)]
        win32::send_mouse_events(&events);
    }

    fn emit_consumer_transitions(&mut self, next_safe_mask: u16) {
        let changed = self.held_consumer_mask ^ next_safe_mask;
        if changed == 0 {
            return;
        }

        let mut media_events: Vec<(ConsumerMediaKey, bool)> = Vec::with_capacity(6);
        for &(bit, key) in CONSUMER_MEDIA_MAP {
            if (changed & bit) != 0 {
                let is_down = (next_safe_mask & bit) != 0;
                media_events.push((key, is_down));
            }
        }

        self.held_consumer_mask = next_safe_mask;

        if media_events.is_empty() {
            return;
        }

        self.injected_events = self
            .injected_events
            .saturating_add(media_events.len() as u64);
        if self.dry_run {
            return;
        }

        #[cfg(windows)]
        win32::send_media_vk_events(&media_events);
    }
}

#[derive(Debug, Clone, Copy)]
enum ConsumerMediaKey {
    PlayPause,
    NextTrack,
    PrevTrack,
    VolumeUp,
    VolumeDown,
    Mute,
}

/// Safe media-only Consumer Control map (Bit 13 Power `0x0030` is explicitly omitted so Windows
/// never sleeps, locks, or shuts down from a consumer report).
const CONSUMER_MEDIA_MAP: &[(u16, ConsumerMediaKey)] = &[
    (CONSUMER_BIT_PLAY_PAUSE, ConsumerMediaKey::PlayPause),
    (CONSUMER_BIT_NEXT_TRACK, ConsumerMediaKey::NextTrack),
    (CONSUMER_BIT_PREV_TRACK, ConsumerMediaKey::PrevTrack),
    (CONSUMER_BIT_VOLUME_UP, ConsumerMediaKey::VolumeUp),
    (CONSUMER_BIT_VOLUME_DOWN, ConsumerMediaKey::VolumeDown),
    (CONSUMER_BIT_MUTE, ConsumerMediaKey::Mute),
];

impl InputInjector for Win32InputInjector {
    fn apply_keyboard(&mut self, report: &KeyboardReport) {
        let transitions = self.kbd_differ.diff(report);
        self.emit_key_transitions(&transitions);
    }

    fn apply_pointer(&mut self, report: &PointerReport) {
        self.apply_pointer_common(
            report.buttons,
            report.dx as i32,
            report.dy as i32,
            (report.wheel_v as i32).saturating_mul(WIN_WHEEL_DELTA),
            (report.wheel_h as i32).saturating_mul(WIN_WHEEL_DELTA),
        );
    }

    fn apply_pointer_high_res(&mut self, report: &PointerHighResReport) {
        let is_continuous = (report.flags & 0x01) != 0;
        let raw_v = report.wheel_v as i32;
        let raw_h = report.wheel_h as i32;
        // High-res reports either carry continuous pixel deltas (`flags & 0x01`), pre-scaled
        // Windows `WHEEL_DELTA` increments (120 per detent, e.g. |delta| >= 40), or discrete notches.
        let (wheel_v_delta, wheel_h_delta) = if is_continuous {
            (raw_v.saturating_mul(4), raw_h.saturating_mul(4))
        } else if raw_v.abs() >= 40 || raw_h.abs() >= 40 {
            (raw_v, raw_h)
        } else {
            (
                raw_v.saturating_mul(WIN_WHEEL_DELTA),
                raw_h.saturating_mul(WIN_WHEEL_DELTA),
            )
        };

        self.apply_pointer_common(
            report.buttons,
            report.dx as i32,
            report.dy as i32,
            wheel_v_delta,
            wheel_h_delta,
        );
    }

    fn apply_consumer(&mut self, report: &ConsumerReport) {
        // Explicitly strip Bit 13 (Power) and any non-media bits.
        let safe_mask = report.bitmask & SAFE_CONSUMER_MEDIA_MASK;
        self.emit_consumer_transitions(safe_mask);
    }

    fn warp_cursor(&mut self, x: i32, y: i32) {
        self.last_warped = Some((x, y));
        self.injected_events = self.injected_events.saturating_add(1);

        if self.dry_run {
            return;
        }

        #[cfg(windows)]
        win32::set_cursor_pos(x, y);
    }

    fn release_all(&mut self) {
        let key_releases = self.kbd_differ.release_all();
        self.emit_key_transitions(&key_releases);

        if self.held_buttons != 0 {
            self.apply_pointer_common(0, 0, 0, 0, 0);
        }

        if self.held_consumer_mask != 0 {
            self.emit_consumer_transitions(0);
        }
    }
}

impl Drop for Win32InputInjector {
    fn drop(&mut self) {
        self.release_all();
    }
}

#[cfg(windows)]
mod win32 {
    use super::*;
    use std::mem::{size_of, zeroed};
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY,
        KEYEVENTF_KEYUP, KEYEVENTF_SCANCODE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN,
        MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MOVE,
        MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_WHEEL, MOUSEEVENTF_XDOWN,
        MOUSEEVENTF_XUP, MOUSEINPUT, VK_MEDIA_NEXT_TRACK, VK_MEDIA_PLAY_PAUSE,
        VK_MEDIA_PREV_TRACK, VK_VOLUME_DOWN, VK_VOLUME_MUTE, VK_VOLUME_UP,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{SetCursorPos, XBUTTON1, XBUTTON2};

    fn make_scancode_input(sc: WinScancode, is_up: bool) -> INPUT {
        let mut flags = KEYEVENTF_SCANCODE;
        if sc.extended {
            flags |= KEYEVENTF_EXTENDEDKEY;
        }
        if is_up {
            flags |= KEYEVENTF_KEYUP;
        }
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: 0,
                    wScan: sc.scancode,
                    dwFlags: flags,
                    time: 0,
                    dwExtraInfo: BTSCREEN_INJECTED_EXTRA_INFO,
                },
            },
        }
    }

    pub fn send_scancode_transitions(transitions: &[(WinScancode, bool)]) {
        let mut inputs: Vec<INPUT> = Vec::with_capacity(transitions.len());
        for &(sc, is_up) in transitions {
            inputs.push(make_scancode_input(sc, is_up));
        }
        if !inputs.is_empty() {
            unsafe {
                SendInput(inputs.len() as u32, inputs.as_ptr(), size_of::<INPUT>() as i32);
            }
        }
    }

    pub fn send_mouse_events(events: &[PendingMouseEvent]) {
        let mut inputs: Vec<INPUT> = Vec::with_capacity(events.len());
        for &ev in events {
            let mut mi: MOUSEINPUT = unsafe { zeroed() };
            mi.dwExtraInfo = BTSCREEN_INJECTED_EXTRA_INFO;

            match ev {
                PendingMouseEvent::Move { dx, dy } => {
                    mi.dx = dx;
                    mi.dy = dy;
                    mi.dwFlags = MOUSEEVENTF_MOVE;
                }
                PendingMouseEvent::Button { bit, down } => match (bit, down) {
                    (0, true) => mi.dwFlags = MOUSEEVENTF_LEFTDOWN,
                    (0, false) => mi.dwFlags = MOUSEEVENTF_LEFTUP,
                    (1, true) => mi.dwFlags = MOUSEEVENTF_RIGHTDOWN,
                    (1, false) => mi.dwFlags = MOUSEEVENTF_RIGHTUP,
                    (2, true) => mi.dwFlags = MOUSEEVENTF_MIDDLEDOWN,
                    (2, false) => mi.dwFlags = MOUSEEVENTF_MIDDLEUP,
                    (3, true) => {
                        mi.dwFlags = MOUSEEVENTF_XDOWN;
                        mi.mouseData = XBUTTON1 as u32;
                    }
                    (3, false) => {
                        mi.dwFlags = MOUSEEVENTF_XUP;
                        mi.mouseData = XBUTTON1 as u32;
                    }
                    (4, true) => {
                        mi.dwFlags = MOUSEEVENTF_XDOWN;
                        mi.mouseData = XBUTTON2 as u32;
                    }
                    (4, false) => {
                        mi.dwFlags = MOUSEEVENTF_XUP;
                        mi.mouseData = XBUTTON2 as u32;
                    }
                    _ => continue,
                },
                PendingMouseEvent::WheelV(delta) => {
                    mi.dwFlags = MOUSEEVENTF_WHEEL;
                    mi.mouseData = delta as u32;
                }
                PendingMouseEvent::WheelH(delta) => {
                    mi.dwFlags = MOUSEEVENTF_HWHEEL;
                    mi.mouseData = delta as u32;
                }
            }

            inputs.push(INPUT {
                r#type: INPUT_MOUSE,
                Anonymous: INPUT_0 { mi },
            });
        }

        if !inputs.is_empty() {
            unsafe {
                SendInput(inputs.len() as u32, inputs.as_ptr(), size_of::<INPUT>() as i32);
            }
        }
    }

    pub fn send_media_vk_events(media_events: &[(ConsumerMediaKey, bool)]) {
        let mut inputs: Vec<INPUT> = Vec::with_capacity(media_events.len());
        for &(key, is_down) in media_events {
            let vk = match key {
                ConsumerMediaKey::PlayPause => VK_MEDIA_PLAY_PAUSE,
                ConsumerMediaKey::NextTrack => VK_MEDIA_NEXT_TRACK,
                ConsumerMediaKey::PrevTrack => VK_MEDIA_PREV_TRACK,
                ConsumerMediaKey::VolumeUp => VK_VOLUME_UP,
                ConsumerMediaKey::VolumeDown => VK_VOLUME_DOWN,
                ConsumerMediaKey::Mute => VK_VOLUME_MUTE,
            };
            let flags = if is_down { 0 } else { KEYEVENTF_KEYUP };
            inputs.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: vk,
                        wScan: 0,
                        dwFlags: flags,
                        time: 0,
                        dwExtraInfo: BTSCREEN_INJECTED_EXTRA_INFO,
                    },
                },
            });
        }

        if !inputs.is_empty() {
            unsafe {
                let _ = SendInput(inputs.len() as u32, inputs.as_ptr(), size_of::<INPUT>() as i32);
            }
        }
    }

    pub fn set_cursor_pos(x: i32, y: i32) {
        unsafe {
            let _ = SetCursorPos(x, y);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dry_run_keyboard_injection_and_release_all() {
        let mut inj = Win32InputInjector::new_dry_run();
        assert_eq!(inj.injected_events_count(), 0);

        // Press Left Ctrl + 'A' (HID 0x04)
        inj.apply_keyboard(&KeyboardReport {
            modifiers: 0x01,
            reserved: 0,
            keys: [0x04, 0, 0, 0, 0, 0],
        });
        assert_eq!(inj.injected_events_count(), 2);

        // Duplicate identical report emits 0 new transitions
        inj.apply_keyboard(&KeyboardReport {
            modifiers: 0x01,
            reserved: 0,
            keys: [0x04, 0, 0, 0, 0, 0],
        });
        assert_eq!(inj.injected_events_count(), 2);

        // release_all releases both held keys
        inj.release_all();
        assert_eq!(inj.injected_events_count(), 4);

        // Calling release_all again is a no-op
        inj.release_all();
        assert_eq!(inj.injected_events_count(), 4);
    }

    #[test]
    fn dry_run_pointer_buttons_move_wheel_and_warp() {
        let mut inj = Win32InputInjector::new_dry_run();

        // Relative move + left button down + vertical scroll
        inj.apply_pointer(&PointerReport {
            buttons: 0x01,
            dx: 12,
            dy: -5,
            wheel_v: 1,
            wheel_h: 0,
        });
        assert_eq!(inj.injected_events_count(), 3);

        // High-res move + XButton1 & XButton2 down + horizontal scroll (left stays held)
        inj.apply_pointer_high_res(&PointerHighResReport {
            buttons: 0x01 | 0x08 | 0x10,
            dx: -300,
            dy: 420,
            wheel_v: 0,
            wheel_h: -2,
            flags: 0,
        });
        // Move (1) + XButton1 down (1) + XButton2 down (1) + WheelH (1) = 4
        assert_eq!(inj.injected_events_count(), 7);

        // Warp cursor
        inj.warp_cursor(1280, 720);
        assert_eq!(inj.last_warped_pos(), Some((1280, 720)));
        assert_eq!(inj.injected_events_count(), 8);

        // Release all should emit 3 button-up events (Left, XButton1, XButton2)
        inj.release_all();
        assert_eq!(inj.injected_events_count(), 11);
    }

    #[test]
    fn dry_run_consumer_allows_media_keys_and_ignores_power_bit_13() {
        let mut inj = Win32InputInjector::new_dry_run();

        // Bit 13 (Power 0x0030) MUST be completely ignored
        inj.apply_consumer(&ConsumerReport { bitmask: 1 << 13 });
        assert_eq!(inj.injected_events_count(), 0);

        // Non-media iOS bits (Home, Menu, Search, Snapshot, Brightness) are also ignored
        inj.apply_consumer(&ConsumerReport {
            bitmask: (1 << 0) | (1 << 1) | (1 << 2) | (1 << 6) | (1 << 14) | (1 << 15),
        });
        assert_eq!(inj.injected_events_count(), 0);

        // Safe media keys: Play/Pause (bit 7) + Volume Up (bit 10) + Power (bit 13, ignored)
        inj.apply_consumer(&ConsumerReport {
            bitmask: CONSUMER_BIT_PLAY_PAUSE | CONSUMER_BIT_VOLUME_UP | (1 << 13),
        });
        assert_eq!(inj.injected_events_count(), 2);

        // Releasing media keys via empty report emits 2 key-up events
        inj.apply_consumer(&ConsumerReport { bitmask: 0 });
        assert_eq!(inj.injected_events_count(), 4);

        // Hold Mute (bit 12), verify release_all releases it
        inj.apply_consumer(&ConsumerReport {
            bitmask: CONSUMER_BIT_MUTE,
        });
        assert_eq!(inj.injected_events_count(), 5);
        inj.release_all();
        assert_eq!(inj.injected_events_count(), 6);
    }
}
