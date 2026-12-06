import Foundation

// MARK: - HID Reports (Cross-Platform Wire Contracts)

/// Standard USB/Bluetooth HID Report IDs for our composite descriptor.
public enum HIDReportID: UInt8, Sendable {
    case keyboard = 0x01
    case pointer = 0x02
    case consumer = 0x03
}

/// 8-bit modifier bitmask per USB HID Boot/Report Keyboard spec.
public struct HIDModifiers: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let leftControl  = HIDModifiers(rawValue: 1 << 0)
    public static let leftShift    = HIDModifiers(rawValue: 1 << 1)
    public static let leftAlt      = HIDModifiers(rawValue: 1 << 2)
    public static let leftGUI      = HIDModifiers(rawValue: 1 << 3) // Command on macOS/iOS
    public static let rightControl = HIDModifiers(rawValue: 1 << 4)
    public static let rightShift   = HIDModifiers(rawValue: 1 << 5)
    public static let rightAlt     = HIDModifiers(rawValue: 1 << 6)
    public static let rightGUI     = HIDModifiers(rawValue: 1 << 7)
}

/// 8-byte standard 6-Key-Rollover keyboard report payload (excluding HIDP header & Report ID).
public struct KeyboardReport: Equatable, Sendable {
    public var modifiers: HIDModifiers
    public var reserved: UInt8
    public var keycodes: [UInt8] // Always serialized to exactly 6 bytes

    public static let empty = KeyboardReport(modifiers: [], keycodes: [])

    public init(modifiers: HIDModifiers = [], reserved: UInt8 = 0, keycodes: [UInt8] = []) {
        self.modifiers = modifiers
        self.reserved = reserved
        self.keycodes = Array(keycodes.prefix(6))
    }

    /// 8-byte payload: [mod, reserved, k0, k1, k2, k3, k4, k5]
    public var payloadBytes: [UInt8] {
        var bytes: [UInt8] = [modifiers.rawValue, reserved, 0, 0, 0, 0, 0, 0]
        for (idx, code) in keycodes.prefix(6).enumerated() {
            bytes[2 + idx] = code
        }
        return bytes
    }

    /// Full HIDP Interrupt DATA|INPUT frame: [0xA1, 0x01, payload(8B)]
    public var hidpInterruptFrame: [UInt8] {
        [0xA1, HIDReportID.keyboard.rawValue] + payloadBytes
    }
}

/// 8-bit mouse button mask (Buttons 1..5 exposed in HID descriptor + 3-bit padding).
public struct HIDMouseButtons: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let left    = HIDMouseButtons(rawValue: 1 << 0) // Button 1
    public static let right   = HIDMouseButtons(rawValue: 1 << 1) // Button 2
    public static let middle  = HIDMouseButtons(rawValue: 1 << 2) // Button 3
    public static let button4 = HIDMouseButtons(rawValue: 1 << 3) // Button 4 (Seamless File Drop trigger)
    public static let button5 = HIDMouseButtons(rawValue: 1 << 4) // Button 5 (Cross-Device Clipboard Paste trigger)
}

/// 5-byte relative pointer + vertical wheel + horizontal pan report payload.
public struct PointerReport: Equatable, Sendable {
    public var buttons: HIDMouseButtons
    public var dx: Int8
    public var dy: Int8
    public var wheelV: Int8
    public var wheelH: Int8

    public static let empty = PointerReport(buttons: [], dx: 0, dy: 0, wheelV: 0, wheelH: 0)

    public init(buttons: HIDMouseButtons = [], dx: Int8 = 0, dy: Int8 = 0, wheelV: Int8 = 0, wheelH: Int8 = 0) {
        self.buttons = buttons
        self.dx = dx
        self.dy = dy
        self.wheelV = wheelV
        self.wheelH = wheelH
    }

    /// 5-byte payload: [buttons, dx, dy, wheelV, wheelH]
    public var payloadBytes: [UInt8] {
        [
            buttons.rawValue,
            UInt8(bitPattern: dx),
            UInt8(bitPattern: dy),
            UInt8(bitPattern: wheelV),
            UInt8(bitPattern: wheelH)
        ]
    }

