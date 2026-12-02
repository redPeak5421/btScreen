import AppKit
import Combine
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import BTScreenCore
import BTScreenBluetooth
import BTScreenInput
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
}

// MARK: - Privacy-Safe Diagnostic Log Entry

public struct DiagnosticEntry: Identifiable, Equatable {
    public enum Category: String {
        case bluetooth = "蓝牙"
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

/// Owns `HIDReportEncoder`, active `HIDTransport` dispatch, and throttled packet counter batching
/// exclusively on a single `.userInteractive` serial queue so `CGEventTap` never blocks and
/// `@MainActor` isolation stays 100% clean.
private final class HIDPipelineWorker: @unchecked Sendable {
    private static let minKeyboardFrameSpacingSeconds: TimeInterval = 0.028
    private static let minCommandChordHoldSeconds: TimeInterval = 0.045

    enum KeystrokeLaunchMode: Sendable {
        case directInput
        case safariAddressBar
    }

    private let queue = DispatchQueue(label: "com.btscreen.hid.pipeline", qos: .userInteractive)
    private let encoder: HIDReportEncoder
    private var transport: HIDTransport
    private let isDescriptorFreshProvider: @Sendable () -> Bool

    private var nextKeyboardSendUptime: TimeInterval = 0
    private var lastQueuedKeyboardReport: KeyboardReport = .empty
    private var keyboardGeneration: UInt64 = 0

    private var pendingKeyboardPackets: Int = 0
    private var pendingPointerPackets: Int = 0
    private var flushScheduled: Bool = false
    private var onTelemetryBatch: ((Int, Int) -> Void)?
    private var onCrossDevicePasteRequested: (() -> Void)?

