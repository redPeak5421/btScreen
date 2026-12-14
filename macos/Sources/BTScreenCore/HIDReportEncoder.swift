import Foundation

/// High-level iOS system actions synthesized with human-paced BLE HID timing.
public enum HIDShortcutMacro: Equatable, Sendable {
    case home                // ⌘+H / ⌘+Q / F3 -> Home Screen (Consumer Menu 0x0040)
    case spotlight           // ⌥+Space / F4 -> iOS Spotlight Search (⌘+Space)
    case inputLanguageSwitch // CapsLock / 🌐 Fn / ⌃+Space -> iOS Input Method Switch (⌃+Space)
    case screenshot          // ⌘+⇧+3 / ⌥+⇧+3 / F13 -> iOS Screenshot (Consumer Snapshot 0x0065)
    case screenshotMarkup    // ⌘+⇧+4 / ⌥+⇧+4 -> iOS Screenshot / Markup
    case crossDevicePaste    // ⌘+⇧+V -> Sync Mac clipboard to iPhone & paste
}

/// A single encoded HID report frame (or human-paced macro) ready for transmission.
public enum HIDEncodedFrame: Equatable, Sendable {
    case keyboard(KeyboardReport)
    case pointer(PointerReport)
    case consumer(ConsumerReport)
    case macro(HIDShortcutMacro)
}

/// Stateful encoder translating OS-agnostic `CapturedInputEvent`s into deduplicated
/// 6-Key-Rollover keyboard reports, macOS-to-iOS shortcut macros, consumer reports,
/// and relative pointer/scroll reports.
public final class HIDReportEncoder {
    private static let maxRolloverKeys = 6

    // macOS Carbon virtual keycodes used in shortcut translation
    private static let macKeyH: UInt16 = 0x04
    private static let macKeyZ: UInt16 = 0x06
    private static let macKeyV: UInt16 = 0x09
    private static let macKeyQ: UInt16 = 0x0C
    private static let macKey3: UInt16 = 0x14
    private static let macKey4: UInt16 = 0x15
    private static let macKeyTab: UInt16 = 0x30
    private static let macKeySpace: UInt16 = 0x31
    private static let macKeyBackspace: UInt16 = 0x33
    private static let macKeyF3: UInt16 = 0x63
    private static let macKeyF13: UInt16 = 0x69
    private static let macKeyF4: UInt16 = 0x76
    private static let macKeyLeftArrow: UInt16 = 0x7B
    private static let macKeyRightArrow: UInt16 = 0x7C
    private static let macKeyLaunchpad: UInt16 = 0x83
    private static let macKeyMissionControl: UInt16 = 0xA0
    private static let macKeySpotlight: UInt16 = 0xB1

    /// macOS Carbon virtual keycodes whose `⌘+<key>` maps to `Ctrl+<key>` on Windows:
    /// C, V, X, A, Z, S, F, W, T, N, R, L, P, B, I, U, K, O, G, D
    private static let windowsCommandToControlMacKeys: Set<UInt16> = [
        0x08, // C
        0x09, // V
        0x07, // X
        0x00, // A
        0x06, // Z
        0x01, // S
        0x03, // F
        0x0D, // W
        0x11, // T
        0x2D, // N
        0x0F, // R
        0x25, // L
        0x23, // P
        0x0B, // B
        0x22, // I
        0x20, // U
        0x28, // K
        0x1F, // O
        0x05, // G
        0x02  // D
    ]

    private static let hidKeyY: UInt8 = 0x1C
    private static let hidKeyTab: UInt8 = 0x2B
    private static let hidKeyF4: UInt8 = 0x3D
    private static let hidKeyHome: UInt8 = 0x4A
    private static let hidKeyForwardDelete: UInt8 = 0x4C
    private static let hidKeyEnd: UInt8 = 0x4D
    private static let hidKeyRightArrow: UInt8 = 0x4F
    private static let hidKeyLeftArrow: UInt8 = 0x50

    private struct WindowsActiveKeyRemap: Equatable {
        let triggerMacKeyCode: UInt16
        let emittedHIDKeyCode: UInt8
        let overrideModifiers: HIDModifiers
        let requiresCommand: Bool
        let requiresAlt: Bool
    }

