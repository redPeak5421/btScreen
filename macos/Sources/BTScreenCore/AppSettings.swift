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

/// Persisted metadata for a known BLE or LAN HID host (iPhone / iPad / Windows PC) identified by its stable UUID.
public struct SavedDeviceRecord: Identifiable, Equatable, Codable, Sendable {
    public let id: String        // CBCentral.identifier.uuidString (stable across RPA rotations via IRK)
    public var alias: String     // User-customizable label e.g. "主力 iPhone"
    public var syncEnabled: Bool // Participates in keyboardBroadcast / fullBroadcast when online
    public var lastConnectedAt: Date
    public var placement: DeviceScreenPlacement
    public var userOverrodeTargetOS: Bool

    public init(
        id: String,
        alias: String,
        syncEnabled: Bool = true,
        lastConnectedAt: Date = Date(),
        placement: DeviceScreenPlacement = DeviceScreenPlacement(),
        userOverrodeTargetOS: Bool = false
    ) {
        self.id = id
        self.alias = alias
        self.syncEnabled = syncEnabled
        self.lastConnectedAt = lastConnectedAt
        self.placement = placement
        self.userOverrodeTargetOS = userOverrodeTargetOS
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.alias = try c.decode(String.self, forKey: .alias)
        self.syncEnabled = try c.decodeIfPresent(Bool.self, forKey: .syncEnabled) ?? true
        self.lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt) ?? Date()
        self.placement = try c.decodeIfPresent(DeviceScreenPlacement.self, forKey: .placement) ?? DeviceScreenPlacement()
        self.userOverrodeTargetOS = try c.decodeIfPresent(Bool.self, forKey: .userOverrodeTargetOS) ?? false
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

    /// Returns `true` when `alias` matches an auto-generated placeholder name (e.g. `"iPhone 2 (A4DB)"`,
    /// `"Windows (A4DB)"`, `"设备 (A4DB)"`, or exact `"iPhone"` / `"iPad"` / `"Windows"` / `"设备"`).
    public static func isAutoGeneratedDeviceAlias(_ alias: String) -> Bool {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "iPhone" || trimmed == "iPad" || trimmed == "Windows" || trimmed == "设备" {
            return true
        }
        return trimmed.range(
            of: "^(iPhone|iPad|Windows|设备)(\\s+\\d+)?\\s*\\([0-9A-Fa-f]{4}\\)$",
            options: .regularExpression
        ) != nil
    }