    /// 4-byte Boot Mouse Input Report payload (`0x2A33`): [buttons, dx, dy, wheelV]
    public var bootPayloadBytes: [UInt8] {
        [
            buttons.rawValue,
            UInt8(bitPattern: dx),
            UInt8(bitPattern: dy),
            UInt8(bitPattern: wheelV)
        ]
    }

    /// Full HIDP Interrupt DATA|INPUT frame: [0xA1, 0x02, payload(5B)]
    public var hidpInterruptFrame: [UInt8] {
        [0xA1, HIDReportID.pointer.rawValue] + payloadBytes
    }
}

/// 16-bit Variable Bitmask Consumer Control (Usage Page `0x0C`, Report ID `0x03`) report.
///
/// iOS's `IOHIDEventService` silently ignores `0x0000..0x03FF` 16-bit Array Consumer descriptors,
/// requiring explicit `0x0A` leaf usages packed into a `Data, Variable, Absolute` (`0x81, 0x02`)
/// bitmask instead. Each static constant below activates the exact bit matching `HIDDescriptor.swift`.
public struct ConsumerReport: Equatable, Sendable {
    public var bitmask: UInt16

    public static let empty               = ConsumerReport(bitmask: 0)
    public static let acHome              = ConsumerReport(bitmask: 1 << 0)  // 0x0223 AC Home
    public static let menu                = ConsumerReport(bitmask: 1 << 1)  // 0x0040 Menu
    public static let acSearch            = ConsumerReport(bitmask: 1 << 2)  // 0x0221 AC Search (Spotlight)
    public static let globe               = ConsumerReport(bitmask: 1 << 3)  // 0x029D AC Keyboard Layout Select
    public static let alKeyboardLayout    = ConsumerReport(bitmask: 1 << 4)  // 0x01AE AL Keyboard Layout (Soft KB)
    public static let eject               = ConsumerReport(bitmask: 1 << 5)  // 0x00B8 Eject (Soft KB)
    public static let snapshot            = ConsumerReport(bitmask: 1 << 6)  // 0x0065 Snapshot (iOS Screenshot)
    public static let acBack              = ConsumerReport(bitmask: 1 << 6)  // Legacy alias
    public static let playPause           = ConsumerReport(bitmask: 1 << 7)  // 0x00CD Play/Pause
    public static let scanNext            = ConsumerReport(bitmask: 1 << 8)  // 0x00B5 Scan Next Track
    public static let scanPrev            = ConsumerReport(bitmask: 1 << 9)  // 0x00B6 Scan Previous Track
    public static let volumeUp            = ConsumerReport(bitmask: 1 << 10) // 0x00E9 Volume Increment
    public static let volumeDown          = ConsumerReport(bitmask: 1 << 11) // 0x00EA Volume Decrement
    public static let mute                = ConsumerReport(bitmask: 1 << 12) // 0x00E2 Mute
    public static let power               = ConsumerReport(bitmask: 1 << 13) // 0x0030 Power / Lock
    public static let brightnessUp        = ConsumerReport(bitmask: 1 << 14) // 0x006F Brightness Increment
    public static let brightnessDown      = ConsumerReport(bitmask: 1 << 15) // 0x0070 Brightness Decrement

    public init(bitmask: UInt16) {
        self.bitmask = bitmask
    }

    /// Backwards-compatible initializer mapping known USB HID Consumer usages (`0x0C`) to their bitmask slot.
    public init(usage: UInt16) {
        switch usage {
        case 0x0000: self = .empty
        case 0x0223: self = .acHome
        case 0x0040: self = .menu
        case 0x0221: self = .acSearch
        case 0x029D: self = .globe
        case 0x01AE: self = .alKeyboardLayout
        case 0x00B8: self = .eject
        case 0x0065: self = .snapshot
        case 0x0224: self = .acBack
        case 0x00CD: self = .playPause
        case 0x00B5: self = .scanNext
        case 0x00B6: self = .scanPrev
        case 0x00E9: self = .volumeUp
        case 0x00EA: self = .volumeDown
        case 0x00E2: self = .mute
        case 0x0030: self = .power
        case 0x006F: self = .brightnessUp
        case 0x0070: self = .brightnessDown
        default:     self = .empty
        }
    }