    private let trackpadProcessor: TrackpadProcessor
    private var settings: BTScreenSettings
    private var pressedKeys: [UInt8] = []
    private var currentModifiers: HIDModifiers = []
    /// Tracks non-modifier usages pressed while `⌘` was held so releasing `⌘` always clears
    /// any key whose `keyUp` was swallowed by macOS AppKit / WindowServer.
    private var commandChordKeys: Set<UInt8> = []

    /// Keys whose `keyDown` triggered a self-contained `.macro` so their `keyUp` is cleanly swallowed.
    private var swallowedMacroKeys: Set<UInt16> = []
    /// Keys whose remapped `keyDown` was already released early (e.g. modifier lifted first or superseded).
    private var swallowedRemapKeyUps: Set<UInt16> = []
    /// Suppresses physical modifier reports (e.g. still-held `⌥` after `⌥+Space`) until modifiers release.
    private var suppressModifiersUntilReleased: Bool = false
    /// Keeps `⌘` held across multiple `Tab` taps while `⌥` remains held on iOS (`⌥+Tab` -> `⌘+Tab`).
    private var altTabSwitcherActive: Bool = false
    /// Keeps `Left Alt` held across multiple `Tab` taps while `⌘` remains held on Windows (`⌘+Tab` -> `Alt+Tab`).
    private var cmdTabToAltTabActive: Bool = false
    /// Currently active single-key chord remap on Windows (e.g. `⌘+C -> Ctrl+C`, `⌘+Q -> Alt+F4`).
    private var windowsActiveRemap: WindowsActiveKeyRemap?
    /// True once an unmapped `⌘+<key>` chord (e.g. `Win+E`) is pressed on Windows so `leftGUI` stays active until `⌘` lifts.
    private var windowsUnmappedGUIChordActive: Bool = false
    /// Suppresses bare `Alt` bleed after an `⌥+←/→ -> Ctrl+←/→` remap until `⌥` is lifted.
    private var suppressAltAfterWindowsRemap: Bool = false

    /// Active target operating system controlling shortcut translation behavior.
    public private(set) var targetOS: TargetOperatingSystem = .ios

    /// Most recently emitted keyboard report state.
    public private(set) var currentKeyboardReport: KeyboardReport = .empty

    /// Currently held mouse buttons bitmask.
    public private(set) var currentButtons: HIDMouseButtons = []

    public init(settings: BTScreenSettings) {
        self.settings = settings
        self.trackpadProcessor = TrackpadProcessor(settings: settings)
    }

    public func updateSettings(_ settings: BTScreenSettings) {
        self.settings = settings
        trackpadProcessor.updateSettings(settings)
    }

    /// Switches target OS translation mode (`.ios` vs `.windows`), safely clearing any in-flight switcher or chord state.
    public func setTargetOS(_ next: TargetOperatingSystem) {
        guard next != targetOS else { return }
        targetOS = next
        pressedKeys.removeAll()
        commandChordKeys.removeAll()
        swallowedMacroKeys.removeAll()
        swallowedRemapKeyUps.removeAll()
        suppressModifiersUntilReleased = false
        altTabSwitcherActive = false
        cmdTabToAltTabActive = false
        windowsActiveRemap = nil
        windowsUnmappedGUIChordActive = false
        suppressAltAfterWindowsRemap = false
        currentKeyboardReport = .empty
        trackpadProcessor.resetScrollAccumulators()
    }

