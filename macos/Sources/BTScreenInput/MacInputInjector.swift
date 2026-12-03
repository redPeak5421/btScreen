import Foundation
import CoreGraphics
import BTScreenCore

/// Injects remote HID keyboard and pointer reports (e.g. from Windows `btScreen-WinAgent` over LAN)
/// into macOS via CoreGraphics `CGEvent` (`CGEventPost` / `.cghidEventTap`).
///
/// Design highlights:
/// - Diffs 6-Key-Rollover `KeyboardReport`s and modifier bitmasks into ordered `.flagsChanged`,
///   `.keyDown`, and `.keyUp` events so modifiers establish before keys press and release after keys lift.
/// - Clamps relative pointer motion across all active macOS displays and synthesizes native drag,
///   multi-click (`clickState`), and vertical/horizontal scroll wheel events.
/// - Tags every synthetic event with `injectedEventUserData` so `MacInputCaptureEngine` passes
///   injected remote events straight through without triggering feedback loops or local hotkeys.
/// - Privacy: never logs keystrokes, keycodes, or typed content.
public final class MacInputInjector: @unchecked Sendable {

    /// Tag written to `.eventSourceUserData` on all events posted by `MacInputInjector` ("BTSCRINJ").
    public static let injectedEventUserData: Int64 = 0x4254_5343_5249_4E4A

    private static let multiClickMaxInterval: TimeInterval = 0.45
    private static let multiClickMaxDistance: CGFloat = 5.0