    public var payloadBytes: [UInt8] {
        [UInt8(bitmask & 0xFF), UInt8((bitmask >> 8) & 0xFF)]
    }

    public var hidpInterruptFrame: [UInt8] {
        [0xA1, HIDReportID.consumer.rawValue] + payloadBytes
    }
}

// MARK: - Device & Connection State

public struct BluetoothDeviceInfo: Identifiable, Hashable, Codable, Sendable {
    public let id: String          // Normalized Bluetooth MAC address e.g. "AA-BB-CC-DD-EE-FF"
    public let name: String
    public let address: String
    public let isConnected: Bool
    public let isLikelyIOS: Bool

    public init(id: String, name: String, address: String, isConnected: Bool = false, isLikelyIOS: Bool = false) {
        self.id = id
        self.name = name
        self.address = address
        self.isConnected = isConnected
        self.isLikelyIOS = isLikelyIOS
    }
}

/// Target operating system of a controlled remote device.
public enum TargetOperatingSystem: String, CaseIterable, Codable, Sendable {
    case ios = "ios"
    case windows = "windows"

    public var displayName: String {
        switch self {
        case .ios: return "iOS / iPadOS"
        case .windows: return "Windows"
        }
    }

    public var isDesktop: Bool {
        self == .windows
    }
}

/// Physical/network transport carrying HID reports to a connected remote peer.
public enum TransportKind: String, Codable, Equatable, Sendable {
    case ble = "ble"
    case lan = "lan"
    case simulated = "simulated"
}

/// Physical and logical geometry of a remote monitor reported over LAN (`protocol/wire_v1.md`).
public struct RemoteDisplayDescriptor: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var x: Int32
    public var y: Int32
    public var width: UInt32
    public var height: UInt32
    public var widthMM: Double
    public var heightMM: Double
    public var dpiScale: Double
    public var isPrimary: Bool

    public enum CodingKeys: String, CodingKey {
        case id
        case name
        case x
        case y
        case width
        case height
        case widthMM = "width_mm"
        case heightMM = "height_mm"
        case dpiScale = "dpi_scale"
        case isPrimary = "is_primary"
    }

    public init(
        id: String,
        name: String,
        x: Int32,
        y: Int32,
        width: UInt32,
        height: UInt32,
        widthMM: Double,
        heightMM: Double,
        dpiScale: Double,
        isPrimary: Bool
    ) {
        self.id = id
        self.name = name
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.widthMM = widthMM
        self.heightMM = heightMM
        self.dpiScale = dpiScale
        self.isPrimary = isPrimary
    }
}

/// Live state of an actively subscribed BLE or LAN HID host (iPhone, iPad, or Windows PC).
public struct ConnectedHIDPeer: Identifiable, Equatable, Sendable {
    public let id: String // CBCentral.identifier.uuidString or LAN peer device UUID
    public var mouseSubscribed: Bool
    public var keyboardSubscribed: Bool
    public var consumerSubscribed: Bool
    public var isDescriptorFresh: Bool
    public let connectedAt: Date
    public var transportKind: TransportKind
    public var targetOS: TargetOperatingSystem
    public var remoteDisplays: [RemoteDisplayDescriptor]
    public var displayName: String?
    public var hasResolvedOS: Bool
    public var detectedFormFactor: DeviceFormFactorPreset?