    public func processEvent(_ event: CapturedInputEvent) -> [HIDEncodedFrame] {
        switch event {
        case .flagsChanged(let modifiers):
            currentModifiers = modifiers
            if !Self.hasCommand(modifiers), !commandChordKeys.isEmpty {
                pressedKeys.removeAll { commandChordKeys.contains($0) }
                commandChordKeys.removeAll()
            }
            if !Self.hasCommand(modifiers) {
                windowsUnmappedGUIChordActive = false
                if cmdTabToAltTabActive {
                    cmdTabToAltTabActive = false
                    pressedKeys.removeAll { $0 == Self.hidKeyTab }
                }
                if let remap = windowsActiveRemap, remap.requiresCommand {
                    pressedKeys.removeAll { $0 == remap.emittedHIDKeyCode }
                    swallowedRemapKeyUps.insert(remap.triggerMacKeyCode)
                    windowsActiveRemap = nil
                }
            }
            if !Self.hasAlt(modifiers) {
                suppressAltAfterWindowsRemap = false
                if altTabSwitcherActive {
                    altTabSwitcherActive = false
                }
                if let remap = windowsActiveRemap, remap.requiresAlt {
                    pressedKeys.removeAll { $0 == remap.emittedHIDKeyCode }
                    swallowedRemapKeyUps.insert(remap.triggerMacKeyCode)
                    windowsActiveRemap = nil
                }
            }
            if modifiers.isEmpty {
                suppressModifiersUntilReleased = false
            }
            if suppressModifiersUntilReleased {
                return []
            }
            return emitKeyboardIfChanged(ensureModifiersEstablishedFirst: false)

        case .keyDown(let macKeyCode, let modifiers):
            currentModifiers = modifiers
            swallowedRemapKeyUps.remove(macKeyCode)

            if settings.enableMacShortcutMapping {
                if targetOS == .windows {
                    // 1. Self-contained Windows macros (Spotlight -> Win+S, Screenshot -> Win+Shift+S, Input Switch)
                    if let macro = resolveWindowsShortcutMacro(macKeyCode: macKeyCode, modifiers: modifiers) {
                        swallowedMacroKeys.insert(macKeyCode)
                        if !modifiers.isEmpty {
                            suppressModifiersUntilReleased = true
                        }
                        pressedKeys.removeAll()
                        commandChordKeys.removeAll()
                        cmdTabToAltTabActive = false
                        windowsActiveRemap = nil
                        windowsUnmappedGUIChordActive = false
                        var frames: [HIDEncodedFrame] = []
                        if currentKeyboardReport != .empty {
                            currentKeyboardReport = .empty
                            frames.append(.keyboard(.empty))
                        }
                        frames.append(.macro(macro))
                        return frames
                    }

                    // 2. ⌘+Tab (or ⌘+⇧+Tab) -> stateful Alt+Tab (holds Left Alt until ⌘ lifts)
                    if macKeyCode == Self.macKeyTab && Self.isCommandOnlyOrCommandShift(modifiers) {
                        suppressModifiersUntilReleased = false
                        if let prev = windowsActiveRemap {
                            pressedKeys.removeAll { $0 == prev.emittedHIDKeyCode }
                            swallowedRemapKeyUps.insert(prev.triggerMacKeyCode)
                            windowsActiveRemap = nil
                        }
                        cmdTabToAltTabActive = true
                        if !pressedKeys.contains(Self.hidKeyTab), pressedKeys.count < Self.maxRolloverKeys {
                            pressedKeys.append(Self.hidKeyTab)
                        }
                        commandChordKeys.insert(Self.hidKeyTab)
                        return emitKeyboardIfChanged(ensureModifiersEstablishedFirst: true)
                    }

                    // 3. Windows single-key chord remaps (⌘C/V/... -> Ctrl+key, ⌘Q -> Alt+F4, ⌘⇧Z -> Ctrl+Y, etc.)
                    if let remap = resolveWindowsKeyRemap(macKeyCode: macKeyCode, modifiers: modifiers) {
                        suppressModifiersUntilReleased = false
                        cmdTabToAltTabActive = false
                        if let prev = windowsActiveRemap, prev.triggerMacKeyCode != macKeyCode {
                            pressedKeys.removeAll { $0 == prev.emittedHIDKeyCode }
                            swallowedRemapKeyUps.insert(prev.triggerMacKeyCode)
                        }
                        windowsActiveRemap = remap
                        if remap.requiresAlt {
                            suppressAltAfterWindowsRemap = true
                        }
                        pressedKeys = [remap.emittedHIDKeyCode]
                        if remap.requiresCommand {
                            commandChordKeys.insert(remap.emittedHIDKeyCode)
                        }
                        return emitKeyboardIfChanged(ensureModifiersEstablishedFirst: true)
                    }

                    // 4. Unmapped key pressed while ⌘ is held (e.g. Win+E, Win+Up) -> allow real Win/GUI chord.
                    if let prev = windowsActiveRemap {
                        pressedKeys.removeAll { $0 == prev.emittedHIDKeyCode }
                        swallowedRemapKeyUps.insert(prev.triggerMacKeyCode)
                        windowsActiveRemap = nil
                    }
                    if Self.hasCommand(modifiers) {
                        windowsUnmappedGUIChordActive = true
                    }
                } else {
                    // iOS / iPadOS path (100% preserved)
                    // 1. Self-contained human-paced iOS macros (Home, Screenshot, Remapped Spotlight, Input Switch)
                    // Note: Physical ⌘+Space is intentionally passed through directly below because
                    // the user's real finger timing on ⌘+Space already works natively on iOS!
                    if let macro = resolveShortcutMacro(macKeyCode: macKeyCode, modifiers: modifiers) {
                        swallowedMacroKeys.insert(macKeyCode)
                        if !modifiers.isEmpty {
                            suppressModifiersUntilReleased = true
                        }
                        pressedKeys.removeAll()
                        commandChordKeys.removeAll()
                        var frames: [HIDEncodedFrame] = []
                        if currentKeyboardReport != .empty {
                            currentKeyboardReport = .empty
                            frames.append(.keyboard(.empty))
                        }
                        frames.append(.macro(macro))
                        return frames
                    }

                    // 2. ⌥+Tab (or ⌥+⇧+Tab) -> ⌘+Tab (or ⌘+⇧+Tab) for iPadOS / Full Keyboard Access
                    if macKeyCode == Self.macKeyTab && Self.isAltOnlyOrAltShift(modifiers) {
                        suppressModifiersUntilReleased = false
                        altTabSwitcherActive = true
                        if !pressedKeys.contains(Self.hidKeyTab), pressedKeys.count < Self.maxRolloverKeys {
                            pressedKeys.append(Self.hidKeyTab)
                        }
                        return emitKeyboardIfChanged(ensureModifiersEstablishedFirst: true)
                    }
                }
            }

            // Typing a new non-macro key lifts any prior macro modifier suppression.
            suppressModifiersUntilReleased = false

            if let hidUsage = KeyCodeMap.hidUsage(forMacKeyCode: macKeyCode),
               !Self.isModifierUsage(hidUsage) {
                if !pressedKeys.contains(hidUsage), pressedKeys.count < Self.maxRolloverKeys {
                    pressedKeys.append(hidUsage)
                }
                if Self.hasCommand(modifiers) {
                    commandChordKeys.insert(hidUsage)
                }
            }
            return emitKeyboardIfChanged(ensureModifiersEstablishedFirst: true)

        case .keyUp(let macKeyCode, let modifiers):
            currentModifiers = modifiers

            if swallowedMacroKeys.remove(macKeyCode) != nil {
                return []
            }
            if swallowedRemapKeyUps.remove(macKeyCode) != nil {
                return []
            }

            if let remap = windowsActiveRemap, remap.triggerMacKeyCode == macKeyCode {
                pressedKeys.removeAll { $0 == remap.emittedHIDKeyCode }
                commandChordKeys.remove(remap.emittedHIDKeyCode)
                windowsActiveRemap = nil
                if suppressModifiersUntilReleased && pressedKeys.isEmpty {
                    return []
                }
                return emitKeyboardIfChanged(ensureModifiersEstablishedFirst: false)
            }

            if let hidUsage = KeyCodeMap.hidUsage(forMacKeyCode: macKeyCode),
               !Self.isModifierUsage(hidUsage) {
                pressedKeys.removeAll { $0 == hidUsage }
                commandChordKeys.remove(hidUsage)
            }
            if suppressModifiersUntilReleased && pressedKeys.isEmpty {
                return []
            }
            return emitKeyboardIfChanged(ensureModifiersEstablishedFirst: false)

        case .capsLockToggle:
            pressedKeys.removeAll()
            commandChordKeys.removeAll()
            cmdTabToAltTabActive = false
            windowsActiveRemap = nil
            windowsUnmappedGUIChordActive = false
            var frames: [HIDEncodedFrame] = []
            if currentKeyboardReport != .empty {
                currentKeyboardReport = .empty
                frames.append(.keyboard(.empty))
            }
            frames.append(.macro(.inputLanguageSwitch))
            return frames

        case .consumerKey(let usage, let isDown):
            return [.consumer(isDown ? ConsumerReport(usage: usage) : .empty)]

        case .consumerPulse(let usage):
            return [.consumer(ConsumerReport(usage: usage)), .consumer(.empty)]

        case .mouseMove(let dx, let dy):
            let steps = trackpadProcessor.processMove(dx: dx, dy: dy)
            return steps.map { step in
                .pointer(
                    PointerReport(
                        buttons: currentButtons,
                        dx: step.dx,
                        dy: step.dy,
                        wheelV: 0,
                        wheelH: 0
                    )
                )
            }

        case .mouseButton(let button, let isDown):
            let nextButtons = isDown
                ? currentButtons.union(button)
                : currentButtons.subtracting(button)
            guard nextButtons != currentButtons else { return [] }
            currentButtons = nextButtons
            return [
                .pointer(
                    PointerReport(
                        buttons: currentButtons,
                        dx: 0,
                        dy: 0,
                        wheelV: 0,
                        wheelH: 0
                    )
                )
            ]

        case .scroll(let deltaX, let deltaY, let isContinuous):
            let steps = trackpadProcessor.processScroll(
                deltaX: deltaX,
                deltaY: deltaY,
                isContinuous: isContinuous,
                targetOS: targetOS
            )
            return steps.map { step in
                .pointer(
                    PointerReport(
                        buttons: currentButtons,
                        dx: 0,
                        dy: 0,
                        wheelV: step.wheelV,
                        wheelH: step.wheelH
                    )
                )
            }
        }
    }

