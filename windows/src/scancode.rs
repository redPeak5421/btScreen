#![deny(unused_must_use)]

//! Bidirectional mapping between USB HID Usage Page `0x07` (Keyboard/Keypad)
//! codes and Windows PS/2 Set-1 scancodes (`SendInput` / `RAWKEYBOARD`), plus a
//! stateful 6-Key-Rollover (`KeyboardReport`) transition differ.

use serde::{Deserialize, Serialize};

use crate::protocol::KeyboardReport;

/// Windows PS/2 Set-1 scan code paired with the `E0` extended-key flag.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct WinScancode {
    pub scancode: u16,
    pub extended: bool,
}

impl WinScancode {
    pub const fn new(scancode: u16, extended: bool) -> Self {
        Self { scancode, extended }
    }
}

/// Ordered key state transition derived from two consecutive `KeyboardReport`s.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum KeyTransition {
    /// USB HID Usage Page `0x07` key pressed (including modifiers `0xE0..=0xE7`).
    Down(u8),
    /// USB HID Usage Page `0x07` key released (including modifiers `0xE0..=0xE7`).
    Up(u8),
}

const fn sc(scancode: u16, extended: bool) -> WinScancode {
    WinScancode { scancode, extended }
}

/// Complete standard USB HID Usage Page `0x07` -> Windows PS/2 Set-1 scancode table
/// per Microsoft WHDC "USB HID to PS/2 Scan Code Translation Table".
///
/// Primary ANSI entries appear before aliases (e.g. `0x31` Backslash before `0x32` Non-US `#`)
/// so reverse lookup (`scancode_to_hid`) resolves deterministically to the canonical ANSI usage.
const HID_TO_SCANCODE_TABLE: &[(u8, WinScancode)] = &[
    // Letters A..Z (0x04..=0x1D)
    (0x04, sc(0x1E, false)), // A
    (0x05, sc(0x30, false)), // B
    (0x06, sc(0x2E, false)), // C
    (0x07, sc(0x20, false)), // D
    (0x08, sc(0x12, false)), // E
    (0x09, sc(0x21, false)), // F
    (0x0A, sc(0x22, false)), // G
    (0x0B, sc(0x23, false)), // H
    (0x0C, sc(0x17, false)), // I
    (0x0D, sc(0x24, false)), // J
    (0x0E, sc(0x25, false)), // K
    (0x0F, sc(0x26, false)), // L
    (0x10, sc(0x32, false)), // M
    (0x11, sc(0x31, false)), // N
    (0x12, sc(0x18, false)), // O
    (0x13, sc(0x19, false)), // P
    (0x14, sc(0x10, false)), // Q
    (0x15, sc(0x13, false)), // R
    (0x16, sc(0x1F, false)), // S
    (0x17, sc(0x14, false)), // T
    (0x18, sc(0x16, false)), // U
    (0x19, sc(0x2F, false)), // V
    (0x1A, sc(0x11, false)), // W
    (0x1B, sc(0x2D, false)), // X
    (0x1C, sc(0x15, false)), // Y
    (0x1D, sc(0x2C, false)), // Z
    // Number row 1..9, 0 (0x1E..=0x27)
    (0x1E, sc(0x02, false)), // 1
    (0x1F, sc(0x03, false)), // 2
    (0x20, sc(0x04, false)), // 3
    (0x21, sc(0x05, false)), // 4
    (0x22, sc(0x06, false)), // 5
    (0x23, sc(0x07, false)), // 6
    (0x24, sc(0x08, false)), // 7
    (0x25, sc(0x09, false)), // 8
    (0x26, sc(0x0A, false)), // 9
    (0x27, sc(0x0B, false)), // 0
    // Editing, whitespace, punctuation, Caps Lock (0x28..=0x39)
    (0x28, sc(0x1C, false)), // Enter
    (0x29, sc(0x01, false)), // Escape
    (0x2A, sc(0x0E, false)), // Backspace
    (0x2B, sc(0x0F, false)), // Tab
    (0x2C, sc(0x39, false)), // Spacebar
    (0x2D, sc(0x0C, false)), // Minus (-/_)
    (0x2E, sc(0x0D, false)), // Equal (= / +)
    (0x2F, sc(0x1A, false)), // Left Bracket ([/{)
    (0x30, sc(0x1B, false)), // Right Bracket (]/})
    (0x31, sc(0x2B, false)), // Backslash (\ / |)
    (0x32, sc(0x2B, false)), // Non-US # and ~ (maps to PS/2 0x2B)
    (0x33, sc(0x27, false)), // Semicolon (;/:)
    (0x34, sc(0x28, false)), // Apostrophe ('/")
    (0x35, sc(0x29, false)), // Grave Accent (`/~)
    (0x36, sc(0x33, false)), // Comma (,/ <)
    (0x37, sc(0x34, false)), // Period (./ >)
    (0x38, sc(0x35, false)), // Slash (// ?)
    (0x39, sc(0x3A, false)), // Caps Lock
    // Function keys F1..F12 (0x3A..=0x45)
    (0x3A, sc(0x3B, false)), // F1
    (0x3B, sc(0x3C, false)), // F2
    (0x3C, sc(0x3D, false)), // F3
    (0x3D, sc(0x3E, false)), // F4
    (0x3E, sc(0x3F, false)), // F5
    (0x3F, sc(0x40, false)), // F6
    (0x40, sc(0x41, false)), // F7
    (0x41, sc(0x42, false)), // F8
    (0x42, sc(0x43, false)), // F9
    (0x43, sc(0x44, false)), // F10
    (0x44, sc(0x57, false)), // F11
    (0x45, sc(0x58, false)), // F12
    // System & Navigation cluster (0x46..=0x52)
    (0x46, sc(0x37, true)),  // Print Screen (E0 37)
    (0x47, sc(0x46, false)), // Scroll Lock
    (0x48, sc(0x45, false)), // Pause
    (0x49, sc(0x52, true)),  // Insert (E0 52)
    (0x4A, sc(0x47, true)),  // Home (E0 47)
    (0x4B, sc(0x49, true)),  // Page Up (E0 49)
    (0x4C, sc(0x53, true)),  // Delete Forward (E0 53)
    (0x4D, sc(0x4F, true)),  // End (E0 4F)
    (0x4E, sc(0x51, true)),  // Page Down (E0 51)
    (0x4F, sc(0x4D, true)),  // Right Arrow (E0 4D)
    (0x50, sc(0x4B, true)),  // Left Arrow (E0 4B)
    (0x51, sc(0x50, true)),  // Down Arrow (E0 50)
    (0x52, sc(0x48, true)),  // Up Arrow (E0 48)
    // Numeric Keypad (0x53..=0x63)
    (0x53, sc(0x45, true)),  // Num Lock (Windows extended 0x45 to disambiguate Pause)
    (0x54, sc(0x35, true)),  // Keypad / (E0 35)
    (0x55, sc(0x37, false)), // Keypad *
    (0x56, sc(0x4A, false)), // Keypad -
    (0x57, sc(0x4E, false)), // Keypad +
    (0x58, sc(0x1C, true)),  // Keypad Enter (E0 1C)
    (0x59, sc(0x4F, false)), // Keypad 1 / End
    (0x5A, sc(0x50, false)), // Keypad 2 / Down
    (0x5B, sc(0x51, false)), // Keypad 3 / PgDn
    (0x5C, sc(0x4B, false)), // Keypad 4 / Left
    (0x5D, sc(0x4C, false)), // Keypad 5
    (0x5E, sc(0x4D, false)), // Keypad 6 / Right
    (0x5F, sc(0x47, false)), // Keypad 7 / Home
    (0x60, sc(0x48, false)), // Keypad 8 / Up
    (0x61, sc(0x49, false)), // Keypad 9 / PgUp
    (0x62, sc(0x52, false)), // Keypad 0 / Ins
    (0x63, sc(0x53, false)), // Keypad . / Del
    // ISO key, Application/Menu, Keypad = (0x64..=0x67)
    (0x64, sc(0x56, false)), // Non-US \ and | (ISO 102nd key)
    (0x65, sc(0x5D, true)),  // Application / Context Menu (E0 5D)
    (0x67, sc(0x59, false)), // Keypad =
    // Extended Function keys F13..F24 (0x68..=0x73)
    (0x68, sc(0x64, false)), // F13
    (0x69, sc(0x65, false)), // F14
    (0x6A, sc(0x66, false)), // F15
    (0x6B, sc(0x67, false)), // F16
    (0x6C, sc(0x68, false)), // F17
    (0x6D, sc(0x69, false)), // F18
    (0x6E, sc(0x6A, false)), // F19
    (0x6F, sc(0x6B, false)), // F20
    (0x70, sc(0x6C, false)), // F21
    (0x71, sc(0x6D, false)), // F22
    (0x72, sc(0x6E, false)), // F23
    (0x73, sc(0x76, false)), // F24
    // Modifiers (0xE0..=0xE7)
    (0xE0, sc(0x1D, false)), // Left Control
    (0xE1, sc(0x2A, false)), // Left Shift
    (0xE2, sc(0x38, false)), // Left Alt
    (0xE3, sc(0x5B, true)),  // Left GUI (Left Win, E0 5B)
    (0xE4, sc(0x1D, true)),  // Right Control (E0 1D)
    (0xE5, sc(0x36, false)), // Right Shift
    (0xE6, sc(0x38, true)),  // Right Alt / AltGr (E0 38)
    (0xE7, sc(0x5C, true)),  // Right GUI (Right Win, E0 5C)
];

