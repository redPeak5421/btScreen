import Foundation
import CoreBluetooth
import os
import BTScreenCore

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

    private var manager: CBPeripheralManager?
    private var wantsAdvertising = false
    private var keepAdvertisingWhenConnected = true
    private var multiCentralAdvRestartArmed = false
    private var servicesInstalled = false
    private var installingServices = false

    private var batteryService: CBMutableService?
    private var deviceInfoService: CBMutableService?
    private var hidService: CBMutableService?
    private var serviceChangedDummy: CBMutableService?
    private var serviceChangedArmed = false

    private var batteryLevelChar: CBMutableCharacteristic?
    private var bootMouseInputChar: CBMutableCharacteristic?
    private var bootKeyboardInputChar: CBMutableCharacteristic?
    private var bootKeyboardOutputChar: CBMutableCharacteristic?
    private var reportChars: [ReportKey: CBMutableCharacteristic] = [:]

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

    /// Per-central HID protocol mode (`0x01` = Report Protocol default, `0x00` = Boot Protocol).
    private var protocolModeByCentral: [UUID: UInt8] = [:]
    /// Centrals that have read `Report Map (0x2A4B)` during the current connection window.
    private var reportMapReadCentralsThisSession: Set<UUID> = []
    private var ledState: UInt8 = 0x00

    // HID Information: bcdHID 1.11, country 0, flags = RemoteWake(0x01) | NormallyConnectable(0x02)
    private static let hidInformationValue = Data([0x11, 0x01, 0x00, 0x03])
    // PnP ID: source USB-IF (0x02), pid.codes vendor 0x1209, product 0xB702, version 1.1
    private static let pnpValue = Data([0x02, 0x09, 0x12, 0x02, 0xB7, 0x01, 0x01])

    // MARK: - Init

    public init(deviceName: String = "btScreen") {
        self._localName = Self.sanitizedLocalName(deviceName)
        super.init()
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
            if let manager = self.manager, manager.state == .poweredOn, self.servicesInstalled {
                if manager.isAdvertising {
                    manager.stopAdvertising()
                    self.setBLEAdvertisingFlag(false)
                }
                self.startAdvertisingIfReady()
                self.emitLog("已开启多设备广播：可在第二台 iPhone/iPad「设置 → 蓝牙」中同时连接本机。")
            } else {
                self.prepareAndAdvertise()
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
            if self.manager == nil {
                self.emitLog("正在初始化 BLE HID 外设（CoreBluetooth）...")
                self.manager = CBPeripheralManager(
                    delegate: self,
                    queue: self.queue,
                    options: [CBPeripheralManagerOptionShowPowerAlertKey: true]
                )
                return
            }
            self.prepareAndAdvertise()
        }
    }

    public func stopAdvertising() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsAdvertising = false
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
                    name: "iPhone (\(peer.shortCode))",
                    address: peer.id,
                    isConnected: true,
                    isLikelyIOS: true
                )
            }
        }
    }

    public func connect(to address: String) throws {
        emitLog("BLE HID 模式下由 iPhone 主动连接：请在 iPhone「设置 → 蓝牙」中点击本机电脑名。")
        try startAdvertising()
    }

    public func disconnect() {
        releaseAll()
        queue.async { [weak self] in
            guard let self else { return }
            self.centrals.removeAll()
            self.connectedOrder.removeAll()
            self.connectedAtByCentral.removeAll()
            self.subscriptions.removeAll()
            self.reportSubscribers.removeAll()
            self.bootMouseSubscribers.removeAll()
            self.bootKeyboardSubscribers.removeAll()
            self.protocolModeByCentral.removeAll()
            self.reportMapReadCentralsThisSession.removeAll()
            self.pendingNotifications.removeAll()
            self.serviceChangedArmed = false
            self.updateSubscribedChannels()
            self.transition(self.wantsAdvertising ? .advertising : .idle)
            self.emitLog("已停止向已连接设备发送 HID 报文（如需彻底断开，请在对应 iPhone 蓝牙中断开）。")
        }
    }

    // MARK: - Report transmission

    public func sendKeyboardReport(_ report: KeyboardReport) {
        let payload = Data(report.payloadBytes)
        queue.async { [weak self] in
            guard let self else { return }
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

        queue.async { [weak self] in
            guard let self else { return }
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
        queue.async { [weak self] in
            guard let self else { return }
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
        var blockedCentrals = Set<UUID>()
        var sentKeyboardStateCentrals = Set<UUID>()
        var deferredKeyboardStateExists = false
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
            return ConnectedHIDPeer(
                id: uuid.uuidString,
                mouseSubscribed: reports.contains(HIDReportID.pointer.rawValue) || bootMouseSubscribers.contains(uuid),
                keyboardSubscribed: reports.contains(HIDReportID.keyboard.rawValue) || bootKeyboardSubscribers.contains(uuid),
                consumerSubscribed: reports.contains(HIDReportID.consumer.rawValue),
                isDescriptorFresh: hasCentralReadCurrentDescriptor(uuid),
                connectedAt: connectedAtByCentral[uuid] ?? Date()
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
                name: "iPhone (\(primaryPeer.shortCode))",
                address: primaryPeer.id,
                isConnected: true,
                isLikelyIOS: true
            )
            transition(.connected(device: info))
        }
    }

    private func scheduleServiceChangedIfNeeded() {
        guard !serviceChangedArmed else { return }
        // Never disrupt an active multi-device session when 2+ devices are already connected.
        guard centrals.count <= 1 else { return }
        serviceChangedArmed = true
        queue.asyncAfter(deadline: .now() + .milliseconds(3800)) { [weak self] in
            guard let self, self.centrals.count <= 1 else { return }
            // Never tear down 0x1812 if a connected central has already read Report Map (0x2A4B)
            // during this connection window (Windows HidBthLE.sys PnP enumeration takes 1.5s-3.5s).
            if !self.reportMapReadCentralsThisSession.isEmpty {
                return
            }
            let channels = self.subscribedChannels
            let fresh = self.isDescriptorFresh
            if !channels.mouse || !fresh {
                self.cycleServiceChanged(reason: "检测到历史蓝牙缓存未读取最新描述表，自动触发 GATT Service Changed 刷新")
            }
        }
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
        if let existing = serviceChangedDummy {
            manager.remove(existing)
            manager.add(existing)
        } else {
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
        }
        emitLog(reason)
    }

    private func hasCentralReadCurrentDescriptor(_ uuid: UUID) -> Bool {
        let saved = UserDefaults.standard.stringArray(forKey: Self.descriptorSchemaDefaultsKey) ?? []
        return saved.contains(uuid.uuidString)
    }

    private func markCentralReadCurrentDescriptor(_ uuid: UUID) {
        var saved = Set(UserDefaults.standard.stringArray(forKey: Self.descriptorSchemaDefaultsKey) ?? [])
        saved.insert(uuid.uuidString)
        UserDefaults.standard.set(Array(saved), forKey: Self.descriptorSchemaDefaultsKey)
        updateSubscribedChannels()
    }

    // MARK: - GATT construction

    private func prepareAndAdvertise() {
        guard let manager, manager.state == .poweredOn else { return }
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
            CBAdvertisementDataServiceUUIDsKey: [UUIDs.hidServiceAdvertised]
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
        BluetoothDeviceInfo(
            id: central.identifier.uuidString,
            name: "iPhone（BLE 键鼠）",
            address: central.identifier.uuidString,
            isConnected: true,
            isLikelyIOS: true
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
            if wantsAdvertising { prepareAndAdvertise() }
        case .poweredOff:
            setBLEAdvertisingFlag(false)
            transition(.error(message: "电脑蓝牙已关闭，请在屏幕右上角控制中心打开蓝牙。"))
            emitLog("电脑蓝牙已关闭。")
        case .unauthorized:
            setBLEAdvertisingFlag(false)
            transition(.error(message: "尚未获得蓝牙权限，请在「系统设置 › 隐私与安全性 › 蓝牙」中开启 btScreen。"))
            emitLog("蓝牙权限未授权。")
        case .unsupported:
            setBLEAdvertisingFlag(false)
            transition(.error(message: "当前电脑硬件不支持低功耗蓝牙外设模式。"))
        default:
            break
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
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
            servicesInstalled = true
            installingServices = false
            emitLog("BLE HID 服务（虚拟鼠标优先 + Boot Mouse 0x2A33 + 键盘 + 媒体键）注册成功。")
            startAdvertisingIfReady()
        default:
            break
        }
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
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
            emitLog("正在广播 BLE 虚拟鼠标与键盘，请在 iPhone「设置 → 蓝牙」中点击本机电脑名完成配对。")
        }
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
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
        }

        if subscriptions[central.identifier]?.isEmpty == true {
            subscriptions.removeValue(forKey: central.identifier)
            centrals.removeValue(forKey: central.identifier)
        }

        updateSubscribedChannels()
        if !isAnyHostConnected {
            pendingNotifications.removeAll()
            serviceChangedArmed = false
            transition(wantsAdvertising ? .advertising : .idle)
            emitLog("全部设备已断开 BLE 键鼠连接，重新等待连接。")
            startAdvertisingIfReady()
        } else if keepAdvertisingWhenConnected, wantsAdvertising {
            scheduleMultiCentralAdvertisingRestart()
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        drainPending()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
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
            case UUIDs.report:
                if let key = reportKey(for: request.characteristic), key.type == 2 {
                    ledState = value[value.startIndex] // CapsLock LED etc. (not logged as content)
                }
            default:
                break
            }
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
    }
}