    public init(
        id: String,
        mouseSubscribed: Bool = false,
        keyboardSubscribed: Bool = false,
        consumerSubscribed: Bool = false,
        isDescriptorFresh: Bool = false,
        connectedAt: Date = Date(),
        transportKind: TransportKind = .ble,
        targetOS: TargetOperatingSystem = .ios,
        remoteDisplays: [RemoteDisplayDescriptor] = [],
        displayName: String? = nil,
        hasResolvedOS: Bool = false,
        detectedFormFactor: DeviceFormFactorPreset? = nil
    ) {
        self.id = id
        self.mouseSubscribed = mouseSubscribed
        self.keyboardSubscribed = keyboardSubscribed
        self.consumerSubscribed = consumerSubscribed
        self.isDescriptorFresh = isDescriptorFresh
        self.connectedAt = connectedAt
        self.transportKind = transportKind
        self.targetOS = targetOS
        self.remoteDisplays = remoteDisplays
        self.displayName = displayName
        self.hasResolvedOS = hasResolvedOS
        self.detectedFormFactor = detectedFormFactor
    }

    public var shortCode: String {
        let cleaned = id.replacingOccurrences(of: "-", with: "").uppercased()
        return String(cleaned.suffix(4))
    }

    public var anyChannelReady: Bool {
        mouseSubscribed || keyboardSubscribed || consumerSubscribed
    }
}

/// Deterministic multi-device HID target routing policy shared between UI and BLE transport.
public struct HIDTargetSelection: Equatable, Sendable {
    public var primaryDeviceID: String?
    public var routingMode: MultiDeviceRoutingMode
    public var syncEnabledDeviceIDs: Set<String>

    public static let `default` = HIDTargetSelection(
        primaryDeviceID: nil,
        routingMode: .singlePrimary,
        syncEnabledDeviceIDs: []
    )

    public init(
        primaryDeviceID: String? = nil,
        routingMode: MultiDeviceRoutingMode = .singlePrimary,
        syncEnabledDeviceIDs: Set<String> = []
    ) {
        self.primaryDeviceID = primaryDeviceID
        self.routingMode = routingMode
        self.syncEnabledDeviceIDs = syncEnabledDeviceIDs
    }

    /// Resolves the active primary device ID among ordered connected device IDs.
    public func resolvedPrimaryID(among connectedIDs: [String]) -> String? {
        guard !connectedIDs.isEmpty else { return nil }
        if let preferred = primaryDeviceID, connectedIDs.contains(preferred) {
            return preferred
        }
        return connectedIDs.first
    }

    /// Returns ordered connected device IDs that should receive Keyboard & Consumer HID reports.
    public func keyboardTargetIDs(among connectedIDs: [String]) -> [String] {
        guard let primary = resolvedPrimaryID(among: connectedIDs) else { return [] }
        switch routingMode {
        case .singlePrimary:
            return [primary]
        case .keyboardBroadcast, .fullBroadcast:
            let targets = connectedIDs.filter { syncEnabledDeviceIDs.contains($0) || $0 == primary }
            return targets.isEmpty ? [primary] : targets
        }
    }

    /// Returns ordered connected device IDs that should receive Mouse / Pointer HID reports.
    public func pointerTargetIDs(among connectedIDs: [String]) -> [String] {
        guard let primary = resolvedPrimaryID(among: connectedIDs) else { return [] }
        switch routingMode {
        case .singlePrimary, .keyboardBroadcast:
            return [primary]
        case .fullBroadcast:
            let targets = connectedIDs.filter { syncEnabledDeviceIDs.contains($0) || $0 == primary }
            return targets.isEmpty ? [primary] : targets
        }
    }
}

public enum TransportConnectionState: Equatable, Sendable {
    case idle
    case advertising
    case connecting(deviceName: String)
    case connected(device: BluetoothDeviceInfo)
    case error(message: String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var connectedDevice: BluetoothDeviceInfo? {
        if case .connected(let dev) = self { return dev }
        return nil
    }
}

public enum CaptureExitReason: String, Sendable {
    case userHotkey = "用户快捷键退出"
    case userButton = "手动停止控制"
    case tripleEscape = "连续三击 Esc 紧急退出"
    case edgeTransition = "鼠标滑回 Mac 屏幕"
    case cmdTabSwitch = "⌘+Tab 切换应用"
    case deviceDisconnected = "蓝牙连接已断开"
    case systemSleepOrLock = "系统锁屏或休眠自动释放"
    case permissionRevoked = "系统输入拦截权限失效"
}

// MARK: - Spatial Display Arrangement & Stub IPC Contracts

public enum ScreenEdge: String, CaseIterable, Codable, Sendable {
    case left
    case right
    case top
    case bottom