/// Returns the complete static USB HID Usage Page `0x07` <-> Windows PS/2 Set-1 mapping table.
pub const fn all_mappings() -> &'static [(u8, WinScancode)] {
    HID_TO_SCANCODE_TABLE
}

/// Maps a USB HID Usage Page `0x07` usage code to its Windows PS/2 Set-1 scancode.
pub fn hid_to_scancode(hid_usage: u8) -> Option<WinScancode> {
    HID_TO_SCANCODE_TABLE
        .iter()
        .find(|&&(usage, _)| usage == hid_usage)
        .map(|&(_, scancode)| scancode)
}

/// Maps a Windows PS/2 Set-1 `(scancode, extended)` pair back to its canonical USB HID usage.
pub fn scancode_to_hid(scancode: u16, extended: bool) -> Option<u8> {
    let target = WinScancode { scancode, extended };
    HID_TO_SCANCODE_TABLE
        .iter()
        .find(|&&(_, mapped)| mapped == target)
        .map(|&(usage, _)| usage)
}

/// Returns `true` if `hid_usage` is one of the 8 standard USB HID modifier keys (`0xE0..=0xE7`).
pub const fn is_modifier_usage(hid_usage: u8) -> bool {
    hid_usage >= 0xE0 && hid_usage <= 0xE7
}

