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
    private static let macKeyV: UInt16 = 0x09
    private static let macKeyQ: UInt16 = 0x0C
    private static let macKey3: UInt16 = 0x14
    private static let macKey4: UInt16 = 0x15
    private static let macKeyTab: UInt16 = 0x30
    private static let macKeySpace: UInt16 = 0x31
    private static let macKeyF3: UInt16 = 0x63
    private static let macKeyF13: UInt16 = 0x69
    private static let macKeyF4: UInt16 = 0x76
    private static let macKeyLaunchpad: UInt16 = 0x83
    private static let macKeyMissionControl: UInt16 = 0xA0
    private static let macKeySpotlight: UInt16 = 0xB1

    private static let hidKeyTab: UInt8 = 0x2B

    private let trackpadProcessor: TrackpadProcessor
    private var settings: BTScreenSettings
    private var pressedKeys: [UInt8] = []
    private var currentModifiers: HIDModifiers = []
    /// Tracks non-modifier usages pressed while `⌘` was held so releasing `⌘` always clears
    /// any key whose `keyUp` was swallowed by macOS AppKit / WindowServer.
    private var commandChordKeys: Set<UInt8> = []

    /// Keys whose `keyDown` triggered a self-contained `.macro` so their `keyUp` is cleanly swallowed.
    private var swallowedMacroKeys: Set<UInt16> = []
    /// Suppresses physical modifier reports (e.g. still-held `⌥` after `⌥+Space`) until modifiers release.
    private var suppressModifiersUntilReleased: Bool = false
    /// Keeps `⌘` held across multiple `Tab` taps while `⌥` remains held (`⌥+Tab` -> `⌘+Tab`).
    private var altTabSwitcherActive: Bool = false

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

    public func processEvent(_ event: CapturedInputEvent) -> [HIDEncodedFrame] {
        switch event {
        case .flagsChanged(let modifiers):
            currentModifiers = modifiers
            if !Self.hasCommand(modifiers), !commandChordKeys.isEmpty {
                pressedKeys.removeAll { commandChordKeys.contains($0) }
                commandChordKeys.removeAll()
            }
            if modifiers.isEmpty {
                suppressModifiersUntilReleased = false
            }
            if altTabSwitcherActive && !Self.hasAlt(modifiers) {
                altTabSwitcherActive = false
            }
            if suppressModifiersUntilReleased {
                return []
            }
            return emitKeyboardIfChanged(ensureModifiersEstablishedFirst: false)

        case .keyDown(let macKeyCode, let modifiers):
            currentModifiers = modifiers

            if settings.enableMacShortcutMapping {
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
                isContinuous: isContinuous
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
        suppressModifiersUntilReleased = false
        altTabSwitcherActive = false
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
        altTabSwitcherActive = false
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

    private func effectiveModifiers() -> HIDModifiers {
        if altTabSwitcherActive {
            var mapped = currentModifiers
            mapped.remove(.leftAlt)
            mapped.remove(.rightAlt)
            mapped.insert(.leftGUI)
            return mapped
        }
        return currentModifiers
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