    /// Complete reverse lookup table from USB HID Usage Page `0x07` to macOS Carbon virtual keycodes (`kVK_*`).
    private static let hidToMacKeyCode: [UInt8: CGKeyCode] = [
        // Letters (ANSI)
        0x04: 0x00, // a/A -> kVK_ANSI_A
        0x05: 0x0B, // b/B -> kVK_ANSI_B
        0x06: 0x08, // c/C -> kVK_ANSI_C
        0x07: 0x02, // d/D -> kVK_ANSI_D
        0x08: 0x0E, // e/E -> kVK_ANSI_E
        0x09: 0x03, // f/F -> kVK_ANSI_F
        0x0A: 0x05, // g/G -> kVK_ANSI_G
        0x0B: 0x04, // h/H -> kVK_ANSI_H
        0x0C: 0x22, // i/I -> kVK_ANSI_I
        0x0D: 0x26, // j/J -> kVK_ANSI_J
        0x0E: 0x28, // k/K -> kVK_ANSI_K
        0x0F: 0x25, // l/L -> kVK_ANSI_L
        0x10: 0x2E, // m/M -> kVK_ANSI_M
        0x11: 0x2D, // n/N -> kVK_ANSI_N
        0x12: 0x1F, // o/O -> kVK_ANSI_O
        0x13: 0x23, // p/P -> kVK_ANSI_P
        0x14: 0x0C, // q/Q -> kVK_ANSI_Q
        0x15: 0x0F, // r/R -> kVK_ANSI_R
        0x16: 0x01, // s/S -> kVK_ANSI_S
        0x17: 0x11, // t/T -> kVK_ANSI_T
        0x18: 0x20, // u/U -> kVK_ANSI_U
        0x19: 0x09, // v/V -> kVK_ANSI_V
        0x1A: 0x0D, // w/W -> kVK_ANSI_W
        0x1B: 0x07, // x/X -> kVK_ANSI_X
        0x1C: 0x10, // y/Y -> kVK_ANSI_Y
        0x1D: 0x06, // z/Z -> kVK_ANSI_Z

        // Number row (1..9, 0)
        0x1E: 0x12, // 1 -> kVK_ANSI_1
        0x1F: 0x13, // 2 -> kVK_ANSI_2
        0x20: 0x14, // 3 -> kVK_ANSI_3
        0x21: 0x15, // 4 -> kVK_ANSI_4
        0x22: 0x17, // 5 -> kVK_ANSI_5
        0x23: 0x16, // 6 -> kVK_ANSI_6
        0x24: 0x1A, // 7 -> kVK_ANSI_7
        0x25: 0x1C, // 8 -> kVK_ANSI_8
        0x26: 0x19, // 9 -> kVK_ANSI_9
        0x27: 0x1D, // 0 -> kVK_ANSI_0

        // Editing, whitespace, and punctuation
        0x28: 0x24, // Return -> kVK_Return
        0x29: 0x35, // Escape -> kVK_Escape
        0x2A: 0x33, // Backspace -> kVK_Delete
        0x2B: 0x30, // Tab -> kVK_Tab
        0x2C: 0x31, // Spacebar -> kVK_Space
        0x2D: 0x1B, // -/_ -> kVK_ANSI_Minus
        0x2E: 0x18, // =/+ -> kVK_ANSI_Equal
        0x2F: 0x21, // [/{ -> kVK_ANSI_LeftBracket
        0x30: 0x1E, // ]/} -> kVK_ANSI_RightBracket
        0x31: 0x2A, // \/| -> kVK_ANSI_Backslash
        0x32: 0x2A, // Non-US #/~ -> kVK_ANSI_Backslash fallback
        0x33: 0x29, // ;/: -> kVK_ANSI_Semicolon
        0x34: 0x27, // '/" -> kVK_ANSI_Quote
        0x35: 0x32, // `/~ -> kVK_ANSI_Grave
        0x36: 0x2B, // ,/< -> kVK_ANSI_Comma
        0x37: 0x2F, // ./> -> kVK_ANSI_Period
        0x38: 0x2C, // //? -> kVK_ANSI_Slash
        0x39: 0x39, // Caps Lock -> kVK_CapsLock
        0x64: 0x0A, // Non-US \ and | -> kVK_ISO_Section

        // Function keys F1..F16
        0x3A: 0x7A, // F1
        0x3B: 0x78, // F2
        0x3C: 0x63, // F3
        0x3D: 0x76, // F4
        0x3E: 0x60, // F5
        0x3F: 0x61, // F6
        0x40: 0x62, // F7
        0x41: 0x64, // F8
        0x42: 0x65, // F9
        0x43: 0x6D, // F10
        0x44: 0x67, // F11
        0x45: 0x6F, // F12
        0x68: 0x69, // F13
        0x69: 0x6B, // F14
        0x6A: 0x71, // F15
        0x6B: 0x6A, // F16

        // Navigation cluster & arrows
        0x49: 0x72, // Insert -> kVK_Help
        0x4A: 0x73, // Home -> kVK_Home
        0x4B: 0x74, // PageUp -> kVK_PageUp
        0x4C: 0x75, // Delete Forward -> kVK_ForwardDelete
        0x4D: 0x77, // End -> kVK_End
        0x4E: 0x79, // PageDown -> kVK_PageDown
        0x4F: 0x7C, // RightArrow -> kVK_RightArrow
        0x50: 0x7B, // LeftArrow -> kVK_LeftArrow
        0x51: 0x7D, // DownArrow -> kVK_DownArrow
        0x52: 0x7E, // UpArrow -> kVK_UpArrow

        // Numeric Keypad
        0x53: 0x47, // Keypad Clear / Num Lock
        0x54: 0x4B, // Keypad /
        0x55: 0x43, // Keypad *
        0x56: 0x4E, // Keypad -
        0x57: 0x45, // Keypad +
        0x58: 0x4C, // Keypad Enter
        0x59: 0x53, // Keypad 1
        0x5A: 0x54, // Keypad 2
        0x5B: 0x55, // Keypad 3
        0x5C: 0x56, // Keypad 4
        0x5D: 0x57, // Keypad 5
        0x5E: 0x58, // Keypad 6
        0x5F: 0x59, // Keypad 7
        0x60: 0x5B, // Keypad 8
        0x61: 0x5C, // Keypad 9
        0x62: 0x52, // Keypad 0
        0x63: 0x41, // Keypad .
        0x67: 0x51, // Keypad =

        // Modifiers (USB HID 0xE0..0xE7)
        0xE0: 0x3B, // Left Control -> kVK_Control
        0xE1: 0x38, // Left Shift -> kVK_Shift
        0xE2: 0x3A, // Left Alt -> kVK_Option
        0xE3: 0x37, // Left GUI -> kVK_Command
        0xE4: 0x3E, // Right Control -> kVK_RightControl
        0xE5: 0x3C, // Right Shift -> kVK_RightShift
        0xE6: 0x3D, // Right Alt -> kVK_RightOption
        0xE7: 0x36  // Right GUI -> kVK_RightCommand
    ]

