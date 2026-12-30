import Foundation
import Darwin
import CoreBluetooth
import IOBluetooth
import os
import BTScreenCore

// MARK: - Deterministic BLE Peer OS & Identity Classifier

/// Pure, unit-testable heuristic classifier that determines whether a connected BLE HID central
/// is an Apple iOS/iPadOS device or a Windows/PC host from reverse-GATT metadata, Bluetooth bonding
/// records, and early HID output report behavior.
public enum BLEPeerClassifier {
    public static let ancsServiceUUID = "7905F431-B5CE-4E99-A40F-4B1E122D00D0"
    public static let amsServiceUUID  = "89D3502B-0F36-433A-8EF4-C502AD55F8DC"

    public struct Classification: Equatable, Sendable {
        public let targetOS: TargetOperatingSystem
        public let formFactor: DeviceFormFactorPreset?
        public let cleanDisplayName: String?
        public let isConfident: Bool

        public init(
            targetOS: TargetOperatingSystem,
            formFactor: DeviceFormFactorPreset?,
            cleanDisplayName: String?,
            isConfident: Bool
        ) {
            self.targetOS = targetOS
            self.formFactor = formFactor
            self.cleanDisplayName = cleanDisplayName
            self.isConfident = isConfident
        }
    }

    public static func classify(
        peripheralName: String? = nil,
        manufacturer: String? = nil,
        modelNumber: String? = nil,
        gapAppearance: UInt16? = nil,
        serviceUUIDs: Set<String> = [],
        didCompleteServiceDiscovery: Bool = false,
        receivedEarlyKeyboardLEDWrite: Bool = false,
        bondedComputerNames: Set<String> = [],
        bondedPhoneNames: Set<String> = []
    ) -> Classification {
        let trimmedRawName = normalizeRawName(peripheralName)
        let cleanName = sanitizeDisplayName(trimmedRawName)
        let lowerName = trimmedRawName?.lowercased() ?? ""
        let lowerManufacturer = normalizeRawName(manufacturer)?.lowercased() ?? ""
        let lowerModel = normalizeRawName(modelNumber)?.lowercased() ?? ""
        let normalizedServices = Set(
            serviceUUIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
        )
        let normalizedComputerNames = Set(
            bondedComputerNames.compactMap { normalizeRawName($0)?.lowercased() }
        )
        let normalizedPhoneNames = Set(
            bondedPhoneNames.compactMap { normalizeRawName($0)?.lowercased() }
        )

        // 1. Apple iOS / iPadOS positive signals (highest priority)
        let hasAppleService = normalizedServices.contains(ancsServiceUUID)
            || normalizedServices.contains(amsServiceUUID)
        let hasAppleModel = lowerModel.hasPrefix("iphone") || lowerModel.hasPrefix("ipad")
        let hasAppleDIS = hasAppleModel && (lowerManufacturer.contains("apple") || lowerManufacturer.isEmpty)
        let hasIOSName = lowerName.contains("iphone")
            || lowerName.contains("ipad")
            || (!lowerName.isEmpty && normalizedPhoneNames.contains(lowerName))

        if hasAppleService || hasAppleDIS || hasIOSName {
            let isIPad = lowerModel.contains("ipad") || lowerName.contains("ipad")
            return Classification(
                targetOS: .ios,
                formFactor: isIPad ? .ipad : .iphone,
                cleanDisplayName: cleanName,
                isConfident: true
            )
        }

        // 2. Windows / PC positive signals
        let hasComputerAppearance: Bool = {
            guard let appearance = gapAppearance else { return false }
            return (appearance >> 6) == 0x0002
        }()
        let matchesBondedComputer = !lowerName.isEmpty && normalizedComputerNames.contains(lowerName)
        let matchesPCNamePattern = !lowerName.isEmpty && (
            lowerName.contains("desktop-")
                || lowerName.contains("laptop-")
                || lowerName.contains("win-")
                || lowerName.contains("surface")
                || lowerName.contains("-pc")
                || lowerName.contains("workstation")
        )
        let completedDiscoveryWithoutAppleServices = didCompleteServiceDiscovery && !hasAppleService

        if hasComputerAppearance
            || matchesBondedComputer
            || matchesPCNamePattern
            || completedDiscoveryWithoutAppleServices
            || receivedEarlyKeyboardLEDWrite {
            return Classification(
                targetOS: .windows,
                formFactor: .windowsLaptop16,
                cleanDisplayName: cleanName,
                isConfident: true
            )
        }

        // 3. Ambiguous / insufficient evidence yet
        return Classification(
            targetOS: .ios,
            formFactor: nil,
            cleanDisplayName: cleanName,
            isConfident: false
        )
    }

    private static func normalizeRawName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = raw
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return stripped.isEmpty ? nil : stripped
    }

    private static func sanitizeDisplayName(_ normalized: String?) -> String? {
        guard let normalized, !normalized.isEmpty else { return nil }
        let lower = normalized.lowercased()
        let genericPlaceholders: Set<String> = [
            "iphone", "ipad", "windows", "设备",
            "unknown", "null", "(null)", "ble device", "bluetooth device"
        ]
        if genericPlaceholders.contains(lower) {
            return nil
        }
        // Reject raw MAC addresses or bare UUID strings as user-facing display names.
        if normalized.range(
            of: "^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$",
            options: .regularExpression
        ) != nil {
            return nil
        }
        if UUID(uuidString: normalized) != nil {
            return nil
        }
        return normalized
    }
}

/// Bluetooth Low Energy HID-over-GATT (HOGP) peripheral transport.
///
/// Why BLE instead of Classic HIDP:
/// On modern macOS, `bluetoothd` permanently owns the Classic HID L2CAP PSMs (0x0011 / 0x0013)
/// and always acts as the HID *host*. When an iPhone (also an HID host) opens those PSMs toward
/// the Mac, `bluetoothd` claims the channels itself and they never reach the app. iOS, however,
/// natively accepts BLE HID keyboards/mice, and `CBPeripheralManager` can expose the HID service
/// as long as every SIG UUID is declared in its full 128-bit canonical form (the short `0x1812`
/// form is rejected as "system reserved").
///
/// Design notes (verified against iOS HOGP / AssistiveTouch virtual mouse behaviour):
/// - Encryption is mandatory on every HID attribute, which triggers bonding on first connect.
/// - Services are added in order: Battery -> Device Information -> HID (HID includes Battery).
/// - HID characteristic order matches Apple's HOGP stack:
///   Control Point -> Protocol Mode -> HID Information -> Boot Mouse / Boot Keyboard ->
///   Report Map (Mouse collection first) -> Report characteristics (Mouse first).
/// - A baseline (all-zero) input report is pushed as soon as a host subscribes.
/// - Rapid relative mouse moves queued while BLE TX is busy are coalesced (clamped to -127...127)
///   so the iOS virtual mouse pointer stays crisp and lag-free without losing button/scroll events.
public final class BLEHIDPeripheralTransport: NSObject, HIDTransport {

    // MARK: - GATT UUIDs (full 128-bit form required by CBPeripheralManager)

    private enum UUIDs {
        static func sig(_ short: String) -> CBUUID {
            CBUUID(string: "0000\(short)-0000-1000-8000-00805F9B34FB")
        }
        static let batteryService = sig("180F")
        static let deviceInfoService = sig("180A")
        static let hidService = sig("1812")
        /// Advertising payload uses the 16-bit alias.
        static let hidServiceAdvertised = CBUUID(string: "1812")

        static let reportReference = sig("2908")
        static let batteryLevel = sig("2A19")
        static let bootKeyboardInputReport = sig("2A22")
        static let bootKeyboardOutputReport = sig("2A32")
        static let bootMouseInputReport = sig("2A33")
        static let hidInformation = sig("2A4A")
        static let reportMap = sig("2A4B")
        static let hidControlPoint = sig("2A4C")
        static let report = sig("2A4D")
        static let protocolMode = sig("2A4E")
        static let manufacturerName = sig("2A29")
        static let modelNumber = sig("2A24")
        static let pnpID = sig("2A50")

        // Reverse-GATT inspection UUIDs (Central/Peripheral client side uses 16-bit SIG & 128-bit Apple UUIDs).
        static let ancsService = CBUUID(string: BLEPeerClassifier.ancsServiceUUID)
        static let amsService = CBUUID(string: BLEPeerClassifier.amsServiceUUID)
        static let inspectGenericAccessService = CBUUID(string: "1800")
        static let inspectGenericAccessServiceFull = sig("1800")
        static let inspectDeviceInfoService = CBUUID(string: "180A")
        static let inspectGapDeviceName = CBUUID(string: "2A00")
        static let inspectGapDeviceNameFull = sig("2A00")
        static let inspectGapAppearance = CBUUID(string: "2A01")
        static let inspectGapAppearanceFull = sig("2A01")
        static let inspectManufacturerName = CBUUID(string: "2A29")
        static let inspectModelNumber = CBUUID(string: "2A24")
    }

    private struct CachedPeerIdentity: Codable, Equatable {
        var targetOS: TargetOperatingSystem
        var formFactor: DeviceFormFactorPreset?
        var displayName: String?
        var updatedAt: Date
    }

    private struct PeerInspectionEvidence {
        var peripheralName: String?
        var manufacturer: String?
        var modelNumber: String?
        var gapAppearance: UInt16?
        var serviceUUIDs: Set<String> = []
        var didCompleteServiceDiscovery: Bool = false
        var receivedEarlyKeyboardLEDWrite: Bool = false
        var bondedComputerNames: Set<String> = []
        var bondedPhoneNames: Set<String> = []
    }

    private struct ReportKey: Hashable {
        let id: UInt8
        let type: UInt8 // 1 = input, 2 = output
    }

    private struct PendingNotification {
        var data: Data
        let characteristic: CBMutableCharacteristic
        let targetCentral: CBCentral
        let reportID: HIDReportID?
        let isBootReport: Bool
    }

    /// Per-channel HID subscription snapshot reported to the UI (privacy-safe).
    public struct SubscribedChannels: Equatable, Sendable {
        public var mouse: Bool
        public var keyboard: Bool
        public var consumer: Bool

        public init(mouse: Bool = false, keyboard: Bool = false, consumer: Bool = false) {
            self.mouse = mouse
            self.keyboard = keyboard
            self.consumer = consumer
        }

        public var anySubscribed: Bool { mouse || keyboard || consumer }
    }

    // MARK: - HIDTransport

    public var state: TransportConnectionState {
        withLock { _state }
    }
    public var onStateChanged: ((TransportConnectionState) -> Void)?
    public var onDiagnosticLog: ((String) -> Void)?
    public var onPacketSent: ((HIDReportID) -> Void)?

    /// Fires whenever iPhone subscribes/unsubscribes individual HID input channels (mouse/keyboard/consumer).
    public var onSubscribedChannelsChanged: ((SubscribedChannels) -> Void)?

    /// Fires whenever the list of simultaneously connected BLE HID peers (or their channel status) changes.
    public var onConnectedPeersChanged: (([ConnectedHIDPeer]) -> Void)?

    /// Fires whenever BLE advertising starts or stops (e.g. continuing background advertising for a 2nd iPhone).
    public var onAdvertisingStateChanged: ((Bool) -> Void)?

    /// Fires whenever a complete encrypted Wire record is reassembled from BLE Bulk GATT (`BULK_UPLINK`)
    /// or received over an open encrypted BLE L2CAP CoC stream.
    public var onBulkRecordReceived: ((_ centralID: String, _ channelID: UInt8, _ sealedRecord: Data) -> Void)? {
        get { withLock { _onBulkRecordReceived } }
        set { withLock { _onBulkRecordReceived = newValue } }
    }

    /// Stable 16-byte host device UUID advertised in `CAPABILITY_PSM` (`B75C0002-...`).
    public let hostDeviceID: UUID

    /// True if at least one connected peer is ready for BLE Bulk transfer (GATT downlink or L2CAP CoC).
    public var hasBulkCapablePeer: Bool {
        if bulkEngine.hasSubscribedDownlinkPeer {
            return true
        }
        return withLock { _l2capSessions.values.contains { $0.isOpen } }
    }

    /// True if `centralID` currently has an active BLE Bulk channel (GATT downlink or L2CAP CoC).
    public func isBulkReady(for centralID: String) -> Bool {
        if bulkEngine.isDownlinkSubscribed(for: centralID) {
            return true
        }
        let key = centralID.uppercased()
        return withLock { _l2capSessions[key]?.isOpen == true }
    }

    /// Published encrypted BLE L2CAP CoC PSM (`0` when unavailable or not yet published).
    public var publishedBulkL2CAPPSM: UInt16 {
        withLock { _publishedBulkL2CAPPSM }
    }

    /// Rolling 256-entry snapshot of P0 HID dispatch intervals in milliseconds (V-04 telemetry).
    public var hidDispatchIntervalsSnapshotMs: [Double] {
        qosScheduler.hidDispatchIntervalsSnapshotMs
    }

    /// Service UUIDs placed in `CBAdvertisementDataServiceUUIDsKey`.
    /// Strictly `0x1812` ONLY — `B75C0001` is NEVER advertised so Windows `HidBthLE.sys` PnP is unaffected.
    public static var advertisedServiceUUIDs: [CBUUID] {
        [UUIDs.hidServiceAdvertised]
    }

    /// Encodes the live 21-byte `CAPABILITY_PSM` read value (`[1B ver=1][2B BE maxPayload=509][2B BE l2capPSM][16B hostDeviceID]`).
    public func currentBulkCapabilityPayload() -> Data {
        BLEBulkCapabilityPayload(
            version: BLEBulkCapabilityPayload.currentVersion,
            maxPayload: UInt16(BLEBulkSessionEngine.defaultMaxATTValueLength),
            l2capPSM: publishedBulkL2CAPPSM,
            hostDeviceID: hostDeviceID
        ).encode()
    }

    /// Sends a sealed Wire Protocol record over BLE Bulk (preferring an open encrypted L2CAP CoC channel,
    /// otherwise fragmenting over Custom Bulk GATT `BULK_DOWNLINK` under P0 HID preemption & credit control).
    @discardableResult
    public func sendBulkRecord(_ sealedRecord: Data, channelID: UInt8, to centralID: String?) -> Bool {
        guard !sealedRecord.isEmpty, sealedRecord.count <= BLEBulkSessionEngine.maxRecordBytes else {
            return false
        }

        let resolvedTargetID: String?
        if let centralID {
            resolvedTargetID = centralID
        } else {
            resolvedTargetID = resolveDefaultBulkTargetID()
        }
        guard let targetID = resolvedTargetID else { return false }

        // Prefer encrypted L2CAP CoC stream when peer has opened one.
        let l2capSession: BLEL2CAPStreamSession? = withLock {
            _l2capSessions[targetID.uppercased()]
        }
        if let l2capSession, l2capSession.isOpen {
            return l2capSession.send(sealedRecord: sealedRecord, channelID: channelID)
        }

        // Fall back to Custom Bulk GATT (`B75C0003`) with sliding-window credit flow control.
        guard bulkEngine.enqueueOutboundRecord(sealedRecord, channelID: channelID, for: targetID) != nil else {
            return false
        }
        queue.async { [weak self] in
            self?.drainPending()
        }
        return true
    }