    public func releaseAll() -> (KeyboardReport, PointerReport, ConsumerReport) {
        pressedKeys.removeAll()
        commandChordKeys.removeAll()
        currentModifiers = []
        swallowedMacroKeys.removeAll()
        swallowedRemapKeyUps.removeAll()
        suppressModifiersUntilReleased = false
        altTabSwitcherActive = false
        cmdTabToAltTabActive = false
        windowsActiveRemap = nil
        windowsUnmappedGUIChordActive = false
        suppressAltAfterWindowsRemap = false
        currentKeyboardReport = .empty
        currentButtons = []
        trackpadProcessor.reset()
        return (.empty, .empty, .empty)
    }

    /// Invoked when an in-capture host hotkey (e.g. `⌃⌥⌘Tab` device switch) fires while physical
    /// modifiers are still held down, preventing the newly selected device from receiving stray
    /// modifier release frames as the user lifts their fingers.
    public func suppressCurrentModifiersUntilReleased() {
        pressedKeys.removeAll()
        commandChordKeys.removeAll()
        swallowedRemapKeyUps.removeAll()
        altTabSwitcherActive = false
        cmdTabToAltTabActive = false
        windowsActiveRemap = nil
        windowsUnmappedGUIChordActive = false
        suppressAltAfterWindowsRemap = false
        currentKeyboardReport = .empty
        if !currentModifiers.isEmpty {
            suppressModifiersUntilReleased = true
        }
    }