    init(
        settings: BTScreenSettings,
        transport: HIDTransport,
        isDescriptorFreshProvider: @escaping @Sendable () -> Bool
    ) {
        self.encoder = HIDReportEncoder(settings: settings)
        self.transport = transport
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

    func setTransport(_ newTransport: HIDTransport) {
        queue.async { [weak self] in
            self?.transport = newTransport
        }
    }

    func updateSettings(_ settings: BTScreenSettings) {
        queue.async { [weak self] in
            self?.encoder.updateSettings(settings)
        }
    }

    func enqueueInputEvent(_ event: CapturedInputEvent) {
        queue.async { [weak self] in
            guard let self else { return }
            let frames = self.encoder.processEvent(event)
            for frame in frames {
                switch frame {
                case .keyboard(let report):
                    self.sendKeyboardReportPacedLocked(report)
                case .pointer(let report):
                    self.transport.sendPointerReport(report)
                case .consumer(let report):
                    self.transport.sendConsumerReport(report)
                case .macro(let macro):
                    self.executeShortcutMacroLocked(macro)
                }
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
            transport.sendKeyboardReport(report)
        } else {
            let delay = nextKeyboardSendUptime - now
            nextKeyboardSendUptime += spacingAfterThisFrame
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.transport.sendKeyboardReport(report)
            }
        }
    }

    private func executeShortcutMacroLocked(_ macro: HIDShortcutMacro) {
        let freshConsumer = isDescriptorFreshProvider()
        let gen = keyboardGeneration

        switch macro {
        case .home:
            // Per Apple's Accessory Design Guidelines for Apple Devices (HID Consumer Page 0x0C),
            // Apple's official iOS/iPadOS Home Button usage is `0x0040` (`Menu`, Bit 1 = `[0x02, 0x00]`),
            // NOT `0x0223` (`AC Home`, which is Android/Windows browser home and ignored by SpringBoard)!
            transport.sendConsumerReport(.menu)
            queue.asyncAfter(deadline: .now() + .milliseconds(65)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.transport.sendConsumerReport(.empty)
            }
            if !freshConsumer {
                scheduleHumanChord(modifiers: .leftGUI, keycode: 0x0B)
            }

        case .screenshot:
            // Consumer Snapshot (0x0065) triggers iPhone SpringBoard Screenshot even with Full Keyboard Access OFF!
            transport.sendConsumerReport(.snapshot)
            queue.asyncAfter(deadline: .now() + .milliseconds(55)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.transport.sendConsumerReport(.empty)
            }
            if !freshConsumer {
                scheduleHumanChord(modifiers: [.leftGUI, .leftShift], keycode: 0x20)
            }

        case .screenshotMarkup:
            transport.sendConsumerReport(.snapshot)
            queue.asyncAfter(deadline: .now() + .milliseconds(55)) { [weak self] in
                guard let self, self.keyboardGeneration == gen else { return }
                self.transport.sendConsumerReport(.empty)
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

    private func scheduleHumanChord(modifiers: HIDModifiers, keycode: UInt8) {
        let gen = keyboardGeneration
        let modOnly = KeyboardReport(modifiers: modifiers, keycodes: [])
        let modAndKey = KeyboardReport(modifiers: modifiers, keycodes: [keycode])
        nextKeyboardSendUptime = max(nextKeyboardSendUptime, ProcessInfo.processInfo.systemUptime) + 0.145
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
            guard let self, self.keyboardGeneration == gen else { return }
            self.transport.sendKeyboardReport(modOnly)
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self, self.keyboardGeneration == gen else { return }
            self.transport.sendKeyboardReport(modAndKey)
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(105)) { [weak self] in
            guard let self, self.keyboardGeneration == gen else { return }
            self.transport.sendKeyboardReport(modOnly)
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(130)) { [weak self] in
            guard let self, self.keyboardGeneration == gen else { return }
            self.transport.sendKeyboardReport(.empty)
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
            self.transport.sendConsumerReport(report)
            self.queue.asyncAfter(deadline: .now() + .milliseconds(durationMs)) { [weak self] in
                self?.transport.sendConsumerReport(.empty)
            }
        }
    }

    func sendPointerButtonPulse(_ button: HIDMouseButtons, durationMs: Int = 70) {
        queue.async { [weak self] in
            guard let self else { return }
            self.transport.sendPointerReport(PointerReport(buttons: button))
            self.queue.asyncAfter(deadline: .now() + .milliseconds(durationMs)) { [weak self] in
                self?.transport.sendPointerReport(.empty)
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
                    self.transport.sendKeyboardReport(report)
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
            if !report.modifiers.isEmpty {
                // Establish modifier byte on iOS one BLE frame BEFORE pressing the key usage.
                let modOnly = KeyboardReport(modifiers: report.modifiers, keycodes: [])
                self.transport.sendKeyboardReport(modOnly)
                self.queue.asyncAfter(deadline: .now() + .milliseconds(22)) { [weak self] in
                    self?.transport.sendKeyboardReport(report)
                }
                self.queue.asyncAfter(deadline: .now() + .milliseconds(22 + durationMs)) { [weak self] in
                    self?.transport.sendKeyboardReport(modOnly)
                }
                self.queue.asyncAfter(deadline: .now() + .milliseconds(40 + durationMs)) { [weak self] in
                    self?.transport.sendKeyboardReport(.empty)
                }
            } else {
                self.transport.sendKeyboardReport(report)
                self.queue.asyncAfter(deadline: .now() + .milliseconds(durationMs)) { [weak self] in
                    self?.transport.sendKeyboardReport(.empty)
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
                self?.transport.sendPointerReport(PointerReport(dx: dx, dy: dy))
            }
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(steps * 18 + 20)) { [weak self] in
            self?.transport.sendPointerReport(.empty)
        }
    }

    func releaseAllAsync() {
        queue.async { [weak self] in
            guard let self else { return }
            self.keyboardGeneration &+= 1
            self.nextKeyboardSendUptime = 0
            self.lastQueuedKeyboardReport = .empty
            let (kb, ptr, consumer) = self.encoder.releaseAll()
            self.transport.sendKeyboardReport(kb)
            self.transport.sendPointerReport(ptr)
            self.transport.sendConsumerReport(consumer)
            self.transport.releaseAll()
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
            keyboardGeneration &+= 1
            nextKeyboardSendUptime = 0
            lastQueuedKeyboardReport = .empty
            let (kb, ptr, consumer) = self.encoder.releaseAll()
            self.transport.sendKeyboardReport(kb)
            self.transport.sendPointerReport(ptr)
            self.transport.sendConsumerReport(consumer)
            self.transport.releaseAll()
        }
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
    @Published public private(set) var activeNormalizedShadowCursor: CGPoint? = nil
    @Published public private(set) var liveMacNormalizedCursor: CGPoint? = nil
    @Published public private(set) var updateStatus: SoftwareUpdateStatus = .idle
    @Published public var requestedSidebarSection: SidebarSection? = nil

    // Core subsystems
    private let classicTransport: ClassicBluetoothHIDTransport
    private let bleTransport: BLEHIDPeripheralTransport
    private let simulatedTransport: SimulatedHIDTransport
    private var activeTransport: HIDTransport
    private let pipeline: HIDPipelineWorker
    private let inputCapture: MacInputCaptureEngine
    private let permissionsManager: PermissionsManager
    private let hudController: CaptureHUDController
    private let displayRouter: VirtualDisplayRouter
    private let deviceStubManager: DeviceStubManager
    private let edgeDropOverlay: EdgeDropOverlayController
    private let transferServer: LocalTransferServer
    private let shortcutProvisioner: ShortcutProvisioner
    private let offlineShortcutFlagBox: OfflineShortcutFlagBox
    private let releaseUpdater: GitHubReleaseUpdater

    private var currentEdgeDragHit: EdgeDragHoverHit? = nil
    private var hasBootstrapped = false
    private var permissionPollTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    public init() {
        var loadedSettings = Self.loadSettings()
        if loadedSettings.transferPairKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            loadedSettings.transferPairKey = BTScreenSettings.generateRandomPairKey()
            if let encoded = try? JSONEncoder().encode(loadedSettings) {
                UserDefaults.standard.set(encoded, forKey: Self.settingsStorageKey)
            }
        }
        let classic = ClassicBluetoothHIDTransport(deviceName: loadedSettings.advertisedDeviceName)
        // macOS bluetoothd owns Classic HID PSMs as host, so iPhone connections use BLE HID-over-GATT.
        let ble = BLEHIDPeripheralTransport(deviceName: loadedSettings.advertisedDeviceName)
        let simulated = SimulatedHIDTransport()
        let transfer = LocalTransferServer(
            port: loadedSettings.transferPort,
            pairKey: loadedSettings.transferPairKey
        )

        self.settings = loadedSettings
        self.classicTransport = classic
        self.bleTransport = ble
        self.simulatedTransport = simulated
        self.activeTransport = ble
        self.pipeline = HIDPipelineWorker(
            settings: loadedSettings,
            transport: ble,
            isDescriptorFreshProvider: { ble.isDescriptorFresh }
        )
        self.inputCapture = MacInputCaptureEngine(
            lockCursorWhileCapturing: loadedSettings.lockLocalCursorWhileCapturing
        )
        self.permissionsManager = PermissionsManager()
        self.hudController = CaptureHUDController()
        self.displayRouter = VirtualDisplayRouter()
        self.deviceStubManager = DeviceStubManager()
        self.edgeDropOverlay = EdgeDropOverlayController()
        self.transferServer = transfer
        self.shortcutProvisioner = ShortcutProvisioner()
        self.offlineShortcutFlagBox = OfflineShortcutFlagBox(loadedSettings.forceOfflineShortcutTemplate)
        self.releaseUpdater = GitHubReleaseUpdater()

        inputCapture.updateSwitchDeviceHotkey(loadedSettings.switchDeviceHotkey)
        inputCapture.updateCmdTabPassThrough(loadedSettings.enableCmdTabDeviceApps)
        ble.setKeepAdvertisingWhenConnected(loadedSettings.keepAdvertisingWhenConnected)
        ble.updateTargetSelection(Self.makeTargetSelection(from: loadedSettings))

        wirePipelineTelemetry()
        wireInputCaptureCallbacks()
        wireMultiScreenAndTransferSubsystems()
        wireTransportCallbacks(for: ble)
        ble.onSubscribedChannelsChanged = { [weak self] channels in
            Task { @MainActor [weak self] in
                guard let self, !self.isSimulatedMode else { return }
                self.isMouseChannelReady = channels.mouse
                self.isKeyboardChannelReady = channels.keyboard
            }
        }
        ble.onConnectedPeersChanged = { [weak self] peers in
            Task { @MainActor [weak self] in
                guard let self, !self.isSimulatedMode else { return }
                self.handleConnectedPeersChanged(peers)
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

    public var activePrimaryAlias: String {
        if let primaryID = resolvedPrimaryDeviceID,
           let saved = settings.savedDevices.first(where: { $0.id == primaryID }) {
            return saved.alias
        }
        if let firstPeer = connectedPeers.first {
            return "iPhone (\(firstPeer.shortCode))"
        }
        return "iPhone"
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
            let alias = saved?.alias ?? "iPhone (\(shortCode))"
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
                lastConnectedAt: peer?.connectedAt ?? saved?.lastConnectedAt ?? .distantPast
            )
        }

        return entries.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            if lhs.isConnected && lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
            return lhs.lastConnectedAt > rhs.lastConnectedAt
        }
    }

    public var canStartCapture: Bool {
        connectionState.isConnected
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
        edgeDropOverlay.hide()
        deviceStubManager.shutdownAll()
        transferServer.stop()
        if isCapturing {
            inputCapture.setCapturing(false, reason: .userButton)
            isCapturing = false
        }
        hudController.hide()
        pipeline.releaseAllSync()
        inputCapture.stopMonitoring()
        isMonitoringInput = false
        activeTransport.stopAdvertising()

        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()

        for token in appObservers {
            NotificationCenter.default.removeObserver(token)
        }
        appObservers.removeAll()

        for token in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(token)
        }
        distributedObservers.removeAll()
    }

    // MARK: - Transport & Connection Actions

    public func startAdvertising() {
        do {
            try activeTransport.startAdvertising()
            lastStatusMessage = isSimulatedMode
                ? "模拟模式：正在广播虚拟蓝牙键鼠，即将自动连接演示设备"
                : "已开启蓝牙广播，请在手机「设置 › 蓝牙」最底部点击「\(hostBluetoothName)」（或「btScreen」）连接"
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
        activeTransport.stopAdvertising()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.startAdvertising()
        }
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
        activeTransport.disconnect()
        lastStatusMessage = "已断开蓝牙连接"
        appendLog(.bluetooth, "手动断开蓝牙连接")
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
        pipeline.setTransport(nextTransport)

        wireTransportCallbacks(for: nextTransport)
        connectionState = nextTransport.state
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

    // MARK: - Capture Control

    public func toggleCapture() {
        if isCapturing {
            stopCapture(reason: .userButton)
        } else {
            startCapture()
        }
    }

    public func startCapture() {
        guard connectionState.isConnected else {
            lastStatusMessage = "请先通过蓝牙连接 iPhone，再开始接管控制"
            appendLog(.capture, "无法开始接管：尚未连接目标设备")
            return
        }

        refreshPermissions()

        if !isMonitoringInput {
            startInputMonitoringIfPossible()
        }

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
            appendLog(.capture, "停止接管控制（\(reason.rawValue)）")
        }
    }

    // MARK: - Quick iOS Actions

    public func sendIOSQuickAction(_ action: IOSQuickAction) {
        guard connectionState.isConnected || action == .releaseAll else {
            lastStatusMessage = "请先连接 iPhone 后再发送快捷指令"
            return
        }

        switch action {
        case .home:
            pipeline.enqueueInputEvent(.keyDown(macKeyCode: 0x04, modifiers: .leftGUI))
            pipeline.enqueueInputEvent(.keyUp(macKeyCode: 0x04, modifiers: []))
            lastStatusMessage = "已发送：返回主屏"
            appendLog(.capture, "发送快捷操作：Home 主屏")

        case .toggleSoftKeyboard:
            pipeline.sendConsumerPulse(ConsumerReport(bitmask: ConsumerReport.alKeyboardLayout.bitmask | ConsumerReport.eject.bitmask))
            lastStatusMessage = "已发送：切换 iPhone 屏幕软键盘"
            appendLog(.capture, "发送快捷操作：唤起/收起软键盘")

        case .spotlight:
            pipeline.enqueueInputEvent(.keyDown(macKeyCode: 0x76, modifiers: []))
            pipeline.enqueueInputEvent(.keyUp(macKeyCode: 0x76, modifiers: []))
            lastStatusMessage = "已发送：打开 Spotlight 搜索 (⌘Space)"
            appendLog(.capture, "发送快捷操作：Spotlight 搜索")

        case .screenshot:
            pipeline.enqueueInputEvent(.keyDown(macKeyCode: 0x69, modifiers: []))
            pipeline.enqueueInputEvent(.keyUp(macKeyCode: 0x69, modifiers: []))
            lastStatusMessage = "已发送：iPhone 截屏"
            appendLog(.capture, "发送快捷操作：iPhone 截屏")

        case .releaseAll:
            pipeline.releaseAllAsync()
            lastStatusMessage = "已强制释放全部按键与鼠标状态"
            appendLog(.capture, "执行紧急释放全部按键状态")
        }
    }

    // MARK: - Permissions Management

    public func refreshPermissions() {
        let snapshot = permissionsManager.currentSnapshot()
        permissions = snapshot
        if !isMonitoringInput && snapshot.accessibility == .granted {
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
        let includePre = settings.includePrereleaseUpdates
        let updater = self.releaseUpdater

        if userInitiated {
            updateStatus = .checking
            appendLog(.update, "正在检查 GitHub Releases 最新版本（\(repo)）…")
        }

        updateTask = Task { @MainActor [weak self] in
            do {
                let outcome = try await updater.checkForUpdates(
                    repository: repo,
                    currentVersionString: currentVersion,
                    includePrereleases: includePre
                )
                guard let self, !Task.isCancelled else { return }
                let now = Date()
                self.settings.lastUpdateCheckTimestamp = now

                switch outcome {
                case .upToDate(let curVer, let note):
                    if userInitiated {
                        self.updateStatus = .upToDate(currentVersion: curVer.description, checkedAt: now, note: note)
                        self.lastStatusMessage = "当前 btScreen v\(curVer.description) 已是最新版本"
                        self.appendLog(.update, "检查完成：当前已是最新版本 v\(curVer.description)")
                    } else if case .checking = self.updateStatus {
                        self.updateStatus = .upToDate(currentVersion: curVer.description, checkedAt: now, note: note)
                    }

                case .updateAvailable(let candidate):
                    if !userInitiated, self.settings.skippedUpdateVersion == candidate.version.description {
                        return
                    }
                    self.updateStatus = .updateAvailable(candidate)
                    self.lastStatusMessage = "发现新版本 btScreen v\(candidate.version.description)，可在「版本与更新」一键升级"
                    self.appendLog(.update, "发现新版本：\(candidate.tagName)（\(candidate.title)）")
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
        let removedAlias = settings.savedDevices.first(where: { $0.id == deviceID })?.alias ?? deviceID
        settings.savedDevices.removeAll { $0.id == deviceID }
        if settings.primaryDeviceID == deviceID {
            settings.primaryDeviceID = connectedPeers.first(where: { $0.id != deviceID })?.id
                ?? settings.savedDevices.first?.id
        }
        appendLog(.bluetooth, "已从设备列表中移除：\(removedAlias)")
    }

    public func advertiseForAdditionalDevice() {
        guard !isSimulatedMode else { return }
        if !settings.keepAdvertisingWhenConnected {
            settings.keepAdvertisingWhenConnected = true
        }
        bleTransport.advertiseForAdditionalDevice()
        lastStatusMessage = "已开启新设备接入广播：请在另一台 iPhone/iPad「设置 → 蓝牙」中点击「\(hostBluetoothName)」"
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
            fileEndpointURL: transferServer.endpointURLString(for: .fileDrop, useIPAddress: true),
            clipEndpointURL: transferServer.endpointURLString(for: .clipboardPaste, useIPAddress: true),
            setupPageURL: transferServer.setupPageURLString(useIPAddress: true),
            targetDeviceName: activePrimaryAlias,
            isConnected: connectionState.isConnected
        )
    }

    public func updateDevicePlacement(_ deviceID: String, placement: DeviceScreenPlacement) {
        if let idx = settings.savedDevices.firstIndex(where: { $0.id == deviceID }) {
            settings.savedDevices[idx].placement = placement
        } else {
            let entryAlias = deviceListEntries.first(where: { $0.id == deviceID })?.alias ?? "iPhone"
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
        appendLog(.system, "已更新设备屏幕排列位置：\(placement.edge.displayName)")
    }

    public func dropFiles(_ fileURLs: [URL], targetDeviceID: String? = nil) {
        guard !fileURLs.isEmpty else { return }
        if let targetDeviceID, settings.primaryDeviceID != targetDeviceID {
            selectPrimaryDevice(targetDeviceID)
        }
        do {
            let staged = try transferServer.stageFiles(fileURLs)
            let mb = Double(staged.totalBytes) / (1024.0 * 1024.0)
            let sizeLabel = mb >= 1.0 ? String(format: "%.1f MB", mb) : String(format: "%.0f KB", max(1, Double(staged.totalBytes) / 1024.0))
            appendLog(.system, "已装载待投送文件（\(fileURLs.count) 项，共 \(sizeLabel)）")
            if connectionState.isConnected {
                pipeline.sendPointerButtonPulse(.button4, durationMs: 75)
                lastStatusMessage = "已触发无感投送：\(staged.title)（\(sizeLabel)）"
            } else {
                lastStatusMessage = "文件已就绪：请连接手机或访问安装页拉取"
            }
        } catch {
            let msg = error.localizedDescription
            transferStatus = .failed(message: msg)
            lastStatusMessage = msg
            appendLog(.system, "装载文件失败：\(msg)")
        }
    }

    public func pickAndSendFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择要投送到手机的文件或文件夹"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            dropFiles(panel.urls)
        }
    }

    public func triggerCrossDevicePaste() {
        do {
            let staged = try transferServer.stageCurrentPasteboard()
            appendLog(.capture, "已装载跨机剪贴板同步载荷（\(staged.title)）")
            guard connectionState.isConnected else {
                lastStatusMessage = "剪贴板载荷已就绪，连接手机后即可同步粘贴"
                return
            }
            // Pulse HID Mouse Button 5 to invoke iPhone's `btScreen跨机粘贴` Shortcut, then auto-send ⌘+V!
            pipeline.sendPointerButtonPulse(.button5, durationMs: 70)
            lastStatusMessage = "正在同步 Mac 剪贴板并粘贴至 \(activePrimaryAlias)..."
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(420))
                guard let self, self.connectionState.isConnected else { return }
                self.pipeline.sendKeyboardPulse(
                    KeyboardReport(modifiers: .leftGUI, keycodes: [0x19]), // 0x19 = HID 'v'
                    durationMs: 55
                )
            }
        } catch {
            let msg = error.localizedDescription
            transferStatus = .failed(message: msg)
            lastStatusMessage = msg
            appendLog(.system, "剪贴板同步提示：\(msg)")
        }
    }

    public func pushShortcutViaAirDrop(isFileDrop: Bool) {
        let kind: ShortcutKind = isFileDrop ? .fileDrop : .clipboardPaste
        _ = try? transferServer.startIfNeeded()
        let endpointURL = transferServer.endpointURLString(for: kind, useIPAddress: true)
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
                let ok = ShortcutProvisioner.shareViaAirDrop(fileURLs: [fileURL])
                self.lastStatusMessage = ok
                    ? "已动态签名（免填地址）并拉起 AirDrop：在手机点「添加快捷指令」即可"
                    : "已生成签名快捷指令：\(fileURL.lastPathComponent)"
                self.appendLog(.system, "已动态签名并下发快捷指令：\(kind.shortcutDisplayName)")

            case .bundledSignedTemplate(let fileURL, _, _):
                let ok = ShortcutProvisioner.shareViaAirDrop(fileURLs: [fileURL])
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
        let setupURL = transferServer.setupPageURLString(useIPAddress: true)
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
        let endpointURL = transferServer.endpointURLString(for: kind, useIPAddress: true)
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

    private func handleConnectedPeersChanged(_ peers: [ConnectedHIDPeer]) {
        connectedPeers = peers
        if peers.isEmpty {
            activeNormalizedShadowCursor = nil
            reconfigureDisplayRouterAndStubs()
            return
        }

        var updatedSaved = settings.savedDevices
        var didMutateSaved = false
        let now = Date()
        let defaultEdges: [ScreenEdge] = [.right, .left, .bottom, .top]

        for peer in peers {
            if let idx = updatedSaved.firstIndex(where: { $0.id == peer.id }) {
                if abs(updatedSaved[idx].lastConnectedAt.timeIntervalSince(now)) > 5 {
                    updatedSaved[idx].lastConnectedAt = now
                    didMutateSaved = true
                }
            } else {
                let nextIndex = updatedSaved.count + 1
                let defaultAlias = "iPhone \(nextIndex) (\(peer.shortCode))"
                let autoEdge = defaultEdges[(nextIndex - 1) % defaultEdges.count]
                updatedSaved.append(
                    SavedDeviceRecord(
                        id: peer.id,
                        alias: defaultAlias,
                        syncEnabled: true,
                        lastConnectedAt: now,
                        placement: DeviceScreenPlacement(edge: autoEdge, offsetRatio: 0.5)
                    )
                )
                didMutateSaved = true
                appendLog(.bluetooth, "已自动记录新设备：\(defaultAlias)（默认停靠屏幕\(autoEdge.displayName)）")
            }
        }

        if didMutateSaved {
            settings.savedDevices = updatedSaved
        }
        if settings.primaryDeviceID == nil, let firstPeer = peers.first {
            settings.primaryDeviceID = firstPeer.id
        }
        activeTransport.updateTargetSelection(currentTargetSelection)
        reconfigureDisplayRouterAndStubs()
        if isCapturing {
            syncHUDVisibility()
        }
    }

    // MARK: - Private Wiring

    private func startInputMonitoringIfPossible() {
        do {
            try inputCapture.startMonitoring(
                hotkey: settings.toggleHotkey,
                enableTripleEsc: settings.enableTripleEscExit
            )
            isMonitoringInput = true
            appendLog(.capture, "全局热键与输入拦截监听已就绪")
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

        transferServer.onStatusChanged = { [weak self] newStatus in
            Task { @MainActor [weak self] in
                self?.transferStatus = newStatus
            }
        }

        let server = self.transferServer
        let flagBox = self.offlineShortcutFlagBox
        transferServer.setSignedShortcutProvider { kind in
            let forceOffline = flagBox.get()
            let endpoint = server.endpointURLString(for: kind, useIPAddress: true)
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
                guard self.connectionState.isConnected else { return }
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

        guard connectionState.isConnected else {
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
                    let scaledDx = dx * self.settings.pointerSensitivity * TrackpadProcessor.basePointerScale
                    let scaledDy = dy * self.settings.pointerSensitivity * TrackpadProcessor.basePointerScale
                    let action = self.displayRouter.processCapturedRelativeMove(dx: scaledDx, dy: scaledDy)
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
                    self.lastExitReason = reason
                    let reasonText = reason?.rawValue ?? "已停止"
                    self.lastStatusMessage = "已返回 Mac（\(reasonText)）"
                    self.appendLog(.capture, "已释放控制返回 Mac（\(reasonText)）")
                }
                self.syncHUDVisibility()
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
        connectionState = newState
        refreshPermissions()

        switch newState {
        case .idle:
            isMouseChannelReady = false
            isKeyboardChannelReady = false
            if wasConnected && isCapturing {
                stopCapture(reason: .deviceDisconnected)
            }
        case .advertising:
            isMouseChannelReady = false
            isKeyboardChannelReady = false
            if wasConnected && isCapturing {
                stopCapture(reason: .deviceDisconnected)
            }
            if wasConnected {
                lastStatusMessage = "iPhone 已断开，正在重新广播「\(hostBluetoothName)」"
                appendLog(.bluetooth, "iPhone 已断开 BLE 键鼠连接")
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
            lastStatusMessage = "已连接到 \(device.name)，可点击「开始接管控制」或按 \(settings.toggleHotkey.displayString)"
            appendLog(.bluetooth, "蓝牙 HID 连接成功：\(device.name)")
            pairedDevices = activeTransport.pairedDevices()
            if isCapturing {
                syncHUDVisibility()
            }
        case .error(let message):
            isMouseChannelReady = false
            isKeyboardChannelReady = false
            if isCapturing {
                stopCapture(reason: .deviceDisconnected)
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

        if old.enableCmdTabDeviceApps != new.enableCmdTabDeviceApps {
            inputCapture.updateCmdTabPassThrough(new.enableCmdTabDeviceApps)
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
        workspaceObservers.append(sleepToken)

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
        workspaceObservers.append(screenSleepToken)

        let activeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissions()
            }
        }
        appObservers.append(activeToken)

        let screenChangeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconfigureDisplayRouterAndStubs()
            }
        }
        appObservers.append(screenChangeToken)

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
        distributedObservers.append(lockToken)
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