    public var subscribedChannels: SubscribedChannels {
        withLock { _channels }
    }

    public var connectedPeers: [ConnectedHIDPeer] {
        withLock { _connectedPeers }
    }

    public var isBLEAdvertising: Bool {
        withLock { _isBLEAdvertising }
    }

    public var isBluetoothPoweredOn: Bool {
        withLock { _isPoweredOn }
    }

    /// Name actually placed in the BLE advertisement (note: macOS overrides GAP name with host computer name).
    public var advertisedLocalName: String {
        withLock { _localName }
    }

    /// True once all currently targeted keyboard peers have read the v4 HID Report Map (`0x2A4B`).
    public var isDescriptorFresh: Bool {
        withLock { _isDescriptorFresh }
    }

    // MARK: - Private State

    private static let descriptorSchemaDefaultsKey = "com.btscreen.hidDescriptor.v5.centrals"
    private static let descriptorBootIDDefaultsKey = "com.btscreen.hidDescriptor.v5.bootID"
    private static let peerIdentityDefaultsKey = "com.btscreen.blePeerIdentity.v1"
    private static let localDeviceIDDefaultsKey = "com.btscreen.lan.localDeviceID.v1"
    private static let fallbackProcessBootID = UUID().uuidString
    private static let earlyKeyboardLEDWindowSeconds: TimeInterval = 3.0
    private static let maxConcurrentCentrals = 4
    private let queue = DispatchQueue(label: "com.btscreen.ble.hid", qos: .userInteractive)
    private let stateLock = NSLock()
    private let logger = Logger(subsystem: "com.btscreen.app", category: "ble-hid")

    private var _state: TransportConnectionState = .idle
    private var _localName: String
    private var _channels = SubscribedChannels()
    private var _connectedPeers: [ConnectedHIDPeer] = []
    private var _isBLEAdvertising = false
    private var _isPoweredOn = true
    private var _isDescriptorFresh = false
    private var _publishedBulkL2CAPPSM: UInt16 = 0
    private var _onBulkRecordReceived: ((String, UInt8, Data) -> Void)?
    private var _l2capSessions: [String: BLEL2CAPStreamSession] = [:]
    private var _primaryTargetID: String?

    private let bulkEngine = BLEBulkSessionEngine()
    private let qosScheduler = BLEHIDBulkQoSScheduler()

    private var manager: CBPeripheralManager?
    private var centralInspector: CBCentralManager?
    private var inspectedPeripherals: [UUID: CBPeripheral] = [:]
    private var inspectionTimeoutItems: [UUID: DispatchWorkItem] = [:]
    private var pendingInspectionUUIDs: Set<UUID> = []
    private var inspectionEvidence: [UUID: PeerInspectionEvidence] = [:]
    private var resolvedPeerIdentities: [UUID: BLEPeerClassifier.Classification] = [:]
    private var cachedPeerIdentities: [String: CachedPeerIdentity]?

    private var pendingReconnectUUIDs: Set<UUID> = []
    private var reconnectPokePeripherals: [UUID: CBPeripheral] = [:]
    private var reconnectTimeoutItems: [UUID: DispatchWorkItem] = [:]

    private var wantsAdvertising = false
    private var keepAdvertisingWhenConnected = true
    private var multiCentralAdvRestartArmed = false
    private var advertisingGeneration: UInt64 = 0
    private var advertisingRestartInFlight = false
    private var suppressNextStartAdvertisingLog = false
    private var lastGATTActivityAt: Date = .distantPast
    private var watchdogTimer: DispatchSourceTimer?
    private var servicesInstalled = false
    private var installingServices = false
    private var bulkL2CAPPublished = false
    private var bulkL2CAPPublishing = false

    private var batteryService: CBMutableService?
    private var deviceInfoService: CBMutableService?
    private var hidService: CBMutableService?
    private var bulkService: CBMutableService?
    private var serviceChangedDummy: CBMutableService?
    private var serviceChangedPulseRemovalItem: DispatchWorkItem?
    private var serviceChangedWorkItem: DispatchWorkItem?
    private var serviceChangedArmed = false

    private var batteryLevelChar: CBMutableCharacteristic?
    private var bootMouseInputChar: CBMutableCharacteristic?
    private var bootKeyboardInputChar: CBMutableCharacteristic?
    private var bootKeyboardOutputChar: CBMutableCharacteristic?
    private var reportChars: [ReportKey: CBMutableCharacteristic] = [:]
    private var bulkCapabilityPSMChar: CBMutableCharacteristic?
    private var bulkDownlinkChar: CBMutableCharacteristic?
    private var bulkUplinkChar: CBMutableCharacteristic?
    private var bulkFlowControlChar: CBMutableCharacteristic?

    private var centrals: [UUID: CBCentral] = [:]
    private var connectedOrder: [UUID] = []
    private var connectedAtByCentral: [UUID: Date] = [:]
    private var targetSelection: HIDTargetSelection = .default
    private var subscriptions: [UUID: Set<CBUUID>] = [:]
    private var reportSubscribers: [UUID: Set<UInt8>] = [:]
    private var bootMouseSubscribers: Set<UUID> = []
    private var bootKeyboardSubscribers: Set<UUID> = []

    /// Last stable state returned on ATT Read requests (relative pointer deltas are always zeroed).
    private var cachedInputs: [UInt8: Data] = [
        HIDReportID.keyboard.rawValue: Data(KeyboardReport.empty.payloadBytes),
        HIDReportID.pointer.rawValue: Data(PointerReport.empty.payloadBytes),
        HIDReportID.consumer.rawValue: Data(ConsumerReport.empty.payloadBytes)
    ]
    private var cachedBootMouse = Data(PointerReport.empty.bootPayloadBytes)

    private var pendingNotifications: [PendingNotification] = []
    private static let maxPendingNotifications = 256
    private var delayedKeyboardDrainScheduled = false
    private var delayedBulkDrainScheduled = false
    private var bulkPauseResumeScheduled = false

    /// Per-central HID protocol mode (`0x01` = Report Protocol default, `0x00` = Boot Protocol).
    private var protocolModeByCentral: [UUID: UInt8] = [:]
    /// Centrals that have read `Report Map (0x2A4B)` during the current connection window.
    private var reportMapReadCentralsThisSession: Set<UUID> = []
    private var ledState: UInt8 = 0x00

    // HID Information: bcdHID 1.11, country 0, flags = RemoteWake(0x01) | NormallyConnectable(0x02)
    private static let hidInformationValue = Data([0x11, 0x01, 0x00, 0x03])
    // PnP ID: source USB-IF (0x02), pid.codes vendor 0x1209, product 0xB702, version 1.1
    private static let pnpValue = Data([0x02, 0x09, 0x12, 0x02, 0xB7, 0x01, 0x01])

    // MARK: - Init & Deinit

    public init(deviceName: String = "btScreen", hostDeviceID: UUID? = nil) {
        self._localName = Self.sanitizedLocalName(deviceName)
        self.hostDeviceID = hostDeviceID ?? Self.loadOrCreateHostDeviceID()
        super.init()
        Self.invalidateDescriptorCacheIfRebooted()
    }

    deinit {
        watchdogTimer?.setEventHandler {}
        watchdogTimer?.cancel()
        watchdogTimer = nil
        serviceChangedPulseRemovalItem?.cancel()
        serviceChangedWorkItem?.cancel()
        for (_, item) in inspectionTimeoutItems {
            item.cancel()
        }
        for (_, item) in reconnectTimeoutItems {
            item.cancel()
        }
    }

    // MARK: - Static Reconnect / Discovery Helpers

    public static func currentSystemBootIdentifier() -> String {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        let result = withUnsafeMutablePointer(to: &bootTime) { ptr in
            sysctlbyname("kern.boottime", ptr, &size, nil, 0)
        }
        if result == 0, bootTime.tv_sec > 0 {
            return String(bootTime.tv_sec)
        }
        return fallbackProcessBootID
    }

    @discardableResult
    public static func invalidateDescriptorCacheIfRebooted(
        defaults: UserDefaults = .standard,
        currentBootID: String = currentSystemBootIdentifier()
    ) -> Bool {
        if defaults.string(forKey: descriptorBootIDDefaultsKey) != currentBootID {
            defaults.removeObject(forKey: descriptorSchemaDefaultsKey)
            defaults.set(currentBootID, forKey: descriptorBootIDDefaultsKey)
            return true
        }
        return false
    }

    public static func extractValidBLEPeerUUIDs(
        from ids: [String],
        excluding active: Set<UUID> = []
    ) -> [UUID] {
        var seen = active
        var result: [UUID] = []
        result.reserveCapacity(ids.count)
        for raw in ids {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let uuid = UUID(uuidString: trimmed) else { continue }
            if seen.insert(uuid).inserted {
                result.append(uuid)
            }
        }
        return result
    }

    public static func computeStaleSubscriberUUIDs(
        trackedReportSubscribers: [UUID: Set<UInt8>],
        trackedBootMouse: Set<UUID>,
        trackedBootKeyboard: Set<UUID>,
        liveSubscribedCentralIDs: Set<UUID>,
        connectedAt: [UUID: Date],
        now: Date,
        graceInterval: TimeInterval = 1.0
    ) -> Set<UUID> {
        var tracked = trackedBootMouse.union(trackedBootKeyboard)
        for (uuid, reportIDs) in trackedReportSubscribers where !reportIDs.isEmpty {
            tracked.insert(uuid)
        }
        var stale = Set<UUID>()
        for uuid in tracked where !liveSubscribedCentralIDs.contains(uuid) {
            let connectedTime = connectedAt[uuid] ?? .distantPast
            if now.timeIntervalSince(connectedTime) >= graceInterval {
                stale.insert(uuid)
            }
        }
        return stale
    }

