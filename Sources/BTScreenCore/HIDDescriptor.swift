import Foundation

/// Composite USB / Bluetooth HID 1.1 Report Descriptor exposing three logical reports:
/// - Report ID `0x02`: Relative Mouse / Pointer with Vertical Wheel & Horizontal AC Pan (5-byte Input) — declared first so iOS prioritizes native pointer / virtual mouse binding
/// - Report ID `0x01`: 6-Key-Rollover Keyboard (8-byte Input + 1-byte LED Output)
/// - Report ID `0x03`: Consumer Control for iOS Home / Soft-Keyboard Eject / Media keys (2-byte Input)
public enum HIDDescriptor {
    /// Spec-compliant HID 1.1 composite report descriptor bytes.
    public static let compositeBytes: [UInt8] = [
        // =====================================================================
        // Report ID 0x02: Generic Desktop Mouse (Relative Pointer + 2D Scroll)
        // Placed FIRST so iOS AssistiveTouch / Pointer Control reliably detects
        // this peripheral as a true pointing device rather than keyboard-only.
        // Input payload: 5 bytes [buttons, dx, dy, wheelV, wheelH]
        // =====================================================================
        0x05, 0x01,       // Usage Page (Generic Desktop)
        0x09, 0x02,       // Usage (Mouse)
        0xA1, 0x01,       // Collection (Application)
        0x85, 0x02,       //   Report ID (2)
        0x09, 0x01,       //   Usage (Pointer)
        0xA1, 0x00,       //   Collection (Physical)

        // 5 Mouse Buttons (Left, Right, Middle, Button 4 File Drop, Button 5 Paste) + 3-bit padding
        0x05, 0x09,       //     Usage Page (Button)
        0x19, 0x01,       //     Usage Minimum (Button 1)
        0x29, 0x05,       //     Usage Maximum (Button 5)
        0x15, 0x00,       //     Logical Minimum (0)
        0x25, 0x01,       //     Logical Maximum (1)
        0x75, 0x01,       //     Report Size (1)
        0x95, 0x05,       //     Report Count (5)
        0x81, 0x02,       //     Input (Data, Variable, Absolute)
        0x95, 0x03,       //     Report Count (3)
        0x81, 0x03,       //     Input (Constant, Variable, Absolute)

        // X, Y, and Vertical Wheel (each signed 8-bit -127..127 relative)
        0x05, 0x01,       //     Usage Page (Generic Desktop)
        0x09, 0x30,       //     Usage (X)
        0x09, 0x31,       //     Usage (Y)
        0x09, 0x38,       //     Usage (Wheel)
        0x15, 0x81,       //     Logical Minimum (-127)
        0x25, 0x7F,       //     Logical Maximum (127)
        0x75, 0x08,       //     Report Size (8)
        0x95, 0x03,       //     Report Count (3)
        0x81, 0x06,       //     Input (Data, Variable, Relative)

        // Horizontal Scroll via Consumer AC Pan (0x0238, signed 8-bit -127..127 relative)
        0x05, 0x0C,       //     Usage Page (Consumer)
        0x0A, 0x38, 0x02, //     Usage (AC Pan / 0x0238)
        0x15, 0x81,       //     Logical Minimum (-127)
        0x25, 0x7F,       //     Logical Maximum (127)
        0x75, 0x08,       //     Report Size (8)
        0x95, 0x01,       //     Report Count (1)
        0x81, 0x06,       //     Input (Data, Variable, Relative)

        0xC0,             //   End Collection (Physical)
        0xC0,             // End Collection (Application)

        // =====================================================================
        // Report ID 0x01: Generic Desktop Keyboard
        // Input payload:  8 bytes [modifiers, reserved, k0, k1, k2, k3, k4, k5]
        // Output payload: 1 byte  [5 LED bits + 3 padding bits]
        // =====================================================================
        0x05, 0x01,       // Usage Page (Generic Desktop)
        0x09, 0x06,       // Usage (Keyboard)
        0xA1, 0x01,       // Collection (Application)
        0x85, 0x01,       //   Report ID (1)

        // Modifier byte (Left/Right Control, Shift, Alt, GUI: 0xE0..0xE7)
        0x05, 0x07,       //   Usage Page (Keyboard/Keypad)
        0x19, 0xE0,       //   Usage Minimum (224 / Left Control)
        0x29, 0xE7,       //   Usage Maximum (231 / Right GUI)
        0x15, 0x00,       //   Logical Minimum (0)
        0x25, 0x01,       //   Logical Maximum (1)
        0x75, 0x01,       //   Report Size (1)
        0x95, 0x08,       //   Report Count (8)
        0x81, 0x02,       //   Input (Data, Variable, Absolute)

        // Reserved byte
        0x95, 0x01,       //   Report Count (1)
        0x75, 0x08,       //   Report Size (8)
        0x81, 0x01,       //   Input (Constant)

        // LED Output report (5 LEDs: NumLock, CapsLock, ScrollLock, Compose, Kana + 3-bit pad)
        0x95, 0x05,       //   Report Count (5)
        0x75, 0x01,       //   Report Size (1)
        0x05, 0x08,       //   Usage Page (LEDs)
        0x19, 0x01,       //   Usage Minimum (Num Lock)
        0x29, 0x05,       //   Usage Maximum (Kana)
        0x91, 0x02,       //   Output (Data, Variable, Absolute)
        0x95, 0x01,       //   Report Count (1)
        0x75, 0x03,       //   Report Size (3)
        0x91, 0x03,       //   Output (Constant, Variable, Absolute)

        // 6-byte Key Array (6KRO)
        0x95, 0x06,       //   Report Count (6)
        0x75, 0x08,       //   Report Size (8)
        0x15, 0x00,       //   Logical Minimum (0)
        0x26, 0xE7, 0x00, //   Logical Maximum (231 / 0x00E7, signed 16-bit positive)
        0x05, 0x07,       //   Usage Page (Keyboard/Keypad)
        0x19, 0x00,       //   Usage Minimum (0)
        0x29, 0xE7,       //   Usage Maximum (231)
        0x81, 0x00,       //   Input (Data, Array, Absolute)
        0xC0,             // End Collection (Application)

        // =====================================================================
        // Report ID 0x03: Consumer Control (16-bit Variable Bitmask for iOS)
        // Input payload: 2 bytes (16 individual 1-bit flags, Data|Var|Abs)
        // =====================================================================
        0x05, 0x0C,       // Usage Page (Consumer)
        0x09, 0x01,       // Usage (Consumer Control)
        0xA1, 0x01,       // Collection (Application)
        0x85, 0x03,       //   Report ID (3)
        0x15, 0x00,       //   Logical Minimum (0)
        0x25, 0x01,       //   Logical Maximum (1)
        0x75, 0x01,       //   Report Size (1)
        0x95, 0x10,       //   Report Count (16)
        0x0A, 0x23, 0x02, //   Bit 0:  AC Home (0x0223)
        0x0A, 0x40, 0x00, //   Bit 1:  Menu (0x0040)
        0x0A, 0x21, 0x02, //   Bit 2:  AC Search / Spotlight (0x0221)
        0x0A, 0x9D, 0x02, //   Bit 3:  AC Keyboard Layout Select / Globe (0x029D)
        0x0A, 0xAE, 0x01, //   Bit 4:  AL Keyboard Layout / Soft Keyboard (0x01AE)
        0x0A, 0xB8, 0x00, //   Bit 5:  Eject / Soft Keyboard (0x00B8)
        0x0A, 0x65, 0x00, //   Bit 6:  Snapshot / iOS Screenshot (0x0065)
        0x0A, 0xCD, 0x00, //   Bit 7:  Play/Pause (0x00CD)
        0x0A, 0xB5, 0x00, //   Bit 8:  Scan Next Track (0x00B5)
        0x0A, 0xB6, 0x00, //   Bit 9:  Scan Previous Track (0x00B6)
        0x0A, 0xE9, 0x00, //   Bit 10: Volume Increment (0x00E9)
        0x0A, 0xEA, 0x00, //   Bit 11: Volume Decrement (0x00EA)
        0x0A, 0xE2, 0x00, //   Bit 12: Mute (0x00E2)
        0x0A, 0x30, 0x00, //   Bit 13: Power / Lock (0x0030)
        0x0A, 0x6F, 0x00, //   Bit 14: Brightness Increment (0x006F)
        0x0A, 0x70, 0x00, //   Bit 15: Brightness Decrement (0x0070)
        0x81, 0x02,       //   Input (Data, Variable, Absolute)
        0xC0              // End Collection (Application)
    ]

    /// `Data` wrapper around `compositeBytes` for SDP / CoreBluetooth / IOBluetooth registration.
    public static var compositeData: Data {
        Data(compositeBytes)
    }
}
