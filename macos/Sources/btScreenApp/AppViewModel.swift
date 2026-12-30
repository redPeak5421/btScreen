import AppKit
import Combine
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import BTScreenCore
import BTScreenBluetooth
import BTScreenInput
import BTScreenLAN
import BTScreenTransfer
import BTScreenUpdate

// MARK: - Quick iOS Actions

public enum IOSQuickAction: String, CaseIterable, Identifiable {
    case home
    case spotlight
    case screenshot
    case toggleSoftKeyboard
    case releaseAll

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .home: return "主屏"
        case .spotlight: return "搜索"
        case .screenshot: return "截屏"
        case .toggleSoftKeyboard: return "软键盘"
        case .releaseAll: return "释放卡键"
        }
    }

    public var subtitle: String {
        switch self {
        case .home: return "⌘H"
        case .spotlight: return "⌘Space"
        case .screenshot: return "⌘⇧3"
        case .toggleSoftKeyboard: return "切换"
        case .releaseAll: return "复位"
        }
    }

    public var iconName: String {
        switch self {
        case .home: return "house.fill"
        case .spotlight: return "magnifyingglass"
        case .screenshot: return "camera.viewfinder"
        case .toggleSoftKeyboard: return "keyboard.chevron.compact.down"
        case .releaseAll: return "arrow.counterclockwise.circle.fill"
        }
    }
}

// MARK: - Unified Device List Item (Online + Remembered Devices)

public struct DeviceListEntry: Identifiable, Equatable {
    public let id: String
    public let alias: String
    public let shortCode: String
    public let isConnected: Bool
    public let isPrimary: Bool
    public let syncEnabled: Bool
    public let isReceivingKeyboard: Bool
    public let isReceivingPointer: Bool
    public let mouseReady: Bool
    public let keyboardReady: Bool
    public let lastConnectedAt: Date
    public let targetOS: TargetOperatingSystem
    public let transportKind: TransportKind

    public init(
        id: String,
        alias: String,
        shortCode: String,
        isConnected: Bool,
        isPrimary: Bool,
        syncEnabled: Bool,
        isReceivingKeyboard: Bool,
        isReceivingPointer: Bool,
        mouseReady: Bool,
        keyboardReady: Bool,
        lastConnectedAt: Date,
        targetOS: TargetOperatingSystem = .ios,
        transportKind: TransportKind = .ble
    ) {
        self.id = id
        self.alias = alias
        self.shortCode = shortCode
        self.isConnected = isConnected
        self.isPrimary = isPrimary
        self.syncEnabled = syncEnabled
        self.isReceivingKeyboard = isReceivingKeyboard
        self.isReceivingPointer = isReceivingPointer
        self.mouseReady = mouseReady
        self.keyboardReady = keyboardReady
        self.lastConnectedAt = lastConnectedAt
        self.targetOS = targetOS
        self.transportKind = transportKind
    }
}

// MARK: - Privacy-Safe Diagnostic Log Entry

public struct DiagnosticEntry: Identifiable, Equatable {
    public enum Category: String {
        case bluetooth = "蓝牙"
        case lan = "局域网"
        case capture = "控制"
        case permission = "权限"
        case update = "更新"
        case system = "系统"
    }

    public let id: UUID
    public let timestamp: Date
    public let category: Category
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), category: Category, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.message = message
    }
}

// MARK: - Dedicated Serial HID Pipeline Worker (Off-Main-Actor)

/// Owns `HIDReportEncoder`, dual-transport (`BLE` + `LAN`) dispatch, and throttled packet counter
/// batching exclusively on a single `.userInteractive` serial queue so `CGEventTap` never blocks
/// and `@MainActor` isolation stays 100% clean.
private final class HIDPipelineWorker: @unchecked Sendable {
    private static let minKeyboardFrameSpacingSeconds: TimeInterval = 0.028
    private static let minCommandChordHoldSeconds: TimeInterval = 0.045

    enum KeystrokeLaunchMode: Sendable {
        case directInput
        case safariAddressBar
    }

    private let queue = DispatchQueue(label: "com.btscreen.hid.pipeline", qos: .userInteractive)
    private let encoder: HIDReportEncoder
    private var settings: BTScreenSettings
    private var bleTransport: HIDTransport
    private let lanTransport: LANWindowsTransport
    private let isDescriptorFreshProvider: @Sendable () -> Bool

    private var activeTargetOS: TargetOperatingSystem = .ios
    private var activeTransportKind: TransportKind = .ble

    private var nextKeyboardSendUptime: TimeInterval = 0
    private var lastQueuedKeyboardReport: KeyboardReport = .empty
    private var keyboardGeneration: UInt64 = 0

    private var pendingKeyboardPackets: Int = 0
    private var pendingPointerPackets: Int = 0
    private var flushScheduled: Bool = false
    private var onTelemetryBatch: ((Int, Int) -> Void)?
    private var onCrossDevicePasteRequested: (() -> Void)?

    private var currentTransport: HIDTransport {
        activeTransportKind == .lan ? lanTransport : bleTransport
    }

    init(
        settings: BTScreenSettings,
        bleTransport: HIDTransport,
        lanTransport: LANWindowsTransport,
        isDescriptorFreshProvider: @escaping @Sendable () -> Bool
    ) {
        self.settings = settings
        self.encoder = HIDReportEncoder(settings: settings)
        self.bleTransport = bleTransport
        self.lanTransport = lanTransport
        self.isDescriptorFreshProvider = isDescriptorFreshProvider
    }

    func setTelemetryHandler(_ handler: @escaping (Int, Int) -> Void) {
        queue.async { [weak self] in
            self?.onTelemetryBatch = handler
        }
    }

    func setCrossDevicePasteHandler(_ handler: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            self?.onCrossDevicePasteRequested = handler
        }
    }

    func setBluetoothTransport(_ newTransport: HIDTransport) {
        queue.async { [weak self] in
            self?.bleTransport = newTransport
        }
    }

    func setActiveTarget(os: TargetOperatingSystem, transportKind: TransportKind) {
        queue.async { [weak self] in
            guard let self else { return }
            let osChanged = self.activeTargetOS != os
            let transportChanged = self.activeTransportKind != transportKind
            if osChanged || transportChanged {
                self.keyboardGeneration &+= 1
                self.nextKeyboardSendUptime = 0
                self.lastQueuedKeyboardReport = .empty
                let (kb, ptr, consumer) = self.encoder.releaseAll()
                if transportChanged {
                    self.currentTransport.sendKeyboardReport(kb)
                    self.currentTransport.sendPointerReport(ptr)
                    self.currentTransport.sendConsumerReport(consumer)
                    self.currentTransport.releaseAll()
                }
            }
            self.activeTargetOS = os
            self.activeTransportKind = transportKind
            self.encoder.setTargetOS(os)
        }
    }

    func updateSettings(_ settings: BTScreenSettings) {
        queue.async { [weak self] in
            guard let self else { return }
            self.settings = settings
            self.encoder.updateSettings(settings)
        }
    }

    func enqueueInputEvent(_ event: CapturedInputEvent) {
        queue.async { [weak self] in
            guard let self else { return }
            let frames = self.encoder.processEvent(event)
            if self.activeTransportKind == .lan {
                self.dispatchFramesLANLocked(frames)
            } else {
                self.dispatchFramesBLELocked(frames)
            }
        }
    }

    func executeMacro(_ macro: HIDShortcutMacro) {
        queue.async { [weak self] in
            self?.executeShortcutMacroLocked(macro)
        }
    }

    private func dispatchFramesBLELocked(_ frames: [HIDEncodedFrame]) {
        for frame in frames {
            switch frame {
            case .keyboard(let report):
                sendKeyboardReportPacedLocked(report)
            case .pointer(let report):
                bleTransport.sendPointerReport(report)
            case .consumer(let report):
                bleTransport.sendConsumerReport(report)
            case .macro(let macro):
                executeShortcutMacroLocked(macro)
            }
        }
    }

    /// Low-latency LAN dispatch: bypasses iOS BLE 28–45ms keyboard pacing and coalesces
    /// multi-chunk pointer motion into a single `Int16` high-resolution LAN pointer packet.
    private func dispatchFramesLANLocked(_ frames: [HIDEncodedFrame]) {
        var index = 0
        while index < frames.count {
            switch frames[index] {
            case .keyboard(let report):
                lastQueuedKeyboardReport = report
                lanTransport.sendKeyboardReport(report)
                index += 1

            case .pointer(let first):
                var sumDx = Int(first.dx)
                var sumDy = Int(first.dy)
                var sumWheelV = Int(first.wheelV)
                var sumWheelH = Int(first.wheelH)
                let buttons = first.buttons
                var nextIndex = index + 1
                while nextIndex < frames.count,
                      case .pointer(let nextPtr) = frames[nextIndex],
                      nextPtr.buttons == buttons {
                    sumDx += Int(nextPtr.dx)
                    sumDy += Int(nextPtr.dy)
                    sumWheelV += Int(nextPtr.wheelV)
                    sumWheelH += Int(nextPtr.wheelH)
                    nextIndex += 1
                }
                lanTransport.sendHighResPointer(
                    buttons: buttons,
                    dx: Int16(clamping: sumDx),
                    dy: Int16(clamping: sumDy),
                    wheelV: Int16(clamping: sumWheelV),
                    wheelH: Int16(clamping: sumWheelH)
                )
                index = nextIndex

            case .consumer(let report):
                lanTransport.sendConsumerReport(report)
                index += 1

            case .macro(let macro):
                executeShortcutMacroLocked(macro)
                index += 1
            }
        }
    }

    private func sendKeyboardReportPacedLocked(_ report: KeyboardReport) {
        let now = ProcessInfo.processInfo.systemUptime
        let gen = keyboardGeneration

        let prevHadCommandKey = !lastQueuedKeyboardReport.modifiers.intersection([.leftGUI, .rightGUI]).isEmpty
            && !lastQueuedKeyboardReport.keycodes.isEmpty
        let isReleasingCommandChord = prevHadCommandKey && report.keycodes.count < lastQueuedKeyboardReport.keycodes.count
        let spacingAfterThisFrame = isReleasingCommandChord
            ? Self.minKeyboardFrameSpacingSeconds
            : (!report.modifiers.intersection([.leftGUI, .rightGUI]).isEmpty && !report.keycodes.isEmpty
                ? Self.minCommandChordHoldSeconds
                : Self.minKeyboardFrameSpacingSeconds)

        lastQueuedKeyboardReport = report

        if now >= nextKeyboardSendUptime {
            nextKeyboardSendUptime = now + spacingAfterThisFrame
            bleTransport.sendKeyboardReport(report)
        } else {
            let delay = nextKeyboardSendUptime - now
            nextKeyboardSendUptime += spacingAfterThisFrame
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.bleTransport.sendKeyboardReport(report)
            }
        }
    }

    private func executeShortcutMacroLocked(_ macro: HIDShortcutMacro) {
        if activeTargetOS == .windows {
            executeWindowsShortcutMacroLocked(macro)
            return
        }

        let freshConsumer = isDescriptorFreshProvider()
        let gen = keyboardGeneration

        switch macro {
        case .home:
            // Per Apple's Accessory Design Guidelines for Apple Devices (HID Consumer Page 0x0C),
            // Apple's official iOS/iPadOS Home Button usage is `0x0040` (`Menu`, Bit 1 = `[0x02, 0x00]`),
            // NOT `0x0223` (`AC Home`, which is Android/Windows browser home and ignored by SpringBoard)!
            bleTransport.sendConsumerReport(.menu)
            queue.asyncAfter(deadline: .now() + .milliseconds(65)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.bleTransport.sendConsumerReport(.empty)
            }
            if !freshConsumer {
                scheduleHumanChord(modifiers: .leftGUI, keycode: 0x0B)
            }

        case .screenshot:
            // Consumer Snapshot (0x0065) triggers iPhone SpringBoard Screenshot even with Full Keyboard Access OFF!
            bleTransport.sendConsumerReport(.snapshot)
            queue.asyncAfter(deadline: .now() + .milliseconds(55)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.bleTransport.sendConsumerReport(.empty)
            }
            if !freshConsumer {
                scheduleHumanChord(modifiers: [.leftGUI, .leftShift], keycode: 0x20)
            }

        case .screenshotMarkup:
            bleTransport.sendConsumerReport(.snapshot)
            queue.asyncAfter(deadline: .now() + .milliseconds(55)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.bleTransport.sendConsumerReport(.empty)
            }
            if !freshConsumer {
                scheduleHumanChord(modifiers: [.leftGUI, .leftShift], keycode: 0x21)
            }

        case .spotlight:
            // Human-paced ⌘+Space chord (proven working natively on iPhone).
            scheduleHumanChord(modifiers: .leftGUI, keycode: 0x2C)

        case .inputLanguageSwitch:
            // Human-paced ⌃+Space chord (proven working natively on iPhone).
            scheduleHumanChord(modifiers: .leftControl, keycode: 0x2C)

        case .crossDevicePaste:
            onCrossDevicePasteRequested?()
        }
    }

    private func executeWindowsShortcutMacroLocked(_ macro: HIDShortcutMacro) {
        let isLAN = (activeTransportKind == .lan)
        switch macro {
        case .home:
            // Win+D (Show Desktop)
            scheduleWindowsChord(modifiers: .leftGUI, keycode: 0x07, fastLAN: isLAN)

        case .spotlight:
            // Win+S (Windows Search)
            scheduleWindowsChord(modifiers: .leftGUI, keycode: 0x16, fastLAN: isLAN)

        case .screenshot, .screenshotMarkup:
            // Win+Shift+S (Windows Snipping Tool)
            scheduleWindowsChord(modifiers: [.leftGUI, .leftShift], keycode: 0x16, fastLAN: isLAN)

        case .inputLanguageSwitch:
            switch settings.windowsInputSwitchShortcut {
            case .winSpace:
                scheduleWindowsChord(modifiers: .leftGUI, keycode: 0x2C, fastLAN: isLAN)
            case .ctrlSpace:
                scheduleWindowsChord(modifiers: .leftControl, keycode: 0x2C, fastLAN: isLAN)
            case .shiftTap:
                scheduleModifierTap(.leftShift, fastLAN: isLAN)
            }

        case .crossDevicePaste:
            onCrossDevicePasteRequested?()
        }
    }

    private func scheduleWindowsChord(modifiers: HIDModifiers, keycode: UInt8, fastLAN: Bool) {
        if fastLAN {
            let gen = keyboardGeneration
            let modOnly = KeyboardReport(modifiers: modifiers, keycodes: [])
            let modAndKey = KeyboardReport(modifiers: modifiers, keycodes: [keycode])
            lanTransport.sendKeyboardReport(modOnly)
            queue.asyncAfter(deadline: .now() + .milliseconds(8)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.lanTransport.sendKeyboardReport(modAndKey)
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(26)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.lanTransport.sendKeyboardReport(modOnly)
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(36)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.lanTransport.sendKeyboardReport(.empty)
            }
        } else {
            scheduleHumanChord(modifiers: modifiers, keycode: keycode)
        }
    }

    private func scheduleModifierTap(_ modifier: HIDModifiers, fastLAN: Bool) {
        let gen = keyboardGeneration
        let modOnly = KeyboardReport(modifiers: modifier, keycodes: [])
        let targetTransport = currentTransport
        if fastLAN {
            targetTransport.sendKeyboardReport(modOnly)
            queue.asyncAfter(deadline: .now() + .milliseconds(24)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                targetTransport.sendKeyboardReport(.empty)
            }
        } else {
            nextKeyboardSendUptime = max(nextKeyboardSendUptime, ProcessInfo.processInfo.systemUptime) + 0.095
            queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                targetTransport.sendKeyboardReport(modOnly)
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(75)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                targetTransport.sendKeyboardReport(.empty)
            }
        }
    }

    private func scheduleHumanChord(modifiers: HIDModifiers, keycode: UInt8) {
        let gen = keyboardGeneration
        let modOnly = KeyboardReport(modifiers: modifiers, keycodes: [])
        let modAndKey = KeyboardReport(modifiers: modifiers, keycodes: [keycode])
        let targetTransport = currentTransport
        nextKeyboardSendUptime = max(nextKeyboardSendUptime, ProcessInfo.processInfo.systemUptime) + 0.145
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
            guard let self, self.keyboardGeneration == gen else { return }
            targetTransport.sendKeyboardReport(modOnly)
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self, self.keyboardGeneration == gen else { return }
            targetTransport.sendKeyboardReport(modAndKey)
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(105)) { [weak self] in
            guard let self, self.keyboardGeneration == gen else { return }
            targetTransport.sendKeyboardReport(modOnly)
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(130)) { [weak self] in
            guard let self, self.keyboardGeneration == gen else { return }
            targetTransport.sendKeyboardReport(.empty)
        }
    }

    func recordPacketSent(_ reportID: HIDReportID) {
        queue.async { [weak self] in
            guard let self else { return }
            switch reportID {
            case .keyboard, .consumer:
                self.pendingKeyboardPackets += 1
            case .pointer:
                self.pendingPointerPackets += 1
            }
            self.scheduleTelemetryFlushLocked()
        }
    }

    func sendConsumerPulse(_ report: ConsumerReport, durationMs: Int = 45) {
        queue.async { [weak self] in
            guard let self else { return }
            let target = self.currentTransport
            target.sendConsumerReport(report)
            self.queue.asyncAfter(deadline: .now() + .milliseconds(durationMs)) {
                target.sendConsumerReport(.empty)
            }
        }
    }

    func sendPointerButtonPulse(_ button: HIDMouseButtons, durationMs: Int = 70) {
        queue.async { [weak self] in
            guard let self else { return }
            let target = self.bleTransport
            target.sendPointerReport(PointerReport(buttons: button))
            self.queue.asyncAfter(deadline: .now() + .milliseconds(durationMs)) {
                target.sendPointerReport(.empty)
            }
        }
    }

    func sendASCIIKeystrokes(
        _ strokes: [(macKeyCode: UInt16, modifiers: HIDModifiers)],
        launchMode: KeystrokeLaunchMode = .directInput,
        pressReturnAtEnd: Bool = true
    ) {
        queue.async { [weak self] in
            guard let self, !strokes.isEmpty else { return }
            let gen = self.keyboardGeneration
            var offsetMs = 0

            func scheduleReport(_ report: KeyboardReport, at ms: Int) {
                self.queue.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                    guard let self, self.keyboardGeneration == gen else { return }
                    self.bleTransport.sendKeyboardReport(report)
                }
            }

            func appendStrokes(_ sequence: [(macKeyCode: UInt16, modifiers: HIDModifiers)]) {
                var previousUsage: UInt8? = nil
                for stroke in sequence {
                    guard let usage = KeyCodeMap.hidUsage(forMacKeyCode: stroke.macKeyCode) else { continue }
                    if previousUsage == usage {
                        // Extra separation for consecutive identical keys (e.g. "tt", "//", "22") over BLE
                        offsetMs += 45
                    }
                    previousUsage = usage

                    let downAt = offsetMs
                    if !stroke.modifiers.isEmpty {
                        // 4-phase framing: Shift down -> Shift+Key down -> Key up (Shift still held!) -> Shift up.
                        // Releasing the key BEFORE Shift prevents iOS Chinese Pinyin IME from interpreting
                        // the sequence as a Shift-toggle that drops ':' and turns "http://ip" into "http ip".
                        let modOnly = KeyboardReport(modifiers: stroke.modifiers, keycodes: [])
                        let modKey = KeyboardReport(modifiers: stroke.modifiers, keycodes: [usage])
                        scheduleReport(modOnly, at: downAt)
                        scheduleReport(modKey, at: downAt + 28)
                        scheduleReport(modOnly, at: downAt + 64)
                        scheduleReport(.empty, at: downAt + 90)
                        offsetMs += 118
                    } else {
                        let keyDown = KeyboardReport(modifiers: [], keycodes: [usage])
                        scheduleReport(keyDown, at: downAt)
                        scheduleReport(.empty, at: downAt + 34)
                        offsetMs += 68
                    }
                }
            }

            scheduleReport(.empty, at: 0)
            offsetMs = 24

            if launchMode == .safariAddressBar {
                // 1. Open Spotlight (⌘+Space)
                let cmdOnly = KeyboardReport(modifiers: .leftGUI, keycodes: [])
                let cmdSpace = KeyboardReport(modifiers: .leftGUI, keycodes: [0x2C])
                scheduleReport(cmdOnly, at: offsetMs)
                scheduleReport(cmdSpace, at: offsetMs + 28)
                scheduleReport(cmdOnly, at: offsetMs + 75)
                scheduleReport(.empty, at: offsetMs + 100)
                offsetMs += 420

                // 2. Launch Safari instead of typing a local IP URL directly into Spotlight
                // (Spotlight treats local IP:port strings as web search queries and opens google.cn/xxx).
                let safariStrokes = ShortcutProvisioner.hidKeystrokesForASCII("safari")
                appendStrokes(safariStrokes)

                let enterDown = KeyboardReport(modifiers: [], keycodes: [0x28])
                scheduleReport(enterDown, at: offsetMs + 30)
                scheduleReport(.empty, at: offsetMs + 66)
                offsetMs += 880

                // 3. Focus Safari's URL bar (⌘+L), which enforces ASCII URL keyboard layout on iOS
                let cmdL = KeyboardReport(modifiers: .leftGUI, keycodes: [0x0F]) // 0x0F = HID 'l'
                scheduleReport(cmdOnly, at: offsetMs)
                scheduleReport(cmdL, at: offsetMs + 28)
                scheduleReport(cmdOnly, at: offsetMs + 75)
                scheduleReport(.empty, at: offsetMs + 100)
                offsetMs += 340
            }

            appendStrokes(strokes)

            if pressReturnAtEnd {
                let enterDown = KeyboardReport(modifiers: [], keycodes: [0x28])
                scheduleReport(enterDown, at: offsetMs + 36)
                scheduleReport(.empty, at: offsetMs + 74)
                offsetMs += 110
            }

            let totalSeconds = Double(offsetMs) / 1000.0
            self.nextKeyboardSendUptime = max(self.nextKeyboardSendUptime, ProcessInfo.processInfo.systemUptime) + totalSeconds
        }
    }

    func sendKeyboardPulse(_ report: KeyboardReport, durationMs: Int = 55) {
        queue.async { [weak self] in
            guard let self else { return }
            let target = self.currentTransport
            let isLAN = (self.activeTransportKind == .lan)
            if !report.modifiers.isEmpty {
                let modOnly = KeyboardReport(modifiers: report.modifiers, keycodes: [])
                if isLAN {
                    target.sendKeyboardReport(modOnly)
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(8)) {
                        target.sendKeyboardReport(report)
                    }
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(8 + min(durationMs, 24))) {
                        target.sendKeyboardReport(modOnly)
                    }
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(16 + min(durationMs, 24))) {
                        target.sendKeyboardReport(.empty)
                    }
                } else {
                    // Establish modifier byte on iOS one BLE frame BEFORE pressing the key usage.
                    target.sendKeyboardReport(modOnly)
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(22)) {
                        target.sendKeyboardReport(report)
                    }
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(22 + durationMs)) {
                        target.sendKeyboardReport(modOnly)
                    }
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(40 + durationMs)) {
                        target.sendKeyboardReport(.empty)
                    }
                }
            } else {
                target.sendKeyboardReport(report)
                self.queue.asyncAfter(deadline: .now() + .milliseconds(durationMs)) {
                    target.sendKeyboardReport(.empty)
                }
            }
        }
    }

    func sendCursorWiggle() {
        let steps = 20
        let radius: Double = 18.0
        for i in 0..<steps {
            let angle = (Double(i) / Double(steps)) * 2.0 * Double.pi
            let dx = Int8(clamping: Int((cos(angle) * radius).rounded()))
            let dy = Int8(clamping: Int((sin(angle) * radius).rounded()))
            queue.asyncAfter(deadline: .now() + .milliseconds(i * 18)) { [weak self] in
                self?.currentTransport.sendPointerReport(PointerReport(dx: dx, dy: dy))
            }
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(steps * 18 + 20)) { [weak self] in
            self?.currentTransport.sendPointerReport(.empty)
        }
    }

    func releaseAllAsync() {
        queue.async { [weak self] in
            guard let self else { return }
            self.releaseAllLocked()
        }
    }

    func suppressModifiersAfterDeviceSwitch() {
        queue.async { [weak self] in
            guard let self else { return }
            self.keyboardGeneration &+= 1
            self.nextKeyboardSendUptime = 0
            self.lastQueuedKeyboardReport = .empty
            self.encoder.suppressCurrentModifiersUntilReleased()
        }
    }

    func releaseAllSync() {
        queue.sync {
            releaseAllLocked()
        }
    }

    private func releaseAllLocked() {
        keyboardGeneration &+= 1
        nextKeyboardSendUptime = 0
        lastQueuedKeyboardReport = .empty
        let (kb, ptr, consumer) = encoder.releaseAll()
        bleTransport.sendKeyboardReport(kb)
        bleTransport.sendPointerReport(ptr)
        bleTransport.sendConsumerReport(consumer)
        bleTransport.releaseAll()
        lanTransport.sendKeyboardReport(kb)
        lanTransport.sendPointerReport(ptr)
        lanTransport.sendConsumerReport(consumer)
        lanTransport.releaseAll()
    }

    private func scheduleTelemetryFlushLocked() {
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(65)) { [weak self] in
            guard let self else { return }
            let kb = self.pendingKeyboardPackets
            let ptr = self.pendingPointerPackets
            self.pendingKeyboardPackets = 0
            self.pendingPointerPackets = 0
            self.flushScheduled = false
            guard kb > 0 || ptr > 0 else { return }
            self.onTelemetryBatch?(kb, ptr)
        }
    }
}