    public static func purgeCachedPeerMetadata(
        for uuid: UUID,
        defaults: UserDefaults = .standard
    ) {
        let target = uuid.uuidString

        if let saved = defaults.stringArray(forKey: descriptorSchemaDefaultsKey) {
            let filtered = saved.filter { $0.caseInsensitiveCompare(target) != .orderedSame }
            if filtered.count != saved.count {
                defaults.set(filtered, forKey: descriptorSchemaDefaultsKey)
            }
        }

        if let data = defaults.data(forKey: peerIdentityDefaultsKey),
           var rawDict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let keysToRemove = rawDict.keys.filter { $0.caseInsensitiveCompare(target) == .orderedSame }
            if !keysToRemove.isEmpty {
                for key in keysToRemove {
                    rawDict.removeValue(forKey: key)
                }
                if let encoded = try? JSONSerialization.data(withJSONObject: rawDict) {
                    defaults.set(encoded, forKey: peerIdentityDefaultsKey)
                }
            }
        }
    }

    private static func loadOrCreateHostDeviceID(in defaults: UserDefaults = .standard) -> UUID {
        if let raw = defaults.string(forKey: localDeviceIDDefaultsKey),
           let existing = UUID(uuidString: raw) {
            return existing
        }
        let created = UUID()
        defaults.set(created.uuidString, forKey: localDeviceIDDefaultsKey)
        return created
    }

    public func updateDeviceName(_ name: String) {
        let resolved = Self.sanitizedLocalName(name)
        queue.async { [weak self] in
            guard let self else { return }
            let changed: Bool = self.withLock {
                let c = self._localName != resolved
                self._localName = resolved
                return c
            }
            if changed, self.manager?.isAdvertising == true {
                self.manager?.stopAdvertising()
                self.startAdvertisingIfReady()
            }
        }
    }

    /// Nudges bonded centrals (iOS) to invalidate cached GATT tables by cycling a temporary service,
    /// which causes macOS `bluetoothd` to send a GATT Service Changed indication (`0x2A05`).
    public func triggerGattCacheRefresh() {
        queue.async { [weak self] in
            self?.cycleServiceChanged(reason: "手动刷新 GATT 服务表")
        }
    }

    /// Controls whether BLE advertising continues after 1st device connects so a 2nd/3rd iPhone can join.
    public func setKeepAdvertisingWhenConnected(_ keep: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.keepAdvertisingWhenConnected = keep
            if !keep, self.isAnyHostConnected, self.manager?.isAdvertising == true {
                self.manager?.stopAdvertising()
                self.setBLEAdvertisingFlag(false)
            } else if keep, self.wantsAdvertising, self.connectedOrder.count < Self.maxConcurrentCentrals {
                self.scheduleMultiCentralAdvertisingRestart()
            }
        }
    }

    /// Explicitly restarts BLE advertising so an additional iPhone/iPad can discover & pair simultaneously.
    public func advertiseForAdditionalDevice() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsAdvertising = true
            self.keepAdvertisingWhenConnected = true
            self.startWatchdogTimerIfNeeded()
            if let manager = self.manager, manager.state == .poweredOn, self.servicesInstalled {
                self.forceRestartAdvertising(
                    delayMs: 120,
                    logMessage: "已开启多设备广播：可在另一台设备（iPhone / iPad / Windows）的蓝牙设置中连接本机。"
                )
            } else if self.ensurePeripheralManagerInitialized() {
                self.prepareAndAdvertise()
            }
        }
    }

    /// Proactively pokes previously paired BLE peers (bounded timeout) so bonded iOS/Windows hosts
    /// re-attach after macOS reboot or wake without toggling Bluetooth off/on.
    public func reconnectSavedPeers(_ peerIDs: [String], reason: String = "自动重连历史设备") {
        queue.async { [weak self] in
            self?.reconnectSavedPeersOnQueue(peerIDs, reason: reason)
        }
    }

    /// Purges all local cached metadata and active session state for a deleted BLE peer,
    /// pulses GATT Service Changed, and hard-restarts BLE advertising for clean re-discovery.
    public func forgetPeer(_ deviceID: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if let uuid = UUID(uuidString: deviceID) {
                Self.purgeCachedPeerMetadata(for: uuid)
                if var cache = self.cachedPeerIdentities {
                    for key in cache.keys where key.caseInsensitiveCompare(uuid.uuidString) == .orderedSame {
                        cache.removeValue(forKey: key)
                    }
                    self.cachedPeerIdentities = cache
                }
                if let central = self.centrals[uuid] {
                    self.sendZeroReleaseToCentral(central, releaseKeyboard: true, releasePointer: true)
                }
                self.evictPeerSessionState(for: uuid, clearPendingReconnect: true)
                self.updateSubscribedChannels()
            }

            self.wantsAdvertising = true
            self.startWatchdogTimerIfNeeded()
            if !self.isAnyHostConnected {
                self.cancelPendingServiceChangedCheck()
                self.transition(.advertising)
            }
            if let manager = self.manager, manager.state == .poweredOn, self.servicesInstalled {
                self.pulseServiceChangedMarker()
                self.forceRestartAdvertising(
                    delayMs: 180,
                    logMessage: "已重置蓝牙广播，可在手机蓝牙中重新搜索并连接本机"
                )
            } else if self.ensurePeripheralManagerInitialized() {
                self.prepareAndAdvertise()
            }
        }
    }

    /// Prunes ghost subscribers, pulses GATT Service Changed when idle, and hard-restarts advertising.
    public func forceRestartAdvertisingAndRefreshGatt() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsAdvertising = true
            self.startWatchdogTimerIfNeeded()
            self.pruneStaleSubscribers()
            if self.servicesInstalled, self.manager?.state == .poweredOn {
                if self.activePeerUUIDs().isEmpty {
                    self.pulseServiceChangedMarker()
                }
                self.forceRestartAdvertising(
                    delayMs: 180,
                    logMessage: "已强制刷新 BLE 蓝牙广播与服务状态"
                )
            } else if self.ensurePeripheralManagerInitialized() {
                self.prepareAndAdvertise()
            }
        }
    }

    /// Recovers BLE advertising, GATT freshness, and saved peers after macOS wakes from sleep.
    public func handleSystemWake(savedPeerIDs: [String]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pruneStaleSubscribers()
            if self.wantsAdvertising {
                self.startWatchdogTimerIfNeeded()
            }
            if self.manager?.state == .poweredOn {
                if self.servicesInstalled {
                    if self.activePeerUUIDs().isEmpty {
                        self.pulseServiceChangedMarker()
                        self.forceRestartAdvertising(delayMs: 180, logMessage: nil)
                    }
                } else if self.wantsAdvertising {
                    self.prepareAndAdvertise()
                }
            }
            if !savedPeerIDs.isEmpty {
                self.reconnectSavedPeersOnQueue(savedPeerIDs, reason: "系统唤醒自动重连历史设备")
            }
        }
    }

    /// Updates primary device & multi-device broadcast routing, releasing held keys on deselected peers.
    public func updateTargetSelection(_ selection: HIDTargetSelection) {
        queue.async { [weak self] in
            guard let self else { return }
            let orderedIDs = self.activePeerUUIDs().map(\.uuidString)
            let oldKB = Set(self.targetSelection.keyboardTargetIDs(among: orderedIDs))
            let oldPtr = Set(self.targetSelection.pointerTargetIDs(among: orderedIDs))

            self.targetSelection = selection
            self.withLock {
                self._primaryTargetID = selection.primaryDeviceID
            }

            let newKB = Set(selection.keyboardTargetIDs(among: orderedIDs))
            let newPtr = Set(selection.pointerTargetIDs(among: orderedIDs))

            for removedID in oldKB.subtracting(newKB) {
                if let uuid = UUID(uuidString: removedID), let central = self.centrals[uuid] {
                    self.sendZeroReleaseToCentral(central, releaseKeyboard: true, releasePointer: false)
                }
            }
            for removedID in oldPtr.subtracting(newPtr) {
                if let uuid = UUID(uuidString: removedID), let central = self.centrals[uuid] {
                    self.sendZeroReleaseToCentral(central, releaseKeyboard: false, releasePointer: true)
                }
            }

            self.updateSubscribedChannels()
        }
    }

    /// BLE advertisements have ~31 bytes; keep the name short so it is not truncated.
    private static func sanitizedLocalName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.utf8.count > 18 {
            return "btScreen"
        }
        return trimmed
    }

    // MARK: - Advertising lifecycle

    public func startAdvertising() throws {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsAdvertising = true
            self.startWatchdogTimerIfNeeded()
            if self.ensurePeripheralManagerInitialized() {
                self.prepareAndAdvertise()
            }
        }
    }

    public func stopAdvertising() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsAdvertising = false
            self.advertisingGeneration &+= 1
            self.advertisingRestartInFlight = false
            self.suppressNextStartAdvertisingLog = false
            self.stopWatchdogTimer()
            self.pendingReconnectUUIDs.removeAll()
            for uuid in Array(self.reconnectPokePeripherals.keys) {
                self.cancelReconnectPoke(for: uuid, restartAdvIfIdle: false)
            }
            for (_, item) in self.reconnectTimeoutItems {
                item.cancel()
            }
            self.reconnectTimeoutItems.removeAll()
            if !self.isAnyHostConnected {
                self.pendingInspectionUUIDs.removeAll()
                for uuid in Array(self.inspectedPeripherals.keys) {
                    self.finishPeripheralInspection(for: uuid)
                }
                for (_, item) in self.inspectionTimeoutItems {
                    item.cancel()
                }
                self.inspectionTimeoutItems.removeAll()
            }
            self.manager?.stopAdvertising()
            self.setBLEAdvertisingFlag(false)
            if !self.isAnyHostConnected {
                self.transition(.idle)
            }
            self.emitLog("已停止 BLE HID 广播。")
        }
    }

    public func pairedDevices() -> [BluetoothDeviceInfo] {
        withLock {
            _connectedPeers.map { peer in
                BluetoothDeviceInfo(
                    id: peer.id,
                    name: Self.resolvedDeviceDisplayName(for: peer),
                    address: peer.id,
                    isConnected: true,
                    isLikelyIOS: peer.targetOS == .ios
                )
            }
        }
    }

    public func connect(to address: String) throws {
        emitLog("BLE HID 模式下由远端设备主动连接：请在 iPhone/iPad 或 Windows 蓝牙设置中点击本机电脑名。")
        try startAdvertising()
    }

    public func disconnect() {
        releaseAll()
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingReconnectUUIDs.removeAll()
            self.resetTransientSessionState(clearServices: false)
            self.transition(self.wantsAdvertising ? .advertising : .idle)
            if self.wantsAdvertising {
                self.forceRestartAdvertising(delayMs: 160)
            }
            self.emitLog("已停止向已连接设备发送 HID 报文（如需彻底断开，请在对应设备的蓝牙设置中断开）。")
        }
    }

    // MARK: - Report transmission

    public func sendKeyboardReport(_ report: KeyboardReport) {
        let payload = Data(report.payloadBytes)
        qosScheduler.recordHIDActivity()
        queue.async { [weak self] in
            guard let self else { return }
            self.qosScheduler.recordHIDActivity()
            self.cachedInputs[HIDReportID.keyboard.rawValue] = payload
            let reportChar = self.reportChars[ReportKey(id: HIDReportID.keyboard.rawValue, type: 1)]
            self.notifyPerCentralProtocolMode(
                reportPayload: payload,
                bootPayload: payload,
                reportChar: reportChar,
                bootChar: self.bootKeyboardInputChar,
                isPointer: false,
                reportID: .keyboard
            )
        }
    }

    public func sendPointerReport(_ report: PointerReport) {
        let payload = Data(report.payloadBytes)
        let bootPayload = Data(report.bootPayloadBytes)
        let readStablePayload = Data(PointerReport(buttons: report.buttons).payloadBytes)
        let readStableBootPayload = Data(PointerReport(buttons: report.buttons).bootPayloadBytes)
        qosScheduler.recordHIDActivity()

        queue.async { [weak self] in
            guard let self else { return }
            self.qosScheduler.recordHIDActivity()
            // Keep relative axes zeroed for ATT Read requests so re-reads never replay phantom motion.
            self.cachedInputs[HIDReportID.pointer.rawValue] = readStablePayload
            self.cachedBootMouse = readStableBootPayload
            let reportChar = self.reportChars[ReportKey(id: HIDReportID.pointer.rawValue, type: 1)]
            self.notifyPerCentralProtocolMode(
                reportPayload: payload,
                bootPayload: bootPayload,
                reportChar: reportChar,
                bootChar: self.bootMouseInputChar,
                isPointer: true,
                reportID: .pointer
            )
        }
    }

    public func sendConsumerReport(_ report: ConsumerReport) {
        let payload = Data(report.payloadBytes)
        qosScheduler.recordHIDActivity()
        queue.async { [weak self] in
            guard let self else { return }
            self.qosScheduler.recordHIDActivity()
            self.cachedInputs[HIDReportID.consumer.rawValue] = payload
            guard let char = self.reportChars[ReportKey(id: HIDReportID.consumer.rawValue, type: 1)] else { return }
            self.notify(payload, on: char, isPointer: false, reportID: .consumer, isBootReport: false)
        }
    }

    public func releaseAll() {
        let emptyKB = Data(KeyboardReport.empty.payloadBytes)
        let emptyPtr = Data(PointerReport.empty.payloadBytes)
        let emptyBootPtr = Data(PointerReport.empty.bootPayloadBytes)
        let emptyConsumer = Data(ConsumerReport.empty.payloadBytes)
        queue.async { [weak self] in
            guard let self else { return }
            self.cachedInputs[HIDReportID.keyboard.rawValue] = emptyKB
            self.cachedInputs[HIDReportID.pointer.rawValue] = emptyPtr
            self.cachedInputs[HIDReportID.consumer.rawValue] = emptyConsumer
            self.cachedBootMouse = emptyBootPtr
            // Release all keys/buttons across EVERY connected peer regardless of current routing filter!
            for central in self.centrals.values {
                self.sendZeroReleaseToCentral(central, releaseKeyboard: true, releasePointer: true)
            }
        }
    }

    private func sendZeroReleaseToCentral(_ central: CBCentral, releaseKeyboard: Bool, releasePointer: Bool) {
        if releaseKeyboard {
            let emptyKB = Data(KeyboardReport.empty.payloadBytes)
            let emptyConsumer = Data(ConsumerReport.empty.payloadBytes)
            if let char = reportChars[ReportKey(id: HIDReportID.keyboard.rawValue, type: 1)],
               subscribedCentrals(for: char).contains(where: { $0.identifier == central.identifier }) {
                deliverOrQueue(emptyKB, on: char, to: central, reportID: nil, isBootReport: false)
            }
            if let bootChar = bootKeyboardInputChar,
               subscribedCentrals(for: bootChar).contains(where: { $0.identifier == central.identifier }) {
                deliverOrQueue(emptyKB, on: bootChar, to: central, reportID: nil, isBootReport: true)
            }
            if let cChar = reportChars[ReportKey(id: HIDReportID.consumer.rawValue, type: 1)],
               subscribedCentrals(for: cChar).contains(where: { $0.identifier == central.identifier }) {
                deliverOrQueue(emptyConsumer, on: cChar, to: central, reportID: nil, isBootReport: false)
            }
        }
        if releasePointer {
            let emptyPtr = Data(PointerReport.empty.payloadBytes)
            let emptyBootPtr = Data(PointerReport.empty.bootPayloadBytes)
            if let pChar = reportChars[ReportKey(id: HIDReportID.pointer.rawValue, type: 1)],
               subscribedCentrals(for: pChar).contains(where: { $0.identifier == central.identifier }) {
                deliverOrQueue(emptyPtr, on: pChar, to: central, reportID: nil, isBootReport: false)
            }
            if let bootMouse = bootMouseInputChar,
               subscribedCentrals(for: bootMouse).contains(where: { $0.identifier == central.identifier }) {
                deliverOrQueue(emptyBootPtr, on: bootMouse, to: central, reportID: nil, isBootReport: true)
            }
        }
    }

    private func resolveTargetCentrals(for char: CBMutableCharacteristic, isPointer: Bool) -> [CBCentral] {
        let subscribed = subscribedCentrals(for: char)
        guard !subscribed.isEmpty else { return [] }
        let orderedIDs = activePeerUUIDs().map(\.uuidString)
        let allowed = Set(
            isPointer
                ? targetSelection.pointerTargetIDs(among: orderedIDs)
                : targetSelection.keyboardTargetIDs(among: orderedIDs)
        )
        return subscribed.filter { allowed.contains($0.identifier.uuidString) }
    }

    private func notifyPerCentralProtocolMode(
        reportPayload: Data,
        bootPayload: Data,
        reportChar: CBMutableCharacteristic?,
        bootChar: CBMutableCharacteristic?,
        isPointer: Bool,
        reportID: HIDReportID
    ) {
        let orderedIDs = activePeerUUIDs().map(\.uuidString)
        let allowed = Set(
            isPointer
                ? targetSelection.pointerTargetIDs(among: orderedIDs)
                : targetSelection.keyboardTargetIDs(among: orderedIDs)
        )
        guard !allowed.isEmpty else { return }

        let reportSubs = Set((reportChar.map { subscribedCentrals(for: $0) } ?? []).map(\.identifier))
        let bootSubs = Set((bootChar.map { subscribedCentrals(for: $0) } ?? []).map(\.identifier))

        var deliveredImmediately = false
        var primaryCounted = false

        for uuid in connectedOrder {
            guard allowed.contains(uuid.uuidString), let central = centrals[uuid] else { continue }
            let mode = protocolModeByCentral[uuid] ?? 0x01
            let hasReport = reportChar != nil && reportSubs.contains(uuid)
            let hasBoot = bootChar != nil && bootSubs.contains(uuid)

            if mode == 0x00, hasBoot, let bootChar {
                let tag: HIDReportID? = primaryCounted ? nil : reportID
                primaryCounted = true
                if deliverOrQueue(bootPayload, on: bootChar, to: central, reportID: tag, isBootReport: true) {
                    deliveredImmediately = true
                }
                continue
            }

            if hasReport, let reportChar {
                let tag: HIDReportID? = primaryCounted ? nil : reportID
                primaryCounted = true
                if deliverOrQueue(reportPayload, on: reportChar, to: central, reportID: tag, isBootReport: false) {
                    deliveredImmediately = true
                }
            }
            if hasBoot, let bootChar {
                let tag: HIDReportID? = (!hasReport && !primaryCounted) ? reportID : nil
                if tag != nil { primaryCounted = true }
                if deliverOrQueue(bootPayload, on: bootChar, to: central, reportID: tag, isBootReport: true) {
                    deliveredImmediately = true
                }
            }
        }

        if deliveredImmediately {
            onPacketSent?(reportID)
        }
    }

    private func notify(
        _ data: Data,
        on char: CBMutableCharacteristic,
        isPointer: Bool,
        reportID: HIDReportID?,
        isBootReport: Bool
    ) {
        let recipients = resolveTargetCentrals(for: char, isPointer: isPointer)
        guard !recipients.isEmpty else { return }

        var deliveredImmediately = false
        var primaryCounted = false
        for central in recipients {
            let reportTag: HIDReportID? = primaryCounted ? nil : reportID
            primaryCounted = true
            if deliverOrQueue(data, on: char, to: central, reportID: reportTag, isBootReport: isBootReport) {
                deliveredImmediately = true
            }
        }
        if deliveredImmediately, let reportID {
            onPacketSent?(reportID)
        }
    }

    @discardableResult
    private func deliverOrQueue(
        _ data: Data,
        on char: CBMutableCharacteristic,
        to central: CBCentral,
        reportID: HIDReportID?,
        isBootReport: Bool
    ) -> Bool {
        guard let manager else { return false }
        let hasPendingForPeer = pendingNotifications.contains { $0.targetCentral.identifier == central.identifier }
        if !hasPendingForPeer, manager.updateValue(data, for: char, onSubscribedCentrals: [central]) {
            qosScheduler.recordHIDDispatch()
            return true
        }
        enqueuePending(
            PendingNotification(
                data: data,
                characteristic: char,
                targetCentral: central,
                reportID: reportID,
                isBootReport: isBootReport
            )
        )
        return false
    }

    /// Coalesces consecutive pure-motion pointer updates per target central when BLE TX backs up,
    /// so one slower iPhone never delays or distorts pointer motion on another iPhone.
    private func enqueuePending(_ item: PendingNotification) {
        if item.reportID == .pointer || item.isBootReport,
           let lastIndex = pendingNotifications.lastIndex(where: {
               $0.targetCentral.identifier == item.targetCentral.identifier
           }),
           pendingNotifications[lastIndex].characteristic === item.characteristic,
           let merged = Self.coalescePointerMotion(existing: pendingNotifications[lastIndex].data, incoming: item.data) {
            pendingNotifications[lastIndex].data = merged
            return
        }

        if pendingNotifications.count >= Self.maxPendingNotifications {
            // Drop oldest pointer motion first; never drop keyboard/consumer state changes.
            if let idx = pendingNotifications.firstIndex(where: { $0.reportID == .pointer }) {
                pendingNotifications.remove(at: idx)
            } else {
                pendingNotifications.removeFirst()
            }
        }
        pendingNotifications.append(item)
    }

    private static func coalescePointerMotion(existing: Data, incoming: Data) -> Data? {
        guard existing.count == incoming.count, existing.count == 4 || existing.count == 5 else { return nil }
        // Only coalesce when button mask matches and neither packet carries wheel/pan scroll.
        guard existing[0] == incoming[0] else { return nil }
        guard existing[3] == 0 && incoming[3] == 0 else { return nil }
        if existing.count == 5, existing[4] != 0 || incoming[4] != 0 { return nil }

        let sumX = Int(Int8(bitPattern: existing[1])) + Int(Int8(bitPattern: incoming[1]))
        let sumY = Int(Int8(bitPattern: existing[2])) + Int(Int8(bitPattern: incoming[2]))
        // If summing overflows a single Int8 packet, keep them separate to preserve full travel distance.
        guard (-127...127).contains(sumX), (-127...127).contains(sumY) else { return nil }

        var merged = existing
        merged[1] = UInt8(bitPattern: Int8(sumX))
        merged[2] = UInt8(bitPattern: Int8(sumY))
        return merged
    }

    private func drainPending() {
        guard let manager else { return }
        var blockedBulkCentrals = Set<UUID>()

        let summary = qosScheduler.runDrainSlice(
            drainP0HID: {
                let sent = drainP0HIDNotifications(using: manager)
                return (sentCount: sent, stillHasPending: !pendingNotifications.isEmpty)
            },
            drainFlowControl: {
                drainBulkFlowControlPDUs(using: manager)
            },
            sendNextP1Bulk: { now in
                sendOneP1BulkFragment(using: manager, now: now, blockedCentrals: &blockedBulkCentrals)
            }
        )

        if summary.bulkThrottledByHID && bulkEngine.hasAnyReadyOutbound() {
            scheduleDelayedBulkDrain(afterMs: 15)
        }
    }

    private func drainP0HIDNotifications(using manager: CBPeripheralManager) -> Int {
        var blockedCentrals = Set<UUID>()
        var sentKeyboardStateCentrals = Set<UUID>()
        var deferredKeyboardStateExists = false
        var sentCount = 0
        var idx = 0
        while idx < pendingNotifications.count {
            let item = pendingNotifications[idx]
            let peerID = item.targetCentral.identifier
            if blockedCentrals.contains(peerID) {
                idx += 1
                continue
            }
            let stillSubscribed = subscribedCentrals(for: item.characteristic).contains { $0.identifier == peerID }
            if !stillSubscribed {
                pendingNotifications.remove(at: idx)
                continue
            }
            let isKeyboardOrConsumer = (item.reportID == .keyboard || item.reportID == .consumer || (item.isBootReport && item.data.count == 8))
            if isKeyboardOrConsumer && sentKeyboardStateCentrals.contains(peerID) {
                // Never burst two keyboard state transitions (e.g. ⌘+C down + C up) inside the same
                // sub-millisecond drain pass; spacing by >=24ms guarantees iOS UIKeyCommand recognition.
                deferredKeyboardStateExists = true
                idx += 1
                continue
            }
            if manager.updateValue(item.data, for: item.characteristic, onSubscribedCentrals: [item.targetCentral]) {
                pendingNotifications.remove(at: idx)
                sentCount += 1
                qosScheduler.recordHIDDispatch()
                if isKeyboardOrConsumer {
                    sentKeyboardStateCentrals.insert(peerID)
                }
                if let reportID = item.reportID { onPacketSent?(reportID) }
            } else {
                blockedCentrals.insert(peerID)
                idx += 1
            }
        }

        if deferredKeyboardStateExists && !delayedKeyboardDrainScheduled {
            delayedKeyboardDrainScheduled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(24)) { [weak self] in
                guard let self else { return }
                self.delayedKeyboardDrainScheduled = false
                self.drainPending()
            }
        }
        return sentCount
    }

    private func drainBulkFlowControlPDUs(using manager: CBPeripheralManager) -> Int {
        guard let flowChar = bulkFlowControlChar else { return 0 }
        let flowSubs = Set(subscribedCentrals(for: flowChar).map(\.identifier))
        var sent = 0
        for centralID in bulkEngine.centralIDsWithPendingFlowControl() {
            guard let uuid = UUID(uuidString: centralID),
                  let central = centrals[uuid],
                  flowSubs.contains(uuid)
            else { continue }

            while let packet = bulkEngine.peekNextFlowControlPacket(for: centralID) {
                if manager.updateValue(packet.wireData, for: flowChar, onSubscribedCentrals: [central]) {
                    bulkEngine.markFlowControlPacketSent(for: centralID)
                    sent += 1
                } else {
                    break
                }
            }
        }
        return sent
    }

    private func sendOneP1BulkFragment(
        using manager: CBPeripheralManager,
        now: TimeInterval,
        blockedCentrals: inout Set<UUID>
    ) -> BLEHIDBulkQoSScheduler.BulkSendStep {
        guard let downlinkChar = bulkDownlinkChar else { return .noneReady }
        let readyIDs = bulkEngine.centralIDsWithReadyOutbound(now: now)
        guard !readyIDs.isEmpty else { return .noneReady }

        let downlinkSubs = Set(subscribedCentrals(for: downlinkChar).map(\.identifier))
        var sawBlocked = false

        for centralID in readyIDs {
            guard let uuid = UUID(uuidString: centralID) else { continue }
            if blockedCentrals.contains(uuid) {
                sawBlocked = true
                continue
            }
            guard let central = centrals[uuid], downlinkSubs.contains(uuid) else {
                bulkEngine.setDownlinkSubscribed(false, for: centralID)
                continue
            }
            bulkEngine.updateMaxPayload(for: centralID, maxUpdateValueLength: central.maximumUpdateValueLength)
            guard let fragment = bulkEngine.peekNextOutboundFragment(for: centralID, now: now) else {
                continue
            }
            if manager.updateValue(fragment.wireData, for: downlinkChar, onSubscribedCentrals: [central]) {
                bulkEngine.markOutboundFragmentSent(fragment)
                return .sent
            } else {
                blockedCentrals.insert(uuid)
                sawBlocked = true
            }
        }
        return sawBlocked ? .txBackpressure : .noneReady
    }

    private func scheduleDelayedBulkDrain(afterMs delayMs: Int) {
        guard !delayedBulkDrainScheduled else { return }
        delayedBulkDrainScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(max(1, delayMs))) { [weak self] in
            guard let self else { return }
            self.delayedBulkDrainScheduled = false
            self.drainPending()
        }
    }

    private func scheduleBulkPauseResume(afterMs delayMs: Int) {
        guard delayMs > 0, !bulkPauseResumeScheduled else { return }
        bulkPauseResumeScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(delayMs + 1)) { [weak self] in
            guard let self else { return }
            self.bulkPauseResumeScheduled = false
            self.drainPending()
        }
    }

    private func resolveDefaultBulkTargetID() -> String? {
        var readyIDs: [String] = []
        let openL2CAPIDs: [String] = withLock {
            _l2capSessions.values.filter(\.isOpen).map(\.peerID)
        }
        for id in openL2CAPIDs {
            if !readyIDs.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
                readyIDs.append(id)
            }
        }
        for id in bulkEngine.subscribedDownlinkCentralIDs {
            if !readyIDs.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
                readyIDs.append(id)
            }
        }
        guard !readyIDs.isEmpty else { return nil }
        if let preferred = withLock({ _primaryTargetID }),
           let matched = readyIDs.first(where: { $0.caseInsensitiveCompare(preferred) == .orderedSame }) {
            return matched
        }
        return readyIDs.first
    }

    private func subscribedCentrals(for char: CBMutableCharacteristic) -> [CBCentral] {
        if let subscribed = char.subscribedCentrals, !subscribed.isEmpty {
            return subscribed
        }
        return []
    }

    private var isAnyHostConnected: Bool {
        !activePeerUUIDs().isEmpty
    }

    private func activePeerUUIDs() -> [UUID] {
        connectedOrder.filter { uuid in
            let reports = reportSubscribers[uuid] ?? []
            return !reports.isEmpty || bootMouseSubscribers.contains(uuid) || bootKeyboardSubscribers.contains(uuid)
        }
    }

    private func updateSubscribedChannels() {
        let activeUUIDs = activePeerUUIDs()
        let peers: [ConnectedHIDPeer] = activeUUIDs.map { uuid in
            let reports = reportSubscribers[uuid] ?? []
            let identity = resolvedPeerIdentities[uuid]
            return ConnectedHIDPeer(
                id: uuid.uuidString,
                mouseSubscribed: reports.contains(HIDReportID.pointer.rawValue) || bootMouseSubscribers.contains(uuid),
                keyboardSubscribed: reports.contains(HIDReportID.keyboard.rawValue) || bootKeyboardSubscribers.contains(uuid),
                consumerSubscribed: reports.contains(HIDReportID.consumer.rawValue),
                isDescriptorFresh: hasCentralReadCurrentDescriptor(uuid),
                connectedAt: connectedAtByCentral[uuid] ?? Date(),
                transportKind: .ble,
                targetOS: identity?.targetOS ?? .ios,
                remoteDisplays: [],
                displayName: identity?.cleanDisplayName,
                hasResolvedOS: identity?.isConfident ?? false,
                detectedFormFactor: identity?.formFactor
            )
        }

        let orderedIDs = peers.map(\.id)
        let primaryID = targetSelection.resolvedPrimaryID(among: orderedIDs)
        let kbTargetIDs = Set(targetSelection.keyboardTargetIDs(among: orderedIDs))
        let primaryPeer = peers.first(where: { $0.id == primaryID }) ?? peers.first

        let nextChannels = SubscribedChannels(
            mouse: primaryPeer?.mouseSubscribed ?? false,
            keyboard: primaryPeer?.keyboardSubscribed ?? false,
            consumer: primaryPeer?.consumerSubscribed ?? false
        )
        let targetedPeers = peers.filter { kbTargetIDs.contains($0.id) }
        let allTargetsFresh = !targetedPeers.isEmpty && targetedPeers.allSatisfy(\.isDescriptorFresh)

        var channelsChanged = false
        var peersChanged = false
        withLock {
            _isDescriptorFresh = allTargetsFresh
            _primaryTargetID = primaryID
            if _channels != nextChannels {
                _channels = nextChannels
                channelsChanged = true
            }
            if _connectedPeers != peers {
                _connectedPeers = peers
                peersChanged = true
            }
        }

        if channelsChanged {
            onSubscribedChannelsChanged?(nextChannels)
        }
        if peersChanged {
            onConnectedPeersChanged?(peers)
        }

        if let primaryPeer {
            let info = BluetoothDeviceInfo(
                id: primaryPeer.id,
                name: Self.resolvedDeviceDisplayName(for: primaryPeer),
                address: primaryPeer.id,
                isConnected: true,
                isLikelyIOS: primaryPeer.targetOS == .ios
            )
            transition(.connected(device: info))
        }
    }

    private func cancelPendingServiceChangedCheck() {
        serviceChangedWorkItem?.cancel()
        serviceChangedWorkItem = nil
        serviceChangedArmed = false
    }

    private func scheduleServiceChangedIfNeeded() {
        guard !serviceChangedArmed else { return }
        // Never disrupt an active multi-device session when 2+ devices are already connected.
        guard centrals.count <= 1 else { return }
        serviceChangedArmed = true
        serviceChangedWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.serviceChangedWorkItem = nil
            self.pruneStaleSubscribers()
            guard self.centrals.count <= 1 else { return }
            let activeUUIDs = self.activePeerUUIDs()
            guard !activeUUIDs.isEmpty else {
                self.cancelPendingServiceChangedCheck()
                return
            }
            let channels = self.subscribedChannels
            // Never tear down 0x1812 on a working connection where both mouse & keyboard are already subscribed.
            if channels.mouse && channels.keyboard {
                for uuid in activeUUIDs {
                    self.markCentralReadCurrentDescriptor(uuid)
                }
                return
            }
            // Never tear down 0x1812 if a connected central has already read Report Map (0x2A4B)
            // during this connection window (Windows HidBthLE.sys PnP enumeration takes 1.5s-3.5s).
            if !channels.mouse && self.reportMapReadCentralsThisSession.isEmpty {
                self.cycleServiceChanged(reason: "检测到历史蓝牙缓存未读取最新描述表，自动触发 GATT Service Changed 刷新")
            }
        }
        serviceChangedWorkItem = item
        queue.asyncAfter(deadline: .now() + .milliseconds(3800), execute: item)
    }

    /// Pulses a lightweight temporary primary GATT service and removes it 200ms later
    /// without touching `0x1812` HID, causing `bluetoothd` to increment its Database Hash (`0x2B2A`)
    /// and queue `0x2A05` Service Changed for bonded hosts after macOS reboot/wake.
    private func pulseServiceChangedMarker() {
        guard let manager, manager.state == .poweredOn, servicesInstalled else { return }
        serviceChangedPulseRemovalItem?.cancel()
        serviceChangedPulseRemovalItem = nil

        if let existing = serviceChangedDummy {
            manager.remove(existing)
        }
        let dummy = CBMutableService(type: CBUUID(nsuuid: UUID()), primary: true)
        dummy.characteristics = [
            CBMutableCharacteristic(
                type: CBUUID(nsuuid: UUID()),
                properties: [.read, .notifyEncryptionRequired],
                value: nil,
                permissions: .readEncryptionRequired
            )
        ]
        serviceChangedDummy = dummy
        manager.add(dummy)

        let item = DispatchWorkItem { [weak self, weak dummy] in
            guard let self, let dummy, self.serviceChangedDummy === dummy else { return }
            self.serviceChangedPulseRemovalItem = nil
            if let manager = self.manager, manager.state == .poweredOn {
                manager.remove(dummy)
                self.serviceChangedDummy = nil
            }
        }
        serviceChangedPulseRemovalItem = item
        queue.asyncAfter(deadline: .now() + .milliseconds(200), execute: item)
    }

    private func cycleServiceChanged(reason: String) {
        guard let manager, manager.state == .poweredOn, servicesInstalled else { return }
        // Rebuild the 0x1812 HID service itself so its attribute handles shift and iOS BTLEServer
        // invalidates its cached Report Map (0x2A4B) and re-reads our v4 descriptor.
        if let existingHid = hidService {
            manager.remove(existingHid)
            reportChars.removeAll()
            reportSubscribers.removeAll()
            bootMouseSubscribers.removeAll()
            bootKeyboardSubscribers.removeAll()
            updateSubscribedChannels()
            let rebuiltHid = buildHIDService()
            hidService = rebuiltHid
            manager.add(rebuiltHid)
        }
        pulseServiceChangedMarker()
        emitLog(reason)
    }

    private func hasCentralReadCurrentDescriptor(_ uuid: UUID) -> Bool {
        let saved = UserDefaults.standard.stringArray(forKey: Self.descriptorSchemaDefaultsKey) ?? []
        return saved.contains { $0.caseInsensitiveCompare(uuid.uuidString) == .orderedSame }
    }

    private func markCentralReadCurrentDescriptor(_ uuid: UUID) {
        var saved = Set(UserDefaults.standard.stringArray(forKey: Self.descriptorSchemaDefaultsKey) ?? [])
        saved.insert(uuid.uuidString)
        UserDefaults.standard.set(Array(saved), forKey: Self.descriptorSchemaDefaultsKey)
        updateSubscribedChannels()
    }

    // MARK: - GATT construction, Watchdog & Reconnect Lifecycle (Runs on self.queue)

    @discardableResult
    private func ensurePeripheralManagerInitialized() -> Bool {
        if manager != nil {
            return true
        }
        emitLog("正在初始化 BLE HID 外设（CoreBluetooth）...")
        manager = CBPeripheralManager(
            delegate: self,
            queue: self.queue,
            options: [CBPeripheralManagerOptionShowPowerAlertKey: true]
        )
        return false
    }

    private func startWatchdogTimerIfNeeded() {
        guard watchdogTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(20), repeating: .seconds(20), leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pruneStaleSubscribers()
            if self.wantsAdvertising,
               self.servicesInstalled,
               self.manager?.state == .poweredOn,
               self.activePeerUUIDs().isEmpty,
               self.reconnectPokePeripherals.isEmpty,
               Date().timeIntervalSince(self.lastGATTActivityAt) >= 12.0 {
                self.forceRestartAdvertising(delayMs: 90, logMessage: nil, silent: true)
            }
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func stopWatchdogTimer() {
        watchdogTimer?.setEventHandler {}
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func forceRestartAdvertising(
        delayMs: Int = 160,
        logMessage: String? = nil,
        silent: Bool = false
    ) {
        advertisingGeneration &+= 1
        let gen = advertisingGeneration
        guard let manager, manager.state == .poweredOn, servicesInstalled, wantsAdvertising else {
            advertisingRestartInFlight = false
            return
        }
        manager.stopAdvertising()
        setBLEAdvertisingFlag(false)
        advertisingRestartInFlight = true
        queue.asyncAfter(deadline: .now() + .milliseconds(max(1, delayMs))) { [weak self] in
            guard let self, self.advertisingGeneration == gen else { return }
            self.advertisingRestartInFlight = false
            guard let manager = self.manager,
                  manager.state == .poweredOn,
                  self.servicesInstalled,
                  self.wantsAdvertising
            else { return }
            let count = self.activePeerUUIDs().count
            guard count == 0 || (self.keepAdvertisingWhenConnected && count < Self.maxConcurrentCentrals) else { return }
            self.suppressNextStartAdvertisingLog = silent
            manager.startAdvertising([
                CBAdvertisementDataLocalNameKey: self.advertisedLocalName,
                CBAdvertisementDataServiceUUIDsKey: Self.advertisedServiceUUIDs
            ])
            if let logMessage {
                self.emitLog(logMessage)
            }
        }
    }

    private func evictPeerSessionState(for uuid: UUID, clearPendingReconnect: Bool) {
        finishPeripheralInspection(for: uuid)
        cancelReconnectPoke(for: uuid, restartAdvIfIdle: false)
        pendingInspectionUUIDs.remove(uuid)
        if clearPendingReconnect {
            pendingReconnectUUIDs.remove(uuid)
        }
        inspectionEvidence.removeValue(forKey: uuid)
        resolvedPeerIdentities.removeValue(forKey: uuid)
        centrals.removeValue(forKey: uuid)
        connectedOrder.removeAll { $0 == uuid }
        connectedAtByCentral.removeValue(forKey: uuid)
        subscriptions.removeValue(forKey: uuid)
        reportSubscribers.removeValue(forKey: uuid)
        bootMouseSubscribers.remove(uuid)
        bootKeyboardSubscribers.remove(uuid)
        protocolModeByCentral.removeValue(forKey: uuid)
        reportMapReadCentralsThisSession.remove(uuid)
        pendingNotifications.removeAll { $0.targetCentral.identifier == uuid }
        bulkEngine.removeCentral(uuid.uuidString)
        let closedSession: BLEL2CAPStreamSession? = withLock {
            _l2capSessions.removeValue(forKey: uuid.uuidString.uppercased())
        }
        closedSession?.close()
    }

    private func pruneStaleSubscribers() {
        var liveIDs = Set<UUID>()
        for (key, char) in reportChars where key.type == 1 {
            for central in subscribedCentrals(for: char) {
                liveIDs.insert(central.identifier)
            }
        }
        if let bootMouseInputChar {
            for central in subscribedCentrals(for: bootMouseInputChar) {
                liveIDs.insert(central.identifier)
            }
        }
        if let bootKeyboardInputChar {
            for central in subscribedCentrals(for: bootKeyboardInputChar) {
                liveIDs.insert(central.identifier)
            }
        }

        let staleUUIDs = Self.computeStaleSubscriberUUIDs(
            trackedReportSubscribers: reportSubscribers,
            trackedBootMouse: bootMouseSubscribers,
            trackedBootKeyboard: bootKeyboardSubscribers,
            liveSubscribedCentralIDs: liveIDs,
            connectedAt: connectedAtByCentral,
            now: Date(),
            graceInterval: 1.0
        )
        guard !staleUUIDs.isEmpty else { return }

        let hadActivePeers = !activePeerUUIDs().isEmpty
        for uuid in staleUUIDs {
            evictPeerSessionState(for: uuid, clearPendingReconnect: false)
        }
        updateSubscribedChannels()

        if activePeerUUIDs().isEmpty {
            pendingNotifications.removeAll()
            cancelPendingServiceChangedCheck()
            if hadActivePeers {
                emitLog("检测到已失效的 BLE 订阅会话，已自动清理并重置广播。")
            }
            if wantsAdvertising {
                transition(.advertising)
                forceRestartAdvertising(delayMs: 120)
            } else {
                transition(.idle)
            }
        }
    }

    private func resetTransientSessionState(clearServices: Bool) {
        advertisingGeneration &+= 1
        advertisingRestartInFlight = false
        suppressNextStartAdvertisingLog = false

        serviceChangedPulseRemovalItem?.cancel()
        serviceChangedPulseRemovalItem = nil
        if !clearServices,
           let dummy = serviceChangedDummy,
           let manager,
           manager.state == .poweredOn {
            manager.remove(dummy)
            serviceChangedDummy = nil
        }

        for (_, item) in inspectionTimeoutItems {
            item.cancel()
        }
        inspectionTimeoutItems.removeAll()

        for (_, item) in reconnectTimeoutItems {
            item.cancel()
        }
        reconnectTimeoutItems.removeAll()

        var peripheralsToCancel: [ObjectIdentifier: CBPeripheral] = [:]
        for (_, peripheral) in inspectedPeripherals {
            peripheralsToCancel[ObjectIdentifier(peripheral)] = peripheral
        }
        for (_, peripheral) in reconnectPokePeripherals {
            peripheralsToCancel[ObjectIdentifier(peripheral)] = peripheral
        }
        inspectedPeripherals.removeAll()
        reconnectPokePeripherals.removeAll()
        for peripheral in peripheralsToCancel.values {
            peripheral.delegate = nil
            centralInspector?.cancelPeripheralConnection(peripheral)
        }

        centrals.removeAll()
        connectedOrder.removeAll()
        connectedAtByCentral.removeAll()
        subscriptions.removeAll()
        reportSubscribers.removeAll()
        bootMouseSubscribers.removeAll()
        bootKeyboardSubscribers.removeAll()
        protocolModeByCentral.removeAll()
        reportMapReadCentralsThisSession.removeAll()
        pendingNotifications.removeAll()
        bulkEngine.removeAllCentrals()
        resetBulkL2CAPState()
        cancelPendingServiceChangedCheck()
        pendingInspectionUUIDs.removeAll()
        inspectionEvidence.removeAll()
        resolvedPeerIdentities.removeAll()

        if clearServices {
            servicesInstalled = false
            installingServices = false
            batteryService = nil
            deviceInfoService = nil
            hidService = nil
            bulkService = nil
            serviceChangedDummy = nil
            batteryLevelChar = nil
            bootMouseInputChar = nil
            bootKeyboardInputChar = nil
            bootKeyboardOutputChar = nil
            reportChars.removeAll()
            bulkCapabilityPSMChar = nil
            bulkDownlinkChar = nil
            bulkUplinkChar = nil
            bulkFlowControlChar = nil
        }

        updateSubscribedChannels()
    }

    private func handleServicesInstalled() {
        let transitionedToInstalled = !servicesInstalled
        servicesInstalled = true
        installingServices = false
        var didPulse = false
        if transitionedToInstalled, activePeerUUIDs().isEmpty {
            pulseServiceChangedMarker()
            didPulse = true
        }
        startAdvertisingIfReady()
        if wantsAdvertising, !pendingReconnectUUIDs.isEmpty {
            let delayMs = didPulse ? 350 : 100
            queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                self?.drainPendingReconnects(reason: "蓝牙服务就绪后自动重连历史设备")
            }
        }
    }

    private func reconnectSavedPeersOnQueue(_ peerIDs: [String], reason: String) {
        let uuids = Self.extractValidBLEPeerUUIDs(from: peerIDs, excluding: Set(activePeerUUIDs()))
        guard !uuids.isEmpty else { return }

        wantsAdvertising = true
        startWatchdogTimerIfNeeded()

        if !ensurePeripheralManagerInitialized() {
            pendingReconnectUUIDs.formUnion(uuids)
            return
        }

        guard let manager, manager.state == .poweredOn, servicesInstalled else {
            pendingReconnectUUIDs.formUnion(uuids)
            if self.manager?.state == .poweredOn {
                prepareAndAdvertise()
            }
            return
        }

        if serviceChangedPulseRemovalItem != nil || advertisingRestartInFlight {
            pendingReconnectUUIDs.formUnion(uuids)
            queue.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                self?.drainPendingReconnects(reason: reason)
            }
            return
        }

        performReconnectPoke(for: uuids, reason: reason)
    }

    private func drainPendingReconnects(reason: String) {
        guard wantsAdvertising,
              !pendingReconnectUUIDs.isEmpty,
              let manager,
              manager.state == .poweredOn,
              servicesInstalled
        else { return }

        if serviceChangedPulseRemovalItem != nil || advertisingRestartInFlight {
            queue.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                self?.drainPendingReconnects(reason: reason)
            }
            return
        }

        let queued = Array(pendingReconnectUUIDs)
        pendingReconnectUUIDs.removeAll()
        performReconnectPoke(for: queued, reason: reason)
    }

    private func performReconnectPoke(for uuids: [UUID], reason: String) {
        let activeSet = Set(activePeerUUIDs())
        let targets = uuids.filter { !activeSet.contains($0) }
        guard !targets.isEmpty else { return }

        let inspector = ensureCentralInspector()
        guard inspector.state == .poweredOn else {
            pendingReconnectUUIDs.formUnion(targets)
            return
        }

        let targetSet = Set(targets)
        var matchedByUUID: [UUID: CBPeripheral] = [:]
        var matchedOrder: [UUID] = []

        for peripheral in inspector.retrievePeripherals(withIdentifiers: targets) {
            let id = peripheral.identifier
            guard targetSet.contains(id), matchedByUUID[id] == nil else { continue }
            matchedByUUID[id] = peripheral
            matchedOrder.append(id)
        }

        let connectedCandidates = inspector.retrieveConnectedPeripherals(withServices: [
            UUIDs.ancsService,
            UUIDs.amsService,
            UUIDs.inspectGenericAccessService,
            UUIDs.inspectDeviceInfoService
        ])
        for peripheral in connectedCandidates {
            let id = peripheral.identifier
            guard targetSet.contains(id), matchedByUUID[id] == nil else { continue }
            matchedByUUID[id] = peripheral
            matchedOrder.append(id)
        }

        var startedCount = 0
        for uuid in matchedOrder {
            guard reconnectPokePeripherals[uuid] == nil,
                  let peripheral = matchedByUUID[uuid]
            else { continue }
            reconnectPokePeripherals[uuid] = peripheral
            peripheral.delegate = self

            reconnectTimeoutItems[uuid]?.cancel()
            let timeoutItem = DispatchWorkItem { [weak self] in
                self?.cancelReconnectPoke(for: uuid, restartAdvIfIdle: true)
            }
            reconnectTimeoutItems[uuid] = timeoutItem
            queue.asyncAfter(deadline: .now() + .milliseconds(4000), execute: timeoutItem)

            inspector.connect(peripheral, options: nil)
            startedCount += 1
        }

        if startedCount > 0 {
            emitLog("正在主动唤醒 \(startedCount) 台历史蓝牙设备（\(reason)）...")
        }
    }

    private func cancelReconnectPoke(for uuid: UUID, restartAdvIfIdle: Bool) {
        reconnectTimeoutItems.removeValue(forKey: uuid)?.cancel()
        if let peripheral = reconnectPokePeripherals.removeValue(forKey: uuid) {
            if inspectedPeripherals[uuid] !== peripheral {
                peripheral.delegate = nil
                centralInspector?.cancelPeripheralConnection(peripheral)
            }
        }
        if restartAdvIfIdle,
           reconnectPokePeripherals.isEmpty,
           activePeerUUIDs().isEmpty,
           wantsAdvertising {
            forceRestartAdvertising(delayMs: 120)
        }
    }

    private func prepareAndAdvertise() {
        guard let manager, manager.state == .poweredOn else { return }
        _ = ensureCentralInspector()
        if servicesInstalled {
            startAdvertisingIfReady()
        } else if !installingServices {
            installingServices = true
            let battery = buildBatteryService()
            batteryService = battery
            manager.add(battery)
        }
    }

    private func startAdvertisingIfReady() {
        guard let manager, manager.state == .poweredOn, servicesInstalled, wantsAdvertising else { return }
        guard !manager.isAdvertising else {
            setBLEAdvertisingFlag(true)
            return
        }
        let connectedCount = activePeerUUIDs().count
        if connectedCount > 0 {
            guard keepAdvertisingWhenConnected, connectedCount < Self.maxConcurrentCentrals else {
                setBLEAdvertisingFlag(false)
                return
            }
        }
        let name = advertisedLocalName
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: name,
            CBAdvertisementDataServiceUUIDsKey: Self.advertisedServiceUUIDs
        ])
    }

    /// Per Bluetooth LE Link-Layer spec, accepting an incoming connection terminates the controller's
    /// advertising set for that connection event. Restarting advertising 400ms later lets a 2nd/3rd
    /// iPhone or iPad discover & connect concurrently while the 1st stays connected.
    private func scheduleMultiCentralAdvertisingRestart() {
        guard wantsAdvertising, keepAdvertisingWhenConnected else { return }
        guard !multiCentralAdvRestartArmed else { return }
        multiCentralAdvRestartArmed = true
        queue.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
            guard let self else { return }
            self.multiCentralAdvRestartArmed = false
            guard let manager = self.manager,
                  manager.state == .poweredOn,
                  self.servicesInstalled,
                  self.wantsAdvertising,
                  self.keepAdvertisingWhenConnected,
                  self.activePeerUUIDs().count < Self.maxConcurrentCentrals
            else { return }
            if manager.isAdvertising {
                manager.stopAdvertising()
            }
            self.startAdvertisingIfReady()
        }
    }

    private func setBLEAdvertisingFlag(_ active: Bool) {
        let changed: Bool = withLock {
            guard _isBLEAdvertising != active else { return false }
            _isBLEAdvertising = active
            return true
        }
        if changed {
            onAdvertisingStateChanged?(active)
        }
    }

    private func buildBatteryService() -> CBMutableService {
        let service = CBMutableService(type: UUIDs.batteryService, primary: true)
        let level = CBMutableCharacteristic(
            type: UUIDs.batteryLevel,
            properties: [.read, .notifyEncryptionRequired],
            value: nil,
            permissions: .readEncryptionRequired
        )
        batteryLevelChar = level
        service.characteristics = [level]
        return service
    }

    private func buildDeviceInfoService() -> CBMutableService {
        let service = CBMutableService(type: UUIDs.deviceInfoService, primary: true)
        service.characteristics = [
            CBMutableCharacteristic(type: UUIDs.manufacturerName, properties: .read,
                                    value: Data("btScreen".utf8), permissions: .readable),
            CBMutableCharacteristic(type: UUIDs.modelNumber, properties: .read,
                                    value: Data("Mouse & Keyboard".utf8), permissions: .readable),
            CBMutableCharacteristic(type: UUIDs.pnpID, properties: .read,
                                    value: Self.pnpValue, permissions: .readable)
        ]
        return service
    }

    private func buildHIDService() -> CBMutableService {
        let service = CBMutableService(type: UUIDs.hidService, primary: true)
        if let batteryService { service.includedServices = [batteryService] }

        let controlPoint = CBMutableCharacteristic(
            type: UUIDs.hidControlPoint,
            properties: .writeWithoutResponse,
            value: nil,
            permissions: .writeEncryptionRequired
        )
        let protocolModeChar = CBMutableCharacteristic(
            type: UUIDs.protocolMode,
            properties: [.read, .writeWithoutResponse],
            value: nil,
            permissions: [.readEncryptionRequired, .writeEncryptionRequired]
        )
        let hidInfo = CBMutableCharacteristic(
            type: UUIDs.hidInformation,
            properties: .read,
            value: Self.hidInformationValue,
            permissions: .readEncryptionRequired
        )

        // Boot Mouse & Boot Keyboard characteristics placed before Report Map (matches Apple HOGP stack).
        let bootMouseInput = CBMutableCharacteristic(
            type: UUIDs.bootMouseInputReport,
            properties: [.read, .notifyEncryptionRequired],
            value: nil,
            permissions: .readEncryptionRequired
        )
        let bootKbdInput = CBMutableCharacteristic(
            type: UUIDs.bootKeyboardInputReport,
            properties: [.read, .notifyEncryptionRequired],
            value: nil,
            permissions: .readEncryptionRequired
        )
        let bootKbdOutput = CBMutableCharacteristic(
            type: UUIDs.bootKeyboardOutputReport,
            properties: [.read, .writeWithoutResponse, .write],
            value: nil,
            permissions: [.readEncryptionRequired, .writeEncryptionRequired]
        )
        bootMouseInputChar = bootMouseInput
        bootKeyboardInputChar = bootKbdInput
        bootKeyboardOutputChar = bootKbdOutput

        // Serve Report Map dynamically (value: nil) so we know with 100% certainty when iOS reads v4.
        let reportMap = CBMutableCharacteristic(
            type: UUIDs.reportMap,
            properties: .read,
            value: nil,
            permissions: .readEncryptionRequired
        )

        // Report characteristics, in the exact same order as the Report Map (Mouse first).
        let keys: [ReportKey] = [
            ReportKey(id: HIDReportID.pointer.rawValue, type: 1),
            ReportKey(id: HIDReportID.keyboard.rawValue, type: 1),
            ReportKey(id: HIDReportID.keyboard.rawValue, type: 2),
            ReportKey(id: HIDReportID.consumer.rawValue, type: 1)
        ]
        var reports: [CBMutableCharacteristic] = []
        for key in keys {
            let char: CBMutableCharacteristic
            if key.type == 1 {
                char = CBMutableCharacteristic(
                    type: UUIDs.report,
                    properties: [.read, .notifyEncryptionRequired],
                    value: nil,
                    permissions: .readEncryptionRequired
                )
            } else {
                char = CBMutableCharacteristic(
                    type: UUIDs.report,
                    properties: [.read, .writeWithoutResponse, .write],
                    value: nil,
                    permissions: [.readEncryptionRequired, .writeEncryptionRequired]
                )
            }
            char.descriptors = [
                CBMutableDescriptor(type: UUIDs.reportReference, value: NSData(data: Data([key.id, key.type])))
            ]
            reportChars[key] = char
            reports.append(char)
        }

        service.characteristics = [
            hidInfo,
            reportMap,
            controlPoint,
            protocolModeChar,
            bootMouseInput,
            bootKbdInput,
            bootKbdOutput
        ] + reports
        return service
    }

    /// Builds the Custom Bulk Transfer Primary Service (`B75C0001-...`) added AFTER `0x1812` HID.
    internal func buildBulkTransferService() -> CBMutableService {
        let service = CBMutableService(type: BLEBulkServiceUUIDs.service, primary: true)

        let capabilityPSM = CBMutableCharacteristic(
            type: BLEBulkServiceUUIDs.capabilityPSM,
            properties: .read,
            value: nil,
            permissions: .readEncryptionRequired
        )
        let downlink = CBMutableCharacteristic(
            type: BLEBulkServiceUUIDs.bulkDownlink,
            properties: .notifyEncryptionRequired,
            value: nil,
            permissions: []
        )
        let uplink = CBMutableCharacteristic(
            type: BLEBulkServiceUUIDs.bulkUplink,
            properties: .writeWithoutResponse,
            value: nil,
            permissions: .writeEncryptionRequired
        )
        let flowControl = CBMutableCharacteristic(
            type: BLEBulkServiceUUIDs.flowControl,
            properties: [.notifyEncryptionRequired, .writeWithoutResponse],
            value: nil,
            permissions: [.readEncryptionRequired, .writeEncryptionRequired]
        )

        bulkCapabilityPSMChar = capabilityPSM
        bulkDownlinkChar = downlink
        bulkUplinkChar = uplink
        bulkFlowControlChar = flowControl

        service.characteristics = [capabilityPSM, downlink, uplink, flowControl]
        return service
    }

    private func publishBulkL2CAPChannelIfNeeded(on peripheral: CBPeripheralManager) {
        guard peripheral.state == .poweredOn, !bulkL2CAPPublished, !bulkL2CAPPublishing else { return }
        bulkL2CAPPublishing = true
        peripheral.publishL2CAPChannel(withEncryption: true)
    }

    private func reportKey(for characteristic: CBCharacteristic) -> ReportKey? {
        for (key, char) in reportChars where char === characteristic {
            return key
        }
        // Fallback: compare by descriptor reference value
        if characteristic.uuid == UUIDs.report,
           let desc = characteristic.descriptors?.first(where: { $0.uuid == UUIDs.reportReference }),
           let value = desc.value as? Data, value.count >= 2 {
            return ReportKey(id: value[value.startIndex], type: value[value.startIndex + 1])
        }
        return nil
    }

    private static func channelLabel(for reportID: UInt8) -> String {
        switch reportID {
        case HIDReportID.pointer.rawValue: return "虚拟鼠标通道（Report ID 2）"
        case HIDReportID.keyboard.rawValue: return "键盘通道（Report ID 1）"
        case HIDReportID.consumer.rawValue: return "媒体/主屏通道（Report ID 3）"
        default: return "HID Report ID \(reportID)"
        }
    }

    // MARK: - Reverse GATT Inspection & Identity Cache (Runs on self.queue)

    private func ensureCentralInspector() -> CBCentralManager {
        if let existing = centralInspector {
            return existing
        }
        let inspector = CBCentralManager(
            delegate: self,
            queue: self.queue,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
        self.centralInspector = inspector
        return inspector
    }

    private func loadCachedPeerIdentitiesIfNeeded() -> [String: CachedPeerIdentity] {
        if let cachedPeerIdentities {
            return cachedPeerIdentities
        }
        guard let data = UserDefaults.standard.data(forKey: Self.peerIdentityDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: CachedPeerIdentity].self, from: data)
        else {
            cachedPeerIdentities = [:]
            return [:]
        }
        cachedPeerIdentities = decoded
        return decoded
    }

    private func restoreCachedPeerIdentityIfNeeded(for uuid: UUID) {
        guard resolvedPeerIdentities[uuid]?.isConfident != true else { return }
        let cache = loadCachedPeerIdentitiesIfNeeded()
        guard let cached = cache[uuid.uuidString] else { return }
        resolvedPeerIdentities[uuid] = BLEPeerClassifier.Classification(
            targetOS: cached.targetOS,
            formFactor: cached.formFactor,
            cleanDisplayName: cached.displayName,
            isConfident: true
        )
    }

    private func saveCachedPeerIdentity(_ classification: BLEPeerClassifier.Classification, for uuid: UUID) {
        guard classification.isConfident else { return }
        var cache = loadCachedPeerIdentitiesIfNeeded()
        let entry = CachedPeerIdentity(
            targetOS: classification.targetOS,
            formFactor: classification.formFactor,
            displayName: classification.cleanDisplayName,
            updatedAt: Date()
        )
        let key = uuid.uuidString
        if let existing = cache[key],
           existing.targetOS == entry.targetOS,
           existing.formFactor == entry.formFactor,
           existing.displayName == entry.displayName {
            return
        }
        cache[key] = entry
        cachedPeerIdentities = cache
        if let encoded = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(encoded, forKey: Self.peerIdentityDefaultsKey)
        }
    }

    private static func fetchBondedBluetoothNames() -> (computers: Set<String>, phones: Set<String>) {
        guard let rawDevices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return ([], [])
        }
        var computers = Set<String>()
        var phones = Set<String>()
        for device in rawDevices {
            guard let name = device.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            let major = device.deviceClassMajor
            if major == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorComputer) {
                computers.insert(name)
            } else if major == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorPhone) {
                phones.insert(name)
            }
        }
        return (computers, phones)
    }

    private func startReverseGATTInspectionIfNeeded(for centralID: UUID) {
        // 1. Instant 0ms restore from UserDefaults cache if previously identified.
        restoreCachedPeerIdentityIfNeeded(for: centralID)

        if resolvedPeerIdentities[centralID]?.isConfident == true,
           resolvedPeerIdentities[centralID]?.cleanDisplayName != nil {
            return
        }

        // 2. Refresh bonded IOBluetoothDevice major-class hints once per connection session.
        if inspectionEvidence[centralID] == nil {
            let bonded = Self.fetchBondedBluetoothNames()
            var evidence = PeerInspectionEvidence()
            evidence.bondedComputerNames = bonded.computers
            evidence.bondedPhoneNames = bonded.phones
            inspectionEvidence[centralID] = evidence
        } else if inspectionEvidence[centralID]?.bondedComputerNames.isEmpty == true
                    && inspectionEvidence[centralID]?.bondedPhoneNames.isEmpty == true {
            let bonded = Self.fetchBondedBluetoothNames()
            inspectionEvidence[centralID]?.bondedComputerNames = bonded.computers
            inspectionEvidence[centralID]?.bondedPhoneNames = bonded.phones
        }

        guard inspectedPeripherals[centralID] == nil else { return }

        let inspector = ensureCentralInspector()
        if inspector.state == .poweredOn {
            beginPeripheralInspection(for: centralID, using: inspector, notifyUpdates: false)
        } else {
            pendingInspectionUUIDs.insert(centralID)
        }
    }

    private func beginPeripheralInspection(
        for centralID: UUID,
        using inspector: CBCentralManager,
        notifyUpdates: Bool
    ) {
        guard inspectedPeripherals[centralID] == nil else { return }
        let peripherals = inspector.retrievePeripherals(withIdentifiers: [centralID])
        guard let peripheral = peripherals.first else { return }

        if let name = peripheral.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            inspectionEvidence[centralID, default: PeerInspectionEvidence()].peripheralName = name
            reclassifyPeer(centralID, notifyUpdates: notifyUpdates)
        }

        if resolvedPeerIdentities[centralID]?.isConfident == true,
           resolvedPeerIdentities[centralID]?.cleanDisplayName != nil {
            return
        }

        peripheral.delegate = self
        inspectedPeripherals[centralID] = peripheral

        inspectionTimeoutItems[centralID]?.cancel()
        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.finishPeripheralInspection(for: centralID)
        }
        inspectionTimeoutItems[centralID] = timeoutItem
        queue.asyncAfter(deadline: .now() + .milliseconds(2500), execute: timeoutItem)

        inspector.connect(peripheral, options: nil)
    }

    private func finishPeripheralInspection(for uuid: UUID) {
        inspectionTimeoutItems.removeValue(forKey: uuid)?.cancel()
        if let peripheral = inspectedPeripherals.removeValue(forKey: uuid) {
            if reconnectPokePeripherals[uuid] !== peripheral {
                peripheral.delegate = nil
                centralInspector?.cancelPeripheralConnection(peripheral)
            }
        }
    }

    private func recordPossibleEarlyKeyboardLEDWrite(for centralID: UUID) {
        let now = Date()
        if let connectedAt = connectedAtByCentral[centralID],
           now.timeIntervalSince(connectedAt) > Self.earlyKeyboardLEDWindowSeconds {
            return
        }
        var evidence = inspectionEvidence[centralID] ?? PeerInspectionEvidence()
        guard !evidence.receivedEarlyKeyboardLEDWrite else { return }
        evidence.receivedEarlyKeyboardLEDWrite = true
        inspectionEvidence[centralID] = evidence
        reclassifyPeer(centralID, notifyUpdates: true)
    }

    private func reclassifyPeer(_ uuid: UUID, notifyUpdates: Bool) {
        let evidence = inspectionEvidence[uuid] ?? PeerInspectionEvidence()
        let fresh = BLEPeerClassifier.classify(
            peripheralName: evidence.peripheralName,
            manufacturer: evidence.manufacturer,
            modelNumber: evidence.modelNumber,
            gapAppearance: evidence.gapAppearance,
            serviceUUIDs: evidence.serviceUUIDs,
            didCompleteServiceDiscovery: evidence.didCompleteServiceDiscovery,
            receivedEarlyKeyboardLEDWrite: evidence.receivedEarlyKeyboardLEDWrite,
            bondedComputerNames: evidence.bondedComputerNames,
            bondedPhoneNames: evidence.bondedPhoneNames
        )

        let existing = resolvedPeerIdentities[uuid]
        let merged: BLEPeerClassifier.Classification
        if fresh.isConfident {
            let resolvedName: String? = {
                if let name = fresh.cleanDisplayName { return name }
                if let existing, existing.targetOS == fresh.targetOS { return existing.cleanDisplayName }
                return nil
            }()
            let resolvedFormFactor: DeviceFormFactorPreset? = {
                if let formFactor = fresh.formFactor { return formFactor }
                if let existing, existing.targetOS == fresh.targetOS { return existing.formFactor }
                return nil
            }()
            merged = BLEPeerClassifier.Classification(
                targetOS: fresh.targetOS,
                formFactor: resolvedFormFactor,
                cleanDisplayName: resolvedName,
                isConfident: true
            )
        } else if let existing, existing.isConfident {
            merged = BLEPeerClassifier.Classification(
                targetOS: existing.targetOS,
                formFactor: existing.formFactor,
                cleanDisplayName: fresh.cleanDisplayName ?? existing.cleanDisplayName,
                isConfident: true
            )
        } else {
            merged = fresh
        }

        guard merged != existing else { return }
        resolvedPeerIdentities[uuid] = merged

        if merged.isConfident {
            saveCachedPeerIdentity(merged, for: uuid)
            if existing?.isConfident != true
                || existing?.targetOS != merged.targetOS
                || existing?.cleanDisplayName != merged.cleanDisplayName {
                let shortID = String(uuid.uuidString.replacingOccurrences(of: "-", with: "").suffix(4)).uppercased()
                let label = merged.cleanDisplayName ?? "\(merged.targetOS.displayName) (\(shortID))"
                emitLog("已识别 BLE 设备：\(label)（\(merged.targetOS.displayName)）")
            }
        }

        if notifyUpdates {
            updateSubscribedChannels()
        }
    }

    private static func decodeUTF8Characteristic(_ data: Data) -> String? {
        guard let raw = String(data: data, encoding: .utf8) else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func resolvedDeviceDisplayName(for peer: ConnectedHIDPeer) -> String {
        if let name = peer.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if peer.hasResolvedOS {
            if peer.targetOS == .windows {
                return "Windows (\(peer.shortCode))"
            }
            return peer.detectedFormFactor == .ipad
                ? "iPad (\(peer.shortCode))"
                : "iPhone (\(peer.shortCode))"
        }
        return peer.targetOS == .windows
            ? "Windows (\(peer.shortCode))"
            : "设备 (\(peer.shortCode))"
    }

    // MARK: - Helpers

    private func transition(_ newState: TransportConnectionState) {
        let changed: Bool = withLock {
            guard _state != newState else { return false }
            _state = newState
            return true
        }
        if changed { onStateChanged?(newState) }
    }

    private func emitLog(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        onDiagnosticLog?(message)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func connectedDeviceInfo(for central: CBCentral) -> BluetoothDeviceInfo {
        let id = central.identifier.uuidString
        let shortCode = String(id.replacingOccurrences(of: "-", with: "").suffix(4)).uppercased()
        let identity = resolvedPeerIdentities[central.identifier]
        let targetOS = identity?.targetOS ?? .ios
        let name: String = {
            if let displayName = identity?.cleanDisplayName, !displayName.isEmpty {
                return displayName
            }
            if identity?.isConfident == true {
                if targetOS == .windows {
                    return "Windows (\(shortCode))"
                }
                return identity?.formFactor == .ipad
                    ? "iPad (\(shortCode))"
                    : "iPhone (\(shortCode))"
            }
            return targetOS == .windows ? "Windows (\(shortCode))" : "设备 (\(shortCode))"
        }()
        return BluetoothDeviceInfo(
            id: id,
            name: name,
            address: id,
            isConnected: true,
            isLikelyIOS: targetOS == .ios
        )
    }
}

// MARK: - CBPeripheralManagerDelegate

extension BLEHIDPeripheralTransport: CBPeripheralManagerDelegate {

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        withLock {
            _isPoweredOn = (peripheral.state == .poweredOn)
        }
        switch peripheral.state {
        case .poweredOn:
            emitLog("CoreBluetooth 已就绪，开始注册蓝牙键鼠服务。")
            if let leftoverDummy = serviceChangedDummy {
                peripheral.remove(leftoverDummy)
                serviceChangedDummy = nil
            }
            publishBulkL2CAPChannelIfNeeded(on: peripheral)
            if wantsAdvertising {
                startWatchdogTimerIfNeeded()
                if servicesInstalled {
                    _ = ensureCentralInspector()
                    if activePeerUUIDs().isEmpty {
                        pulseServiceChangedMarker()
                    }
                    forceRestartAdvertising(delayMs: 120)
                    if !pendingReconnectUUIDs.isEmpty {
                        queue.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                            self?.drainPendingReconnects(reason: "蓝牙重新就绪后自动重连历史设备")
                        }
                    }
                } else {
                    prepareAndAdvertise()
                }
            }
        case .poweredOff:
            resetTransientSessionState(clearServices: false)
            setBLEAdvertisingFlag(false)
            transition(.error(message: "电脑蓝牙已关闭，请在屏幕右上角控制中心打开蓝牙。"))
            emitLog("电脑蓝牙已关闭。")
        case .resetting:
            resetTransientSessionState(clearServices: true)
            setBLEAdvertisingFlag(false)
            transition(wantsAdvertising ? .advertising : .idle)
            emitLog("系统蓝牙服务正在重置，就绪后将自动重建 HID 服务与广播。")
        case .unauthorized:
            resetTransientSessionState(clearServices: false)
            setBLEAdvertisingFlag(false)
            transition(.error(message: "尚未获得蓝牙权限，请在「系统设置 › 隐私与安全性 › 蓝牙」中开启 btScreen。"))
            emitLog("蓝牙权限未授权。")
        case .unsupported:
            resetTransientSessionState(clearServices: false)
            setBLEAdvertisingFlag(false)
            transition(.error(message: "当前电脑硬件不支持低功耗蓝牙外设模式。"))
        default:
            break
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            if let dummy = serviceChangedDummy, service.uuid == dummy.uuid {
                serviceChangedDummy = nil
                serviceChangedPulseRemovalItem?.cancel()
                serviceChangedPulseRemovalItem = nil
                emitLog("刷新 GATT Service Changed 临时标记失败（已忽略）：\(error.localizedDescription)")
                return
            }
            if service.uuid == BLEBulkServiceUUIDs.service {
                emitLog("注册 BLE Bulk 数据通道服务失败（保留纯 HID 模式）：\(error.localizedDescription)")
                handleServicesInstalled()
                return
            }
            installingServices = false
            emitLog("注册 GATT 服务 \(service.uuid) 失败：\(error.localizedDescription)")
            transition(.error(message: "注册 BLE HID 服务失败：\(error.localizedDescription)"))
            return
        }
        switch service.uuid {
        case UUIDs.batteryService:
            let dis = buildDeviceInfoService()
            deviceInfoService = dis
            peripheral.add(dis)
        case UUIDs.deviceInfoService:
            let hid = buildHIDService()
            hidService = hid
            peripheral.add(hid)
        case UUIDs.hidService:
            emitLog("BLE HID 服务（虚拟鼠标优先 + Boot Mouse 0x2A33 + 键盘 + 媒体键）注册成功。")
            if !servicesInstalled {
                let bulk = buildBulkTransferService()
                bulkService = bulk
                peripheral.add(bulk)
            }
        case BLEBulkServiceUUIDs.service:
            emitLog("BLE Bulk 高速数据通道服务（B75C0001）注册成功。")
            handleServicesInstalled()
        default:
            break
        }
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didPublishL2CAPChannel PSM: CBL2CAPPSM,
        error: Error?
    ) {
        bulkL2CAPPublishing = false
        if let error {
            bulkL2CAPPublished = false
            withLock { _publishedBulkL2CAPPSM = 0 }
            emitLog("发布 BLE L2CAP CoC 通道失败（将仅使用 Custom Bulk GATT）：\(error.localizedDescription)")
            return
        }
        bulkL2CAPPublished = true
        withLock { _publishedBulkL2CAPPSM = PSM }
        emitLog("已发布加密 BLE L2CAP CoC 通道（PSM: 0x\(String(format: "%04X", PSM))）")
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didUnpublishL2CAPChannel PSM: CBL2CAPPSM,
        error: Error?
    ) {
        bulkL2CAPPublished = false
        bulkL2CAPPublishing = false
        withLock { _publishedBulkL2CAPPSM = 0 }
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didOpen channel: CBL2CAPChannel?,
        error: Error?
    ) {
        if let error {
            emitLog("BLE L2CAP CoC 通道打开失败：\(error.localizedDescription)")
            return
        }
        guard let channel else { return }
        let peerID = channel.peer.identifier.uuidString
        let key = peerID.uppercased()
        let session = BLEL2CAPStreamSession(channel: channel, peerID: peerID)
        session.onRecordReceived = { [weak self] incomingPeerID, channelID, sealedRecord in
            self?.onBulkRecordReceived?(incomingPeerID, channelID, sealedRecord)
        }
        session.onClosed = { [weak self] closedPeerID, _ in
            guard let self else { return }
            self.withLock {
                if self._l2capSessions[closedPeerID.uppercased()] === session {
                    self._l2capSessions.removeValue(forKey: closedPeerID.uppercased())
                }
            }
        }
        let previous: BLEL2CAPStreamSession? = withLock {
            let old = _l2capSessions[key]
            _l2capSessions[key] = session
            return old
        }
        previous?.close()
        session.open()
        let shortID = String(peerID.replacingOccurrences(of: "-", with: "").suffix(4)).uppercased()
        emitLog("设备 (\(shortID)) 已建立加密 BLE L2CAP CoC 数据流（PSM: 0x\(String(format: "%04X", channel.psm))）")
    }

    private func resetBulkL2CAPState() {
        bulkL2CAPPublished = false
        bulkL2CAPPublishing = false
        let sessionsToClose: [BLEL2CAPStreamSession] = withLock {
            _publishedBulkL2CAPPSM = 0
            let sessions = Array(_l2capSessions.values)
            _l2capSessions.removeAll()
            return sessions
        }
        for session in sessionsToClose {
            session.close()
        }
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        let suppressLog = suppressNextStartAdvertisingLog
        suppressNextStartAdvertisingLog = false
        if let error {
            setBLEAdvertisingFlag(false)
            emitLog("BLE 广播启动失败：\(error.localizedDescription)")
            if !isAnyHostConnected {
                transition(.error(message: "BLE 广播启动失败：\(error.localizedDescription)"))
            }
            return
        }
        setBLEAdvertisingFlag(true)
        if !isAnyHostConnected {
            transition(.advertising)
            if !suppressLog {
                emitLog("正在广播 BLE 虚拟鼠标与键盘，请在 iPhone/iPad 或 Windows 蓝牙设置中点击本机电脑名完成配对。")
            }
        }
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        lastGATTActivityAt = Date()
        if reconnectPokePeripherals[central.identifier] != nil {
            cancelReconnectPoke(for: central.identifier, restartAdvIfIdle: false)
        }

        if characteristic.uuid == BLEBulkServiceUUIDs.bulkDownlink
            || characteristic.uuid == BLEBulkServiceUUIDs.flowControl {
            centrals[central.identifier] = central
            subscriptions[central.identifier, default: []].insert(characteristic.uuid)
            let centralID = central.identifier.uuidString
            let maxLen = central.maximumUpdateValueLength
            if characteristic.uuid == BLEBulkServiceUUIDs.bulkDownlink {
                bulkEngine.setDownlinkSubscribed(true, for: centralID, maxUpdateValueLength: maxLen)
                let shortID = String(centralID.replacingOccurrences(of: "-", with: "").suffix(4)).uppercased()
                let effectiveMax = BLEBulkSessionEngine.effectiveMaxPayloadLength(maxLen)
                emitLog("设备 (\(shortID)) 已订阅 BLE Bulk 下行通道（有效单包 \(effectiveMax) B）")
            } else {
                bulkEngine.setFlowControlSubscribed(true, for: centralID)
                bulkEngine.updateMaxPayload(for: centralID, maxUpdateValueLength: maxLen)
            }
            drainPending()
            return
        }

        let isNewCentral = centrals[central.identifier] == nil
        centrals[central.identifier] = central
        if !connectedOrder.contains(central.identifier) {
            connectedOrder.append(central.identifier)
            connectedAtByCentral[central.identifier] = Date()
        }
        subscriptions[central.identifier, default: []].insert(characteristic.uuid)
        let fresh = hasCentralReadCurrentDescriptor(central.identifier)
        if !fresh {
            scheduleServiceChangedIfNeeded()
        }

        if let key = reportKey(for: characteristic), key.type == 1,
           let char = reportChars[key] {
            reportSubscribers[central.identifier, default: []].insert(key.id)
            // Always push a clean zeroed baseline report on subscribe so a joining 2nd device never inherits held keys.
            let zeroBaseline: Data
            switch key.id {
            case HIDReportID.keyboard.rawValue: zeroBaseline = Data(KeyboardReport.empty.payloadBytes)
            case HIDReportID.pointer.rawValue:  zeroBaseline = Data(PointerReport.empty.payloadBytes)
            case HIDReportID.consumer.rawValue: zeroBaseline = Data(ConsumerReport.empty.payloadBytes)
            default: zeroBaseline = Data()
            }
            if !zeroBaseline.isEmpty {
                _ = peripheral.updateValue(zeroBaseline, for: char, onSubscribedCentrals: [central])
            }
            let shortID = String(central.identifier.uuidString.replacingOccurrences(of: "-", with: "").suffix(4)).uppercased()
            emitLog("设备 (\(shortID)) 已订阅：\(Self.channelLabel(for: key.id))")
        } else if characteristic.uuid == UUIDs.bootMouseInputReport, let bootMouseInputChar {
            bootMouseSubscribers.insert(central.identifier)
            _ = peripheral.updateValue(Data(PointerReport.empty.bootPayloadBytes), for: bootMouseInputChar, onSubscribedCentrals: [central])
        } else if characteristic.uuid == UUIDs.bootKeyboardInputReport, let bootKeyboardInputChar {
            bootKeyboardSubscribers.insert(central.identifier)
            _ = peripheral.updateValue(Data(KeyboardReport.empty.payloadBytes), for: bootKeyboardInputChar, onSubscribedCentrals: [central])
        } else if characteristic.uuid == UUIDs.batteryLevel, let batteryLevelChar {
            _ = peripheral.updateValue(Data([100]), for: batteryLevelChar, onSubscribedCentrals: [central])
            return
        } else {
            return
        }

        startReverseGATTInspectionIfNeeded(for: central.identifier)
        updateSubscribedChannels()
        if isNewCentral {
            let count = activePeerUUIDs().count
            emitLog("BLE 键鼠连接成功（当前在线 \(count) 台设备）")
        }

        if keepAdvertisingWhenConnected, activePeerUUIDs().count < Self.maxConcurrentCentrals {
            scheduleMultiCentralAdvertisingRestart()
        } else if peripheral.isAdvertising {
            peripheral.stopAdvertising()
            setBLEAdvertisingFlag(false)
        }
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        if characteristic.uuid == BLEBulkServiceUUIDs.bulkDownlink
            || characteristic.uuid == BLEBulkServiceUUIDs.flowControl {
            subscriptions[central.identifier]?.remove(characteristic.uuid)
            let centralID = central.identifier.uuidString
            if characteristic.uuid == BLEBulkServiceUUIDs.bulkDownlink {
                bulkEngine.setDownlinkSubscribed(false, for: centralID)
            } else {
                bulkEngine.setFlowControlSubscribed(false, for: centralID)
            }
            let peerHasRemainingHID = (reportSubscribers[central.identifier]?.isEmpty == false)
                || bootMouseSubscribers.contains(central.identifier)
                || bootKeyboardSubscribers.contains(central.identifier)
            if subscriptions[central.identifier]?.isEmpty == true {
                subscriptions.removeValue(forKey: central.identifier)
                if !peerHasRemainingHID {
                    centrals.removeValue(forKey: central.identifier)
                }
            }
            return
        }

        subscriptions[central.identifier]?.remove(characteristic.uuid)
        if let key = reportKey(for: characteristic), key.type == 1 {
            reportSubscribers[central.identifier]?.remove(key.id)
            if reportSubscribers[central.identifier]?.isEmpty == true {
                reportSubscribers.removeValue(forKey: central.identifier)
            }
        } else if characteristic.uuid == UUIDs.bootMouseInputReport {
            bootMouseSubscribers.remove(central.identifier)
        } else if characteristic.uuid == UUIDs.bootKeyboardInputReport {
            bootKeyboardSubscribers.remove(central.identifier)
        }

        let peerHasRemainingHID = (reportSubscribers[central.identifier]?.isEmpty == false)
            || bootMouseSubscribers.contains(central.identifier)
            || bootKeyboardSubscribers.contains(central.identifier)

        if !peerHasRemainingHID {
            connectedOrder.removeAll { $0 == central.identifier }
            connectedAtByCentral.removeValue(forKey: central.identifier)
            protocolModeByCentral.removeValue(forKey: central.identifier)
            reportMapReadCentralsThisSession.remove(central.identifier)
            pendingNotifications.removeAll { $0.targetCentral.identifier == central.identifier }
            pendingInspectionUUIDs.remove(central.identifier)
            inspectionEvidence.removeValue(forKey: central.identifier)
            resolvedPeerIdentities.removeValue(forKey: central.identifier)
            finishPeripheralInspection(for: central.identifier)
            cancelReconnectPoke(for: central.identifier, restartAdvIfIdle: false)
        }

        if subscriptions[central.identifier]?.isEmpty == true {
            subscriptions.removeValue(forKey: central.identifier)
            centrals.removeValue(forKey: central.identifier)
        }

        updateSubscribedChannels()
        if !isAnyHostConnected {
            pendingNotifications.removeAll()
            cancelPendingServiceChangedCheck()
            transition(wantsAdvertising ? .advertising : .idle)
            emitLog("全部设备已断开 BLE 键鼠连接，重新等待连接。")
            if wantsAdvertising {
                forceRestartAdvertising(delayMs: 120)
            }
        } else if keepAdvertisingWhenConnected, wantsAdvertising {
            scheduleMultiCentralAdvertisingRestart()
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        drainPending()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        lastGATTActivityAt = Date()
        if request.characteristic.uuid == BLEBulkServiceUUIDs.capabilityPSM {
            centrals[request.central.identifier] = request.central
            bulkEngine.updateMaxPayload(
                for: request.central.identifier.uuidString,
                maxUpdateValueLength: request.central.maximumUpdateValueLength
            )
            let value = currentBulkCapabilityPayload()
            guard request.offset <= value.count else {
                peripheral.respond(to: request, withResult: .invalidOffset)
                return
            }
            request.value = value.subdata(in: request.offset..<value.count)
            peripheral.respond(to: request, withResult: .success)
            return
        }

        if request.characteristic.uuid == UUIDs.reportMap {
            reportMapReadCentralsThisSession.insert(request.central.identifier)
        } else {
            scheduleServiceChangedIfNeeded()
        }

        let value: Data
        switch request.characteristic.uuid {
        case UUIDs.reportMap:
            value = HIDDescriptor.compositeData
            if request.offset == 0 {
                markCentralReadCurrentDescriptor(request.central.identifier)
                emitLog("远端设备已读取最新 HID 描述表（Report Map 0x2A4B）")
            }
        case UUIDs.batteryLevel:
            value = Data([100])
        case UUIDs.protocolMode:
            value = Data([protocolModeByCentral[request.central.identifier] ?? 0x01])
        case UUIDs.hidControlPoint:
            value = Data([0x00])
        case UUIDs.bootMouseInputReport:
            value = cachedBootMouse
        case UUIDs.bootKeyboardInputReport:
            value = cachedInputs[HIDReportID.keyboard.rawValue] ?? Data(KeyboardReport.empty.payloadBytes)
        case UUIDs.bootKeyboardOutputReport:
            value = Data([ledState])
        case UUIDs.report:
            if let key = reportKey(for: request.characteristic) {
                value = key.type == 1 ? (cachedInputs[key.id] ?? Data()) : Data([ledState])
            } else {
                value = Data()
            }
        default:
            value = Data()
        }
        guard request.offset <= value.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = value.subdata(in: request.offset..<value.count)
        peripheral.respond(to: request, withResult: .success)
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        lastGATTActivityAt = Date()
        for request in requests {
            guard let value = request.value, !value.isEmpty else { continue }
            switch request.characteristic.uuid {
            case UUIDs.protocolMode:
                let mode = value[value.startIndex]
                protocolModeByCentral[request.central.identifier] = mode
                let shortID = String(request.central.identifier.uuidString.replacingOccurrences(of: "-", with: "").suffix(4)).uppercased()
                emitLog("设备 (\(shortID)) 切换 HID 协议模式：\(mode == 0x00 ? "Boot 模式" : "Report 模式")")
            case UUIDs.hidControlPoint:
                // 0x00 = Suspend, 0x01 = Exit Suspend
                break
            case UUIDs.bootKeyboardOutputReport:
                ledState = value[value.startIndex]
                recordPossibleEarlyKeyboardLEDWrite(for: request.central.identifier)
            case UUIDs.report:
                if let key = reportKey(for: request.characteristic), key.type == 2 {
                    ledState = value[value.startIndex] // CapsLock LED etc. (not logged as content)
                    if key.id == HIDReportID.keyboard.rawValue {
                        recordPossibleEarlyKeyboardLEDWrite(for: request.central.identifier)
                    }
                }
            case BLEBulkServiceUUIDs.bulkUplink:
                let centralID = request.central.identifier.uuidString
                centrals[request.central.identifier] = request.central
                bulkEngine.updateMaxPayload(
                    for: centralID,
                    maxUpdateValueLength: request.central.maximumUpdateValueLength
                )
                let result = bulkEngine.ingestUplinkFragment(value, from: centralID)
                if !result.flowControlPDUs.isEmpty {
                    drainPending()
                }
                if let completed = result.completedRecord {
                    onBulkRecordReceived?(completed.centralID, completed.channelID, completed.data)
                }
            case BLEBulkServiceUUIDs.flowControl:
                let centralID = request.central.identifier.uuidString
                centrals[request.central.identifier] = request.central
                let action = bulkEngine.ingestFlowControlPDU(value, from: centralID)
                if action.pauseDurationMs > 0 {
                    scheduleBulkPauseResume(afterMs: Int(action.pauseDurationMs))
                }
                drainPending()
            default:
                break
            }
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate (Reverse GATT Inspection)

extension BLEHIDPeripheralTransport: CBCentralManagerDelegate, CBPeripheralDelegate {

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }

        if !pendingInspectionUUIDs.isEmpty {
            let queued = pendingInspectionUUIDs
            pendingInspectionUUIDs.removeAll()
            let activeSet = Set(activePeerUUIDs())
            for uuid in queued where activeSet.contains(uuid) {
                beginPeripheralInspection(for: uuid, using: central, notifyUpdates: true)
            }
        }

        if wantsAdvertising,
           !pendingReconnectUUIDs.isEmpty,
           let manager,
           manager.state == .poweredOn,
           servicesInstalled {
            if serviceChangedPulseRemovalItem != nil || advertisingRestartInFlight {
                queue.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                    self?.drainPendingReconnects(reason: "蓝牙服务就绪后自动重连历史设备")
                }
            } else {
                drainPendingReconnects(reason: "蓝牙中心管理器就绪后自动重连历史设备")
            }
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let uuid = peripheral.identifier
        let isInspecting = (inspectedPeripherals[uuid] === peripheral)
        let isReconnectPoke = (reconnectPokePeripherals[uuid] === peripheral)
        guard isInspecting || isReconnectPoke else {
            peripheral.delegate = nil
            central.cancelPeripheralConnection(peripheral)
            return
        }

        var startedServiceDiscovery = false
        if isInspecting {
            if let name = peripheral.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inspectionEvidence[uuid, default: PeerInspectionEvidence()].peripheralName = name
                reclassifyPeer(uuid, notifyUpdates: true)
            }

            if resolvedPeerIdentities[uuid]?.isConfident == true,
               resolvedPeerIdentities[uuid]?.cleanDisplayName != nil {
                finishPeripheralInspection(for: uuid)
            } else {
                peripheral.discoverServices([
                    UUIDs.ancsService,
                    UUIDs.amsService,
                    UUIDs.inspectDeviceInfoService,
                    UUIDs.inspectGenericAccessService
                ])
                startedServiceDiscovery = true
            }
        }

        if isReconnectPoke {
            if !startedServiceDiscovery {
                peripheral.discoverServices([
                    UUIDs.ancsService,
                    UUIDs.amsService,
                    UUIDs.inspectGenericAccessService
                ])
            }
            reconnectTimeoutItems[uuid]?.cancel()
            let releaseItem = DispatchWorkItem { [weak self] in
                self?.cancelReconnectPoke(for: uuid, restartAdvIfIdle: false)
            }
            reconnectTimeoutItems[uuid] = releaseItem
            queue.asyncAfter(deadline: .now() + .milliseconds(1800), execute: releaseItem)
        }
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let uuid = peripheral.identifier
        if inspectedPeripherals[uuid] === peripheral {
            finishPeripheralInspection(for: uuid)
        }
        if reconnectPokePeripherals[uuid] === peripheral {
            cancelReconnectPoke(for: uuid, restartAdvIfIdle: true)
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        let uuid = peripheral.identifier
        if inspectedPeripherals[uuid] === peripheral {
            finishPeripheralInspection(for: uuid)
        }
        if reconnectPokePeripherals[uuid] === peripheral {
            cancelReconnectPoke(for: uuid, restartAdvIfIdle: true)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let uuid = peripheral.identifier
        guard inspectedPeripherals[uuid] === peripheral else { return }
        guard error == nil else { return }

        let services = peripheral.services ?? []
        var evidence = inspectionEvidence[uuid] ?? PeerInspectionEvidence()
        for service in services {
            evidence.serviceUUIDs.insert(service.uuid.uuidString.uppercased())
        }
        evidence.didCompleteServiceDiscovery = true
        inspectionEvidence[uuid] = evidence
        reclassifyPeer(uuid, notifyUpdates: true)

        if resolvedPeerIdentities[uuid]?.isConfident == true,
           resolvedPeerIdentities[uuid]?.cleanDisplayName != nil {
            finishPeripheralInspection(for: uuid)
            return
        }

        for service in services {
            if service.uuid == UUIDs.inspectDeviceInfoService || service.uuid == UUIDs.deviceInfoService {
                peripheral.discoverCharacteristics(
                    [UUIDs.inspectManufacturerName, UUIDs.inspectModelNumber],
                    for: service
                )
            } else if service.uuid == UUIDs.inspectGenericAccessService
                        || service.uuid == UUIDs.inspectGenericAccessServiceFull {
                peripheral.discoverCharacteristics(
                    [UUIDs.inspectGapDeviceName, UUIDs.inspectGapAppearance],
                    for: service
                )
            }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        let uuid = peripheral.identifier
        guard error == nil, inspectedPeripherals[uuid] === peripheral else { return }
        for char in service.characteristics ?? [] {
            let charUUID = char.uuid
            if charUUID == UUIDs.inspectManufacturerName
                || charUUID == UUIDs.manufacturerName
                || charUUID == UUIDs.inspectModelNumber
                || charUUID == UUIDs.modelNumber
                || charUUID == UUIDs.inspectGapDeviceName
                || charUUID == UUIDs.inspectGapDeviceNameFull
                || charUUID == UUIDs.inspectGapAppearance
                || charUUID == UUIDs.inspectGapAppearanceFull {
                peripheral.readValue(for: char)
            }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let uuid = peripheral.identifier
        guard error == nil,
              inspectedPeripherals[uuid] === peripheral,
              let data = characteristic.value,
              !data.isEmpty
        else { return }

        let charUUID = characteristic.uuid
        if charUUID == UUIDs.inspectManufacturerName || charUUID == UUIDs.manufacturerName {
            if let value = Self.decodeUTF8Characteristic(data) {
                inspectionEvidence[uuid, default: PeerInspectionEvidence()].manufacturer = value
                reclassifyPeer(uuid, notifyUpdates: true)
            }
        } else if charUUID == UUIDs.inspectModelNumber || charUUID == UUIDs.modelNumber {
            if let value = Self.decodeUTF8Characteristic(data) {
                inspectionEvidence[uuid, default: PeerInspectionEvidence()].modelNumber = value
                reclassifyPeer(uuid, notifyUpdates: true)
            }
        } else if charUUID == UUIDs.inspectGapDeviceName || charUUID == UUIDs.inspectGapDeviceNameFull {
            if let value = Self.decodeUTF8Characteristic(data) {
                inspectionEvidence[uuid, default: PeerInspectionEvidence()].peripheralName = value
                reclassifyPeer(uuid, notifyUpdates: true)
            }
        } else if charUUID == UUIDs.inspectGapAppearance || charUUID == UUIDs.inspectGapAppearanceFull {
            if data.count >= 2 {
                let lo = UInt16(data[data.startIndex])
                let hi = UInt16(data[data.startIndex + 1])
                let appearance = lo | (hi << 8)
                inspectionEvidence[uuid, default: PeerInspectionEvidence()].gapAppearance = appearance
                reclassifyPeer(uuid, notifyUpdates: true)
            }
        }

        if resolvedPeerIdentities[uuid]?.isConfident == true,
           resolvedPeerIdentities[uuid]?.cleanDisplayName != nil {
            finishPeripheralInspection(for: uuid)
        }
    }

    public func peripheralDidUpdateName(_ peripheral: CBPeripheral) {
        let uuid = peripheral.identifier
        guard inspectedPeripherals[uuid] === peripheral,
              let name = peripheral.name,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        inspectionEvidence[uuid, default: PeerInspectionEvidence()].peripheralName = name
        reclassifyPeer(uuid, notifyUpdates: true)
        if resolvedPeerIdentities[uuid]?.isConfident == true,
           resolvedPeerIdentities[uuid]?.cleanDisplayName != nil {
            finishPeripheralInspection(for: uuid)
        }
    }
}