    // MARK: - Private Helpers

    private func resolveShortcutMacro(macKeyCode: UInt16, modifiers: HIDModifiers) -> HIDShortcutMacro? {
        // ⌘+H, ⌘+Q, or unmodified F3 / Mission Control -> Home Screen
        if ((macKeyCode == Self.macKeyH || macKeyCode == Self.macKeyQ) && Self.isCommandOnly(modifiers)) ||
           (modifiers.isEmpty && (macKeyCode == Self.macKeyF3 || macKeyCode == Self.macKeyMissionControl)) {
            return .home
        }

        // ⌘+⇧+3, ⌥+⇧+3, or F13 (PrintScreen) -> iOS Screenshot
        if (macKeyCode == Self.macKey3 && (Self.isCommandShiftOnly(modifiers) || Self.isAltShiftOnly(modifiers))) ||
           (modifiers.isEmpty && macKeyCode == Self.macKeyF13) {
            return .screenshot
        }

        // ⌘+⇧+4 or ⌥+⇧+4 -> iOS Screenshot / Markup
        if macKeyCode == Self.macKey4 && (Self.isCommandShiftOnly(modifiers) || Self.isAltShiftOnly(modifiers)) {
            return .screenshotMarkup
        }

        // ⌘+⇧+V -> Cross-device clipboard sync + paste
        if settings.enableCrossDevicePaste && macKeyCode == Self.macKeyV && Self.isCommandShiftOnly(modifiers) {
            return .crossDevicePaste
        }

        // ⌥+Space or unmodified F4 / Spotlight / Launchpad -> Spotlight Search
        if (macKeyCode == Self.macKeySpace && Self.isAltOnly(modifiers)) ||
           (modifiers.isEmpty && (
                macKeyCode == Self.macKeyF4 ||
                macKeyCode == Self.macKeySpotlight ||
                macKeyCode == Self.macKeyLaunchpad
           )) {
            return .spotlight
        }

        // ⌃+Space -> Input Language Switch
        if macKeyCode == Self.macKeySpace && Self.isControlOnly(modifiers) {
            return .inputLanguageSwitch
        }

        return nil
    }

