import Foundation

/// Bidirectional-friendly lookup from macOS Carbon virtual keycodes (`kVK_*`)
/// to USB HID Usage Page `0x07` (Keyboard/Keypad) usage codes and human-readable key labels.
public enum KeyCodeMap {
    /// Complete ANSI/macOS Carbon virtual keycode (`kVK_*`) to USB HID Usage Page `0x07` table.
    private static let macToHIDTable: [UInt16: UInt8] = [
        // Letters (ANSI)
        0x00: 0x04, // kVK_ANSI_A -> a/A
        0x0B: 0x05, // kVK_ANSI_B -> b/B
        0x08: 0x06, // kVK_ANSI_C -> c/C
        0x02: 0x07, // kVK_ANSI_D -> d/D
        0x0E: 0x08, // kVK_ANSI_E -> e/E
        0x03: 0x09, // kVK_ANSI_F -> f/F
        0x05: 0x0A, // kVK_ANSI_G -> g/G
        0x04: 0x0B, // kVK_ANSI_H -> h/H
        0x22: 0x0C, // kVK_ANSI_I -> i/I
        0x26: 0x0D, // kVK_ANSI_J -> j/J
        0x28: 0x0E, // kVK_ANSI_K -> k/K
        0x25: 0x0F, // kVK_ANSI_L -> l/L
        0x2E: 0x10, // kVK_ANSI_M -> m/M
        0x2D: 0x11, // kVK_ANSI_N -> n/N
        0x1F: 0x12, // kVK_ANSI_O -> o/O
        0x23: 0x13, // kVK_ANSI_P -> p/P
        0x0C: 0x14, // kVK_ANSI_Q -> q/Q
        0x0F: 0x15, // kVK_ANSI_R -> r/R
        0x01: 0x16, // kVK_ANSI_S -> s/S
        0x11: 0x17, // kVK_ANSI_T -> t/T
        0x20: 0x18, // kVK_ANSI_U -> u/U
        0x09: 0x19, // kVK_ANSI_V -> v/V
        0x0D: 0x1A, // kVK_ANSI_W -> w/W
        0x07: 0x1B, // kVK_ANSI_X -> x/X
        0x10: 0x1C, // kVK_ANSI_Y -> y/Y
        0x06: 0x1D, // kVK_ANSI_Z -> z/Z

        // Number row (1..9, 0)
        0x12: 0x1E, // kVK_ANSI_1
        0x13: 0x1F, // kVK_ANSI_2
        0x14: 0x20, // kVK_ANSI_3
        0x15: 0x21, // kVK_ANSI_4
        0x17: 0x22, // kVK_ANSI_5
        0x16: 0x23, // kVK_ANSI_6
        0x1A: 0x24, // kVK_ANSI_7
        0x1C: 0x25, // kVK_ANSI_8
        0x19: 0x26, // kVK_ANSI_9
        0x1D: 0x27, // kVK_ANSI_0

        // Editing, whitespace, and punctuation
        0x24: 0x28, // kVK_Return -> Return (ENTER)
        0x35: 0x29, // kVK_Escape -> ESCAPE
        0x33: 0x2A, // kVK_Delete -> Backspace (DELETE)
        0x30: 0x2B, // kVK_Tab -> Tab
        0x31: 0x2C, // kVK_Space -> Spacebar
        0x1B: 0x2D, // kVK_ANSI_Minus -> -/_
        0x18: 0x2E, // kVK_ANSI_Equal -> =/+
        0x21: 0x2F, // kVK_ANSI_LeftBracket -> [/{
        0x1E: 0x30, // kVK_ANSI_RightBracket -> ]/}
        0x2A: 0x31, // kVK_ANSI_Backslash -> \/|
        0x29: 0x33, // kVK_ANSI_Semicolon -> ;/:
        0x27: 0x34, // kVK_ANSI_Quote -> '/"
        0x32: 0x35, // kVK_ANSI_Grave -> `/~
        0x2B: 0x36, // kVK_ANSI_Comma -> ,/<
        0x2F: 0x37, // kVK_ANSI_Period -> ./>
        0x2C: 0x38, // kVK_ANSI_Slash -> //?
        0x39: 0x39, // kVK_CapsLock -> Caps Lock
        0x0A: 0x64, // kVK_ISO_Section -> Non-US \ and |

        // Function keys F1..F16
        0x7A: 0x3A, // kVK_F1
        0x78: 0x3B, // kVK_F2
        0x63: 0x3C, // kVK_F3
        0x76: 0x3D, // kVK_F4
        0x60: 0x3E, // kVK_F5
        0x61: 0x3F, // kVK_F6
        0x62: 0x40, // kVK_F7
        0x64: 0x41, // kVK_F8
        0x65: 0x42, // kVK_F9
        0x6D: 0x43, // kVK_F10
        0x67: 0x44, // kVK_F11
        0x6F: 0x45, // kVK_F12
        0x69: 0x68, // kVK_F13
        0x6B: 0x69, // kVK_F14
        0x71: 0x6A, // kVK_F15
        0x6A: 0x6B, // kVK_F16

        // Navigation cluster & arrows
        0x72: 0x49, // kVK_Help -> Insert
        0x73: 0x4A, // kVK_Home -> Home
        0x74: 0x4B, // kVK_PageUp -> PageUp
        0x75: 0x4C, // kVK_ForwardDelete -> Delete Forward
        0x77: 0x4D, // kVK_End -> End
        0x79: 0x4E, // kVK_PageDown -> PageDown
        0x7C: 0x4F, // kVK_RightArrow -> RightArrow
        0x7B: 0x50, // kVK_LeftArrow -> LeftArrow
        0x7D: 0x51, // kVK_DownArrow -> DownArrow
        0x7E: 0x52, // kVK_UpArrow -> UpArrow

        // Numeric Keypad
        0x47: 0x53, // kVK_ANSI_KeypadClear -> Keypad Num Lock / Clear
        0x4B: 0x54, // kVK_ANSI_KeypadDivide -> Keypad /
        0x43: 0x55, // kVK_ANSI_KeypadMultiply -> Keypad *
        0x4E: 0x56, // kVK_ANSI_KeypadMinus -> Keypad -
        0x45: 0x57, // kVK_ANSI_KeypadPlus -> Keypad +
        0x4C: 0x58, // kVK_ANSI_KeypadEnter -> Keypad ENTER
        0x53: 0x59, // kVK_ANSI_Keypad1
        0x54: 0x5A, // kVK_ANSI_Keypad2
        0x55: 0x5B, // kVK_ANSI_Keypad3
        0x56: 0x5C, // kVK_ANSI_Keypad4
        0x57: 0x5D, // kVK_ANSI_Keypad5
        0x58: 0x5E, // kVK_ANSI_Keypad6
        0x59: 0x5F, // kVK_ANSI_Keypad7
        0x5B: 0x60, // kVK_ANSI_Keypad8
        0x5C: 0x61, // kVK_ANSI_Keypad9
        0x52: 0x62, // kVK_ANSI_Keypad0
        0x41: 0x63, // kVK_ANSI_KeypadDecimal -> Keypad .
        0x51: 0x67, // kVK_ANSI_KeypadEquals -> Keypad =

        // Modifiers (USB HID 0xE0..0xE7)
        0x3B: 0xE0, // kVK_Control -> Left Control
        0x38: 0xE1, // kVK_Shift -> Left Shift
        0x3A: 0xE2, // kVK_Option -> Left Alt
        0x37: 0xE3, // kVK_Command -> Left GUI
        0x3E: 0xE4, // kVK_RightControl -> Right Control
        0x3C: 0xE5, // kVK_RightShift -> Right Shift
        0x3D: 0xE6, // kVK_RightOption -> Right Alt
        0x36: 0xE7  // kVK_RightCommand -> Right GUI
    ]