    public var opposite: ScreenEdge {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }

    public var displayName: String {
        switch self {
        case .left: return "左侧"
        case .right: return "右侧"
        case .top: return "上方"
        case .bottom: return "下方"
        }
    }
}

public enum DeviceFormFactorPreset: String, CaseIterable, Codable, Sendable {
    case iphone          = "iphone"          // 393 × 852 logical pt · ~65.5 × 142.2 mm active screen
    case ipad            = "ipad"            // 820 × 1180 logical pt · ~166.0 × 240.0 mm active screen
    case windowsLaptop14 = "windowsLaptop14" // 1920 × 1200 · ~302.0 × 189.0 mm (14" laptop)
    case windowsLaptop16 = "windowsLaptop16" // 1920 × 1200 · ~345.0 × 215.0 mm (16" laptop)
    case windowsMonitor24 = "windowsMonitor24" // 1920 × 1080 · ~531.0 × 299.0 mm (24" monitor)
    case windowsMonitor27 = "windowsMonitor27" // 2560 × 1440 · ~597.0 × 336.0 mm (27" monitor)

    public static var iosPresets: [DeviceFormFactorPreset] {
        [.iphone, .ipad]
    }

    public static var windowsPresets: [DeviceFormFactorPreset] {
        [.windowsLaptop14, .windowsLaptop16, .windowsMonitor24, .windowsMonitor27]
    }

    public var isWindowsPreset: Bool {
        switch self {
        case .iphone, .ipad:
            return false
        case .windowsLaptop14, .windowsLaptop16, .windowsMonitor24, .windowsMonitor27:
            return true
        }
    }

    public var displayName: String {
        switch self {
        case .iphone:           return "iPhone"
        case .ipad:             return "iPad"
        case .windowsLaptop14:  return "14\" 笔记本"
        case .windowsLaptop16:  return "16\" 笔记本"
        case .windowsMonitor24: return "24\" 显示器"
        case .windowsMonitor27: return "27\" 显示器"
        }
    }

    public var shortLabel: String {
        switch self {
        case .iphone:           return "iPhone"
        case .ipad:             return "iPad"
        case .windowsLaptop14:  return "14\""
        case .windowsLaptop16:  return "16\""
        case .windowsMonitor24: return "24\""
        case .windowsMonitor27: return "27\""
        }
    }

    public var logicalWidth: Double {
        switch self {
        case .iphone:           return 393.0
        case .ipad:             return 820.0
        case .windowsLaptop14:  return 1920.0
        case .windowsLaptop16:  return 1920.0
        case .windowsMonitor24: return 1920.0
        case .windowsMonitor27: return 2560.0
        }
    }

    public var logicalHeight: Double {
        switch self {
        case .iphone:           return 852.0
        case .ipad:             return 1180.0
        case .windowsLaptop14:  return 1200.0
        case .windowsLaptop16:  return 1200.0
        case .windowsMonitor24: return 1080.0
        case .windowsMonitor27: return 1440.0
        }
    }

    /// Approximate physical active screen width in millimeters (portrait for iOS, landscape for Windows).
    public var physicalWidthMM: Double {
        switch self {
        case .iphone:           return 65.5
        case .ipad:             return 166.0
        case .windowsLaptop14:  return 302.0
        case .windowsLaptop16:  return 345.0
        case .windowsMonitor24: return 531.0
        case .windowsMonitor27: return 597.0
        }
    }