/// Maps a modifier bit index (`0..=7`) to its USB HID usage (`0xE0..=0xE7`).
pub const fn modifier_bit_to_hid(bit_index: u8) -> Option<u8> {
    if bit_index < 8 {
        Some(0xE0 + bit_index)
    } else {
        None
    }
}

/// Maps a USB HID modifier usage (`0xE0..=0xE7`) to its single-bit mask (`1 << bit_index`).
pub const fn hid_to_modifier_bit(hid_usage: u8) -> Option<u8> {
    if hid_usage >= 0xE0 && hid_usage <= 0xE7 {
        Some(1u8 << (hid_usage - 0xE0))
    } else {
        None
    }
}

/// Stateful converter turning USB HID 6-Key-Rollover `KeyboardReport` snapshots
/// into ordered `KeyTransition` (`Down`/`Up`) events suitable for Windows `SendInput`.
///
/// Transition ordering guarantees:
/// 1. Released non-modifier keys emit `Up` first.
/// 2. Released modifiers emit `Up` next.
/// 3. Newly pressed modifiers emit `Down` BEFORE newly pressed regular keys so
///    chords such as `Ctrl+C` or `Shift+A` always register the modifier first.
#[derive(Debug, Clone, Default)]
pub struct KeyboardStateDiffer {
    held_modifiers: u8,
    held_keys: Vec<u8>,
}