    private func resolveWindowsShortcutMacro(macKeyCode: UInt16, modifiers: HIDModifiers) -> HIDShortcutMacro? {
        // ⌘+Space, ⌥+Space, or unmodified F4 / Spotlight / Launchpad -> Windows Search (Win+S)
        if (macKeyCode == Self.macKeySpace && (Self.isCommandOnly(modifiers) || Self.isAltOnly(modifiers))) ||
           (modifiers.isEmpty && (
                macKeyCode == Self.macKeyF4 ||
                macKeyCode == Self.macKeySpotlight ||
                macKeyCode == Self.macKeyLaunchpad
           )) {
            return .spotlight
        }

        // ⌘+⇧+3, ⌘+⇧+4, ⌥+⇧+3, ⌥+⇧+4, or unmodified F13 -> Windows Snipping Tool (Win+Shift+S)
        if ((macKeyCode == Self.macKey3 || macKeyCode == Self.macKey4) &&
            (Self.isCommandShiftOnly(modifiers) || Self.isAltShiftOnly(modifiers))) ||
           (modifiers.isEmpty && macKeyCode == Self.macKeyF13) {
            return .screenshot
        }

        // ⌘+⇧+V -> Cross-device clipboard sync + Ctrl+V on Windows when enabled
        if settings.enableCrossDevicePaste && macKeyCode == Self.macKeyV && Self.isCommandShiftOnly(modifiers) {
            return .crossDevicePaste
        }

        // ⌃+Space -> Windows Input Language Switch
        if macKeyCode == Self.macKeySpace && Self.isControlOnly(modifiers) {
            return .inputLanguageSwitch
        }

        return nil
    }

