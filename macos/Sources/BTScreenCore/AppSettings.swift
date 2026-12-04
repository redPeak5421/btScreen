import Foundation

/// Acceleration profile for trackpad-to-iOS-pointer mapping.
public enum PointerAccelerationCurve: String, CaseIterable, Codable, Identifiable, Sendable {
    case linear = "linear"
    case smooth = "smooth"
    case precise = "precise"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .linear: return "线性匀速"
        case .smooth: return "平滑加速（推荐）"
        case .precise: return "精细点按"
        }
    }

    public var detail: String {
        switch self {
        case .linear: return "1:1 等比位移，适合习惯传统鼠标手感"
        case .smooth: return "慢移精准、快划跨屏，贴合 macOS 触控板直觉"
        case .precise: return "低速区大幅降敏，点击精细小按钮更稳"
        }
    }
}

/// Configurable global hotkey for switching between Mac & iPhone control.
public struct HotkeyCombo: Equatable, Codable, Sendable {
    public var macKeyCode: UInt16
    public var modifiers: HIDModifiers
    public var keyLabel: String

    /// Default: Control + Option + Command + P (keyCode 35)
    public static let defaultToggle = HotkeyCombo(
        macKeyCode: 35,
        modifiers: [.leftControl, .leftAlt, .leftGUI],
        keyLabel: "P"
    )

    /// Default primary-device switch hotkey: Control + Option + Command + Tab (keyCode 48)
    public static let defaultSwitchDevice = HotkeyCombo(
        macKeyCode: 48,
        modifiers: [.leftControl, .leftAlt, .leftGUI],
        keyLabel: "Tab"
    )

    public init(macKeyCode: UInt16, modifiers: HIDModifiers, keyLabel: String) {
        self.macKeyCode = macKeyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    public var displayString: String {
        var parts: [String] = []
        if modifiers.contains(.leftControl) || modifiers.contains(.rightControl) { parts.append("⌃") }
        if modifiers.contains(.leftAlt) || modifiers.contains(.rightAlt) { parts.append("⌥") }
        if modifiers.contains(.leftShift) || modifiers.contains(.rightShift) { parts.append("⇧") }
        if modifiers.contains(.leftGUI) || modifiers.contains(.rightGUI) { parts.append("⌘") }
        parts.append(keyLabel.uppercased())
        return parts.joined()
    }

    /// Normalize left/right modifiers for matching convenience.
    public func matches(keyCode: UInt16, modifiers incoming: HIDModifiers) -> Bool {
        guard keyCode == macKeyCode else { return false }
        let wantCtrl = modifiers.contains(.leftControl) || modifiers.contains(.rightControl)
        let wantOpt  = modifiers.contains(.leftAlt) || modifiers.contains(.rightAlt)
        let wantShift = modifiers.contains(.leftShift) || modifiers.contains(.rightShift)
        let wantCmd  = modifiers.contains(.leftGUI) || modifiers.contains(.rightGUI)

        let hasCtrl  = incoming.contains(.leftControl) || incoming.contains(.rightControl)
        let hasOpt   = incoming.contains(.leftAlt) || incoming.contains(.rightAlt)
        let hasShift = incoming.contains(.leftShift) || incoming.contains(.rightShift)
        let hasCmd   = incoming.contains(.leftGUI) || incoming.contains(.rightGUI)

        return wantCtrl == hasCtrl && wantOpt == hasOpt && wantShift == hasShift && wantCmd == hasCmd
    }
}

/// Routing strategy when 1 or more BLE HID centrals (iPhones / iPads) are connected simultaneously.
public enum MultiDeviceRoutingMode: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Keyboard + Mouse go exclusively to the selected Primary Device; other connected devices stay live for <1ms switching.
    case singlePrimary = "singlePrimary"
    /// Keyboard & system shortcuts broadcast simultaneously to all sync-enabled connected devices; Mouse stays on Primary Device.
    case keyboardBroadcast = "keyboardBroadcast"
    /// Both Keyboard and Mouse reports broadcast simultaneously to all sync-enabled connected devices.
    case fullBroadcast = "fullBroadcast"