impl KeyboardStateDiffer {
    pub fn new() -> Self {
        Self::default()
    }

    /// Returns the currently tracked USB HID modifier bitmask.
    pub fn held_modifiers(&self) -> u8 {
        self.held_modifiers
    }

    /// Returns the currently tracked pressed non-modifier USB HID usage codes.
    pub fn held_keys(&self) -> &[u8] {
        &self.held_keys
    }

    /// Computes ordered `KeyTransition` events to move from the previously tracked
    /// keyboard state to `report`, updating internal state accordingly.
    pub fn diff(&mut self, report: &KeyboardReport) -> Vec<KeyTransition> {
        let mut transitions = Vec::new();

        // USB HID phantom/ErrorRollOver condition: all 6 key slots equal 0x01.
        // Per USB HID specification, preserve previously held non-modifier keys while
        // still honoring modifier updates.
        let is_rollover_phantom = report.keys.iter().all(|&k| k == 0x01);

        let mut next_keys: Vec<u8> = if is_rollover_phantom {
            self.held_keys.clone()
        } else {
            let mut dedup = Vec::with_capacity(6);
            for &usage in &report.keys {
                // Skip 0x00 (NoEvent), 0x01 (RollOver), 0x02 (POSTFail), 0x03 (ErrorUndefined)
                // and ignore modifier codes accidentally placed in the key array.
                if usage >= 0x04 && !is_modifier_usage(usage) && !dedup.contains(&usage) {
                    dedup.push(usage);
                }
            }
            dedup
        };

        // 1. Release non-modifier keys no longer present (reverse order for clean chord unwind).
        for &old_key in self.held_keys.iter().rev() {
            if !next_keys.contains(&old_key) {
                transitions.push(KeyTransition::Up(old_key));
            }
        }

        // 2. Release modifiers that transitioned 1 -> 0.
        let released_mods = self.held_modifiers & !report.modifiers;
        for bit in 0..8u8 {
            if (released_mods & (1u8 << bit)) != 0 {
                transitions.push(KeyTransition::Up(0xE0 + bit));
            }
        }

        // 3. Press modifiers that transitioned 0 -> 1 BEFORE new regular keys.
        let pressed_mods = !self.held_modifiers & report.modifiers;
        for bit in 0..8u8 {
            if (pressed_mods & (1u8 << bit)) != 0 {
                transitions.push(KeyTransition::Down(0xE0 + bit));
            }
        }

        // 4. Press newly added non-modifier keys.
        for &new_key in &next_keys {
            if !self.held_keys.contains(&new_key) {
                transitions.push(KeyTransition::Down(new_key));
            }
        }

        self.held_modifiers = report.modifiers;
        // Keep held_keys deterministic while retaining active keys.
        next_keys.shrink_to_fit();
        self.held_keys = next_keys;

        transitions
    }

    /// Releases every currently tracked key and modifier and clears internal state.
    /// Regular keys are released before modifiers so applications do not observe
    /// stray unmodified keystrokes during unwind.
    pub fn release_all(&mut self) -> Vec<KeyTransition> {
        let mut transitions = Vec::with_capacity(self.held_keys.len() + 8);
        for &key in self.held_keys.iter().rev() {
            transitions.push(KeyTransition::Up(key));
        }
        for bit in 0..8u8 {
            if (self.held_modifiers & (1u8 << bit)) != 0 {
                transitions.push(KeyTransition::Up(0xE0 + bit));
            }
        }
        self.held_keys.clear();
        self.held_modifiers = 0;
        transitions
    }
}