    /// Approximate physical active screen height in millimeters (portrait for iOS, landscape for Windows).
    public var physicalHeightMM: Double {
        switch self {
        case .iphone:           return 142.2
        case .ipad:             return 240.0
        case .windowsLaptop14:  return 189.0
        case .windowsLaptop16:  return 215.0
        case .windowsMonitor24: return 299.0
        case .windowsMonitor27: return 336.0
        }
    }
}

/// Spatial placement of a remote screen docked against `"mac"` or another `SavedDeviceRecord.id`.
public struct DeviceScreenPlacement: Equatable, Codable, Sendable {
    public static let macAnchorID = "mac"

    public var anchorID: String
    public var edge: ScreenEdge
    public var offsetRatio: Double // 0.0 ... 1.0 along shared edge (0.5 = centered)
    public var preset: DeviceFormFactorPreset
    public var isLandscape: Bool
    public var targetOS: TargetOperatingSystem
    public var customWidthMM: Double?
    public var customHeightMM: Double?
    public var customLogicalWidth: Double?
    public var customLogicalHeight: Double?

    public init(
        anchorID: String = Self.macAnchorID,
        edge: ScreenEdge = .right,
        offsetRatio: Double = 0.5,
        preset: DeviceFormFactorPreset = .iphone,
        isLandscape: Bool = false,
        targetOS: TargetOperatingSystem = .ios,
        customWidthMM: Double? = nil,
        customHeightMM: Double? = nil,
        customLogicalWidth: Double? = nil,
        customLogicalHeight: Double? = nil
    ) {
        self.anchorID = anchorID
        self.edge = edge
        self.offsetRatio = min(max(offsetRatio, 0.0), 1.0)
        self.preset = preset
        self.isLandscape = isLandscape
        self.targetOS = targetOS
        self.customWidthMM = customWidthMM
        self.customHeightMM = customHeightMM
        self.customLogicalWidth = customLogicalWidth
        self.customLogicalHeight = customLogicalHeight
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.anchorID = try c.decodeIfPresent(String.self, forKey: .anchorID) ?? Self.macAnchorID
        self.edge = try c.decodeIfPresent(ScreenEdge.self, forKey: .edge) ?? .right
        let rawRatio = try c.decodeIfPresent(Double.self, forKey: .offsetRatio) ?? 0.5
        self.offsetRatio = min(max(rawRatio, 0.0), 1.0)
        let decodedPreset = try c.decodeIfPresent(DeviceFormFactorPreset.self, forKey: .preset) ?? .iphone
        self.preset = decodedPreset
        self.isLandscape = try c.decodeIfPresent(Bool.self, forKey: .isLandscape) ?? false
        self.targetOS = try c.decodeIfPresent(TargetOperatingSystem.self, forKey: .targetOS)
            ?? (decodedPreset.isWindowsPreset ? .windows : .ios)
        self.customWidthMM = try c.decodeIfPresent(Double.self, forKey: .customWidthMM)
        self.customHeightMM = try c.decodeIfPresent(Double.self, forKey: .customHeightMM)
        self.customLogicalWidth = try c.decodeIfPresent(Double.self, forKey: .customLogicalWidth)
        self.customLogicalHeight = try c.decodeIfPresent(Double.self, forKey: .customLogicalHeight)
    }

    /// Internal remote pointer travel bounds `(width, height)`, preferring custom remote bounds when > 0.
    public var logicalPointerSize: (width: Double, height: Double) {
        if let cw = customLogicalWidth, let ch = customLogicalHeight,
           cw.isFinite, ch.isFinite, cw > 0, ch > 0 {
            return (width: cw, height: ch)
        }
        let shouldSwapForLandscape = isLandscape && targetOS == .ios && !preset.isWindowsPreset
        return shouldSwapForLandscape
            ? (width: preset.logicalHeight, height: preset.logicalWidth)
            : (width: preset.logicalWidth, height: preset.logicalHeight)
    }