    private func resolveWindowsKeyRemap(macKeyCode: UInt16, modifiers: HIDModifiers) -> WindowsActiveKeyRemap? {
        // ⌘+Q -> Alt + F4
        if macKeyCode == Self.macKeyQ && Self.isCommandOnly(modifiers) {
            return WindowsActiveKeyRemap(
                triggerMacKeyCode: macKeyCode,
                emittedHIDKeyCode: Self.hidKeyF4,
                overrideModifiers: [.leftAlt],
                requiresCommand: true,
                requiresAlt: false
            )
        }

        // ⌘+⇧+Z -> Ctrl + Y (Redo)
        if macKeyCode == Self.macKeyZ && Self.isCommandShiftOnly(modifiers) {
            return WindowsActiveKeyRemap(
                triggerMacKeyCode: macKeyCode,
                emittedHIDKeyCode: Self.hidKeyY,
                overrideModifiers: [.leftControl],
                requiresCommand: true,
                requiresAlt: false
            )
        }

        // ⌘+← / ⌘+→ -> Home / End (preserving Shift for selection)
        if macKeyCode == Self.macKeyLeftArrow && Self.isCommandOnlyOrCommandShift(modifiers) {
            return WindowsActiveKeyRemap(
                triggerMacKeyCode: macKeyCode,
                emittedHIDKeyCode: Self.hidKeyHome,
                overrideModifiers: modifiers.intersection([.leftShift, .rightShift]),
                requiresCommand: true,
                requiresAlt: false
            )
        }
        if macKeyCode == Self.macKeyRightArrow && Self.isCommandOnlyOrCommandShift(modifiers) {
            return WindowsActiveKeyRemap(
                triggerMacKeyCode: macKeyCode,
                emittedHIDKeyCode: Self.hidKeyEnd,
                overrideModifiers: modifiers.intersection([.leftShift, .rightShift]),
                requiresCommand: true,
                requiresAlt: false
            )
        }

        // ⌥+← / ⌥+→ -> Ctrl + ← / → (word jump, preserving Shift for selection)
        if macKeyCode == Self.macKeyLeftArrow && Self.isAltOnlyOrAltShift(modifiers) {
            var mapped = modifiers.intersection([.leftShift, .rightShift])
            mapped.insert(.leftControl)
            return WindowsActiveKeyRemap(
                triggerMacKeyCode: macKeyCode,
                emittedHIDKeyCode: Self.hidKeyLeftArrow,
                overrideModifiers: mapped,
                requiresCommand: false,
                requiresAlt: true
            )
        }
        if macKeyCode == Self.macKeyRightArrow && Self.isAltOnlyOrAltShift(modifiers) {
            var mapped = modifiers.intersection([.leftShift, .rightShift])
            mapped.insert(.leftControl)
            return WindowsActiveKeyRemap(
                triggerMacKeyCode: macKeyCode,
                emittedHIDKeyCode: Self.hidKeyRightArrow,
                overrideModifiers: mapped,
                requiresCommand: false,
                requiresAlt: true
            )
        }

        // ⌘+Backspace -> ForwardDelete (0x4C) conservatively without multi-key Explorer hazards
        if macKeyCode == Self.macKeyBackspace && Self.isCommandOnly(modifiers) {
            return WindowsActiveKeyRemap(
                triggerMacKeyCode: macKeyCode,
                emittedHIDKeyCode: Self.hidKeyForwardDelete,
                overrideModifiers: [],
                requiresCommand: true,
                requiresAlt: false
            )
        }

        // ⌘+C/V/X/A/Z/S/F/W/T/N/R/L/P/B/I/U/K/O/G/D -> Ctrl + <key> (preserving Shift/Alt if also held)
        if Self.windowsCommandToControlMacKeys.contains(macKeyCode),
           Self.hasCommand(modifiers),
           !Self.hasControl(modifiers),
           let hidUsage = KeyCodeMap.hidUsage(forMacKeyCode: macKeyCode) {
            var mapped = modifiers
            mapped.remove(.leftGUI)
            mapped.remove(.rightGUI)
            mapped.insert(.leftControl)
            return WindowsActiveKeyRemap(
                triggerMacKeyCode: macKeyCode,
                emittedHIDKeyCode: hidUsage,
                overrideModifiers: mapped,
                requiresCommand: true,
                requiresAlt: false
            )
        }

        return nil
    }

    private func effectiveModifiers() -> HIDModifiers {
        if targetOS == .windows && settings.enableMacShortcutMapping {
            if let remap = windowsActiveRemap {
                return remap.overrideModifiers
            }
            if cmdTabToAltTabActive {
                var mapped = currentModifiers
                mapped.remove(.leftGUI)
                mapped.remove(.rightGUI)
                mapped.insert(.leftAlt)
                return mapped
            }
            var mapped = currentModifiers
            if !windowsUnmappedGUIChordActive {
                // Defer bare GUI/Win on Windows so remapped ⌘-chords never flash the Start Menu.
                mapped.remove(.leftGUI)
                mapped.remove(.rightGUI)
            }
            if suppressAltAfterWindowsRemap {
                mapped.remove(.leftAlt)
                mapped.remove(.rightAlt)
            }
            return mapped
        }

        if altTabSwitcherActive {
            var mapped = currentModifiers
            mapped.remove(.leftAlt)
            mapped.remove(.rightAlt)
            mapped.insert(.leftGUI)
            return mapped
        }
        return currentModifiers
    }