    /// Human-readable display labels for macOS virtual keycodes (for Hotkey Recorder & HUD).
    private static let displayLabels: [UInt16: String] = [
        // Letters
        0x00: "A", 0x0B: "B", 0x08: "C", 0x02: "D", 0x0E: "E", 0x03: "F",
        0x05: "G", 0x04: "H", 0x22: "I", 0x26: "J", 0x28: "K", 0x25: "L",
        0x2E: "M", 0x2D: "N", 0x1F: "O", 0x23: "P", 0x0C: "Q", 0x0F: "R",
        0x01: "S", 0x11: "T", 0x20: "U", 0x09: "V", 0x0D: "W", 0x07: "X",
        0x10: "Y", 0x06: "Z",

        // Digits
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5",
        0x16: "6", 0x1A: "7", 0x1C: "8", 0x19: "9", 0x1D: "0",

        // Punctuation & Editing
        0x24: "↩",
        0x30: "⇥",
        0x31: "Space",
        0x33: "⌫",
        0x35: "Esc",
        0x1B: "-",
        0x18: "=",
        0x21: "[",
        0x1E: "]",
        0x2A: "\\",
        0x29: ";",
        0x27: "'",
        0x32: "`",
        0x2B: ",",
        0x2F: ".",
        0x2C: "/",
        0x39: "⇪",
        0x0A: "§",

        // Function keys
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4",
        0x60: "F5", 0x61: "F6", 0x62: "F7", 0x64: "F8",
        0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12",
        0x69: "F13", 0x6B: "F14", 0x71: "F15", 0x6A: "F16",

        // Navigation & Arrows
        0x72: "Insert",
        0x73: "Home",
        0x74: "PgUp",
        0x75: "⌦",
        0x77: "End",
        0x79: "PgDn",
        0x7B: "←",
        0x7C: "→",
        0x7D: "↓",
        0x7E: "↑",

        // Keypad
        0x47: "Clear",
        0x4B: "Num/",
        0x43: "Num*",
        0x4E: "Num-",
        0x45: "Num+",
        0x4C: "Num↩",
        0x52: "Num0", 0x53: "Num1", 0x54: "Num2", 0x55: "Num3", 0x56: "Num4",
        0x57: "Num5", 0x58: "Num6", 0x59: "Num7", 0x5B: "Num8", 0x5C: "Num9",
        0x41: "Num.",
        0x51: "Num=",

        // Modifiers
        0x3B: "⌃",
        0x38: "⇧",
        0x3A: "⌥",
        0x37: "⌘",
        0x3E: "R⌃",
        0x3C: "R⇧",
        0x3D: "R⌥",
        0x36: "R⌘"
    ]

    /// Maps a macOS Carbon virtual keycode (`kVK_*`) to its USB HID Usage Page `0x07` code.
    public static func hidUsage(forMacKeyCode keyCode: UInt16) -> UInt8? {
        macToHIDTable[keyCode]
    }

    /// Returns a concise, human-readable label for the given macOS virtual keycode.
    public static func displayName(forMacKeyCode keyCode: UInt16) -> String {
        displayLabels[keyCode] ?? "Key(\(keyCode))"
    }
}