    public var id: String { rawValue }

    public var shortTitle: String {
        switch self {
        case .singlePrimary: return "单机主控"
        case .keyboardBroadcast: return "键盘同输"
        case .fullBroadcast: return "键鼠同步"
        }
    }

    public var summaryText: String {
        switch self {
        case .singlePrimary: return "键鼠仅发往主控设备，其余在线设备毫秒级秒切"
        case .keyboardBroadcast: return "键盘同步发给多台勾选设备，鼠标仅控制主设备"
        case .fullBroadcast: return "键盘与鼠标同时发给所有勾选的在线设备"
        }
    }
}

/// Persisted metadata for a known BLE HID host (iPhone / iPad) identified by its CoreBluetooth Central UUID.
public struct SavedDeviceRecord: Identifiable, Equatable, Codable, Sendable {
    public let id: String        // CBCentral.identifier.uuidString (stable across RPA rotations via IRK)
    public var alias: String     // User-customizable label e.g. "主力 iPhone"
    public var syncEnabled: Bool // Participates in keyboardBroadcast / fullBroadcast when online
    public var lastConnectedAt: Date
    public var placement: DeviceScreenPlacement

    public init(
        id: String,
        alias: String,
        syncEnabled: Bool = true,
        lastConnectedAt: Date = Date(),
        placement: DeviceScreenPlacement = DeviceScreenPlacement()
    ) {
        self.id = id
        self.alias = alias
        self.syncEnabled = syncEnabled
        self.lastConnectedAt = lastConnectedAt
        self.placement = placement
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.alias = try c.decode(String.self, forKey: .alias)
        self.syncEnabled = try c.decodeIfPresent(Bool.self, forKey: .syncEnabled) ?? true
        self.lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt) ?? Date()
        self.placement = try c.decodeIfPresent(DeviceScreenPlacement.self, forKey: .placement) ?? DeviceScreenPlacement()
    }

    /// Last 4 hex characters of the Central UUID for visual disambiguation.
    public var shortCode: String {
        let cleaned = id.replacingOccurrences(of: "-", with: "").uppercased()
        return String(cleaned.suffix(4))
    }

    /// Target operating system for this saved device (stored on `placement.targetOS`).
    public var targetOS: TargetOperatingSystem {
        get { placement.targetOS }
        set { placement.targetOS = newValue }
    }
}

/// Shortcut emitted to Windows when the user invokes input-language switching (CapsLock / ⌃+Space).
public enum WindowsInputSwitchShortcut: String, CaseIterable, Codable, Identifiable, Sendable {
    case winSpace = "winSpace"
    case ctrlSpace = "ctrlSpace"
    case shiftTap = "shiftTap"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .winSpace: return "Win + Space"
        case .ctrlSpace: return "Ctrl + Space"
        case .shiftTap: return "轻按 Shift"
        }
    }
}

/// Release track used when checking GitHub Releases for application updates.
public enum UpdateChannel: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Stable GitHub Releases only (`prerelease == false`).
    case release = "release"
    /// Preview track: includes GitHub Pre-releases (and any newer stable Releases).
    case prerelease = "prerelease"

    public var id: String { rawValue }

    public var shortTitle: String {
        switch self {
        case .release: return "正式版"
        case .prerelease: return "预览版"
        }
    }

    public var segmentedTitle: String {
        switch self {
        case .release: return "正式版 Release"
        case .prerelease: return "预览版 Pre"
        }
    }

    public var displayName: String {
        switch self {
        case .release: return "正式版 (Release)"
        case .prerelease: return "预览版 (Pre-release)"
        }
    }

    public var detail: String {
        switch self {
        case .release: return "仅检查稳定正式版（GitHub Release）"
        case .prerelease: return "优先检查预览版（GitHub Pre-release），同时兼容更新的正式版"
        }
    }

    public var includesPrereleases: Bool {
        self == .prerelease
    }
}