    private static func hasControl(_ mods: HIDModifiers) -> Bool {
        mods.contains(.leftControl) || mods.contains(.rightControl)
    }

    private static func hasAlt(_ mods: HIDModifiers) -> Bool {
        mods.contains(.leftAlt) || mods.contains(.rightAlt)
    }

    private static func hasCommand(_ mods: HIDModifiers) -> Bool {
        mods.contains(.leftGUI) || mods.contains(.rightGUI)
    }

    private static func hasShift(_ mods: HIDModifiers) -> Bool {
        mods.contains(.leftShift) || mods.contains(.rightShift)
    }

    private static func isCommandOnly(_ mods: HIDModifiers) -> Bool {
        let others: HIDModifiers = [.leftControl, .rightControl, .leftAlt, .rightAlt, .leftShift, .rightShift]
        return hasCommand(mods) && mods.intersection(others).isEmpty
    }

    private static func isCommandOnlyOrCommandShift(_ mods: HIDModifiers) -> Bool {
        let others: HIDModifiers = [.leftControl, .rightControl, .leftAlt, .rightAlt]
        return hasCommand(mods) && mods.intersection(others).isEmpty
    }

    private static func isCommandShiftOnly(_ mods: HIDModifiers) -> Bool {
        let others: HIDModifiers = [.leftControl, .rightControl, .leftAlt, .rightAlt]
        return hasCommand(mods) && hasShift(mods) && mods.intersection(others).isEmpty
    }

    private static func isAltShiftOnly(_ mods: HIDModifiers) -> Bool {
        let others: HIDModifiers = [.leftControl, .rightControl, .leftGUI, .rightGUI]
        return hasAlt(mods) && hasShift(mods) && mods.intersection(others).isEmpty
    }

    private static func isControlOnly(_ mods: HIDModifiers) -> Bool {
        let hasCtrl = mods.contains(.leftControl) || mods.contains(.rightControl)
        let others: HIDModifiers = [.leftGUI, .rightGUI, .leftAlt, .rightAlt, .leftShift, .rightShift]
        return hasCtrl && mods.intersection(others).isEmpty
    }

    private static func isAltOnly(_ mods: HIDModifiers) -> Bool {
        let others: HIDModifiers = [.leftControl, .rightControl, .leftGUI, .rightGUI, .leftShift, .rightShift]
        return hasAlt(mods) && mods.intersection(others).isEmpty
    }

    private static func isAltOnlyOrAltShift(_ mods: HIDModifiers) -> Bool {
        let others: HIDModifiers = [.leftControl, .rightControl, .leftGUI, .rightGUI]
        return hasAlt(mods) && mods.intersection(others).isEmpty
    }

    private static func isModifierUsage(_ usage: UInt8) -> Bool {
        usage >= 0xE0 && usage <= 0xE7
    }

    private func emitKeyboardIfChanged(ensureModifiersEstablishedFirst: Bool) -> [HIDEncodedFrame] {
        let targetMods = effectiveModifiers()
        let nextReport = KeyboardReport(
            modifiers: targetMods,
            reserved: 0,
            keycodes: pressedKeys
        )
        guard nextReport != currentKeyboardReport else { return [] }

        var frames: [HIDEncodedFrame] = []
        if ensureModifiersEstablishedFirst,
           !targetMods.isEmpty,
           !pressedKeys.isEmpty,
           currentKeyboardReport.modifiers != targetMods {
            let modPreFrame = KeyboardReport(modifiers: targetMods, reserved: 0, keycodes: [])
            if modPreFrame != currentKeyboardReport {
                frames.append(.keyboard(modPreFrame))
            }
        }

        currentKeyboardReport = nextReport
        frames.append(.keyboard(nextReport))
        return frames
    }
}