    private static let modifierDescriptors: [(bit: HIDModifiers, keyCode: CGKeyCode)] = [
        (.leftControl,  0x3B),
        (.leftShift,    0x38),
        (.leftAlt,      0x3A),
        (.leftGUI,      0x37),
        (.rightControl, 0x3E),
        (.rightShift,   0x3C),
        (.rightAlt,     0x3D),
        (.rightGUI,     0x36)
    ]

    private let lock = NSLock()
    private var activeModifiers: HIDModifiers = []
    private var activeKeys: [UInt8] = []
    private var activeButtons: HIDMouseButtons = []
    private var trackedCursorPosition: CGPoint?

    // Multi-click synthesis state for left/right clicks
    private var lastClickButton: HIDMouseButtons?
    private var lastClickUptime: TimeInterval = 0
    private var lastClickLocation: CGPoint = .zero
    private var currentClickCount: Int64 = 1

    public init() {}

    /// Reverse lookup helper mapping a USB HID Usage Page `0x07` code to a macOS Carbon virtual keycode.
    public static func macKeyCode(forHIDUsage usage: UInt8) -> CGKeyCode? {
        hidToMacKeyCode[usage]
    }

    // MARK: - Keyboard Injection

    /// Diffs an incoming 6KRO `KeyboardReport` against the previously injected state and posts
    /// ordered `flagsChanged`, `keyDown`, and `keyUp` `CGEvent`s to `.cghidEventTap`.
    public func injectKeyboard(_ report: KeyboardReport) {
        lock.lock()
        defer { lock.unlock() }

        let source = makeEventSource()
        let prevMods = activeModifiers
        let newMods = report.modifiers
        let prevKeys = activeKeys
        let newKeys = report.keycodes.filter { $0 >= 0x04 }

        let prevKeySet = Set(prevKeys)
        let newKeySet = Set(newKeys)

        let addedMods = newMods.subtracting(prevMods)
        let removedMods = prevMods.subtracting(newMods)

        var runningMods = prevMods

        // 1. Establish newly pressed modifiers first so chords register cleanly.
        if !addedMods.isEmpty {
            for desc in Self.modifierDescriptors where addedMods.contains(desc.bit) {
                runningMods.insert(desc.bit)
                postFlagsChanged(source: source, keyCode: desc.keyCode, modifiers: runningMods)
            }
        }

        // 2. Release keys that are no longer held while their modifiers are still active.
        let flagsWhileKeysActive = Self.cgEventFlags(for: runningMods)
        for usage in prevKeys where !newKeySet.contains(usage) {
            guard let macKey = Self.hidToMacKeyCode[usage] else { continue }
            postKeyEvent(source: source, keyCode: macKey, keyDown: false, flags: flagsWhileKeysActive)
        }

        // 3. Press newly added keys.
        for usage in newKeys where !prevKeySet.contains(usage) {
            guard let macKey = Self.hidToMacKeyCode[usage] else { continue }
            postKeyEvent(source: source, keyCode: macKey, keyDown: true, flags: flagsWhileKeysActive)
        }

        // 4. Release modifiers that were lifted.
        if !removedMods.isEmpty {
            for desc in Self.modifierDescriptors where removedMods.contains(desc.bit) {
                runningMods.remove(desc.bit)
                postFlagsChanged(source: source, keyCode: desc.keyCode, modifiers: runningMods)
            }
        }

        activeModifiers = newMods
        activeKeys = newKeys
    }

    // MARK: - Pointer Injection