// MARK: - Main Application ViewModel

private final class OfflineShortcutFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ initial: Bool) { self.value = initial }
    func set(_ next: Bool) {
        lock.lock()
        value = next
        lock.unlock()
    }
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LifecycleObserverTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var workspace: [NSObjectProtocol] = []
    private var app: [NSObjectProtocol] = []
    private var distributed: [NSObjectProtocol] = []

    func addWorkspace(_ token: NSObjectProtocol) {
        lock.withLock { workspace.append(token) }
    }

    func addApp(_ token: NSObjectProtocol) {
        lock.withLock { app.append(token) }
    }

    func addDistributed(_ token: NSObjectProtocol) {
        lock.withLock { distributed.append(token) }
    }

    func removeAll() {
        let (ws, ap, dist) = lock.withLock {
            let snapshot = (workspace, app, distributed)
            workspace.removeAll()
            app.removeAll()
            distributed.removeAll()
            return snapshot
        }
        for token in ws {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        for token in ap {
            NotificationCenter.default.removeObserver(token)
        }
        for token in dist {
            DistributedNotificationCenter.default().removeObserver(token)
        }
    }
}

@MainActor
public final class AppViewModel: ObservableObject {
    private static let settingsStorageKey = "com.btscreen.settings.v1"
    private static let speedCalibrationV2Key = "com.btscreen.speedCalibration.v2"
    private static let maxDiagnosticEntries = 120

    // Persisted local-only preferences
    @Published public var settings: BTScreenSettings {
        didSet {
            guard settings != oldValue else { return }
            persistSettings(settings)
            applySettingsChange(old: oldValue, new: settings)
        }
    }

    // Live state
    @Published public private(set) var connectionState: TransportConnectionState = .idle
    @Published public private(set) var isCapturing: Bool = false
    @Published public private(set) var isSimulatedMode: Bool = false
    @Published public private(set) var connectedPeers: [ConnectedHIDPeer] = []
    @Published public private(set) var isBLEAdvertisingInBackground: Bool = false
    @Published public private(set) var pairedDevices: [BluetoothDeviceInfo] = []
    @Published public private(set) var discoveredDevices: [BluetoothDeviceInfo] = []
    @Published public private(set) var isScanningNearby: Bool = false
    @Published public private(set) var permissions: SystemPermissionsSnapshot = SystemPermissionsSnapshot()
    @Published public private(set) var lastStatusMessage: String?
    @Published public private(set) var lastExitReason: CaptureExitReason?

    // Privacy-safe packet telemetry (strictly counters — never keystroke content)
    @Published public private(set) var keyboardPacketsSent: Int = 0
    @Published public private(set) var pointerPacketsSent: Int = 0
    @Published public private(set) var lastActivityPulse: Date?
    @Published public private(set) var isMouseChannelReady: Bool = false
    @Published public private(set) var isKeyboardChannelReady: Bool = false

    // Connection / permission / mode logs (never keystroke content)
    @Published public private(set) var diagnosticLogs: [DiagnosticEntry] = []

    // Monitoring & UI coordination flags
    @Published public private(set) var isMonitoringInput: Bool = false
    @Published public var isRecordingHotkey: Bool = false
    @Published public private(set) var transferStatus: TransferStatus = .idle
    @Published public private(set) var activeTransferBearer: TransferBearerKind? = nil
    @Published public private(set) var preferAirDropDirect: Bool = false
    @Published public private(set) var activeNormalizedShadowCursor: CGPoint? = nil
    @Published public private(set) var liveMacNormalizedCursor: CGPoint? = nil
    @Published public private(set) var updateStatus: SoftwareUpdateStatus = .idle
    @Published public var requestedSidebarSection: SidebarSection? = nil
    @Published public private(set) var windowsPairingCode: String = ""
    @Published public private(set) var macNaturalScrollingEnabled: Bool = true

    /// Injectable AirDrop launcher (defaults to `ShortcutProvisioner.shareViaAirDrop(fileURLs:)`).
    public var airDropLauncher: ([URL]) -> Bool {
        get { transferCoordinator.airDropLauncher }
        set { transferCoordinator.airDropLauncher = newValue }
    }

    /// Configurable iOS HTTP pull watchdog duration before auto-falling back to AirDrop / BLE HID (default `1.5s`).
    public var iosPullWatchdogDuration: Duration {
        get { transferCoordinator.iosPullWatchdogDuration }
        set { transferCoordinator.iosPullWatchdogDuration = newValue }
    }

    /// Rolling timestamps of recent iOS HTTP pull timeouts within the 10-minute direct-AirDrop memory window.
    public var iosHTTPPullTimeoutTimestamps: [Date] {
        transferCoordinator.iosHTTPPullTimeoutTimestamps
    }

    // Core subsystems
    private let classicTransport: ClassicBluetoothHIDTransport
    private let bleTransport: BLEHIDPeripheralTransport
    private let lanTransport: LANWindowsTransport
    private let transferCoordinator: MultiPathTransferCoordinator
    private let simulatedTransport: SimulatedHIDTransport
    private var activeTransport: HIDTransport
    private let pipeline: HIDPipelineWorker
    private let inputCapture: MacInputCaptureEngine
    private let macInputInjector: MacInputInjector
    private let shadowTrackpadProcessor: TrackpadProcessor
    private let permissionsManager: PermissionsManager
    private let hudController: CaptureHUDController
    private let displayRouter: VirtualDisplayRouter
    private let deviceStubManager: DeviceStubManager
    private let edgeDropOverlay: EdgeDropOverlayController
    private let transferServer: LocalTransferServer
    private let shortcutProvisioner: ShortcutProvisioner
    private let offlineShortcutFlagBox: OfflineShortcutFlagBox
    private let releaseUpdater: GitHubReleaseUpdater

    private var blePeers: [ConnectedHIDPeer] = []
    private var lanPeers: [ConnectedHIDPeer] = []
    private var attachedBLEBulkPeerIDs: Set<String> = []
    private var coordinatorCancellables: Set<AnyCancellable> = []
    private var bleConnectionState: TransportConnectionState = .idle
    private var lanConnectionState: TransportConnectionState = .idle
    private var currentEdgeDragHit: EdgeDragHoverHit? = nil
    private var hasBootstrapped = false
    private var permissionPollTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private let lifecycleObservers = LifecycleObserverTokens()

    public init() {
        var loadedSettings = Self.loadSettings()
        var needsInitialPersist = false
        if loadedSettings.transferPairKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            loadedSettings.transferPairKey = BTScreenSettings.generateRandomPairKey()
            needsInitialPersist = true
        }
        if SavedDeviceRecord.healConsistency(records: &loadedSettings.savedDevices, onlinePeers: []) {
            needsInitialPersist = true
        }
        if needsInitialPersist, let encoded = try? JSONEncoder().encode(loadedSettings) {
            UserDefaults.standard.set(encoded, forKey: Self.settingsStorageKey)
        }
        let classic = ClassicBluetoothHIDTransport(deviceName: loadedSettings.advertisedDeviceName)
        // macOS bluetoothd owns Classic HID PSMs as host, so iPhone connections use BLE HID-over-GATT.
        let ble = BLEHIDPeripheralTransport(deviceName: loadedSettings.advertisedDeviceName)
        let lan = LANWindowsTransport(
            deviceName: loadedSettings.advertisedDeviceName,
            port: loadedSettings.windowsLANPort
        )
        let simulated = SimulatedHIDTransport()
        let transfer = LocalTransferServer(
            port: loadedSettings.transferPort,
            pairKey: loadedSettings.transferPairKey
        )

        self.settings = loadedSettings
        self.macNaturalScrollingEnabled = Self.readMacNaturalScrollingEnabled()
        self.classicTransport = classic
        self.bleTransport = ble
        self.lanTransport = lan
        self.transferCoordinator = MultiPathTransferCoordinator()
        self.simulatedTransport = simulated
        self.activeTransport = ble
        self.windowsPairingCode = lan.currentPairingCode
        self.pipeline = HIDPipelineWorker(
            settings: loadedSettings,
            bleTransport: ble,
            lanTransport: lan,
            isDescriptorFreshProvider: { ble.isDescriptorFresh }
        )
        self.inputCapture = MacInputCaptureEngine(
            lockCursorWhileCapturing: loadedSettings.lockLocalCursorWhileCapturing
        )
        self.macInputInjector = MacInputInjector()
        self.shadowTrackpadProcessor = TrackpadProcessor(settings: loadedSettings)
        self.permissionsManager = PermissionsManager()
        self.hudController = CaptureHUDController()
        self.displayRouter = VirtualDisplayRouter()
        self.deviceStubManager = DeviceStubManager()
        self.edgeDropOverlay = EdgeDropOverlayController()
        self.transferServer = transfer
        self.shortcutProvisioner = ShortcutProvisioner()
        self.offlineShortcutFlagBox = OfflineShortcutFlagBox(loadedSettings.forceOfflineShortcutTemplate)
        self.releaseUpdater = GitHubReleaseUpdater()