    /// Physical active screen dimensions `(width, height)` in millimeters, preferring custom EDID bounds when > 0.
    public var physicalSizeMM: (width: Double, height: Double) {
        if let cw = customWidthMM, let ch = customHeightMM,
           cw.isFinite, ch.isFinite, cw > 0, ch > 0 {
            return (width: cw, height: ch)
        }
        let shouldSwapForLandscape = isLandscape && targetOS == .ios && !preset.isWindowsPreset
        return shouldSwapForLandscape
            ? (width: preset.physicalHeightMM, height: preset.physicalWidthMM)
            : (width: preset.physicalWidthMM, height: preset.physicalHeightMM)
    }
}

/// Local DistributedNotification IPC constants shared between `btScreen` and `BTScreenDeviceStub`.
public enum DeviceStubIPC {
    public static let stubActivatedNotification = "com.btscreen.stub.activated"
    public static let stubTerminateNotification = "com.btscreen.stub.terminate"
    public static let deviceIDKey = "deviceID"
    public static let infoPlistDeviceIDKey = "BTScreenDeviceID"
    public static let infoPlistDeviceAliasKey = "BTScreenDeviceAlias"
}

// MARK: - Captured Input Events (OS-Agnostic Intermediate Events)

public enum CapturedInputEvent: Sendable {
    case keyDown(macKeyCode: UInt16, modifiers: HIDModifiers)
    case keyUp(macKeyCode: UInt16, modifiers: HIDModifiers)
    case flagsChanged(modifiers: HIDModifiers)
    case capsLockToggle
    case consumerKey(usage: UInt16, isDown: Bool)
    case consumerPulse(usage: UInt16)
    case mouseMove(dx: Double, dy: Double)
    case mouseButton(button: HIDMouseButtons, isDown: Bool)
    case scroll(deltaX: Double, deltaY: Double, isContinuous: Bool)
}

// MARK: - Pluggable Transport & Capture Protocols (Future Win/Linux/Dongle Ready)

public protocol HIDTransport: AnyObject {
    var state: TransportConnectionState { get }
    var onStateChanged: ((TransportConnectionState) -> Void)? { get set }
    var onDiagnosticLog: ((String) -> Void)? { get set }
    var onPacketSent: ((HIDReportID) -> Void)? { get set }

    func startAdvertising() throws
    func stopAdvertising()
    func pairedDevices() -> [BluetoothDeviceInfo]
    func connect(to address: String) throws
    func disconnect()

    func sendKeyboardReport(_ report: KeyboardReport)
    func sendPointerReport(_ report: PointerReport)
    func sendConsumerReport(_ report: ConsumerReport)
    func releaseAll()

    func updateTargetSelection(_ selection: HIDTargetSelection)
}

public extension HIDTransport {
    func updateTargetSelection(_ selection: HIDTargetSelection) {}
}

public protocol InputCaptureBackend: AnyObject {
    var isCapturing: Bool { get }
    var onCaptureStateChanged: ((Bool, CaptureExitReason?) -> Void)? { get set }
    var onInputEvent: ((CapturedInputEvent) -> Void)? { get set }
    var onToggleHotkeyPressed: (() -> Void)? { get set }
    var onSwitchDeviceHotkeyPressed: (() -> Void)? { get set }

    func startMonitoring(hotkey: HotkeyCombo, enableTripleEsc: Bool) throws
    func stopMonitoring()
    func updateHotkey(_ hotkey: HotkeyCombo, enableTripleEsc: Bool)
    func setCapturing(_ enabled: Bool, reason: CaptureExitReason?)
}

public extension InputCaptureBackend {
    var onSwitchDeviceHotkeyPressed: (() -> Void)? {
        get { nil }
        set {}
    }
}

// MARK: - System Permissions Model

public enum PermissionStatus: String, Equatable, Sendable {
    case granted
    case denied
    case undetermined
}

public struct SystemPermissionsSnapshot: Equatable, Sendable {
    public var bluetooth: PermissionStatus
    public var accessibility: PermissionStatus
    public var inputMonitoring: PermissionStatus

    public init(
        bluetooth: PermissionStatus = .undetermined,
        accessibility: PermissionStatus = .undetermined,
        inputMonitoring: PermissionStatus = .undetermined
    ) {
        self.bluetooth = bluetooth
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
    }

    public var allGranted: Bool {
        bluetooth == .granted && accessibility == .granted && inputMonitoring == .granted
    }
}