    /// Injects a standard 5-byte relative `PointerReport` (buttons, `Int8` dx/dy, `Int8` wheelV/wheelH).
    public func injectPointer(_ report: PointerReport) {
        injectPointerInternal(
            buttons: report.buttons,
            dx: Int(report.dx),
            dy: Int(report.dy),
            wheelV: Int(report.wheelV),
            wheelH: Int(report.wheelH),
            flags: 0
        )
    }

    /// Injects a high-resolution LAN pointer frame (`Int16` dx/dy/wheelV/wheelH, raw button bitmask).
    public func injectPointerHighRes(
        buttons: UInt8,
        dx: Int16,
        dy: Int16,
        wheelV: Int16,
        wheelH: Int16,
        flags: UInt8 = 0
    ) {
        injectPointerInternal(
            buttons: HIDMouseButtons(rawValue: buttons),
            dx: Int(dx),
            dy: Int(dy),
            wheelV: Int(wheelV),
            wheelH: Int(wheelH),
            flags: flags
        )
    }

    /// Warps the macOS cursor to `point` (clamped onto active Mac displays) and notifies hover targets.
    public func warpCursor(to point: CGPoint) {
        lock.lock()
        defer { lock.unlock() }

        let clamped = Self.clampToMacDisplays(point)
        trackedCursorPosition = clamped
        let source = makeEventSource()
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        CGWarpMouseCursorPosition(clamped)

        if let moveEvent = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: clamped,
            mouseButton: .left
        ) {
            moveEvent.flags = Self.cgEventFlags(for: activeModifiers)
            moveEvent.setIntegerValueField(.mouseEventDeltaX, value: 0)
            moveEvent.setIntegerValueField(.mouseEventDeltaY, value: 0)
            postTaggedEvent(moveEvent)
        }
    }

    /// Immediately releases all currently pressed remote keys, modifiers, and mouse buttons on macOS.
    public func releaseAll() {
        lock.lock()
        defer { lock.unlock() }

        let source = makeEventSource()
        let flags = Self.cgEventFlags(for: activeModifiers)

        // Release held non-modifier keys
        for usage in activeKeys {
            guard let macKey = Self.hidToMacKeyCode[usage] else { continue }
            postKeyEvent(source: source, keyCode: macKey, keyDown: false, flags: flags)
        }
        activeKeys.removeAll()

        // Release held modifiers
        if !activeModifiers.isEmpty {
            var runningMods = activeModifiers
            for desc in Self.modifierDescriptors where runningMods.contains(desc.bit) {
                runningMods.remove(desc.bit)
                postFlagsChanged(source: source, keyCode: desc.keyCode, modifiers: runningMods)
            }
            activeModifiers = []
        }

        // Release held mouse buttons
        if !activeButtons.isEmpty {
            let pos = currentCursorPositionLocked()
            let prev = activeButtons
            activeButtons = []
            postButtonTransitions(source: source, from: prev, to: [], at: pos, flags: [])
        }

        lastClickButton = nil
        lastClickUptime = 0
        currentClickCount = 1
    }

    // MARK: - Private Pointer Pipeline

    private func injectPointerInternal(
        buttons newButtons: HIDMouseButtons,
        dx: Int,
        dy: Int,
        wheelV: Int,
        wheelH: Int,
        flags: UInt8
    ) {
        lock.lock()
        defer { lock.unlock() }

        let source = makeEventSource()
        let cgFlags = Self.cgEventFlags(for: activeModifiers)
        var cursorPos = currentCursorPositionLocked()

        // 1. Apply relative motion (clamped to active Mac display geometry)
        if dx != 0 || dy != 0 {
            let proposed = CGPoint(x: cursorPos.x + CGFloat(dx), y: cursorPos.y + CGFloat(dy))
            let clamped = Self.clampToMacDisplays(proposed)
            cursorPos = clamped
            trackedCursorPosition = clamped

            let (moveType, moveButton): (CGEventType, CGMouseButton) = {
                if activeButtons.contains(.left) {
                    return (.leftMouseDragged, .left)
                } else if activeButtons.contains(.right) {
                    return (.rightMouseDragged, .right)
                } else if !activeButtons.intersection([.middle, .button4, .button5]).isEmpty {
                    return (.otherMouseDragged, .center)
                } else {
                    return (.mouseMoved, .left)
                }
            }()

            if let event = CGEvent(
                mouseEventSource: source,
                mouseType: moveType,
                mouseCursorPosition: clamped,
                mouseButton: moveButton
            ) {
                event.flags = cgFlags
                event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
                event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
                postTaggedEvent(event)
            }
        }

        // 2. Apply mouse button transitions
        if newButtons != activeButtons {
            let prevButtons = activeButtons
            activeButtons = newButtons
            postButtonTransitions(source: source, from: prevButtons, to: newButtons, at: cursorPos, flags: cgFlags)
        }

        // 3. Apply vertical / horizontal scroll wheel
        if wheelV != 0 || wheelH != 0 {
            let isContinuousPixels = (flags & 0x01) != 0
            let usePixelUnits: Bool
            let axisV: Int32
            let axisH: Int32

            if isContinuousPixels {
                usePixelUnits = true
                axisV = Int32(clamping: wheelV)
                axisH = Int32(clamping: wheelH)
            } else if abs(wheelV) >= 40 || abs(wheelH) >= 40 {
                // High-resolution Windows WHEEL_DELTA (120 per detent) -> smooth pixel scroll (~30px per detent)
                usePixelUnits = true
                axisV = Int32(clamping: Int((Double(wheelV) / 4.0).rounded()))
                axisH = Int32(clamping: Int((Double(wheelH) / 4.0).rounded()))
            } else {
                usePixelUnits = false
                axisV = Int32(clamping: wheelV)
                axisH = Int32(clamping: wheelH)
            }

            if let scrollEvent = CGEvent(
                scrollWheelEvent2Source: source,
                units: usePixelUnits ? .pixel : .line,
                wheelCount: 2,
                wheel1: axisV,
                wheel2: axisH,
                wheel3: 0
            ) {
                scrollEvent.flags = cgFlags
                postTaggedEvent(scrollEvent)
            }
        }
    }

    private func postButtonTransitions(
        source: CGEventSource?,
        from prev: HIDMouseButtons,
        to next: HIDMouseButtons,
        at position: CGPoint,
        flags: CGEventFlags
    ) {
        let now = ProcessInfo.processInfo.systemUptime

        // Left button
        if prev.contains(.left) != next.contains(.left) {
            let isDown = next.contains(.left)
            let clickCount = updateClickState(button: .left, isDown: isDown, at: position, now: now)
            if let event = CGEvent(
                mouseEventSource: source,
                mouseType: isDown ? .leftMouseDown : .leftMouseUp,
                mouseCursorPosition: position,
                mouseButton: .left
            ) {
                event.flags = flags
                event.setIntegerValueField(.mouseEventClickState, value: clickCount)
                postTaggedEvent(event)
            }
        }

        // Right button
        if prev.contains(.right) != next.contains(.right) {
            let isDown = next.contains(.right)
            let clickCount = updateClickState(button: .right, isDown: isDown, at: position, now: now)
            if let event = CGEvent(
                mouseEventSource: source,
                mouseType: isDown ? .rightMouseDown : .rightMouseUp,
                mouseCursorPosition: position,
                mouseButton: .right
            ) {
                event.flags = flags
                event.setIntegerValueField(.mouseEventClickState, value: clickCount)
                postTaggedEvent(event)
            }
        }

        // Middle / XButton1 / XButton2
        let extraButtons: [(mask: HIDMouseButtons, buttonNumber: Int64)] = [
            (.middle, 2),
            (.button4, 3),
            (.button5, 4)
        ]
        for entry in extraButtons {
            if prev.contains(entry.mask) != next.contains(entry.mask) {
                let isDown = next.contains(entry.mask)
                if let event = CGEvent(
                    mouseEventSource: source,
                    mouseType: isDown ? .otherMouseDown : .otherMouseUp,
                    mouseCursorPosition: position,
                    mouseButton: .center
                ) {
                    event.flags = flags
                    event.setIntegerValueField(.mouseEventButtonNumber, value: entry.buttonNumber)
                    event.setIntegerValueField(.mouseEventClickState, value: 1)
                    postTaggedEvent(event)
                }
            }
        }
    }

    private func updateClickState(
        button: HIDMouseButtons,
        isDown: Bool,
        at position: CGPoint,
        now: TimeInterval
    ) -> Int64 {
        if isDown {
            let dist = hypot(position.x - lastClickLocation.x, position.y - lastClickLocation.y)
            if lastClickButton == button,
               (now - lastClickUptime) <= Self.multiClickMaxInterval,
               dist <= Self.multiClickMaxDistance {
                currentClickCount = min(currentClickCount + 1, 3)
            } else {
                currentClickCount = 1
            }
            lastClickButton = button
            lastClickUptime = now
            lastClickLocation = position
        }
        return currentClickCount
    }

    // MARK: - Low-Level CGEvent Helpers

    private func makeEventSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0.0
        return source
    }

    private func postKeyEvent(source: CGEventSource?, keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else {
            return
        }
        event.flags = flags
        postTaggedEvent(event)
    }

    private func postFlagsChanged(source: CGEventSource?, keyCode: CGKeyCode, modifiers: HIDModifiers) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) else {
            return
        }
        event.type = .flagsChanged
        event.flags = Self.cgEventFlags(for: modifiers)
        postTaggedEvent(event)
    }

    private func postTaggedEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.injectedEventUserData)
        event.post(tap: .cghidEventTap)
    }

    private static func cgEventFlags(for modifiers: HIDModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.leftControl) || modifiers.contains(.rightControl) {
            flags.insert(.maskControl)
        }
        if modifiers.contains(.leftShift) || modifiers.contains(.rightShift) {
            flags.insert(.maskShift)
        }
        if modifiers.contains(.leftAlt) || modifiers.contains(.rightAlt) {
            flags.insert(.maskAlternate)
        }
        if modifiers.contains(.leftGUI) || modifiers.contains(.rightGUI) {
            flags.insert(.maskCommand)
        }
        return flags
    }

    private func currentCursorPositionLocked() -> CGPoint {
        if let live = CGEvent(source: nil)?.location {
            trackedCursorPosition = live
            return live
        }
        if let tracked = trackedCursorPosition {
            return tracked
        }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        trackedCursorPosition = center
        return center
    }

    private static func clampToMacDisplays(_ proposed: CGPoint) -> CGPoint {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0
        let status = CGGetActiveDisplayList(UInt32(displayIDs.count), &displayIDs, &displayCount)

        let rects: [CGRect]
        if status == .success, displayCount > 0 {
            rects = displayIDs.prefix(Int(displayCount)).map { CGDisplayBounds($0) }
        } else {
            rects = [CGDisplayBounds(CGMainDisplayID())]
        }

        // If the proposed point already lies inside any active display, keep it unchanged.
        for rect in rects {
            let maxX = max(rect.minX, rect.maxX - 1.0)
            let maxY = max(rect.minY, rect.maxY - 1.0)
            if proposed.x >= rect.minX && proposed.x <= maxX && proposed.y >= rect.minY && proposed.y <= maxY {
                return proposed
            }
        }

        // Otherwise clamp to the nearest active display rectangle.
        var bestPoint = proposed
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for rect in rects {
            let maxX = max(rect.minX, rect.maxX - 1.0)
            let maxY = max(rect.minY, rect.maxY - 1.0)
            let candidate = CGPoint(
                x: min(max(proposed.x, rect.minX), maxX),
                y: min(max(proposed.y, rect.minY), maxY)
            )
            let dist = hypot(candidate.x - proposed.x, candidate.y - proposed.y)
            if dist < bestDistance {
                bestDistance = dist
                bestPoint = candidate
            }
        }
        return bestPoint
    }
}