    /// Returns `realName` cleanly, appending `" (<shortCode>)"` only when another saved record with a
    /// different ID already uses the exact same `realName`.
    public static func disambiguatedAlias(
        _ realName: String,
        deviceID: String,
        shortCode: String,
        existingRecords: [SavedDeviceRecord]
    ) -> String {
        let trimmed = realName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let hasCollision = existingRecords.contains { other in
            other.id != deviceID
                && other.alias.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
        return hasCollision ? "\(trimmed) (\(shortCode))" : trimmed
    }

    /// Infers the closest Windows screen form-factor preset from a remote monitor descriptor.
    public static func inferredWindowsPreset(for display: RemoteDisplayDescriptor) -> DeviceFormFactorPreset {
        let widthMM = Double(display.widthMM)
        if widthMM >= 560 {
            return .windowsMonitor27
        } else if widthMM >= 460 {
            return .windowsMonitor24
        } else if widthMM >= 325 {
            return .windowsLaptop16
        } else if widthMM > 0 {
            return .windowsLaptop14
        }
        return Double(display.width) >= 2560 ? .windowsMonitor27 : .windowsLaptop16
    }

    /// Summary of changes produced when reconciling saved devices with currently connected peers.
    public struct ReconcileOutcome: Equatable, Sendable {
        public struct AddedDevice: Equatable, Sendable {
            public let id: String
            public let alias: String
            public let edge: ScreenEdge
            public let transportKind: TransportKind

            public init(id: String, alias: String, edge: ScreenEdge, transportKind: TransportKind) {
                self.id = id
                self.alias = alias
                self.edge = edge
                self.transportKind = transportKind
            }
        }

        public let didMutate: Bool
        public let addedDevices: [AddedDevice]

        public init(didMutate: Bool, addedDevices: [AddedDevice]) {
            self.didMutate = didMutate
            self.addedDevices = addedDevices
        }
    }

    /// Heals any saved device records whose auto-generated alias or form-factor preset contradicts
    /// their `placement.targetOS` (e.g. `"iPhone 2 (A4DB)"` with `targetOS == .windows`), and upgrades
    /// auto-generated aliases to online peers' real display names while never touching user-customized aliases.
    @discardableResult
    public static func healConsistency(
        records: inout [SavedDeviceRecord],
        onlinePeers: [ConnectedHIDPeer] = []
    ) -> Bool {
        let peerByID = Dictionary(uniqueKeysWithValues: onlinePeers.map { ($0.id, $0) })
        var didMutate = false

        for idx in records.indices {
            var record = records[idx]
            let peer = peerByID[record.id]
            let trimmedAlias = record.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            let isAutoAlias = isAutoGeneratedDeviceAlias(trimmedAlias)
            let peerRealName: String? = {
                guard let raw = peer?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty else { return nil }
                return raw
            }()

            if record.placement.targetOS == .windows {
                if !record.placement.preset.isWindowsPreset {
                    if let detected = peer?.detectedFormFactor, detected.isWindowsPreset {
                        record.placement.preset = detected
                    } else {
                        record.placement.preset = .windowsLaptop16
                    }
                    record.placement.isLandscape = true
                }
                if isAutoAlias {
                    if let realName = peerRealName {
                        record.alias = disambiguatedAlias(
                            realName,
                            deviceID: record.id,
                            shortCode: record.shortCode,
                            existingRecords: records
                        )
                    } else if trimmedAlias.hasPrefix("iPhone")
                        || trimmedAlias.hasPrefix("iPad")
                        || trimmedAlias.hasPrefix("设备")
                        || trimmedAlias == "Windows" {
                        record.alias = "Windows (\(record.shortCode))"
                    }
                }
            } else {
                if record.placement.preset.isWindowsPreset {
                    record.placement.preset = (peer?.detectedFormFactor == .ipad) ? .ipad : .iphone
                    record.placement.isLandscape = false
                    record.placement.customWidthMM = nil
                    record.placement.customHeightMM = nil
                    record.placement.customLogicalWidth = nil
                    record.placement.customLogicalHeight = nil
                }
                if isAutoAlias {
                    if let realName = peerRealName {
                        record.alias = disambiguatedAlias(
                            realName,
                            deviceID: record.id,
                            shortCode: record.shortCode,
                            existingRecords: records
                        )
                    } else {
                        let isIPad = (record.placement.preset == .ipad) || (peer?.detectedFormFactor == .ipad)
                        let iosPrefix = isIPad ? "iPad" : "iPhone"
                        if trimmedAlias.hasPrefix("Windows") {
                            record.alias = "\(iosPrefix) (\(record.shortCode))"
                        } else if trimmedAlias.hasPrefix("设备"),
                                  let peer, (peer.hasResolvedOS || peer.transportKind == .lan) {
                            record.alias = "\(iosPrefix) (\(record.shortCode))"
                        } else if isIPad && trimmedAlias.hasPrefix("iPhone") {
                            record.alias = "iPad (\(record.shortCode))"
                        }
                    }
                }
            }

            if record != records[idx] {
                records[idx] = record
                didMutate = true
            }
        }

        return didMutate
    }

    /// Reconciles persisted `SavedDeviceRecord` entries with live connected peers (BLE + LAN),
    /// syncing resolved OS/form-factor/display geometry, creating neutral entries for unresolved BLE peers,
    /// and healing consistency across all saved records.
    public static func reconcile(
        records: inout [SavedDeviceRecord],
        with mergedPeers: [ConnectedHIDPeer],
        now: Date = Date()
    ) -> ReconcileOutcome {
        var didMutate = false
        var addedDevices: [ReconcileOutcome.AddedDevice] = []
        let defaultEdges: [ScreenEdge] = [.right, .left, .bottom, .top]

        for peer in mergedPeers {
            let primaryDisplay = peer.remoteDisplays.first(where: { $0.isPrimary }) ?? peer.remoteDisplays.first

            if let idx = records.firstIndex(where: { $0.id == peer.id }) {
                if abs(records[idx].lastConnectedAt.timeIntervalSince(now)) > 5 {
                    records[idx].lastConnectedAt = now
                    didMutate = true
                }

                let shouldSyncOS = (peer.hasResolvedOS || peer.transportKind == .lan) && !records[idx].userOverrodeTargetOS
                if shouldSyncOS {
                    if records[idx].placement.targetOS != peer.targetOS {
                        records[idx].placement.targetOS = peer.targetOS
                        didMutate = true
                        if peer.targetOS == .windows {
                            if !records[idx].placement.preset.isWindowsPreset {
                                if let disp = primaryDisplay {
                                    records[idx].placement.preset = inferredWindowsPreset(for: disp)
                                    records[idx].placement.isLandscape = Double(disp.width) >= Double(disp.height)
                                } else if let detected = peer.detectedFormFactor, detected.isWindowsPreset {
                                    records[idx].placement.preset = detected
                                    records[idx].placement.isLandscape = true
                                } else {
                                    records[idx].placement.preset = .windowsLaptop16
                                    records[idx].placement.isLandscape = true
                                }
                            }
                        } else {
                            if records[idx].placement.preset.isWindowsPreset {
                                records[idx].placement.preset = (peer.detectedFormFactor == .ipad) ? .ipad : .iphone
                                records[idx].placement.isLandscape = false
                                records[idx].placement.customWidthMM = nil
                                records[idx].placement.customHeightMM = nil
                                records[idx].placement.customLogicalWidth = nil
                                records[idx].placement.customLogicalHeight = nil
                            } else if peer.detectedFormFactor == .ipad && records[idx].placement.preset == .iphone {
                                records[idx].placement.preset = .ipad
                            }
                        }
                    } else if peer.targetOS == .ios,
                              peer.detectedFormFactor == .ipad,
                              records[idx].placement.preset == .iphone {
                        records[idx].placement.preset = .ipad
                        didMutate = true
                    }
                }

                if peer.transportKind == .lan, let disp = primaryDisplay {
                    let widthMM = Double(disp.widthMM)
                    let heightMM = Double(disp.heightMM)
                    let logicalW = Double(disp.width)
                    let logicalH = Double(disp.height)
                    if widthMM > 0 && heightMM > 0 {
                        if records[idx].placement.customWidthMM != widthMM
                            || records[idx].placement.customHeightMM != heightMM {
                            records[idx].placement.customWidthMM = widthMM
                            records[idx].placement.customHeightMM = heightMM
                            didMutate = true
                        }
                    }
                    if logicalW > 0 && logicalH > 0 {
                        if records[idx].placement.customLogicalWidth != logicalW
                            || records[idx].placement.customLogicalHeight != logicalH {
                            records[idx].placement.customLogicalWidth = logicalW
                            records[idx].placement.customLogicalHeight = logicalH
                            didMutate = true
                        }
                    }
                    if records[idx].placement.targetOS == .windows, !records[idx].placement.preset.isWindowsPreset {
                        records[idx].placement.preset = inferredWindowsPreset(for: disp)
                        records[idx].placement.isLandscape = logicalW >= logicalH
                        didMutate = true
                    }
                }
            } else {
                let nextIndex = records.count + 1
                let autoEdge = defaultEdges[(nextIndex - 1) % defaultEdges.count]
                var initialPlacement = DeviceScreenPlacement(edge: autoEdge, offsetRatio: 0.5)
                initialPlacement.targetOS = peer.targetOS
                if peer.targetOS == .windows {
                    if let disp = primaryDisplay {
                        let widthMM = Double(disp.widthMM)
                        let heightMM = Double(disp.heightMM)
                        let logicalW = Double(disp.width)
                        let logicalH = Double(disp.height)
                        initialPlacement.preset = inferredWindowsPreset(for: disp)
                        initialPlacement.isLandscape = logicalW >= logicalH
                        if widthMM > 0 && heightMM > 0 {
                            initialPlacement.customWidthMM = widthMM
                            initialPlacement.customHeightMM = heightMM
                        }
                        if logicalW > 0 && logicalH > 0 {
                            initialPlacement.customLogicalWidth = logicalW
                            initialPlacement.customLogicalHeight = logicalH
                        }
                    } else if let detected = peer.detectedFormFactor, detected.isWindowsPreset {
                        initialPlacement.preset = detected
                        initialPlacement.isLandscape = true
                    } else {
                        initialPlacement.preset = .windowsLaptop16
                        initialPlacement.isLandscape = true
                    }
                } else if peer.detectedFormFactor == .ipad {
                    initialPlacement.preset = .ipad
                }

                let trimmedDisplayName = peer.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let defaultAlias: String = {
                    if let name = trimmedDisplayName, !name.isEmpty {
                        return disambiguatedAlias(
                            name,
                            deviceID: peer.id,
                            shortCode: peer.shortCode,
                            existingRecords: records
                        )
                    }
                    if peer.hasResolvedOS || peer.transportKind == .lan {
                        if peer.targetOS == .windows {
                            return "Windows (\(peer.shortCode))"
                        }
                        return peer.detectedFormFactor == .ipad
                            ? "iPad (\(peer.shortCode))"
                            : "iPhone (\(peer.shortCode))"
                    }
                    return "设备 (\(peer.shortCode))"
                }()

                records.append(
                    SavedDeviceRecord(
                        id: peer.id,
                        alias: defaultAlias,
                        syncEnabled: true,
                        lastConnectedAt: now,
                        placement: initialPlacement,
                        userOverrodeTargetOS: false
                    )
                )
                didMutate = true
                addedDevices.append(
                    ReconcileOutcome.AddedDevice(
                        id: peer.id,
                        alias: defaultAlias,
                        edge: autoEdge,
                        transportKind: peer.transportKind
                    )
                )
            }
        }

        if healConsistency(records: &records, onlinePeers: mergedPeers) {
            didMutate = true
        }

        return ReconcileOutcome(didMutate: didMutate, addedDevices: addedDevices)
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

/// Vertical scroll direction policy when controlling a connected phone or iPad (iOS / iPadOS).
public enum PhoneScrollDirection: String, CaseIterable, Codable, Identifiable, Sendable {
    case followMac = "followMac"
    case inverted = "inverted"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .followMac: return "与 Mac 相同"
        case .inverted: return "与 Mac 相反"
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
    public var phoneScrollDirection: PhoneScrollDirection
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
        phoneScrollDirection: .followMac,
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
        phoneScrollDirection: PhoneScrollDirection = .followMac,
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
        self.phoneScrollDirection = phoneScrollDirection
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
        self.phoneScrollDirection = try c.decodeIfPresent(PhoneScrollDirection.self, forKey: .phoneScrollDirection) ?? d.phoneScrollDirection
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