        let initialSelection = Self.makeTargetSelection(from: loadedSettings)
        inputCapture.updateSwitchDeviceHotkey(loadedSettings.switchDeviceHotkey)
        inputCapture.updateCmdTabPassThrough(loadedSettings.enableCmdTabDeviceApps)
        ble.setKeepAdvertisingWhenConnected(loadedSettings.keepAdvertisingWhenConnected)
        ble.updateTargetSelection(initialSelection)
        lan.updateTargetSelection(initialSelection)

        wirePipelineTelemetry()
        wireInputCaptureCallbacks()
        wireMultiScreenAndTransferSubsystems()
        wireTransportCallbacks(for: ble)
        wireLANTransportCallbacks()
        ble.onSubscribedChannelsChanged = { [weak self] channels in
            Task { @MainActor [weak self] in
                guard let self, !self.isSimulatedMode else { return }
                if self.activePrimaryTransportKind != .lan {
                    self.isMouseChannelReady = channels.mouse
                    self.isKeyboardChannelReady = channels.keyboard
                }
            }
        }
        ble.onConnectedPeersChanged = { [weak self] peers in
            Task { @MainActor [weak self] in
                guard let self, !self.isSimulatedMode else { return }
                self.syncBLEPeers(peers)
            }
        }
        ble.onAdvertisingStateChanged = { [weak self] adv in
            Task { @MainActor [weak self] in
                guard let self, !self.isSimulatedMode else { return }
                self.isBLEAdvertisingInBackground = adv
            }
        }
        wireDiscoveryCallbacks()
        observeSystemLifecycle()
        syncActiveTargetPipelineAndInputCapture()
    }

    deinit {
        lifecycleObservers.removeAll()
    }

    /// Reads macOS global "Natural scrolling" (`com.apple.swipescrolldirection`), defaulting to `true` when unset.
    public static func readMacNaturalScrollingEnabled() -> Bool {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        return CFPreferencesCopyAppValue(
            "com.apple.swipescrolldirection" as CFString,
            kCFPreferencesAnyApplication
        ) as? Bool ?? true
    }

    public func refreshMacScrollDirection() {
        let current = Self.readMacNaturalScrollingEnabled()
        if macNaturalScrollingEnabled != current {
            macNaturalScrollingEnabled = current
        }
    }

    // MARK: - Computed Helpers

    /// Name the iPhone shows in Settings -> Bluetooth. macOS forces the BLE GAP Device Name
    /// to the Mac's computer name, so the iPhone lists the Mac name rather than "btScreen".
    public var hostBluetoothName: String {
        isSimulatedMode ? settings.advertisedDeviceName : classicTransport.hostBluetoothName
    }

    public var hostBluetoothAddress: String {
        isSimulatedMode ? "00:11:22:33:44:55" : classicTransport.hostBluetoothAddress
    }

    public var isBluetoothPoweredOn: Bool {
        isSimulatedMode ? true : bleTransport.isBluetoothPoweredOn
    }

    public var activeDeviceName: String {
        if connectionState.isConnected {
            return activeTargetSummary
        }
        if case .connecting(let name) = connectionState {
            return name
        }
        return activePrimaryAlias
    }

    public var currentTargetSelection: HIDTargetSelection {
        Self.makeTargetSelection(from: settings)
    }

    private static func makeTargetSelection(from settings: BTScreenSettings) -> HIDTargetSelection {
        HIDTargetSelection(
            primaryDeviceID: settings.primaryDeviceID,
            routingMode: settings.multiDeviceRoutingMode,
            syncEnabledDeviceIDs: Set(settings.savedDevices.filter(\.syncEnabled).map(\.id))
        )
    }

    public var resolvedPrimaryDeviceID: String? {
        let onlineIDs = connectedPeers.map(\.id)
        if !onlineIDs.isEmpty {
            return currentTargetSelection.resolvedPrimaryID(among: onlineIDs)
        }
        if let preferred = settings.primaryDeviceID,
           settings.savedDevices.contains(where: { $0.id == preferred }) {
            return preferred
        }
        return settings.savedDevices.first?.id
    }

    public var windowsLANPortDisplay: UInt16 {
        let port = lanTransport.listeningPort
        return port > 0 ? port : settings.windowsLANPort
    }

    public var connectedLANPeersCount: Int {
        lanPeers.count
    }

    public var activePrimaryPeer: ConnectedHIDPeer? {
        guard let primaryID = resolvedPrimaryDeviceID else { return connectedPeers.first }
        return connectedPeers.first(where: { $0.id == primaryID })
    }

    public var activePrimaryTargetOS: TargetOperatingSystem {
        if let primaryID = resolvedPrimaryDeviceID {
            return targetOS(for: primaryID)
        }
        return activePrimaryPeer?.targetOS ?? .ios
    }

    public var activePrimaryTransportKind: TransportKind {
        if let primaryID = resolvedPrimaryDeviceID {
            return transportKind(for: primaryID)
        }
        return activePrimaryPeer?.transportKind ?? (isSimulatedMode ? .simulated : .ble)
    }

    private func targetOS(for deviceID: String) -> TargetOperatingSystem {
        if let peer = connectedPeers.first(where: { $0.id == deviceID }), peer.transportKind == .lan {
            return peer.targetOS
        }
        if let saved = settings.savedDevices.first(where: { $0.id == deviceID }) {
            return saved.placement.targetOS
        }
        if let peer = connectedPeers.first(where: { $0.id == deviceID }) {
            return peer.targetOS
        }
        return .ios
    }

    private func transportKind(for deviceID: String) -> TransportKind {
        if let peer = connectedPeers.first(where: { $0.id == deviceID }) {
            return peer.transportKind
        }
        return isSimulatedMode ? .simulated : .ble
    }

    private func placement(for deviceID: String) -> DeviceScreenPlacement {
        if let saved = settings.savedDevices.first(where: { $0.id == deviceID }) {
            return saved.placement
        }
        return DeviceScreenPlacement()
    }

    /// Returns `true` when `alias` is an auto-generated placeholder (e.g. `"iPhone 2 (A4DB)"`,
    /// `"Windows (A4DB)"`, `"设备 (A4DB)"`, or exact `"iPhone"` / `"iPad"` / `"Windows"` / `"设备"`).
    public static func isAutoGeneratedDeviceAlias(_ alias: String) -> Bool {
        SavedDeviceRecord.isAutoGeneratedDeviceAlias(alias)
    }

    /// Heals any saved devices whose auto-generated alias or preset disagrees with `placement.targetOS`
    /// and upgrades auto-generated aliases to online peers' resolved real display names.
    public func healSavedDevicesConsistency() {
        var healed = settings.savedDevices
        if SavedDeviceRecord.healConsistency(records: &healed, onlinePeers: connectedPeers) {
            settings.savedDevices = healed
        }
    }

    /// Updates the live BLE peer snapshot and reconciles saved devices, OS detection, aliases, and BLE Bulk sessions.
    public func syncBLEPeers(_ peers: [ConnectedHIDPeer]) {
        blePeers = peers
        reconcileBLEBulkAttachments(onlineBLEPeers: peers)
        handleUnifiedPeersChanged()
    }

    private func reconcileBLEBulkAttachments(onlineBLEPeers: [ConnectedHIDPeer]) {
        let onlineIDsUpper = Set(onlineBLEPeers.map { $0.id.uppercased() })
        for staleID in attachedBLEBulkPeerIDs.subtracting(onlineIDsUpper) {
            lanTransport.detachBLEBulkPeer(peerID: staleID)
            attachedBLEBulkPeerIDs.remove(staleID)
        }

        for peer in onlineBLEPeers {
            let effectiveOS = targetOS(for: peer.id)
            guard effectiveOS == .windows || peer.targetOS == .windows else { continue }
            if bleTransport.isBulkReady(for: peer.id) {
                ensureBLEBulkAttached(for: peer.id, displayName: peer.displayName)
            }
        }
    }

    private func ensureBLEBulkAttached(for peerID: String, displayName: String? = nil) {
        let normalized = peerID.uppercased()
        guard !lanTransport.hasBLEBulkPeer(peerID) else {
            attachedBLEBulkPeerIDs.insert(normalized)
            return
        }
        let ltk = lanTransport.knownLTK(for: peerID)
            ?? LANWindowsTransport.deriveOOBBootstrapPairSecret(
                token: Data("\(bleTransport.hostDeviceID.uuidString):\(normalized)".utf8)
            )
        let ble = self.bleTransport
        let isL2CAP = ble.publishedBulkL2CAPPSM != 0
        do {
            try lanTransport.attachBLEBulkPeer(
                peerID: peerID,
                ltk: ltk,
                role: .server,
                deviceName: displayName,
                isL2CAP: isL2CAP
            ) { sealedRecord, channelID in
                ble.sendBulkRecord(sealedRecord, channelID: channelID, to: peerID)
            }
            attachedBLEBulkPeerIDs.insert(normalized)
        } catch {
            appendLog(.bluetooth, "挂载 BLE Bulk 离线通道失败：\(error.localizedDescription)")
        }
    }

    public var activePrimaryAlias: String {
        if let primaryID = resolvedPrimaryDeviceID,
           let saved = settings.savedDevices.first(where: { $0.id == primaryID }) {
            return saved.alias
        }
        if let primaryPeer = activePrimaryPeer ?? connectedPeers.first {
            if let displayName = primaryPeer.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !displayName.isEmpty {
                return displayName
            }
            if primaryPeer.hasResolvedOS || primaryPeer.transportKind == .lan {
                if primaryPeer.targetOS == .windows {
                    return "Windows (\(primaryPeer.shortCode))"
                }
                return primaryPeer.detectedFormFactor == .ipad
                    ? "iPad (\(primaryPeer.shortCode))"
                    : "iPhone (\(primaryPeer.shortCode))"
            }
            return "设备 (\(primaryPeer.shortCode))"
        }
        return "设备"
    }

    public var activeKeyboardTargetCount: Int {
        let onlineIDs = connectedPeers.map(\.id)
        return currentTargetSelection.keyboardTargetIDs(among: onlineIDs).count
    }

    public var activeTargetSummary: String {
        let kbCount = activeKeyboardTargetCount
        if kbCount >= 2 {
            return "\(activePrimaryAlias) 等 \(kbCount) 台同输"
        }
        return activePrimaryAlias
    }

    /// Complete ordered device list combining live BLE connections and remembered historical devices.
    public var deviceListEntries: [DeviceListEntry] {
        let onlineIDs = connectedPeers.map(\.id)
        let selection = currentTargetSelection
        let resolvedPrimary = resolvedPrimaryDeviceID
        let kbSet = Set(selection.keyboardTargetIDs(among: onlineIDs))
        let ptrSet = Set(selection.pointerTargetIDs(among: onlineIDs))
        let peerByID = Dictionary(uniqueKeysWithValues: connectedPeers.map { ($0.id, $0) })
        let savedByID = Dictionary(uniqueKeysWithValues: settings.savedDevices.map { ($0.id, $0) })

        var allIDs: [String] = []
        for peer in connectedPeers where !allIDs.contains(peer.id) {
            allIDs.append(peer.id)
        }
        let offlineSaved = settings.savedDevices
            .filter { peerByID[$0.id] == nil }
            .sorted { $0.lastConnectedAt > $1.lastConnectedAt }
        for saved in offlineSaved where !allIDs.contains(saved.id) {
            allIDs.append(saved.id)
        }

        let entries = allIDs.map { id -> DeviceListEntry in
            let peer = peerByID[id]
            let saved = savedByID[id]
            let cleanedHex = id.replacingOccurrences(of: "-", with: "").uppercased()
            let shortCode = saved?.shortCode ?? peer?.shortCode ?? String(cleanedHex.suffix(4))
            let resolvedOS: TargetOperatingSystem = {
                if let peer, peer.transportKind == .lan { return peer.targetOS }
                return saved?.placement.targetOS ?? peer?.targetOS ?? .ios
            }()
            let resolvedTransport: TransportKind = peer?.transportKind ?? (isSimulatedMode ? .simulated : .ble)
            let fallbackAlias: String = {
                if let peer, !peer.hasResolvedOS && peer.transportKind == .ble && saved == nil {
                    return "设备 (\(shortCode))"
                }
                if resolvedOS == .windows {
                    return "Windows (\(shortCode))"
                }
                let isIPad = (saved?.placement.preset == .ipad) || (peer?.detectedFormFactor == .ipad)
                return isIPad ? "iPad (\(shortCode))" : "iPhone (\(shortCode))"
            }()
            let trimmedPeerName = peer?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyPeerName = (trimmedPeerName?.isEmpty == false) ? trimmedPeerName : nil
            let alias = saved?.alias ?? nonEmptyPeerName ?? fallbackAlias
            let isOnline = peer != nil
            return DeviceListEntry(
                id: id,
                alias: alias,
                shortCode: shortCode,
                isConnected: isOnline,
                isPrimary: id == resolvedPrimary,
                syncEnabled: saved?.syncEnabled ?? true,
                isReceivingKeyboard: isOnline && kbSet.contains(id),
                isReceivingPointer: isOnline && ptrSet.contains(id),
                mouseReady: peer?.mouseSubscribed ?? false,
                keyboardReady: peer?.keyboardSubscribed ?? false,
                lastConnectedAt: peer?.connectedAt ?? saved?.lastConnectedAt ?? .distantPast,
                targetOS: resolvedOS,
                transportKind: resolvedTransport
            )
        }

        return entries.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            if lhs.isConnected && lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
            return lhs.lastConnectedAt > rhs.lastConnectedAt
        }
    }

    public var canStartCapture: Bool {
        connectionState.isConnected || !connectedPeers.isEmpty
    }

    public var isAdvertising: Bool {
        if case .advertising = connectionState { return true }
        return false
    }

    public var statusBadgeTitle: String {
        if isCapturing { return "控制中" }
        switch connectionState {
        case .idle: return "未广播"
        case .advertising: return "等待连接"
        case .connecting: return "连接中"
        case .connected: return "已连接"
        case .error: return "异常"
        }
    }

    public var sortedPairedDevices: [BluetoothDeviceInfo] {
        pairedDevices.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            if lhs.isLikelyIOS != rhs.isLikelyIOS { return lhs.isLikelyIOS }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private var savedBLEDeviceIDs: [String] {
        settings.savedDevices
            .map(\.id)
            .filter { UUID(uuidString: $0) != nil }
    }

    // MARK: - App Lifecycle

    public func bootstrap() {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        appendLog(.system, "btScreen v\(BTScreenBuildInfo.currentShortVersion) 启动完成（零遥测、零按键与剪贴板落盘）")
        if let port = try? transferServer.startIfNeeded() {
            appendLog(.system, "局域网无感互传服务已就绪（端口 \(port)）")
        }
        refreshPermissions()
        refreshPairedDevices()
        reconfigureDisplayRouterAndStubs()
        startInputMonitoringIfPossible()

        if settings.autoAdvertiseOnLaunch {
            startAdvertising()
            if !isSimulatedMode && !savedBLEDeviceIDs.isEmpty {
                bleTransport.reconnectSavedPeers(savedBLEDeviceIDs, reason: "启动后自动唤醒历史蓝牙设备")
            }
        }

        if settings.enableWindowsLANServer {
            startWindowsLANServerIfEnabled()
        }

        if settings.autoCheckUpdatesOnLaunch {
            scheduleAutomaticStartupUpdateCheck()
        }
    }

    public func shutdown() {
        updateTask?.cancel()
        updateTask = nil
        permissionPollTask?.cancel()
        permissionPollTask = nil
        transferCoordinator.cancelAllWatchdogs()
        coordinatorCancellables.removeAll()
        edgeDropOverlay.hide()
        deviceStubManager.shutdownAll()
        transferServer.stop()
        if isCapturing {
            inputCapture.setCapturing(false, reason: .userButton)
            isCapturing = false
        }
        hudController.hide()
        pipeline.releaseAllSync()
        macInputInjector.releaseAll()
        inputCapture.stopMonitoring()
        isMonitoringInput = false
        activeTransport.stopAdvertising()
        lanTransport.stopAdvertising()

        lifecycleObservers.removeAll()
    }

    // MARK: - Transport & Connection Actions

    public func startAdvertising() {
        do {
            try activeTransport.startAdvertising()
            lastStatusMessage = isSimulatedMode
                ? "模拟模式：正在广播虚拟蓝牙键鼠，即将自动连接演示设备"
                : "已开启蓝牙广播，请在手机或 Windows 电脑的蓝牙设置中点击「\(hostBluetoothName)」（或「btScreen」）连接"
            appendLog(.bluetooth, "请求开启蓝牙键鼠广播（名称：\(hostBluetoothName)）")
        } catch {
            let msg = "无法开启蓝牙广播：\(error.localizedDescription)"
            lastStatusMessage = msg
            appendLog(.bluetooth, msg)
        }
    }

    public func stopAdvertising() {
        activeTransport.stopAdvertising()
        lastStatusMessage = "已停止蓝牙广播"
        appendLog(.bluetooth, "已停止蓝牙 HID 广播")
    }

    /// Mac's Classic Bluetooth controller name (what the iPhone may have bonded earlier).
    public var classicHostName: String {
        classicTransport.hostBluetoothName
    }

    public func restartAdvertising() {
        if isSimulatedMode {
            activeTransport.stopAdvertising()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                self?.startAdvertising()
            }
            return
        }

        bleTransport.forceRestartAdvertisingAndRefreshGatt()
        let blePeerIDs = savedBLEDeviceIDs
        if !blePeerIDs.isEmpty && connectedPeers.isEmpty {
            bleTransport.reconnectSavedPeers(blePeerIDs, reason: "手动刷新蓝牙连接")
        }
        lastStatusMessage = "已刷新蓝牙广播与服务状态，请在手机蓝牙设置中查看「\(hostBluetoothName)」"
        appendLog(.bluetooth, "已手动刷新 BLE 蓝牙广播与 GATT 服务状态")
    }

    public func refreshBluetoothGattCache() {
        guard !isSimulatedMode else { return }
        bleTransport.triggerGattCacheRefresh()
        lastStatusMessage = "已刷新蓝牙连接状态（如手机仍未显示虚拟鼠标，请在手机蓝牙中「忽略此设备」后重连）"
    }

    public func refreshPairedDevices() {
        pairedDevices = activeTransport.pairedDevices()
        appendLog(.bluetooth, "已刷新蓝牙配对列表（共 \(pairedDevices.count) 台设备）")
    }

    public func toggleNearbyScan() {
        guard !isSimulatedMode else {
            lastStatusMessage = "当前为模拟演示模式，请关闭模拟演示后再扫描真实附近蓝牙设备"
            return
        }
        if isScanningNearby {
            classicTransport.stopDiscovery()
        } else {
            classicTransport.startDiscovery(durationSeconds: 12)
            lastStatusMessage = "正在扫描附近蓝牙设备，请保持 iPhone 停留在「设置 → 蓝牙」页面..."
        }
    }

    /// Launches Apple's native `IOBluetoothPairingController` sheet while HID SDP is active.
    public func presentSystemPairingPanel() {
        if isSimulatedMode {
            switchTransportMode(simulated: false)
        }
        if !isAdvertising && !connectionState.isConnected {
            startAdvertising()
        }
        appendLog(.bluetooth, "正在打开苹果原生蓝牙配对弹窗（IOBluetoothPairingController）...")
        lastStatusMessage = "请在系统配对弹窗中选中您的 iPhone（确保 iPhone 停留在「设置 → 蓝牙」页）"

        if let paired = BluetoothPairingPanel.runPairingModal() {
            appendLog(.bluetooth, "系统配对完成：\(paired.name) (\(paired.address))，等待 iPhone 建立 HID 通道...")
            refreshPairedDevices()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard let self, !self.connectionState.isConnected else { return }
                self.connect(device: paired)
            }
        } else {
            refreshPairedDevices()
            appendLog(.bluetooth, "已关闭系统蓝牙配对弹窗")
        }
    }

    /// Launches Apple's native `IOBluetoothDeviceSelectorController` sheet to pick & connect a device.
    public func presentDeviceSelectorPanel() {
        if isSimulatedMode {
            switchTransportMode(simulated: false)
        }
        if !isAdvertising && !connectionState.isConnected {
            startAdvertising()
        }
        appendLog(.bluetooth, "正在打开苹果原生蓝牙设备选择器（IOBluetoothDeviceSelectorController）...")
        if let selected = BluetoothPairingPanel.runDeviceSelectorModal() {
            appendLog(.bluetooth, "已选择设备：\(selected.name) (\(selected.address))，等待建立 HID 通道...")
            refreshPairedDevices()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard let self, !self.connectionState.isConnected else { return }
                self.connect(device: selected)
            }
        } else {
            refreshPairedDevices()
            appendLog(.bluetooth, "已取消蓝牙设备选择")
        }
    }

    private func wireDiscoveryCallbacks() {
        classicTransport.onDiscoveredDevicesChanged = { [weak self] devices in
            Task { @MainActor [weak self] in
                self?.discoveredDevices = devices
            }
        }
        classicTransport.onDiscoveryStateChanged = { [weak self] scanning in
            Task { @MainActor [weak self] in
                self?.isScanningNearby = scanning
            }
        }
    }

    public func connect(device: BluetoothDeviceInfo) {
        do {
            try activeTransport.connect(to: device.address)
            settings.lastConnectedDeviceAddress = device.address
            lastStatusMessage = "正在连接到 \(device.name)..."
            appendLog(.bluetooth, "主动发起连接：\(device.name)")
        } catch {
            let msg = "连接 \(device.name) 失败：\(error.localizedDescription)"
            lastStatusMessage = msg
            appendLog(.bluetooth, msg)
        }
    }

    public func disconnect() {
        if isCapturing {
            stopCapture(reason: .deviceDisconnected)
        }
        pipeline.releaseAllAsync()
        macInputInjector.releaseAll()
        activeTransport.disconnect()
        lanTransport.disconnect()
        lastStatusMessage = "已断开设备连接"
        appendLog(.bluetooth, "手动断开蓝牙与局域网设备连接")
        refreshPairedDevices()
    }

    public func switchTransportMode(simulated: Bool) {
        guard simulated != isSimulatedMode else { return }

        if isCapturing {
            stopCapture(reason: .userButton)
        }
        pipeline.releaseAllAsync()
        activeTransport.stopAdvertising()
        activeTransport.disconnect()
        clearTransportCallbacks(for: activeTransport)

        isSimulatedMode = simulated
        let nextTransport: HIDTransport = simulated ? simulatedTransport : bleTransport
        activeTransport = nextTransport
        pipeline.setBluetoothTransport(nextTransport)

        wireTransportCallbacks(for: nextTransport)
        bleConnectionState = nextTransport.state
        if simulated {
            blePeers = []
            connectedPeers = []
            connectionState = nextTransport.state
        } else {
            handleUnifiedPeersChanged()
        }
        syncActiveTargetPipelineAndInputCapture()
        refreshPairedDevices()

        if simulated {
            appendLog(.system, "已切换至「模拟演示模式」（离线体验界面、悬浮 HUD 与触控手感）")
            lastStatusMessage = "已进入模拟演示模式，可点击下方演示设备或开启广播进行体验"
            startAdvertising()
        } else {
            appendLog(.system, "已切换至「真实 BLE 蓝牙键鼠模式」")
            lastStatusMessage = "已切换回真实蓝牙模式"
            startAdvertising()
        }
    }

    // MARK: - Windows LAN Companion Actions

    public func regenerateWindowsPairingCode() {
        windowsPairingCode = lanTransport.regeneratePairingCode()
        lastStatusMessage = "已刷新 Windows 局域网配对码：\(windowsPairingCode)"
        appendLog(.lan, "已刷新 Windows 局域网配对码")
    }

    public func updateDeviceTargetOS(_ deviceID: String, targetOS: TargetOperatingSystem) {
        var updated = placement(for: deviceID)
        let existingIdx = settings.savedDevices.firstIndex(where: { $0.id == deviceID })
        if updated.targetOS == targetOS,
           let existingIdx,
           settings.savedDevices[existingIdx].userOverrodeTargetOS {
            return
        }
        updated.targetOS = targetOS
        if targetOS == .windows {
            if !updated.preset.isWindowsPreset {
                updated.preset = .windowsLaptop16
            }
            updated.isLandscape = true
        } else {
            if updated.preset.isWindowsPreset {
                updated.preset = .iphone
            }
            updated.isLandscape = false
            updated.customWidthMM = nil
            updated.customHeightMM = nil
            updated.customLogicalWidth = nil
            updated.customLogicalHeight = nil
        }

        var savedDevices = settings.savedDevices
        if let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) {
            var record = savedDevices[idx]
            record.placement = updated
            record.userOverrodeTargetOS = true
            if Self.isAutoGeneratedDeviceAlias(record.alias) {
                let prefix = (targetOS == .windows)
                    ? "Windows"
                    : (record.placement.preset == .ipad ? "iPad" : "iPhone")
                record.alias = "\(prefix) (\(record.shortCode))"
            }
            savedDevices[idx] = record
        } else {
            let cleanedHex = deviceID.replacingOccurrences(of: "-", with: "").uppercased()
            let shortCode = String(cleanedHex.suffix(4))
            let prefix = (targetOS == .windows)
                ? "Windows"
                : (updated.preset == .ipad ? "iPad" : "iPhone")
            let existingAlias = deviceListEntries.first(where: { $0.id == deviceID })?.alias
            let resolvedAlias: String
            if let existingAlias, !Self.isAutoGeneratedDeviceAlias(existingAlias) {
                resolvedAlias = existingAlias
            } else {
                resolvedAlias = "\(prefix) (\(shortCode))"
            }
            savedDevices.append(
                SavedDeviceRecord(
                    id: deviceID,
                    alias: resolvedAlias,
                    syncEnabled: true,
                    lastConnectedAt: Date(),
                    placement: updated,
                    userOverrodeTargetOS: true
                )
            )
        }
        settings.savedDevices = savedDevices
        reconfigureDisplayRouterAndStubs()
        syncActiveTargetPipelineAndInputCapture()
        recomputeUnifiedConnectionState()
        appendLog(.system, "已切换设备系统类型：\(targetOS.displayName)")
    }

    public func connectToWindowsAgent(host: String, port: UInt16, pairingCode: String?) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return }
        let normalizedCode = pairingCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        lanTransport.connectToAgent(
            host: trimmedHost,
            port: port,
            pairingCode: (normalizedCode?.isEmpty == false) ? normalizedCode : nil
        )
        lastStatusMessage = "正在主动连接 Windows 助手 \(trimmedHost):\(port)..."
        appendLog(.lan, "发起主动连接 Windows 助手：\(trimmedHost):\(port)")
    }

    private func startWindowsLANServerIfEnabled() {
        guard settings.enableWindowsLANServer else { return }
        do {
            try lanTransport.startAdvertising()
            windowsPairingCode = lanTransport.currentPairingCode
            appendLog(.lan, "Windows 局域网助手服务已就绪（端口 \(windowsLANPortDisplay)）")
        } catch {
            appendLog(.lan, "启动 Windows 局域网助手服务失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Capture Control

    public func toggleCapture() {
        if isCapturing {
            stopCapture(reason: .userButton)
        } else {
            startCapture()
        }
    }

    public func startCapture() {
        guard canStartCapture else {
            lastStatusMessage = "请先通过蓝牙或局域网连接设备，再开始接管控制"
            appendLog(.capture, "无法开始接管：尚未连接目标设备")
            return
        }

        refreshPermissions()

        if !isMonitoringInput {
            startInputMonitoringIfPossible()
        }

        syncActiveTargetPipelineAndInputCapture()

        // Even if global Accessibility tap is not yet authorized (e.g. after app update),
        // MacInputCaptureEngine's frontmost local monitor captures all keys, shortcuts, and mouse!
        lastExitReason = nil
        inputCapture.setCapturing(true, reason: nil)
        if !isMonitoringInput {
            appendLog(.capture, "当前以窗口前台模式接管键鼠（授予「辅助功能」后支持后台全局热键）")
        }
    }

    public func stopCapture(reason: CaptureExitReason = .userButton) {
        if inputCapture.isCapturing {
            inputCapture.setCapturing(false, reason: reason)
        } else if isCapturing {
            isCapturing = false
            lastExitReason = reason
            lastStatusMessage = "已返回 Mac：\(reason.rawValue)"
            hudController.hide()
            pipeline.releaseAllAsync()
            inputCapture.updateCmdTabPassThrough(settings.enableCmdTabDeviceApps)
            appendLog(.capture, "停止接管控制（\(reason.rawValue)）")
        }
    }

    // MARK: - Quick iOS / Windows Actions

    public func sendIOSQuickAction(_ action: IOSQuickAction) {
        guard canStartCapture || action == .releaseAll else {
            lastStatusMessage = "请先连接设备后再发送快捷指令"
            return
        }

        let isWindows = activePrimaryTargetOS == .windows
        switch action {
        case .home:
            pipeline.executeMacro(.home)
            lastStatusMessage = isWindows ? "已发送：显示 Windows 桌面 (Win+D)" : "已发送：返回主屏"
            appendLog(.capture, isWindows ? "发送快捷操作：显示 Windows 桌面" : "发送快捷操作：Home 主屏")

        case .toggleSoftKeyboard:
            if isWindows {
                pipeline.sendKeyboardPulse(
                    KeyboardReport(modifiers: [.leftGUI, .leftControl], keycodes: [0x12]), // Win+Ctrl+O
                    durationMs: 40
                )
                lastStatusMessage = "已发送：切换 Windows 屏幕键盘 (Win+Ctrl+O)"
                appendLog(.capture, "发送快捷操作：切换 Windows 屏幕键盘")
            } else {
                pipeline.sendConsumerPulse(ConsumerReport(bitmask: ConsumerReport.alKeyboardLayout.bitmask | ConsumerReport.eject.bitmask))
                lastStatusMessage = "已发送：切换 iPhone 屏幕软键盘"
                appendLog(.capture, "发送快捷操作：唤起/收起软键盘")
            }

        case .spotlight:
            pipeline.executeMacro(.spotlight)
            lastStatusMessage = isWindows ? "已发送：打开 Windows 搜索 (Win+S)" : "已发送：打开 Spotlight 搜索 (⌘Space)"
            appendLog(.capture, isWindows ? "发送快捷操作：Windows 搜索" : "发送快捷操作：Spotlight 搜索")

        case .screenshot:
            pipeline.executeMacro(.screenshot)
            lastStatusMessage = isWindows ? "已发送：Windows 截屏 (Win+Shift+S)" : "已发送：iPhone 截屏"
            appendLog(.capture, isWindows ? "发送快捷操作：Windows 截屏" : "发送快捷操作：iPhone 截屏")

        case .releaseAll:
            pipeline.releaseAllAsync()
            macInputInjector.releaseAll()
            lastStatusMessage = "已强制释放全部按键与鼠标状态"
            appendLog(.capture, "执行紧急释放全部按键状态")
        }
    }

    // MARK: - Permissions Management

    public func refreshPermissions() {
        let previous = permissions
        let snapshot = permissionsManager.currentSnapshot()
        permissions = snapshot
        let axNeedsTapUpgrade = snapshot.accessibility == .granted
            && (!isMonitoringInput || !inputCapture.hasKeyboardCapableGlobalTap)
        let listenJustGranted = previous.inputMonitoring != .granted
            && snapshot.inputMonitoring == .granted
        if axNeedsTapUpgrade || listenJustGranted {
            startInputMonitoringIfPossible()
        }
        if snapshot.accessibility == .granted {
            permissionPollTask?.cancel()
            permissionPollTask = nil
        } else if permissionPollTask == nil {
            permissionPollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard let self, !Task.isCancelled else { break }
                    self.refreshPermissions()
                }
            }
        }
    }

    public func requestAccessibility() {
        permissionsManager.requestAccessibilityPrompt()
        appendLog(.permission, "已触发系统「辅助功能」授权提示")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            refreshPermissions()
        }
    }

    public func requestInputMonitoring() {
        permissionsManager.requestInputMonitoringPrompt()
        appendLog(.permission, "已触发系统「输入监控」授权提示")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            refreshPermissions()
        }
    }

    public func openAccessibilitySettings() {
        permissionsManager.openAccessibilitySettings()
        appendLog(.permission, "打开系统设置 → 隐私与安全性 → 辅助功能")
    }

    public func openInputMonitoringSettings() {
        permissionsManager.openInputMonitoringSettings()
        appendLog(.permission, "打开系统设置 → 隐私与安全性 → 输入监控")
    }

    public func openBluetoothSettings() {
        permissionsManager.openBluetoothSettings()
        appendLog(.permission, "打开系统设置 → 隐私与安全性 → 蓝牙")
    }

    public func openBluetoothPairingPane() {
        permissionsManager.openBluetoothPairingSettings()
        appendLog(.bluetooth, "已打开 Mac「系统设置 → 蓝牙」以开启经典蓝牙可发现模式")
    }

    public func revealAppInFinder() {
        permissionsManager.revealAppInFinder()
        appendLog(.permission, "已在 Finder 中定位 btScreen.app（可直接拖入「输入监控」或「辅助功能」列表）")
    }

    // MARK: - Diagnostic Log Utilities

    public func clearDiagnosticLogs() {
        diagnosticLogs.removeAll()
        appendLog(.system, "已清空诊断日志")
    }

    // MARK: - Software Update Management (GitHub Releases)

    public var currentAppVersionDisplay: String {
        "v\(BTScreenBuildInfo.currentShortVersion)"
    }

    public var currentAppBuildDisplay: String {
        BTScreenBuildInfo.currentBuildNumber
    }

    public var githubRepositorySlug: String {
        BTScreenBuildInfo.configuredGitHubRepository
    }

    public var hasAvailableUpdateBadge: Bool {
        guard let candidate = updateStatus.availableCandidate else { return false }
        if case .readyToInstall = updateStatus {
            return true
        }
        return settings.skippedUpdateVersion != candidate.version.description
    }

    private func scheduleAutomaticStartupUpdateCheck() {
        let minimumAutoCheckInterval: TimeInterval = 6 * 3600 // 6 hours
        if let lastCheck = settings.lastUpdateCheckTimestamp,
           Date().timeIntervalSince(lastCheck) < minimumAutoCheckInterval {
            return
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard let self, !Task.isCancelled, self.settings.autoCheckUpdatesOnLaunch else { return }
            if !self.updateStatus.isBusy {
                self.checkForUpdates(userInitiated: false)
            }
        }
    }

    public func navigateToSoftwareUpdateAndCheck() {
        requestedSidebarSection = .settings
        if !updateStatus.isBusy {
            checkForUpdates(userInitiated: true)
        }
    }

    public func checkForUpdates(userInitiated: Bool = true) {
        guard !updateStatus.isBusy else { return }
        updateTask?.cancel()

        let repo = githubRepositorySlug
        let currentVersion = BTScreenBuildInfo.currentShortVersion
        let channel = settings.updateChannel
        let updater = self.releaseUpdater

        if userInitiated {
            updateStatus = .checking
            appendLog(.update, "正在检查更新（\(channel.displayName)，\(repo)）…")
        }

        updateTask = Task { @MainActor [weak self] in
            do {
                let outcome = try await updater.checkForUpdates(
                    repository: repo,
                    currentVersionString: currentVersion,
                    channel: channel
                )
                guard let self, !Task.isCancelled else { return }
                let now = Date()
                self.settings.lastUpdateCheckTimestamp = now

                switch outcome {
                case .upToDate(let curVer, let note):
                    if userInitiated {
                        self.updateStatus = .upToDate(currentVersion: curVer.description, checkedAt: now, note: note)
                        let noteSuffix = note.map { "（\($0)）" } ?? ""
                        self.lastStatusMessage = "当前 btScreen v\(curVer.description) 已是\(channel.shortTitle)最新\(noteSuffix)"
                        self.appendLog(.update, "检查完成（\(channel.shortTitle)）：当前已是最新版本 v\(curVer.description)\(noteSuffix)")
                    } else if case .checking = self.updateStatus {
                        self.updateStatus = .upToDate(currentVersion: curVer.description, checkedAt: now, note: note)
                    }

                case .updateAvailable(let candidate):
                    if !userInitiated, self.settings.skippedUpdateVersion == candidate.version.description {
                        return
                    }
                    self.updateStatus = .updateAvailable(candidate)
                    let kindLabel = candidate.isPrerelease ? "预览版" : "新版本"
                    self.lastStatusMessage = "发现\(kindLabel) btScreen v\(candidate.version.description)，可在「设置」一键升级"
                    self.appendLog(.update, "发现\(kindLabel)：\(candidate.tagName)（\(candidate.title)）")
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                let msg = error.localizedDescription
                if userInitiated {
                    self.updateStatus = .failed(message: msg)
                    self.lastStatusMessage = msg
                    self.appendLog(.update, "检查更新失败：\(msg)")
                }
            }
        }
    }

    public func downloadAndInstallUpdate(autoInstallWhenReady: Bool = true) {
        guard let candidate = updateStatus.availableCandidate else { return }
        guard candidate.primaryAsset != nil else {
            NSWorkspace.shared.open(candidate.htmlURL)
            return
        }

        updateTask?.cancel()
        let updater = self.releaseUpdater
        let currentVersion = BTScreenBuildInfo.currentShortVersion
        let totalExpected = candidate.primaryAsset?.size ?? 0

        updateStatus = .downloading(candidate: candidate, bytesReceived: 0, totalBytes: totalExpected)
        appendLog(.update, "开始下载更新包：\(candidate.primaryAsset?.name ?? candidate.tagName)")

        updateTask = Task { @MainActor [weak self] in
            do {
                let prepared = try await updater.downloadAndPrepare(
                    candidate: candidate,
                    currentVersion: currentVersion,
                    onProgress: { [weak self] received, total in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if case .downloading = self.updateStatus {
                                self.updateStatus = .downloading(
                                    candidate: candidate,
                                    bytesReceived: received,
                                    totalBytes: max(total, totalExpected)
                                )
                            }
                        }
                    },
                    onVerifying: { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.updateStatus = .verifying(candidate: candidate)
                        }
                    }
                )

                guard let self, !Task.isCancelled else { return }
                self.updateStatus = .readyToInstall(prepared)
                self.appendLog(.update, "更新包校验通过（SHA-256 & 代码签名有效）：v\(candidate.version.description)")

                if autoInstallWhenReady {
                    self.applyReadyUpdateAndRelaunch()
                } else {
                    self.lastStatusMessage = "btScreen v\(candidate.version.description) 已下载并通过校验，可立即安装"
                }
            } catch is CancellationError {
                guard let self else { return }
                self.updateStatus = .updateAvailable(candidate)
                self.appendLog(.update, "已取消下载更新包")
            } catch {
                guard let self, !Task.isCancelled else { return }
                let msg = error.localizedDescription
                self.updateStatus = .failed(message: msg)
                self.lastStatusMessage = msg
                self.appendLog(.update, "下载或校验更新包失败：\(msg)")
            }
        }
    }

    public func cancelUpdateDownload() {
        updateTask?.cancel()
        updateTask = nil
        if let candidate = updateStatus.availableCandidate {
            updateStatus = .updateAvailable(candidate)
        } else {
            updateStatus = .idle
        }
    }

    public func applyReadyUpdateAndRelaunch() {
        guard case .readyToInstall(let artifact) = updateStatus else { return }
        let versionText = artifact.candidate.version.description
        updateStatus = .installing(version: versionText)
        appendLog(.update, "正在应用更新 v\(versionText)…")

        do {
            try GitHubReleaseUpdater.applyPreparedUpdateAndRelaunch(artifact) { [weak self] in
                self?.shutdown()
            }
            // If payload was a .dmg/.pkg installer opened via LaunchServices (non-terminating), restore state cleanly:
            if case .installerPackage = artifact.payload {
                updateStatus = .readyToInstall(artifact)
                lastStatusMessage = "已打开安装包：请按系统向导完成更新"
            }
        } catch {
            updateStatus = .readyToInstall(artifact)
            let msg = error.localizedDescription
            lastStatusMessage = msg
            appendLog(.update, "应用更新未完成：\(msg)")
        }
    }

    public func revealPreparedUpdateInFinder() {
        guard case .readyToInstall(let artifact) = updateStatus else { return }
        switch artifact.payload {
        case .appBundle(let appURL, _):
            NSWorkspace.shared.activateFileViewerSelecting([appURL])
        case .installerPackage(let fileURL, _, _):
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        }
    }

    public func skipAvailableUpdateVersion() {
        guard let candidate = updateStatus.availableCandidate else { return }
        settings.skippedUpdateVersion = candidate.version.description
        lastStatusMessage = "已忽略版本 v\(candidate.version.description) 的启动自动提醒"
        appendLog(.update, "已标记忽略版本：v\(candidate.version.description)")
    }

    public func openGitHubReleasesPage() {
        let urlString = "https://github.com/\(githubRepositorySlug)/releases"
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    public func formattedDiagnosticLogText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return diagnosticLogs.map { entry in
            "[\(formatter.string(from: entry.timestamp))] [\(entry.category.rawValue)] \(entry.message)"
        }.joined(separator: "\n")
    }

    public func resetHotkeyToDefault() {
        settings.toggleHotkey = .defaultToggle
        settings.switchDeviceHotkey = .defaultSwitchDevice
        lastStatusMessage = "已恢复默认快捷键：接管 \(HotkeyCombo.defaultToggle.displayString) · 切设备 \(HotkeyCombo.defaultSwitchDevice.displayString)"
        appendLog(.system, "快捷键已恢复默认")
    }

    // MARK: - Multi-Device List & Routing Actions

    public func selectPrimaryDevice(_ deviceID: String) {
        settings.primaryDeviceID = deviceID
        syncActiveTargetPipelineAndInputCapture()
        recomputeUnifiedConnectionState()
        let name = settings.savedDevices.first(where: { $0.id == deviceID })?.alias ?? "选中设备"
        lastStatusMessage = "已设为主控设备：\(name)"
        appendLog(.bluetooth, "切换主控设备：\(name)")
        if isCapturing {
            syncHUDVisibility()
            hudController.pulseActivity()
        }
    }

    public func cyclePrimaryDevice() {
        let candidates: [String]
        if connectedPeers.count >= 2 {
            candidates = connectedPeers.map(\.id)
        } else if settings.savedDevices.count >= 2 {
            candidates = settings.savedDevices.map(\.id)
        } else {
            return
        }

        let currentID = resolvedPrimaryDeviceID
        let nextID: String
        if let currentID, let idx = candidates.firstIndex(of: currentID) {
            nextID = candidates[(idx + 1) % candidates.count]
        } else {
            nextID = candidates[0]
        }
        pipeline.suppressModifiersAfterDeviceSwitch()
        selectPrimaryDevice(nextID)
    }

    public func setMultiDeviceRoutingMode(_ mode: MultiDeviceRoutingMode) {
        guard settings.multiDeviceRoutingMode != mode else { return }
        settings.multiDeviceRoutingMode = mode
        lastStatusMessage = "已切换多设备模式：\(mode.shortTitle)（\(mode.summaryText)）"
        appendLog(.capture, "多设备分发模式：\(mode.shortTitle)")
    }

    public func toggleDeviceSync(_ deviceID: String) {
        guard let idx = settings.savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        settings.savedDevices[idx].syncEnabled.toggle()
        let enabled = settings.savedDevices[idx].syncEnabled
        let alias = settings.savedDevices[idx].alias
        appendLog(.bluetooth, "\(alias) 多机同步接收：\(enabled ? "开启" : "关闭")")
    }

    public func renameDevice(_ deviceID: String, newAlias: String) {
        let trimmed = newAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = settings.savedDevices.firstIndex(where: { $0.id == deviceID }) {
            settings.savedDevices[idx].alias = trimmed
        } else {
            settings.savedDevices.append(
                SavedDeviceRecord(id: deviceID, alias: trimmed, syncEnabled: true, lastConnectedAt: Date())
            )
        }
        appendLog(.bluetooth, "设备备注已更新为：\(trimmed)")
        if isCapturing {
            syncHUDVisibility()
        }
    }

    public func removeSavedDevice(_ deviceID: String) {
        let removedAlias = settings.savedDevices.first(where: { $0.id == deviceID })?.alias
            ?? deviceListEntries.first(where: { $0.id == deviceID })?.alias
            ?? deviceID
        if isCapturing && resolvedPrimaryDeviceID == deviceID {
            stopCapture(reason: .deviceDisconnected)
        }
        settings.savedDevices.removeAll { $0.id == deviceID }
        if settings.primaryDeviceID == deviceID {
            settings.primaryDeviceID = connectedPeers.first(where: { $0.id != deviceID })?.id
                ?? settings.savedDevices.first?.id
        }
        if !isSimulatedMode && UUID(uuidString: deviceID) != nil {
            bleTransport.forgetPeer(deviceID)
        }
        lastStatusMessage = "已移除「\(removedAlias)」并重置蓝牙广播；若手机系统蓝牙「我的设备」中仍保留本机，请点 ⓘ「忽略此设备」后在底部重新连接"
        appendLog(.bluetooth, "已移除设备「\(removedAlias)」并重置蓝牙广播状态")
    }

    public func reconnectSavedDevice(_ deviceID: String) {
        if isSimulatedMode {
            startAdvertising()
            return
        }
        if !isAdvertising && !connectionState.isConnected {
            startAdvertising()
        }
        let alias = settings.savedDevices.first(where: { $0.id == deviceID })?.alias ?? "历史设备"
        bleTransport.reconnectSavedPeers([deviceID], reason: "手动重连设备")
        lastStatusMessage = "正在唤醒连接「\(alias)」并刷新蓝牙服务（若手机侧曾取消配对，请在手机蓝牙中点 ⓘ 忽略后重连）"
        appendLog(.bluetooth, "手动尝试唤醒重连历史蓝牙设备：\(alias)")
    }

    public func advertiseForAdditionalDevice() {
        guard !isSimulatedMode else { return }
        if !settings.keepAdvertisingWhenConnected {
            settings.keepAdvertisingWhenConnected = true
        }
        bleTransport.advertiseForAdditionalDevice()
        lastStatusMessage = "已开启新设备接入广播：请在另一台设备（iPhone/iPad/Windows）的蓝牙设置中点击「\(hostBluetoothName)」"
    }

    // MARK: - Spatial Display Canvas & Seamless File/Clipboard Actions

    public var macScreenLogicalSize: CGSize {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return CGSize(width: max(bounds.width, 800), height: max(bounds.height, 600))
    }

    public var macScreenPhysicalSizeMM: CGSize {
        let mm = CGDisplayScreenSize(CGMainDisplayID())
        if mm.width >= 80, mm.height >= 60 {
            return mm
        }
        // Fallback to 16" MacBook Pro physical size if headless/virtual display reports zero mm
        return CGSize(width: 344.2, height: 222.5)
    }

    public var macScreenAspectRatio: CGFloat {
        let size = macScreenLogicalSize
        return size.width / max(size.height, 1)
    }

    public var canvasDeviceItems: [CanvasDeviceItem] {
        let savedByID = Dictionary(uniqueKeysWithValues: settings.savedDevices.map { ($0.id, $0) })
        return deviceListEntries.map { entry in
            let placement = savedByID[entry.id]?.placement ?? DeviceScreenPlacement()
            return CanvasDeviceItem(
                id: entry.id,
                alias: entry.alias,
                isConnected: entry.isConnected,
                isPrimary: entry.isPrimary,
                placement: placement
            )
        }
    }

    public var transferPanelState: TransferPanelState {
        let badge: String
        let detail: String
        let busy: Bool
        let completed: Bool

        switch transferStatus {
        case .idle:
            badge = "就绪"
            detail = connectionState.isConnected
                ? "拖入任意文件或按 ⌘⇧V，自动通过蓝牙侧键唤醒手机高速拉取"
                : "连接手机后，拖入文件或按 ⌘⇧V 即可无感传至手机"
            busy = false
            completed = false
        case .readyWaitingPull(let title, _):
            badge = "等待手机拉取"
            detail = "已就绪：\(title)（已发送侧键唤醒信号）"
            busy = true
            completed = false
        case .transferring(let title, let sent, let total):
            let pct = total > 0 ? Int((Double(sent) / Double(total)) * 100.0) : 0
            badge = "传输中 \(pct)%"
            detail = "正在高速传输：\(title)"
            busy = true
            completed = false
        case .completed(let title):
            badge = "已完成"
            detail = "传输完成：\(title)"
            busy = false
            completed = true
        case .failed(let msg):
            badge = "异常"
            detail = msg
            busy = false
            completed = false
        }

        return TransferPanelState(
            statusBadgeText: badge,
            statusDetail: detail,
            isBusy: busy,
            isCompleted: completed,
            fileEndpointURL: transferServer.preferredShortcutEndpointURLString(for: .fileDrop),
            clipEndpointURL: transferServer.preferredShortcutEndpointURLString(for: .clipboardPaste),
            setupPageURL: transferServer.preferredSetupPageURLString(),
            targetDeviceName: activePrimaryAlias,
            isConnected: connectionState.isConnected,
            activeChannelLabel: resolvedActiveChannelLabel
        )
    }

    public var resolvedActiveChannelLabel: String? {
        if let activeTransferBearer {
            return activeTransferBearer.localizedDisplayLabel
        }
        guard connectionState.isConnected else { return nil }
        if activePrimaryTransportKind == .lan {
            let bearer = lanTransport.activeBearer(for: resolvedPrimaryDeviceID) ?? .lanDirectUnicast
            return bearer.localizedDisplayLabel
        }
        if activePrimaryTargetOS == .windows {
            if let primaryID = resolvedPrimaryDeviceID,
               (bleTransport.isBulkReady(for: primaryID) || lanTransport.hasBLEBulkPeer(primaryID)) {
                return TransferBearerKind.bleBulkGATT.localizedDisplayLabel
            }
            return nil
        }
        return (preferAirDropDirect ? TransferBearerKind.iosAirDropFallback : TransferBearerKind.iosLocalHTTP)
            .localizedDisplayLabel
    }

    public func updateDevicePlacement(_ deviceID: String, placement: DeviceScreenPlacement) {
        if let idx = settings.savedDevices.firstIndex(where: { $0.id == deviceID }) {
            settings.savedDevices[idx].placement = placement
        } else {
            let fallbackPrefix = placement.targetOS == .windows
                ? "Windows"
                : (placement.preset == .ipad ? "iPad" : "iPhone")
            let entryAlias = deviceListEntries.first(where: { $0.id == deviceID })?.alias ?? fallbackPrefix
            settings.savedDevices.append(
                SavedDeviceRecord(
                    id: deviceID,
                    alias: entryAlias,
                    syncEnabled: true,
                    lastConnectedAt: Date(),
                    placement: placement
                )
            )
        }
        reconfigureDisplayRouterAndStubs()
        syncActiveTargetPipelineAndInputCapture()
        appendLog(.system, "已更新设备屏幕排列位置：\(placement.edge.displayName)")
    }

    public func dropFiles(_ fileURLs: [URL], targetDeviceID: String? = nil) {
        guard !fileURLs.isEmpty else { return }
        if let targetDeviceID, settings.primaryDeviceID != targetDeviceID {
            selectPrimaryDevice(targetDeviceID)
        }

        let effectiveTargetID = targetDeviceID ?? resolvedPrimaryDeviceID
        let targetKind = effectiveTargetID.map { transportKind(for: $0) } ?? activePrimaryTransportKind
        let targetOS = effectiveTargetID.map { self.targetOS(for: $0) } ?? activePrimaryTargetOS

        // 1. Mac ⇄ Windows (BOTH .lan AND .ble with active BLE Bulk): route through MultiPathTransferCoordinator!
        if targetOS == .windows, let deviceID = effectiveTargetID {
            if bleTransport.isBulkReady(for: deviceID) && !lanTransport.hasBLEBulkPeer(deviceID) {
                let name = deviceListEntries.first(where: { $0.id == deviceID })?.alias
                ensureBLEBulkAttached(for: deviceID, displayName: name)
            }
            let hasLAN = (targetKind == .lan) || lanTransport.hasTCPPeer(deviceID)
            let hasBLEBulk = bleTransport.isBulkReady(for: deviceID) || lanTransport.hasBLEBulkPeer(deviceID)

            if hasLAN || hasBLEBulk {
                let summary = fileURLs.count == 1
                    ? fileURLs[0].lastPathComponent
                    : "\(fileURLs[0].lastPathComponent) 等 \(fileURLs.count) 个文件"
                let coordinator = self.transferCoordinator
                let lan = self.lanTransport
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let outcome = await coordinator.sendFilesToWindows(
                        fileURLs,
                        peerID: deviceID,
                        lanTransport: lan,
                        hasBLEBulk: hasBLEBulk
                    )
                    if outcome.dispatched, let bearer = outcome.bearerUsed {
                        self.transferStatus = .completed(title: summary)
                        if let hint = outcome.fallbackHint {
                            self.lastStatusMessage = "\(hint)（\(summary)）"
                        } else {
                            self.lastStatusMessage = "已通过\(bearer.localizedDisplayLabel)发送至 Windows：\(summary)"
                        }
                        self.appendLog(.lan, "已通过\(bearer.localizedDisplayLabel)直传文件至 Windows（\(fileURLs.count) 项）：\(summary)")
                    } else {
                        let msg = outcome.fallbackHint ?? "无法直传文件至 Windows，请检查网络连接或开启蓝牙离线通道"
                        self.transferStatus = .failed(message: msg)
                        self.lastStatusMessage = msg
                        self.appendLog(.lan, "Windows 文件直传未完成：\(msg)")
                    }
                }
                return
            }

            // Windows BLE without WinAgent Bulk service yet: fall back to HTTP staging (NEVER pulse iOS Button 4!).
            do {
                let staged = try transferServer.stageFiles(fileURLs)
                let mb = Double(staged.totalBytes) / (1024.0 * 1024.0)
                let sizeLabel = mb >= 1.0 ? String(format: "%.1f MB", mb) : String(format: "%.0f KB", max(1, Double(staged.totalBytes) / 1024.0))
                lastStatusMessage = "文件已就绪（\(sizeLabel)）：请在 Windows 浏览器打开互传页下载，或运行 WinAgent 启用跨网/蓝牙直传"
                appendLog(.system, "已装载 Windows 网页互传文件（\(fileURLs.count) 项，共 \(sizeLabel)）")
            } catch {
                let msg = error.localizedDescription
                transferStatus = .failed(message: msg)
                lastStatusMessage = msg
                appendLog(.system, "装载文件失败：\(msg)")
            }
            return
        }

        // 2. Mac ⇄ iOS: .local P2P/USB HTTP staging + Button 4 pulse + 1.5s Pull Watchdog -> native AirDrop!
        let outcome = transferCoordinator.dispatchIOSFileDrop(
            fileURLs: fileURLs,
            transferServer: transferServer,
            isPeerConnected: canStartCapture,
            pulseButton4: { [weak self] in
                self?.pipeline.sendPointerButtonPulse(.button4, durationMs: 75)
            }
        )

        switch outcome {
        case .immediateAirDrop(let launched):
            let summary = fileURLs.count == 1
                ? fileURLs[0].lastPathComponent
                : "\(fileURLs[0].lastPathComponent) 等 \(fileURLs.count) 个文件"
            transferStatus = launched ? .completed(title: summary) : .failed(message: "隔空投送当前不可用")

        case .stagedHTTPWaitingPull(let title, let totalBytes):
            let mb = Double(totalBytes) / (1024.0 * 1024.0)
            let sizeLabel = mb >= 1.0 ? String(format: "%.1f MB", mb) : String(format: "%.0f KB", max(1, Double(totalBytes) / 1024.0))
            appendLog(.system, "已装载待投送文件（\(fileURLs.count) 项，共 \(sizeLabel)）")
            if canStartCapture {
                lastStatusMessage = "已触发无感投送：\(title)（\(sizeLabel)，1.5 秒无直连拉取将自动切换隔空投送）"
            } else {
                lastStatusMessage = "文件已就绪：请连接手机或访问安装页拉取"
            }

        case .failed(let msg):
            transferStatus = .failed(message: msg)
            lastStatusMessage = msg
            appendLog(.system, "装载文件失败：\(msg)")
        }
    }

    public func pickAndSendFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择要投送到设备的文件或文件夹"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            dropFiles(panel.urls)
        }
    }

    public func triggerCrossDevicePaste() {
        let targetID = resolvedPrimaryDeviceID
        let targetKind = activePrimaryTransportKind
        let targetOS = activePrimaryTargetOS

        // 1. Mac ⇄ Windows (BOTH .lan AND .ble with active BLE Bulk): encrypted clipboard push + Ctrl+V!
        if targetOS == .windows, let deviceID = targetID {
            if bleTransport.isBulkReady(for: deviceID) && !lanTransport.hasBLEBulkPeer(deviceID) {
                let name = deviceListEntries.first(where: { $0.id == deviceID })?.alias
                ensureBLEBulkAttached(for: deviceID, displayName: name)
            }
            let hasLAN = (targetKind == .lan) || lanTransport.hasTCPPeer(deviceID)
            let hasBLEBulk = bleTransport.isBulkReady(for: deviceID) || lanTransport.hasBLEBulkPeer(deviceID)

            if hasLAN || hasBLEBulk {
                let pb = NSPasteboard.general
                let clipboardText = pb.string(forType: .string).flatMap { $0.isEmpty ? nil : $0 }
                let clipboardPNG = clipboardText == nil ? Self.readPasteboardPNGData(from: pb) : nil

                guard clipboardText != nil || (clipboardPNG?.isEmpty == false) else {
                    lastStatusMessage = "当前 Mac 剪贴板为空或不包含可同步的文本/图片"
                    return
                }

                let coordinator = self.transferCoordinator
                let lan = self.lanTransport
                let alias = self.activePrimaryAlias
                lastStatusMessage = "正在推送剪贴板并粘贴至 \(alias)..."

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let outcome: WindowsTransferExecutionResult
                    let isImage: Bool
                    if let text = clipboardText {
                        isImage = false
                        outcome = await coordinator.sendClipboardTextToWindows(
                            text,
                            peerID: deviceID,
                            lanTransport: lan,
                            hasBLEBulk: hasBLEBulk
                        )
                        if outcome.dispatched {
                            let label = outcome.bearerUsed?.localizedDisplayLabel ?? "跨网直连"
                            self.appendLog(.lan, "已通过\(label)同步 Mac 文本剪贴板至 Windows（\(text.count) 字符）")
                        }
                    } else if let pngData = clipboardPNG, !pngData.isEmpty {
                        isImage = true
                        outcome = await coordinator.sendClipboardPNGToWindows(
                            pngData,
                            peerID: deviceID,
                            lanTransport: lan,
                            hasBLEBulk: hasBLEBulk
                        )
                        if outcome.dispatched {
                            let kb = max(1, pngData.count / 1024)
                            let label = outcome.bearerUsed?.localizedDisplayLabel ?? "跨网直连"
                            self.appendLog(.lan, "已通过\(label)同步 Mac 图片剪贴板至 Windows（\(kb) KB）")
                        }
                    } else {
                        return
                    }

                    guard outcome.dispatched else {
                        self.lastStatusMessage = outcome.fallbackHint ?? "剪贴板同步至 Windows 失败"
                        return
                    }

                    let usedBLE = outcome.bearerUsed == .bleBulkGATT || outcome.bearerUsed == .bleL2CAP
                    let pasteDelayMs = usedBLE ? (isImage ? 260 : 120) : 45
                    try? await Task.sleep(for: .milliseconds(pasteDelayMs))
                    guard self.canStartCapture else { return }
                    self.pipeline.sendKeyboardPulse(
                        KeyboardReport(modifiers: .leftControl, keycodes: [0x19]), // Ctrl+V (0x19 = HID 'v')
                        durationMs: usedBLE ? 40 : 24
                    )
                    let label = outcome.bearerUsed?.localizedDisplayLabel ?? "跨网直连"
                    self.lastStatusMessage = "已通过\(label)粘贴至 \(alias)"
                }
                return
            }

            // Windows BLE without WinAgent Bulk service yet: HTTP fallback (never pulses iOS Button 5).
            do {
                let staged = try transferServer.stageCurrentPasteboardDetailed()
                appendLog(.capture, "已装载 Windows 网页剪贴板同步载荷（\(staged.title)）")
                lastStatusMessage = "当前为蓝牙直连 Windows，已准备好网页互传剪贴板；运行 WinAgent 可支持跨网或纯蓝牙自动同步粘贴"
            } catch {
                let msg = error.localizedDescription
                transferStatus = .failed(message: msg)
                lastStatusMessage = msg
                appendLog(.system, "剪贴板同步提示：\(msg)")
            }
            return
        }

        // 2. Mac ⇄ iOS: stage detailed pasteboard + pulse Button 5 + 1.5s Pull Watchdog
        //    (image timeout -> temp PNG 30s shred + AirDrop; ASCII timeout <= 512 chars -> offline BLE HID typing!).
        do {
            let staged = try transferServer.stageCurrentPasteboardDetailed()
            appendLog(.capture, "已装载跨机剪贴板同步载荷（\(staged.title)）")
            let outcome = transferCoordinator.dispatchIOSClipboardPaste(
                staged: staged,
                transferServer: transferServer,
                isPeerConnected: canStartCapture,
                pulseButton5: { [weak self] in
                    self?.pipeline.sendPointerButtonPulse(.button5, durationMs: 70)
                },
                typePlainASCIIFallback: { [weak self] ascii in
                    guard let self else { return }
                    let strokes = ShortcutProvisioner.hidKeystrokesForASCII(ascii)
                    self.pipeline.sendASCIIKeystrokes(strokes, launchMode: .directInput, pressReturnAtEnd: false)
                }
            )
            switch outcome {
            case .stagedHTTPWaitingPull:
                lastStatusMessage = "正在同步 Mac 剪贴板并粘贴至 \(activePrimaryAlias)（1.5 秒无直连将自动离线兜底）..."
            case .stagedHTTPNoConnectedPeer:
                lastStatusMessage = "剪贴板载荷已就绪，连接手机后即可同步粘贴"
            }
        } catch {
            let msg = error.localizedDescription
            transferStatus = .failed(message: msg)
            lastStatusMessage = msg
            appendLog(.system, "剪贴板同步提示：\(msg)")
        }
    }

    /// Exports the signed `btScreen离线剪贴板.shortcut` (`BTS1:<Base64>:<CRC16>` decoder) via AirDrop (§4.2).
    public func exportOfflineClipboardShortcutViaAirDrop() {
        lastStatusMessage = "正在准备「\(ShortcutProvisioner.offlineClipboardShortcutDisplayName)」离线剪贴板快捷指令..."
        let provisioner = self.shortcutProvisioner
        Task { @MainActor [weak self] in
            guard let self else { return }
            let signedURL = await Task.detached(priority: .userInitiated) {
                provisioner.provisionOfflineClipboardShortcut()
            }.value
            guard let signedURL else {
                self.lastStatusMessage = "未能签发离线剪贴板快捷指令（请检查本机是否登录 Apple ID 或存在预签名模板）"
                self.appendLog(.system, "离线剪贴板快捷指令签发不可用")
                return
            }
            let ok = self.airDropLauncher([signedURL])
            self.lastStatusMessage = ok
                ? "已通过隔空投送发送「\(ShortcutProvisioner.offlineClipboardShortcutDisplayName)」：在手机点添加即可支持离线短文本粘贴"
                : "已生成离线剪贴板快捷指令：\(signedURL.lastPathComponent)"
            self.appendLog(.system, "已导出离线剪贴板快捷指令：\(signedURL.lastPathComponent)")
        }
    }

    private static func readPasteboardPNGData(from pasteboard: NSPasteboard) -> Data? {
        if let png = pasteboard.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]),
           !png.isEmpty {
            return png
        }
        return nil
    }

    public func pushShortcutViaAirDrop(isFileDrop: Bool) {
        let kind: ShortcutKind = isFileDrop ? .fileDrop : .clipboardPaste
        _ = try? transferServer.startIfNeeded()
        let endpointURL = transferServer.preferredShortcutEndpointURLString(for: kind)
        let forceOffline = settings.forceOfflineShortcutTemplate

        lastStatusMessage = "正在准备「\(kind.shortcutDisplayName)」快捷指令包..."
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.shortcutProvisioner.prepareShortcut(
                kind: kind,
                endpointURL: endpointURL,
                forceOfflineTemplate: forceOffline
            )
            switch result {
            case .dynamicSigned(let fileURL, _):
                let ok = self.airDropLauncher([fileURL])
                self.lastStatusMessage = ok
                    ? "已动态签名（.local 免换 IP）并拉起 AirDrop：在手机点「添加快捷指令」即可"
                    : "已生成签名快捷指令：\(fileURL.lastPathComponent)"
                self.appendLog(.system, "已动态签名并下发快捷指令：\(kind.shortcutDisplayName)")

            case .bundledSignedTemplate(let fileURL, _, _):
                let ok = self.airDropLauncher([fileURL])
                self.lastStatusMessage = ok
                    ? "已发送无 Apple ID 通用签名模板：手机弹出地址框时点「蓝牙自动敲入地址」"
                    : "已定位通用签名模板：\(fileURL.lastPathComponent)"
                self.appendLog(.system, "使用预签名通用模板下发：\(kind.shortcutDisplayName)")

            case .manualSetupPage(_, _, let reason):
                self.lastStatusMessage = "改用局域网安装页引导（\(reason)）"
                self.openTransferSetupOnPhoneViaBLE()
            }
        }
    }

    public func openTransferSetupOnPhoneViaBLE() {
        _ = try? transferServer.startIfNeeded()
        let setupURL = transferServer.preferredSetupPageURLString()
        guard connectionState.isConnected else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(setupURL, forType: .string)
            lastStatusMessage = "尚未连接手机，已将安装页地址复制到剪贴板：\(setupURL)"
            return
        }
        let strokes = ShortcutProvisioner.hidKeystrokesForASCII(setupURL)
        pipeline.sendASCIIKeystrokes(strokes, launchMode: .safariAddressBar, pressReturnAtEnd: true)
        lastStatusMessage = "正在手机 Safari 地址栏打开安装页（建议手机切至英文输入法，或直接扫码打开）"
        appendLog(.capture, "通过 Safari 地址栏打开快捷指令安装页")
    }

    public func typeTransferEndpointViaBLE(isFileDrop: Bool) {
        let kind: ShortcutKind = isFileDrop ? .fileDrop : .clipboardPaste
        _ = try? transferServer.startIfNeeded()
        let endpointURL = transferServer.preferredShortcutEndpointURLString(for: kind)
        guard connectionState.isConnected else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(endpointURL, forType: .string)
            lastStatusMessage = "尚未连接手机，已将地址复制到剪贴板"
            return
        }
        let strokes = ShortcutProvisioner.hidKeystrokesForASCII(endpointURL)
        pipeline.sendASCIIKeystrokes(strokes, launchMode: .directInput, pressReturnAtEnd: true)
        lastStatusMessage = "正在向手机输入「\(kind.shortcutDisplayName)」地址（请确保手机当前为英文输入法）"
        appendLog(.capture, "自动输入快捷指令地址（\(kind.shortcutDisplayName)）")
    }

    public func pulseMouseSideButton(_ buttonNumber: Int) {
        guard activePrimaryTargetOS != .windows else {
            lastStatusMessage = "Windows 设备无需使用 iOS 鼠标侧键对码"
            return
        }
        let button: HIDMouseButtons = (buttonNumber == 5) ? .button5 : .button4
        pipeline.sendPointerButtonPulse(button, durationMs: 80)
        lastStatusMessage = "已向 \(activePrimaryAlias) 发送鼠标「按钮 \(buttonNumber)」脉冲信号"
        appendLog(.capture, "发送辅助触控对码脉冲：鼠标按钮 \(buttonNumber)")
    }

    public func regenerateTransferPairKey() {
        settings.transferPairKey = BTScreenSettings.generateRandomPairKey()
        transferServer.updateConfig(port: settings.transferPort, pairKey: settings.transferPairKey)
        lastStatusMessage = "已重置本地配对密钥（需重新更新手机快捷指令中的连接地址）"
        appendLog(.system, "已重置局域网传输配对密钥")
    }

    private func handleUnifiedPeersChanged() {
        let previousActiveID = displayRouter.activeDeviceID
        var merged: [ConnectedHIDPeer] = []
        var seenIDs: Set<String> = []
        // Prefer LAN peer entry if a device somehow reports the same ID on both transports.
        for peer in lanPeers where seenIDs.insert(peer.id).inserted {
            merged.append(peer)
        }
        for peer in blePeers where seenIDs.insert(peer.id).inserted {
            merged.append(peer)
        }

        connectedPeers = merged

        if merged.isEmpty {
            healSavedDevicesConsistency()
            activeNormalizedShadowCursor = nil
            if isCapturing {
                stopCapture(reason: .deviceDisconnected)
            }
            recomputeUnifiedConnectionState()
            reconfigureDisplayRouterAndStubs()
            syncActiveTargetPipelineAndInputCapture()
            return
        }

        if isCapturing, let activeID = previousActiveID, !seenIDs.contains(activeID) {
            stopCapture(reason: .deviceDisconnected)
        }

        var updatedSaved = settings.savedDevices
        let outcome = SavedDeviceRecord.reconcile(records: &updatedSaved, with: merged, now: Date())

        for added in outcome.addedDevices {
            let logCategory: DiagnosticEntry.Category = (added.transportKind == .lan) ? .lan : .bluetooth
            appendLog(logCategory, "已自动记录新设备：\(added.alias)（默认停靠屏幕\(added.edge.displayName)）")
        }

        if outcome.didMutate {
            settings.savedDevices = updatedSaved
        }
        if settings.primaryDeviceID == nil || !seenIDs.contains(settings.primaryDeviceID ?? ""),
           let firstPeer = merged.first {
            settings.primaryDeviceID = firstPeer.id
        }

        let selection = currentTargetSelection
        activeTransport.updateTargetSelection(selection)
        lanTransport.updateTargetSelection(selection)
        recomputeUnifiedConnectionState()
        reconfigureDisplayRouterAndStubs()
        syncActiveTargetPipelineAndInputCapture()
        if isCapturing {
            syncHUDVisibility()
        }
    }

    private func syncActiveTargetPipelineAndInputCapture() {
        let targetOS = activePrimaryTargetOS
        let transportKind = activePrimaryTransportKind
        pipeline.setActiveTarget(os: targetOS, transportKind: transportKind)
        // When targeting Windows, disable macOS ⌘+Tab pass-through so ⌘+Tab flows into
        // HIDReportEncoder and translates into Windows Alt+Tab; restored on exit or iOS target.
        inputCapture.updateCmdTabPassThrough(settings.enableCmdTabDeviceApps && targetOS != .windows)
    }

    private func recomputeUnifiedConnectionState() {
        guard !isSimulatedMode else { return }

        if let primaryPeer = activePrimaryPeer {
            let deviceInfo = BluetoothDeviceInfo(
                id: primaryPeer.id,
                name: activePrimaryAlias,
                address: primaryPeer.id,
                isConnected: true,
                isLikelyIOS: activePrimaryTargetOS == .ios
            )
            connectionState = .connected(device: deviceInfo)
            if primaryPeer.transportKind == .lan {
                isMouseChannelReady = true
                isKeyboardChannelReady = true
            } else {
                let channels = bleTransport.subscribedChannels
                isMouseChannelReady = channels.mouse || primaryPeer.mouseSubscribed
                isKeyboardChannelReady = channels.keyboard || primaryPeer.keyboardSubscribed
            }
            return
        }

        if bleConnectionState.isConnected {
            connectionState = bleConnectionState
        } else if case .connecting = bleConnectionState {
            connectionState = bleConnectionState
        } else if case .advertising = bleConnectionState {
            connectionState = .advertising
        } else if case .error = bleConnectionState {
            connectionState = bleConnectionState
        } else {
            connectionState = bleConnectionState
        }
    }

    // MARK: - Private Wiring

    private func startInputMonitoringIfPossible() {
        do {
            try inputCapture.startMonitoring(
                hotkey: settings.toggleHotkey,
                enableTripleEsc: settings.enableTripleEscExit
            )
            let hasKeyboardTap = inputCapture.hasKeyboardCapableGlobalTap
            isMonitoringInput = hasKeyboardTap
            if hasKeyboardTap {
                appendLog(.capture, "全局热键与输入拦截监听已就绪")
            } else {
                appendLog(.permission, "已启用屏幕边缘监听（开启「辅助功能」后自动升级后台全局热键与键盘拦截）")
            }
        } catch {
            isMonitoringInput = false
            appendLog(.permission, "等待系统授权后启用全局拦截：\(error.localizedDescription)")
        }
    }

    private func wirePipelineTelemetry() {
        pipeline.setTelemetryHandler { [weak self] kbDelta, ptrDelta in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.keyboardPacketsSent += kbDelta
                self.pointerPacketsSent += ptrDelta
                self.lastActivityPulse = Date()
                if self.isCapturing {
                    self.hudController.pulseActivity()
                }
            }
        }
    }

    private func wireMultiScreenAndTransferSubsystems() {
        pipeline.setCrossDevicePasteHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerCrossDevicePaste()
            }
        }

        // Mirror MultiPathTransferCoordinator published state into AppViewModel for SwiftUI updates.
        transferCoordinator.$activeBearer
            .receive(on: RunLoop.main)
            .sink { [weak self] bearer in
                self?.activeTransferBearer = bearer
            }
            .store(in: &coordinatorCancellables)

        transferCoordinator.$preferAirDropDirect
            .receive(on: RunLoop.main)
            .sink { [weak self] direct in
                self?.preferAirDropDirect = direct
            }
            .store(in: &coordinatorCancellables)

        transferCoordinator.onStatusMessage = { [weak self] msg in
            self?.lastStatusMessage = msg
        }

        transferCoordinator.onLog = { [weak self] msg in
            self?.appendLog(.system, msg)
        }

        // Wire Tier 1 BLE Bulk (`B75C0001` GATT / L2CAP) <-> LANWindowsTransport encrypted record pipeline.
        let ble = self.bleTransport
        let lan = self.lanTransport
        bleTransport.onBulkRecordReceived = { [weak self] centralID, channelID, sealedRecord in
            if !lan.hasBLEBulkPeer(centralID) {
                let normalized = centralID.uppercased()
                let ltk = lan.knownLTK(for: centralID)
                    ?? LANWindowsTransport.deriveOOBBootstrapPairSecret(
                        token: Data("\(ble.hostDeviceID.uuidString):\(normalized)".utf8)
                    )
                try? lan.attachBLEBulkPeer(
                    peerID: centralID,
                    ltk: ltk,
                    role: .server,
                    isL2CAP: ble.publishedBulkL2CAPPSM != 0
                ) { record, ch in
                    ble.sendBulkRecord(record, channelID: ch, to: centralID)
                }
                Task { @MainActor [weak self] in
                    self?.attachedBLEBulkPeerIDs.insert(normalized)
                }
            }
            lan.ingestBLEBulkRecord(from: centralID, channelID: channelID, sealedRecord: sealedRecord)
        }

        lanTransport.onPeerBearerChanged = { [weak self] _, bearer in
            Task { @MainActor [weak self] in
                self?.transferCoordinator.updateActiveBearer(bearer)
            }
        }

        // Wire LocalTransferServer HTTP pull activity -> cancel 1.5s AirDrop watchdog & reset preferAirDropDirect!
        transferServer.onPullActivity = { [weak self] kind, method in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.transferCoordinator.handleIOSHTTPPullActivity(kind: kind, method: method)
                if kind == .clipboardPaste && method == "GET" && self.canStartCapture && self.activePrimaryTargetOS == .ios {
                    try? await Task.sleep(for: .milliseconds(240))
                    guard self.canStartCapture && self.activePrimaryTargetOS == .ios else { return }
                    self.pipeline.sendKeyboardPulse(
                        KeyboardReport(modifiers: .leftGUI, keycodes: [0x19]), // ⌘+V (0x19 = HID 'v')
                        durationMs: 55
                    )
                }
            }
        }

        let offlineExportToken = NotificationCenter.default.addObserver(
            forName: FileTransferView.exportOfflineClipboardShortcutNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.exportOfflineClipboardShortcutViaAirDrop()
            }
        }
        lifecycleObservers.addApp(offlineExportToken)

        transferServer.onStatusChanged = { [weak self] newStatus in
            Task { @MainActor [weak self] in
                self?.transferStatus = newStatus
            }
        }

        let server = self.transferServer
        let flagBox = self.offlineShortcutFlagBox
        transferServer.setSignedShortcutProvider { kind in
            let forceOffline = flagBox.get()
            let endpoint = server.preferredShortcutEndpointURLString(for: kind)
            return ShortcutProvisioner.signedShortcutData(
                kind: kind,
                endpointURL: endpoint,
                forceOfflineTemplate: forceOffline
            )
        }

        deviceStubManager.onDiagnosticLog = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.appendLog(.system, msg)
            }
        }

        deviceStubManager.onDeviceStubActivated = { [weak self] deviceID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.selectPrimaryDevice(deviceID)
                guard self.canStartCapture else { return }
                self.displayRouter.enterDeviceExplicitly(deviceID: deviceID)
                self.syncNormalizedShadowCursor()
                if !self.isCapturing {
                    self.startCapture()
                }
            }
        }

        inputCapture.onUncapturedMouseMoved = { [weak self] location, dx, dy, isLeftDragging in
            Task { @MainActor [weak self] in
                guard let self, !self.isCapturing else { return }
                self.handleUncapturedMouseMotion(
                    location: location,
                    dx: dx,
                    dy: dy,
                    isLeftDragging: isLeftDragging
                )
            }
        }

        inputCapture.onUncapturedLeftMouseUp = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let hit = self.currentEdgeDragHit {
                    self.currentEdgeDragHit = nil
                    self.edgeDropOverlay.hide()
                    let urls = Self.readDraggedFileURLs()
                    if !urls.isEmpty {
                        self.dropFiles(urls, targetDeviceID: hit.deviceID)
                    }
                }
            }
        }
    }

    private func handleUncapturedMouseMotion(
        location: CGPoint,
        dx: Double,
        dy: Double,
        isLeftDragging: Bool
    ) {
        syncLiveMacNormalizedCursor(location: location)

        guard canStartCapture else {
            if currentEdgeDragHit != nil {
                currentEdgeDragHit = nil
                edgeDropOverlay.hide()
            }
            return
        }

        if isLeftDragging {
            if let hit = displayRouter.detectEdgeFileDrag(x: location.x, y: location.y),
               !Self.readDraggedFileURLs().isEmpty {
                if currentEdgeDragHit != hit {
                    currentEdgeDragHit = hit
                    edgeDropOverlay.showOnMainScreen(edge: hit.edge, deviceAlias: hit.alias)
                }
            } else if currentEdgeDragHit != nil {
                currentEdgeDragHit = nil
                edgeDropOverlay.hide()
            }
            return
        }

        if currentEdgeDragHit != nil {
            currentEdgeDragHit = nil
            edgeDropOverlay.hide()
        }

        guard settings.enableEdgeTransition else { return }
        let action = displayRouter.processUncapturedMacMouse(
            x: location.x,
            y: location.y,
            dx: dx,
            dy: dy,
            timestamp: ProcessInfo.processInfo.systemUptime
        )
        if case .enterDevice(let deviceID, _, _, let anchorMacX, let anchorMacY) = action {
            if settings.primaryDeviceID != deviceID {
                settings.primaryDeviceID = deviceID
            }
            syncActiveTargetPipelineAndInputCapture()
            if transportKind(for: deviceID) == .lan {
                if let entry = displayRouter.enterEdgeRatio(for: deviceID, macX: anchorMacX, macY: anchorMacY) {
                    lanTransport.sendEnterEdge(
                        deviceID: deviceID,
                        edge: entry.edge,
                        normalizedRatio: entry.ratio
                    )
                } else {
                    let fallbackEdge = placement(for: deviceID).edge.opposite
                    lanTransport.sendEnterEdge(
                        deviceID: deviceID,
                        edge: fallbackEdge,
                        normalizedRatio: 0.5
                    )
                }
            }
            liveMacNormalizedCursor = nil
            syncNormalizedShadowCursor()
            inputCapture.enterCaptureAtEdge(anchorPoint: CGPoint(x: anchorMacX, y: anchorMacY))
        }
    }

    public func refreshLiveMacCursorIfVisible() {
        guard !isCapturing, let loc = CGEvent(source: nil)?.location else { return }
        syncLiveMacNormalizedCursor(location: loc)
    }

    private func syncLiveMacNormalizedCursor(location: CGPoint) {
        guard !isCapturing else {
            if liveMacNormalizedCursor != nil {
                liveMacNormalizedCursor = nil
            }
            return
        }
        // Only publish live Mac cursor coordinates when a normal app window is open on screen
        let hasVisibleMainWindow = NSApplication.shared.windows.contains {
            $0.isVisible && $0.level == .normal
        }
        guard hasVisibleMainWindow else { return }

        let rect = displayRouter.macScreenRect
        guard rect.width > 1, rect.height > 1 else { return }
        let u = min(max((location.x - rect.minX) / rect.width, 0.0), 1.0)
        let v = min(max((location.y - rect.minY) / rect.height, 0.0), 1.0)
        let next = CGPoint(x: u, y: v)
        if let prev = liveMacNormalizedCursor, hypot(next.x - prev.x, next.y - prev.y) < 0.01 {
            return
        }
        liveMacNormalizedCursor = next
    }

    private static func readDraggedFileURLs() -> [URL] {
        let dragBoard = NSPasteboard(name: .drag)
        guard let urls = dragBoard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return urls
    }

    private func reconfigureDisplayRouterAndStubs() {
        let cgBounds = CGDisplayBounds(CGMainDisplayID())
        let macRect = DisplayRect(
            x: cgBounds.origin.x,
            y: cgBounds.origin.y,
            width: max(cgBounds.width, 800),
            height: max(cgBounds.height, 600)
        )
        let physMM = macScreenPhysicalSizeMM
        let savedByID = Dictionary(uniqueKeysWithValues: settings.savedDevices.map { ($0.id, $0) })
        let deviceConfigs = deviceListEntries.map { entry in
            (
                id: entry.id,
                alias: entry.alias,
                isConnected: entry.isConnected,
                placement: savedByID[entry.id]?.placement ?? DeviceScreenPlacement()
            )
        }
        displayRouter.configure(
            macScreen: macRect,
            macPhysicalSizeMM: (width: Double(physMM.width), height: Double(physMM.height)),
            devices: deviceConfigs
        )

        let dpiScale = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
        let localMacDisplay = RemoteDisplayDescriptor(
            id: "DISPLAY_MAIN",
            name: hostBluetoothName,
            x: Int32(clamping: Int(cgBounds.origin.x.rounded())),
            y: Int32(clamping: Int(cgBounds.origin.y.rounded())),
            width: UInt32(max(Int(cgBounds.width.rounded()), 800)),
            height: UInt32(max(Int(cgBounds.height.rounded()), 600)),
            widthMM: Double(physMM.width),
            heightMM: Double(physMM.height),
            dpiScale: dpiScale,
            isPrimary: true
        )
        lanTransport.updateLocalDisplays([localMacDisplay])

        let onlineStubSpecs: [(id: String, alias: String, index: Int)] = deviceListEntries
            .filter(\.isConnected)
            .enumerated()
            .map { offset, entry in
                (id: entry.id, alias: entry.alias, index: offset + 1)
            }
        deviceStubManager.syncOnlineDevices(onlineStubSpecs, enabled: settings.enableCmdTabDeviceApps)
    }

    private func syncNormalizedShadowCursor() {
        if let norm = displayRouter.activeNormalizedCursor {
            let next = CGPoint(x: norm.u, y: norm.v)
            if let prev = activeNormalizedShadowCursor {
                if hypot(next.x - prev.x, next.y - prev.y) < 0.015 {
                    return
                }
            }
            activeNormalizedShadowCursor = next
        } else if activeNormalizedShadowCursor != nil {
            activeNormalizedShadowCursor = nil
        }
    }

    private func wireInputCaptureCallbacks() {
        let worker = self.pipeline
        inputCapture.onInputEvent = { [weak self] event in
            worker.enqueueInputEvent(event)
            if case .mouseMove(let dx, let dy) = event {
                Task { @MainActor [weak self] in
                    guard let self, self.isCapturing, self.settings.enableEdgeTransition else { return }
                    // LAN Windows peers report exact hardware cursor edge exits via `onRemoteReturnEdge`.
                    guard self.activePrimaryTransportKind != .lan else { return }
                    let scaled = self.shadowTrackpadProcessor.scaledMoveDelta(dx: dx, dy: dy)
                    let action = self.displayRouter.processCapturedRelativeMove(dx: scaled.dx, dy: scaled.dy)
                    switch action {
                    case .none:
                        self.syncNormalizedShadowCursor()
                    case .returnToMac(let macX, let macY):
                        self.activeNormalizedShadowCursor = nil
                        self.inputCapture.exitCaptureWarpingCursor(
                            to: CGPoint(x: macX, y: macY),
                            reason: .edgeTransition
                        )
                    case .switchDevice(let nextDeviceID, _, _):
                        self.selectPrimaryDevice(nextDeviceID)
                        if self.transportKind(for: nextDeviceID) == .lan {
                            let nextEdge = self.placement(for: nextDeviceID).edge.opposite
                            let norm = self.displayRouter.activeNormalizedCursor
                            let ratio = (nextEdge == .top || nextEdge == .bottom) ? (norm?.u ?? 0.5) : (norm?.v ?? 0.5)
                            self.lanTransport.sendEnterEdge(
                                deviceID: nextDeviceID,
                                edge: nextEdge,
                                normalizedRatio: ratio
                            )
                        }
                        self.syncNormalizedShadowCursor()
                    case .enterDevice:
                        self.syncNormalizedShadowCursor()
                    }
                }
            }
        }

        inputCapture.onToggleHotkeyPressed = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isRecordingHotkey else { return }
                if self.isCapturing {
                    self.stopCapture(reason: .userHotkey)
                } else {
                    self.startCapture()
                }
            }
        }

        inputCapture.onSwitchDeviceHotkeyPressed = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isRecordingHotkey else { return }
                self.cyclePrimaryDevice()
            }
        }

        inputCapture.onCaptureStateChanged = { [weak self] capturing, reason in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isCapturing = capturing
                if capturing {
                    self.liveMacNormalizedCursor = nil
                    self.syncActiveTargetPipelineAndInputCapture()
                    if self.displayRouter.activeDeviceID == nil, let primary = self.resolvedPrimaryDeviceID {
                        self.displayRouter.enterDeviceExplicitly(deviceID: primary)
                    }
                    self.syncNormalizedShadowCursor()
                    self.lastExitReason = nil
                    self.lastStatusMessage = "已接管控制 \(self.activeDeviceName)，滑回边缘或按 \(self.settings.toggleHotkey.displayString) 返回 Mac"
                    self.appendLog(.capture, "开始接管控制：\(self.activeDeviceName)")
                } else {
                    self.displayRouter.exitToMac()
                    self.activeNormalizedShadowCursor = nil
                    self.refreshLiveMacCursorIfVisible()
                    self.pipeline.releaseAllAsync()
                    self.inputCapture.updateCmdTabPassThrough(self.settings.enableCmdTabDeviceApps)
                    self.lastExitReason = reason
                    let reasonText = reason?.rawValue ?? "已停止"
                    self.lastStatusMessage = "已返回 Mac（\(reasonText)）"
                    self.appendLog(.capture, "已释放控制返回 Mac（\(reasonText)）")
                }
                self.syncHUDVisibility()
            }
        }
    }

    private func wireLANTransportCallbacks() {
        let worker = self.pipeline
        let injector = self.macInputInjector

        lanTransport.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lanConnectionState = newState
                self.windowsPairingCode = self.lanTransport.currentPairingCode
                self.recomputeUnifiedConnectionState()
            }
        }

        lanTransport.onDiagnosticLog = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.appendLog(.lan, message)
            }
        }

        lanTransport.onPacketSent = { reportID in
            worker.recordPacketSent(reportID)
        }

        lanTransport.onConnectedPeersChanged = { [weak self] peers in
            Task { @MainActor [weak self] in
                guard let self, !self.isSimulatedMode else { return }
                self.lanPeers = peers
                self.windowsPairingCode = self.lanTransport.currentPairingCode
                self.handleUnifiedPeersChanged()
            }
        }

        lanTransport.onRemoteReturnEdge = { [weak self] deviceID, edge, normalizedRatio in
            Task { @MainActor [weak self] in
                guard let self, self.isCapturing, self.settings.enableEdgeTransition else { return }
                let action = self.displayRouter.handleRemoteEdgeReturn(
                    deviceID: deviceID,
                    edge: edge,
                    normalizedRatio: normalizedRatio
                )
                switch action {
                case .returnToMac(let macX, let macY):
                    self.activeNormalizedShadowCursor = nil
                    self.inputCapture.exitCaptureWarpingCursor(
                        to: CGPoint(x: macX, y: macY),
                        reason: .edgeTransition
                    )
                case .switchDevice(let nextDeviceID, _, _):
                    self.selectPrimaryDevice(nextDeviceID)
                    if self.transportKind(for: nextDeviceID) == .lan {
                        let nextEdge = self.placement(for: nextDeviceID).edge.opposite
                        self.lanTransport.sendEnterEdge(
                            deviceID: nextDeviceID,
                            edge: nextEdge,
                            normalizedRatio: normalizedRatio
                        )
                    }
                    self.syncNormalizedShadowCursor()
                case .enterDevice, .none:
                    break
                }
            }
        }

        lanTransport.onRemoteInputEvent = { [weak self] deviceID, frame in
            switch frame {
            case .keyboard(let report):
                injector.injectKeyboard(report)
            case .pointer(let report):
                injector.injectPointer(report)
            case .pointerHighRes(let buttons, let dx, let dy, let wheelV, let wheelH, let flags):
                injector.injectPointerHighRes(
                    buttons: buttons,
                    dx: dx,
                    dy: dy,
                    wheelV: wheelV,
                    wheelH: wheelH,
                    flags: flags
                )
            case .releaseAll:
                injector.releaseAll()
            case .enterEdge(let edge, let normalizedRatio, _):
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let ratio = min(max(Double(normalizedRatio), 0.0), 1.0)
                    let action = self.displayRouter.handleRemoteEdgeReturn(
                        deviceID: deviceID,
                        edge: edge,
                        normalizedRatio: ratio
                    )
                    if case .returnToMac(let macX, let macY) = action {
                        injector.warpCursor(to: CGPoint(x: macX, y: macY))
                    } else {
                        let rect = self.displayRouter.macScreenRect
                        let targetPoint: CGPoint
                        switch edge {
                        case .left:
                            targetPoint = CGPoint(x: rect.minX + 6.0, y: rect.minY + ratio * rect.height)
                        case .right:
                            targetPoint = CGPoint(x: rect.maxX - 6.0, y: rect.minY + ratio * rect.height)
                        case .top:
                            targetPoint = CGPoint(x: rect.minX + ratio * rect.width, y: rect.minY + 6.0)
                        case .bottom:
                            targetPoint = CGPoint(x: rect.minX + ratio * rect.width, y: rect.maxY - 6.0)
                        }
                        injector.warpCursor(to: targetPoint)
                    }
                }
            default:
                break
            }
        }

        lanTransport.onRemoteClipboardReceived = { [weak self] _, text, pngData in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let pb = NSPasteboard.general
                if let text, !text.isEmpty {
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                    self.appendLog(.lan, "已从 Windows 同步剪贴板文本（\(text.count) 字符）")
                } else if let pngData, !pngData.isEmpty {
                    pb.clearContents()
                    pb.setData(pngData, forType: .png)
                    let kb = max(1, pngData.count / 1024)
                    self.appendLog(.lan, "已从 Windows 同步剪贴板图片（\(kb) KB）")
                }
            }
        }

        lanTransport.onRemoteFileReceived = { [weak self] _, savedURL in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let filename = savedURL.lastPathComponent
                self.transferStatus = .completed(title: filename)
                self.lastStatusMessage = "已接收来自 Windows 的文件：\(filename)"
                self.appendLog(.lan, "已接收 Windows 文件并保存：\(filename)")
            }
        }
    }

    private func wireTransportCallbacks(for transport: HIDTransport) {
        transport.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                self?.handleTransportStateChanged(newState)
            }
        }

        transport.onDiagnosticLog = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.appendLog(.bluetooth, message)
            }
        }

        let worker = self.pipeline
        transport.onPacketSent = { reportID in
            worker.recordPacketSent(reportID)
        }
    }

    private func clearTransportCallbacks(for transport: HIDTransport) {
        transport.onStateChanged = nil
        transport.onDiagnosticLog = nil
        transport.onPacketSent = nil
    }

    private func handleTransportStateChanged(_ newState: TransportConnectionState) {
        let wasConnected = connectionState.isConnected
        bleConnectionState = newState
        if isSimulatedMode {
            connectionState = newState
        } else {
            recomputeUnifiedConnectionState()
        }
        refreshPermissions()

        switch newState {
        case .idle:
            if connectedPeers.isEmpty {
                isMouseChannelReady = false
                isKeyboardChannelReady = false
                if wasConnected && isCapturing {
                    stopCapture(reason: .deviceDisconnected)
                }
            }
        case .advertising:
            if connectedPeers.isEmpty {
                isMouseChannelReady = false
                isKeyboardChannelReady = false
                if wasConnected && isCapturing {
                    stopCapture(reason: .deviceDisconnected)
                }
                if wasConnected {
                    let deviceLabel = resolvedPrimaryDeviceID
                        .flatMap { id in settings.savedDevices.first(where: { $0.id == id })?.alias }
                        ?? "蓝牙设备"
                    lastStatusMessage = "\(deviceLabel) 已断开，正在重新广播「\(hostBluetoothName)」"
                    appendLog(.bluetooth, "\(deviceLabel) 已断开 BLE 键鼠连接")
                }
            }
        case .connecting(let name):
            lastStatusMessage = "正在与 \(name) 建立蓝牙 HID 通道..."
        case .connected(let device):
            if isSimulatedMode {
                isMouseChannelReady = true
                isKeyboardChannelReady = true
            } else {
                let channels = bleTransport.subscribedChannels
                isMouseChannelReady = channels.mouse
                isKeyboardChannelReady = channels.keyboard
            }
            settings.lastConnectedDeviceAddress = device.address
            let displayLabel = isSimulatedMode
                ? device.name
                : (settings.savedDevices.first(where: { $0.id == device.id })?.alias ?? device.name)
            lastStatusMessage = "已连接到 \(displayLabel)，可点击「开始接管控制」或按 \(settings.toggleHotkey.displayString)"
            appendLog(.bluetooth, "蓝牙 HID 连接成功：\(displayLabel)")
            pairedDevices = activeTransport.pairedDevices()
            if isCapturing {
                syncHUDVisibility()
            }
        case .error(let message):
            if connectedPeers.isEmpty {
                isMouseChannelReady = false
                isKeyboardChannelReady = false
                if isCapturing {
                    stopCapture(reason: .deviceDisconnected)
                }
            }
            lastStatusMessage = message
            appendLog(.bluetooth, "连接错误：\(message)")
        }
    }

    private func syncHUDVisibility() {
        if isCapturing && settings.showFloatingHUD {
            hudController.show(
                deviceName: activeTargetSummary,
                hotkey: settings.toggleHotkey,
                switchDeviceHotkey: connectedPeers.count >= 2 ? settings.switchDeviceHotkey : nil,
                enableTripleEsc: settings.enableTripleEscExit,
                isSimulated: isSimulatedMode
            )
        } else {
            hudController.hide()
        }
    }

    private func applySettingsChange(old: BTScreenSettings, new: BTScreenSettings) {
        pipeline.updateSettings(new)
        shadowTrackpadProcessor.updateSettings(new)

        if old.phoneScrollDirection != new.phoneScrollDirection {
            appendLog(.capture, "手机上下滑动方向已切换为：\(new.phoneScrollDirection.displayName)")
        }

        if old.toggleHotkey != new.toggleHotkey || old.enableTripleEscExit != new.enableTripleEscExit {
            inputCapture.updateHotkey(new.toggleHotkey, enableTripleEsc: new.enableTripleEscExit)
        }

        if old.switchDeviceHotkey != new.switchDeviceHotkey {
            inputCapture.updateSwitchDeviceHotkey(new.switchDeviceHotkey)
        }

        if old.lockLocalCursorWhileCapturing != new.lockLocalCursorWhileCapturing {
            inputCapture.updateLockCursor(new.lockLocalCursorWhileCapturing)
        }

        if old.advertisedDeviceName != new.advertisedDeviceName {
            classicTransport.updateDeviceName(new.advertisedDeviceName)
            bleTransport.updateDeviceName(new.advertisedDeviceName)
        }

        if old.keepAdvertisingWhenConnected != new.keepAdvertisingWhenConnected {
            bleTransport.setKeepAdvertisingWhenConnected(new.keepAdvertisingWhenConnected)
        }

        if old.enableWindowsLANServer != new.enableWindowsLANServer {
            if new.enableWindowsLANServer {
                startWindowsLANServerIfEnabled()
            } else {
                lanTransport.stopAdvertising()
                appendLog(.lan, "已停止 Windows 局域网助手监听")
            }
        }

        if old.enableCmdTabDeviceApps != new.enableCmdTabDeviceApps
            || old.primaryDeviceID != new.primaryDeviceID
            || old.savedDevices != new.savedDevices {
            syncActiveTargetPipelineAndInputCapture()
        }

        if old.forceOfflineShortcutTemplate != new.forceOfflineShortcutTemplate {
            offlineShortcutFlagBox.set(new.forceOfflineShortcutTemplate)
        }

        if old.transferPort != new.transferPort || old.transferPairKey != new.transferPairKey {
            transferServer.updateConfig(port: new.transferPort, pairKey: new.transferPairKey)
        }

        if old.savedDevices != new.savedDevices || old.enableCmdTabDeviceApps != new.enableCmdTabDeviceApps {
            reconfigureDisplayRouterAndStubs()
        }

        let oldSelection = Self.makeTargetSelection(from: old)
        let newSelection = Self.makeTargetSelection(from: new)
        if oldSelection != newSelection {
            activeTransport.updateTargetSelection(newSelection)
            lanTransport.updateTargetSelection(newSelection)
        }

        if old.updateChannel != new.updateChannel {
            appendLog(.update, "更新途径已切换为：\(new.updateChannel.displayName)")
            switch updateStatus {
            case .upToDate, .updateAvailable, .failed:
                updateStatus = .idle
            case .idle, .checking, .downloading, .verifying, .readyToInstall, .installing:
                break
            }
        }

        if old.showFloatingHUD != new.showFloatingHUD
            || old.toggleHotkey != new.toggleHotkey
            || old.switchDeviceHotkey != new.switchDeviceHotkey
            || old.enableTripleEscExit != new.enableTripleEscExit
            || old.primaryDeviceID != new.primaryDeviceID
            || old.multiDeviceRoutingMode != new.multiDeviceRoutingMode
            || old.savedDevices != new.savedDevices
        {
            syncHUDVisibility()
        }
    }

    private func observeSystemLifecycle() {
        let wsCenter = NSWorkspace.shared.notificationCenter

        let sleepToken = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isCapturing else { return }
                self.stopCapture(reason: .systemSleepOrLock)
            }
        }
        lifecycleObservers.addWorkspace(sleepToken)

        let screenSleepToken = wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isCapturing else { return }
                self.stopCapture(reason: .systemSleepOrLock)
            }
        }
        lifecycleObservers.addWorkspace(screenSleepToken)

        let wakeToken = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshPermissions()
                self.refreshMacScrollDirection()
                if !self.isSimulatedMode && (self.settings.autoAdvertiseOnLaunch || self.isAdvertising || self.connectionState.isConnected) {
                    self.bleTransport.handleSystemWake(savedPeerIDs: self.savedBLEDeviceIDs)
                    self.appendLog(.bluetooth, "系统唤醒：正在刷新蓝牙广播并尝试重连历史设备")
                }
            }
        }
        lifecycleObservers.addWorkspace(wakeToken)

        let activeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissions()
                self?.refreshMacScrollDirection()
            }
        }
        lifecycleObservers.addApp(activeToken)

        let screenChangeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconfigureDisplayRouterAndStubs()
            }
        }
        lifecycleObservers.addApp(screenChangeToken)

        let lockToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isCapturing else { return }
                self.stopCapture(reason: .systemSleepOrLock)
            }
        }
        lifecycleObservers.addDistributed(lockToken)

        let scrollDirToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("SwipeScrollDirectionDidChangeNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMacScrollDirection()
            }
        }
        lifecycleObservers.addDistributed(scrollDirToken)
    }

    private func appendLog(_ category: DiagnosticEntry.Category, _ message: String) {
        let entry = DiagnosticEntry(category: category, message: message)
        diagnosticLogs.append(entry)
        if diagnosticLogs.count > Self.maxDiagnosticEntries {
            diagnosticLogs.removeFirst(diagnosticLogs.count - Self.maxDiagnosticEntries)
        }
    }

    // MARK: - Local-Only Persistence

    private static func loadSettings() -> BTScreenSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsStorageKey),
              var decoded = try? JSONDecoder().decode(BTScreenSettings.self, from: data)
        else {
            UserDefaults.standard.set(true, forKey: speedCalibrationV2Key)
            return .default
        }
        if !UserDefaults.standard.bool(forKey: speedCalibrationV2Key) {
            decoded.pointerSensitivity = 1.0
            decoded.scrollSensitivity = 1.0
            UserDefaults.standard.set(true, forKey: speedCalibrationV2Key)
            if let migratedData = try? JSONEncoder().encode(decoded) {
                UserDefaults.standard.set(migratedData, forKey: settingsStorageKey)
            }
        }
        return decoded
    }

    private func persistSettings(_ settings: BTScreenSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsStorageKey)
        }
    }
}