/// User-customizable application preferences (stored locally in UserDefaults, never uploaded).
public struct BTScreenSettings: Equatable, Codable, Sendable {
    public var pointerSensitivity: Double        // 0.3 ... 3.0
    public var accelerationCurve: PointerAccelerationCurve
    public var scrollSensitivity: Double         // 0.3 ... 3.0
    public var naturalScrolling: Bool
    public var enableHorizontalScroll: Bool
    public var toggleHotkey: HotkeyCombo
    public var switchDeviceHotkey: HotkeyCombo
    public var enableTripleEscExit: Bool
    public var showFloatingHUD: Bool
    public var lockLocalCursorWhileCapturing: Bool
    public var autoAdvertiseOnLaunch: Bool
    public var enableMacShortcutMapping: Bool
    public var lastConnectedDeviceAddress: String?
    public var advertisedDeviceName: String
    public var savedDevices: [SavedDeviceRecord]
    public var primaryDeviceID: String?
    public var multiDeviceRoutingMode: MultiDeviceRoutingMode
    public var keepAdvertisingWhenConnected: Bool
    public var enableEdgeTransition: Bool
    public var enableCmdTabDeviceApps: Bool
    public var enableCrossDevicePaste: Bool
    public var transferPort: UInt16
    public var transferPairKey: String
    public var forceOfflineShortcutTemplate: Bool
    public var autoCheckUpdatesOnLaunch: Bool
    public var includePrereleaseUpdates: Bool
    public var skippedUpdateVersion: String?
    public var lastUpdateCheckTimestamp: Date?
    public var enableWindowsLANServer: Bool
    public var windowsLANPort: UInt16
    public var windowsInputSwitchShortcut: WindowsInputSwitchShortcut

    /// Strongly-typed update channel view backed by `includePrereleaseUpdates` for storage compatibility.
    public var updateChannel: UpdateChannel {
        get { includePrereleaseUpdates ? .prerelease : .release }
        set { includePrereleaseUpdates = newValue.includesPrereleases }
    }

    public static func generateRandomPairKey() -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return String((0..<16).map { _ in alphabet.randomElement()! })
    }

    public static let `default` = BTScreenSettings(
        pointerSensitivity: 1.0,
        accelerationCurve: .smooth,
        scrollSensitivity: 1.0,
        naturalScrolling: true,
        enableHorizontalScroll: true,
        toggleHotkey: .defaultToggle,
        switchDeviceHotkey: .defaultSwitchDevice,
        enableTripleEscExit: true,
        showFloatingHUD: true,
        lockLocalCursorWhileCapturing: true,
        autoAdvertiseOnLaunch: true,
        enableMacShortcutMapping: true,
        lastConnectedDeviceAddress: nil,
        advertisedDeviceName: "btScreen Keyboard & Trackpad",
        savedDevices: [],
        primaryDeviceID: nil,
        multiDeviceRoutingMode: .singlePrimary,
        keepAdvertisingWhenConnected: true,
        enableEdgeTransition: true,
        enableCmdTabDeviceApps: true,
        enableCrossDevicePaste: true,
        transferPort: 58220,
        transferPairKey: "",
        forceOfflineShortcutTemplate: false,
        autoCheckUpdatesOnLaunch: true,
        includePrereleaseUpdates: false,
        skippedUpdateVersion: nil,
        lastUpdateCheckTimestamp: nil,
        enableWindowsLANServer: true,
        windowsLANPort: 58221,
        windowsInputSwitchShortcut: .winSpace
    )

    public init(
        pointerSensitivity: Double,
        accelerationCurve: PointerAccelerationCurve,
        scrollSensitivity: Double,
        naturalScrolling: Bool,
        enableHorizontalScroll: Bool,
        toggleHotkey: HotkeyCombo,
        switchDeviceHotkey: HotkeyCombo = .defaultSwitchDevice,
        enableTripleEscExit: Bool,
        showFloatingHUD: Bool,
        lockLocalCursorWhileCapturing: Bool,
        autoAdvertiseOnLaunch: Bool,
        enableMacShortcutMapping: Bool = true,
        lastConnectedDeviceAddress: String?,
        advertisedDeviceName: String,
        savedDevices: [SavedDeviceRecord] = [],
        primaryDeviceID: String? = nil,
        multiDeviceRoutingMode: MultiDeviceRoutingMode = .singlePrimary,
        keepAdvertisingWhenConnected: Bool = true,
        enableEdgeTransition: Bool = true,
        enableCmdTabDeviceApps: Bool = true,
        enableCrossDevicePaste: Bool = true,
        transferPort: UInt16 = 58220,
        transferPairKey: String = "",
        forceOfflineShortcutTemplate: Bool = false,
        autoCheckUpdatesOnLaunch: Bool = true,
        includePrereleaseUpdates: Bool = false,
        skippedUpdateVersion: String? = nil,
        lastUpdateCheckTimestamp: Date? = nil,
        enableWindowsLANServer: Bool = true,
        windowsLANPort: UInt16 = 58221,
        windowsInputSwitchShortcut: WindowsInputSwitchShortcut = .winSpace
    ) {
        self.pointerSensitivity = pointerSensitivity
        self.accelerationCurve = accelerationCurve
        self.scrollSensitivity = scrollSensitivity
        self.naturalScrolling = naturalScrolling
        self.enableHorizontalScroll = enableHorizontalScroll
        self.toggleHotkey = toggleHotkey
        self.switchDeviceHotkey = switchDeviceHotkey
        self.enableTripleEscExit = enableTripleEscExit
        self.showFloatingHUD = showFloatingHUD
        self.lockLocalCursorWhileCapturing = lockLocalCursorWhileCapturing
        self.autoAdvertiseOnLaunch = autoAdvertiseOnLaunch
        self.enableMacShortcutMapping = enableMacShortcutMapping
        self.lastConnectedDeviceAddress = lastConnectedDeviceAddress
        self.advertisedDeviceName = advertisedDeviceName
        self.savedDevices = savedDevices
        self.primaryDeviceID = primaryDeviceID
        self.multiDeviceRoutingMode = multiDeviceRoutingMode
        self.keepAdvertisingWhenConnected = keepAdvertisingWhenConnected
        self.enableEdgeTransition = enableEdgeTransition
        self.enableCmdTabDeviceApps = enableCmdTabDeviceApps
        self.enableCrossDevicePaste = enableCrossDevicePaste
        self.transferPort = transferPort
        self.transferPairKey = transferPairKey
        self.forceOfflineShortcutTemplate = forceOfflineShortcutTemplate
        self.autoCheckUpdatesOnLaunch = autoCheckUpdatesOnLaunch
        self.includePrereleaseUpdates = includePrereleaseUpdates
        self.skippedUpdateVersion = skippedUpdateVersion
        self.lastUpdateCheckTimestamp = lastUpdateCheckTimestamp
        self.enableWindowsLANServer = enableWindowsLANServer
        self.windowsLANPort = windowsLANPort
        self.windowsInputSwitchShortcut = windowsInputSwitchShortcut
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.pointerSensitivity = try c.decodeIfPresent(Double.self, forKey: .pointerSensitivity) ?? d.pointerSensitivity
        self.accelerationCurve = try c.decodeIfPresent(PointerAccelerationCurve.self, forKey: .accelerationCurve) ?? d.accelerationCurve
        self.scrollSensitivity = try c.decodeIfPresent(Double.self, forKey: .scrollSensitivity) ?? d.scrollSensitivity
        self.naturalScrolling = try c.decodeIfPresent(Bool.self, forKey: .naturalScrolling) ?? d.naturalScrolling
        self.enableHorizontalScroll = try c.decodeIfPresent(Bool.self, forKey: .enableHorizontalScroll) ?? d.enableHorizontalScroll
        self.toggleHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .toggleHotkey) ?? d.toggleHotkey
        self.switchDeviceHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .switchDeviceHotkey) ?? d.switchDeviceHotkey
        self.enableTripleEscExit = try c.decodeIfPresent(Bool.self, forKey: .enableTripleEscExit) ?? d.enableTripleEscExit
        self.showFloatingHUD = try c.decodeIfPresent(Bool.self, forKey: .showFloatingHUD) ?? d.showFloatingHUD
        self.lockLocalCursorWhileCapturing = try c.decodeIfPresent(Bool.self, forKey: .lockLocalCursorWhileCapturing) ?? d.lockLocalCursorWhileCapturing
        self.autoAdvertiseOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoAdvertiseOnLaunch) ?? d.autoAdvertiseOnLaunch
        self.enableMacShortcutMapping = try c.decodeIfPresent(Bool.self, forKey: .enableMacShortcutMapping) ?? d.enableMacShortcutMapping
        self.lastConnectedDeviceAddress = try c.decodeIfPresent(String.self, forKey: .lastConnectedDeviceAddress)
        self.advertisedDeviceName = try c.decodeIfPresent(String.self, forKey: .advertisedDeviceName) ?? d.advertisedDeviceName
        self.savedDevices = try c.decodeIfPresent([SavedDeviceRecord].self, forKey: .savedDevices) ?? d.savedDevices
        self.primaryDeviceID = try c.decodeIfPresent(String.self, forKey: .primaryDeviceID)
        self.multiDeviceRoutingMode = try c.decodeIfPresent(MultiDeviceRoutingMode.self, forKey: .multiDeviceRoutingMode) ?? d.multiDeviceRoutingMode
        self.keepAdvertisingWhenConnected = try c.decodeIfPresent(Bool.self, forKey: .keepAdvertisingWhenConnected) ?? d.keepAdvertisingWhenConnected
        self.enableEdgeTransition = try c.decodeIfPresent(Bool.self, forKey: .enableEdgeTransition) ?? d.enableEdgeTransition
        self.enableCmdTabDeviceApps = try c.decodeIfPresent(Bool.self, forKey: .enableCmdTabDeviceApps) ?? d.enableCmdTabDeviceApps
        self.enableCrossDevicePaste = try c.decodeIfPresent(Bool.self, forKey: .enableCrossDevicePaste) ?? d.enableCrossDevicePaste
        self.transferPort = try c.decodeIfPresent(UInt16.self, forKey: .transferPort) ?? d.transferPort
        self.transferPairKey = try c.decodeIfPresent(String.self, forKey: .transferPairKey) ?? d.transferPairKey
        self.forceOfflineShortcutTemplate = try c.decodeIfPresent(Bool.self, forKey: .forceOfflineShortcutTemplate) ?? d.forceOfflineShortcutTemplate
        self.autoCheckUpdatesOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoCheckUpdatesOnLaunch) ?? d.autoCheckUpdatesOnLaunch
        self.includePrereleaseUpdates = try c.decodeIfPresent(Bool.self, forKey: .includePrereleaseUpdates) ?? d.includePrereleaseUpdates
        self.skippedUpdateVersion = try c.decodeIfPresent(String.self, forKey: .skippedUpdateVersion)
        self.lastUpdateCheckTimestamp = try c.decodeIfPresent(Date.self, forKey: .lastUpdateCheckTimestamp)
        self.enableWindowsLANServer = try c.decodeIfPresent(Bool.self, forKey: .enableWindowsLANServer) ?? d.enableWindowsLANServer
        self.windowsLANPort = try c.decodeIfPresent(UInt16.self, forKey: .windowsLANPort) ?? d.windowsLANPort
        self.windowsInputSwitchShortcut = try c.decodeIfPresent(WindowsInputSwitchShortcut.self, forKey: .windowsInputSwitchShortcut) ?? d.windowsInputSwitchShortcut
    }
}
