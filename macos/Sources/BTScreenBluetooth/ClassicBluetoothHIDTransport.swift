import Foundation
import IOBluetooth
import SystemConfiguration
import os
import BTScreenCore

/// Errors thrown by `ClassicBluetoothHIDTransport` during Bluetooth HID advertising or connection.
public enum ClassicBluetoothHIDError: LocalizedError, Sendable {
    case bluetoothPoweredOff
    case sdpPublishFailed
    case l2capRegistrationFailed(psm: UInt16)
    case deviceNotFound(address: String)
    case channelOpenFailed(psm: UInt16, status: IOReturn)

    public var errorDescription: String? {
        switch self {
        case .bluetoothPoweredOff:
            return "本机蓝牙未开启，请先在系统设置中打开蓝牙后重试。"
        case .sdpPublishFailed:
            return "无法发布 Bluetooth HID 服务记录（SDP），请确认已授予应用蓝牙权限。"
        case .l2capRegistrationFailed(let psm):
            return String(format: "无法注册 L2CAP 入站监听通道 (PSM 0x%04X)。", psm)
        case .deviceNotFound(let address):
            return "未找到蓝牙设备（地址：\(address)），请先在系统蓝牙中完成配对。"
        case .channelOpenFailed(let psm, let status):
            return String(format: "无法打开 L2CAP 通道 (PSM 0x%04X，状态码：0x%08X)。", psm, status)
        }
    }
}

/// macOS Classic Bluetooth HID 1.1 peripheral transport over `IOBluetooth` L2CAP channels.
///
/// Advertises a composite Keyboard + Relative Pointer + Consumer Control SDP record
/// (CoD `0x0025C0`, Control PSM `0x0011`, Interrupt PSM `0x0013`) and streams HIDP reports
/// on a dedicated high-priority serial queue so `CGEventTap` callbacks never block.
public final class ClassicBluetoothHIDTransport: NSObject, HIDTransport, IOBluetoothL2CAPChannelDelegate, IOBluetoothDeviceInquiryDelegate {

    // MARK: - Protocol Constants

    public static let controlPSM: BluetoothL2CAPPSM = 0x0011
    public static let interruptPSM: BluetoothL2CAPPSM = 0x0013

    /// Bluetooth Class of Device: Limited Discoverable (0x002000) | Peripheral (0x000500) | Combo Keyboard/Pointing (0x0000C0).
    public static let comboHIDClassOfDevice: BluetoothClassOfDevice = 0x0025C0

    private static let codDurationSeconds: TimeInterval = 300
    private static let codRefreshIntervalSeconds: TimeInterval = 240

    // MARK: - HIDTransport Properties

    public private(set) var state: TransportConnectionState = .idle
    public var onStateChanged: ((TransportConnectionState) -> Void)?
    public var onDiagnosticLog: ((String) -> Void)?
    public var onPacketSent: ((HIDReportID) -> Void)?

    /// Returns `true` when the local Mac Bluetooth controller is powered on.
    public var isBluetoothPoweredOn: Bool {
        IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
    }

    /// The real Bluetooth name that nearby iPhones see in `Settings -> Bluetooth`.
    public var hostBluetoothName: String {
        if let scName = SCDynamicStoreCopyComputerName(nil, nil) as String? {
            let trimmed = scName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let name = IOBluetoothHostController.default()?.nameAsString()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        return Host.current().localizedName ?? "此 Mac"
    }

    /// The local Mac Bluetooth MAC address.
    public var hostBluetoothAddress: String {
        IOBluetoothHostController.default()?.addressAsString() ?? ""
    }

    /// Callbacks for active nearby Bluetooth device scanning (helps pair when iPhone doesn't see Mac).
    public var onDiscoveredDevicesChanged: (([BluetoothDeviceInfo]) -> Void)?
    public var onDiscoveryStateChanged: ((Bool) -> Void)?

    // MARK: - Internal State

    private let stateLock = NSLock()
    private let txQueue = DispatchQueue(label: "com.btscreen.bluetooth.tx", qos: .userInteractive)
    private let connectQueue = DispatchQueue(label: "com.btscreen.bluetooth.connect", qos: .userInitiated)
    private let codTimerQueue = DispatchQueue(label: "com.btscreen.bluetooth.cod", qos: .utility)
    private let logger = Logger(subsystem: "com.btscreen.app", category: "bluetooth-hid")

    private var deviceName: String
    private var isAdvertising: Bool = false

    private var deviceInquiry: IOBluetoothDeviceInquiry?
    private var discoveredByAddress: [String: BluetoothDeviceInfo] = [:]

    private var sdpServiceRecord: IOBluetoothSDPServiceRecord?
    private var connectNotification: IOBluetoothUserNotification?
    private var controlNotification: IOBluetoothUserNotification?
    private var interruptNotification: IOBluetoothUserNotification?
    private var codRefreshTimer: DispatchSourceTimer?

    private var controlChannel: IOBluetoothL2CAPChannel?
    private var interruptChannel: IOBluetoothL2CAPChannel?
    private var controlChannelOpen: Bool = false
    private var interruptChannelOpen: Bool = false
    private var pendingOutgoingInterruptAfterControl: Bool = false
    private var activeRemoteDevice: IOBluetoothDevice?

    // Latest HID report snapshots (used to answer HIDP GET_REPORT requests on the Control channel).
    private var latestKeyboardReport: KeyboardReport = .empty
    private var latestPointerReport: PointerReport = .empty
    private var latestConsumerReport: ConsumerReport = .empty
    private let protocolHandler = HIDPProtocolHandler()

    // Throttling timestamp for write error diagnostic logs (privacy-safe: status codes only).
    private var lastWriteErrorLogUptime: TimeInterval = 0

    // MARK: - Initialization & Lifecycle

    public init(deviceName: String = "btScreen Keyboard & Trackpad") {
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.deviceName = trimmed.isEmpty ? "btScreen Keyboard & Trackpad" : trimmed
        super.init()
    }

    deinit {
        stopCodRefreshTimer()
        connectNotification?.unregister()
        controlNotification?.unregister()
        interruptNotification?.unregister()
        _ = sdpServiceRecord?.remove()
        controlChannel?.setDelegate(nil)
        interruptChannel?.setDelegate(nil)
        _ = interruptChannel?.close()
        _ = controlChannel?.close()
    }

    // MARK: - Configuration

    /// Updates the advertised Bluetooth HID service name. If currently advertising,
    /// re-publishes the SDP service record so remote hosts see the updated name.
    public func updateDeviceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "btScreen Keyboard & Trackpad" : trimmed

        let shouldRepublishSDP: Bool = withLock {
            let changed = (self.deviceName != resolved)
            self.deviceName = resolved
            return changed && self.isAdvertising
        }

        if shouldRepublishSDP {
            republishSDPRecord(serviceName: resolved)
        }
    }

    // MARK: - Advertising

    public func startAdvertising() throws {
        guard isBluetoothPoweredOn else {
            let error = ClassicBluetoothHIDError.bluetoothPoweredOff
            transitionState(.error(message: error.localizedDescription))
            emitLog("启动广播失败：本机蓝牙未开启。")
            throw error
        }

        let (alreadyAdvertising, currentName, connectedNow): (Bool, String, Bool) = withLock {
            (self.isAdvertising, self.deviceName, self.state.isConnected)
        }

        if alreadyAdvertising {
            applyComboClassOfDevice()
            startCodRefreshTimer()
            if !connectedNow {
                transitionState(.advertising)
            }
            emitLog("Bluetooth HID 广播已处于运行状态，已刷新设备类别 (CoD 0x0025C0)。")
            return
        }

        let sdpDictionary = SDPServiceRecordBuilder.buildCompositeHIDDictionary(
            serviceName: currentName,
            descriptor: HIDDescriptor.compositeData
        )

        guard let record = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: sdpDictionary) else {
            let error = ClassicBluetoothHIDError.sdpPublishFailed
            transitionState(.error(message: error.localizedDescription))
            emitLog("发布 HID SDP 服务记录失败：bluetoothd 返回 nil。")
            throw error
        }

        let connNotif = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(handleDeviceConnected(_:device:))
        )

        guard let ctrlNotif = IOBluetoothL2CAPChannel.register(
            forChannelOpenNotifications: self,
            selector: #selector(handleIncomingL2CAPChannel(_:channel:)),
            withPSM: Self.controlPSM,
            direction: kIOBluetoothUserNotificationChannelDirectionAny
        ) else {
            connNotif?.unregister()
            _ = record.remove()
            let error = ClassicBluetoothHIDError.l2capRegistrationFailed(psm: Self.controlPSM)
            transitionState(.error(message: error.localizedDescription))
            emitLog("注册 L2CAP Control (0x0011) 监听失败。")
            throw error
        }

        guard let intrNotif = IOBluetoothL2CAPChannel.register(
            forChannelOpenNotifications: self,
            selector: #selector(handleIncomingL2CAPChannel(_:channel:)),
            withPSM: Self.interruptPSM,
            direction: kIOBluetoothUserNotificationChannelDirectionAny
        ) else {
            ctrlNotif.unregister()
            connNotif?.unregister()
            _ = record.remove()
            let error = ClassicBluetoothHIDError.l2capRegistrationFailed(psm: Self.interruptPSM)
            transitionState(.error(message: error.localizedDescription))
            emitLog("注册 L2CAP Interrupt (0x0013) 监听失败。")
            throw error
        }

        withLock {
            self.sdpServiceRecord = record
            self.connectNotification = connNotif
            self.controlNotification = ctrlNotif
            self.interruptNotification = intrNotif
            self.isAdvertising = true
        }

        applyComboClassOfDevice()
        startCodRefreshTimer()

        if !connectedNow {
            transitionState(.advertising)
        }
        emitLog("已发布 HID 1.1 复合服务记录（Keyboard + Pointer + Consumer），正在监听 L2CAP 0x0011 / 0x0013。")
    }

    public func stopAdvertising() {
        stopCodRefreshTimer()

        // Release any active keys/buttons before tearing down channels.
        sendReleaseAllFramesSyncIfConnected()

        let resources: (
            connNotif: IOBluetoothUserNotification?,
            ctrlNotif: IOBluetoothUserNotification?,
            intrNotif: IOBluetoothUserNotification?,
            record: IOBluetoothSDPServiceRecord?,
            ctrlCh: IOBluetoothL2CAPChannel?,
            intrCh: IOBluetoothL2CAPChannel?
        ) = withLock {
            let snapshot = (
                self.connectNotification,
                self.controlNotification,
                self.interruptNotification,
                self.sdpServiceRecord,
                self.controlChannel,
                self.interruptChannel
            )
            self.connectNotification = nil
            self.controlNotification = nil
            self.interruptNotification = nil
            self.sdpServiceRecord = nil
            self.controlChannel = nil
            self.interruptChannel = nil
            self.controlChannelOpen = false
            self.interruptChannelOpen = false
            self.pendingOutgoingInterruptAfterControl = false
            self.activeRemoteDevice = nil
            self.isAdvertising = false
            self.latestKeyboardReport = .empty
            self.latestPointerReport = .empty
            self.latestConsumerReport = .empty
            return snapshot
        }

        resources.connNotif?.unregister()
        resources.ctrlNotif?.unregister()
        resources.intrNotif?.unregister()
        _ = resources.record?.remove()

        resources.intrCh?.setDelegate(nil)
        resources.ctrlCh?.setDelegate(nil)
        _ = resources.intrCh?.close()
        _ = resources.ctrlCh?.close()

        transitionState(.idle)
        emitLog("已停止 Bluetooth HID 广播并清理 SDP 与 L2CAP 通道。")
    }

    // MARK: - Device Enumeration & Connection

    public func pairedDevices() -> [BluetoothDeviceInfo] {
        guard let rawDevices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return []
        }

        let (activeAddress, isHIDConnected): (String?, Bool) = withLock {
            let addr = self.activeRemoteDevice?.addressString.map(Self.normalizeAddress)
            return (addr, self.state.isConnected)
        }

        var seenAddresses = Set<String>()
        var results: [BluetoothDeviceInfo] = []

        for device in rawDevices {
            guard let rawAddress = device.addressString else { continue }
            let normalized = Self.normalizeAddress(rawAddress)
            guard !normalized.isEmpty, seenAddresses.insert(normalized).inserted else { continue }

            let displayName = Self.resolvedDeviceName(device, fallbackAddress: normalized)
            let isActiveHID = (activeAddress == normalized) && isHIDConnected
            let connected = isActiveHID || device.isConnected()
            let likelyIOS = Self.isLikelyIOSDevice(name: displayName, classOfDevice: device.classOfDevice)

            results.append(
                BluetoothDeviceInfo(
                    id: normalized,
                    name: displayName,
                    address: normalized,
                    isConnected: connected,
                    isLikelyIOS: likelyIOS
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected {
                return lhs.isConnected && !rhs.isConnected
            }
            if lhs.isLikelyIOS != rhs.isLikelyIOS {
                return lhs.isLikelyIOS && !rhs.isLikelyIOS
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public func connect(to address: String) throws {
        guard isBluetoothPoweredOn else {
            let error = ClassicBluetoothHIDError.bluetoothPoweredOff
            transitionState(.error(message: error.localizedDescription))
            emitLog("发起连接失败：本机蓝牙未开启。")
            throw error
        }

        // Ensure HID SDP & incoming L2CAP 0x0011/0x0013 listeners are live before waking the iPhone.
        if !withLock({ self.isAdvertising }) {
            try startAdvertising()
        }

        let normalized = Self.normalizeAddress(address)
        guard let device = findBluetoothDevice(normalizedAddress: normalized, originalAddress: address) else {
            let error = ClassicBluetoothHIDError.deviceNotFound(address: address)
            emitLog("未找到目标蓝牙设备：\(normalized)")
            throw error
        }

        // If already connected to this exact device over HID, do not tear down the live channels.
        let alreadyLiveForSameDevice: Bool = withLock {
            guard self.state.isConnected,
                  let currentAddr = self.activeRemoteDevice?.addressString else {
                return false
            }
            return Self.normalizeAddress(currentAddr) == normalized
        }
        if alreadyLiveForSameDevice {
            emitLog("目标设备 \(normalized) 的 HID 通道已处于连接状态。")
            return
        }

        closeActiveChannels(preserveAdvertisingState: false)

        let displayName = Self.resolvedDeviceName(device, fallbackAddress: normalized)
        withLock {
            self.activeRemoteDevice = device
            self.pendingOutgoingInterruptAfterControl = false
        }

        transitionState(.connecting(deviceName: displayName))
        emitLog("正在异步唤醒 \(displayName) (\(normalized)) 并等待 iPhone 建立 HID 通道...")

        // CRITICAL: Never block the Main Thread with synchronous Bluetooth ACL/L2CAP calls.
        // Run ACL wakeup + non-blocking L2CAP registration on `connectQueue` so the Main RunLoop
        // stays 100% free to immediately receive `handleIncomingL2CAPChannel` and answer HIDP Control packets!
        connectQueue.async { [weak self] in
            guard let self else { return }
            let aclStatus = device.openConnection(nil, withPageTimeout: 5000, authenticationRequired: false)
            self.logger.info("Async ACL wakeup for \(displayName, privacy: .public) returned \(aclStatus, privacy: .public)")

            // Trigger IOBluetoothCoreBluetoothCoordinator to attach CBClassicPeer L2CAP callbacks
            // off the main thread if incoming channels haven't already opened.
            self.connectQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                let needControl = self.withLock { !self.controlChannelOpen && !self.interruptChannelOpen }
                if needControl {
                    var outCtrl: IOBluetoothL2CAPChannel?
                    let st = device.openL2CAPChannelAsync(&outCtrl, withPSM: Self.controlPSM, delegate: self)
                    self.logger.info("Background openL2CAPChannelAsync(0x0011) returned \(st, privacy: .public)")
                    if st == kIOReturnSuccess, let ch = outCtrl {
                        self.withLock {
                            if self.controlChannel == nil { self.controlChannel = ch }
                        }
                    }
                }
            }

            // Give iOS up to 5 seconds to complete HID L2CAP 0x0011 + 0x0013 handshake.
            self.connectQueue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self else { return }
                let stillConnectingToSame: Bool = self.withLock {
                    if case .connecting = self.state,
                       let addr = self.activeRemoteDevice?.addressString,
                       Self.normalizeAddress(addr) == normalized {
                        return true
                    }
                    return false
                }
                if stillConnectingToSame {
                    let fallback: TransportConnectionState = self.withLock {
                        self.isAdvertising ? .advertising : .idle
                    }
                    self.transitionState(fallback)
                    self.emitLog("等待 iPhone 建立 HID 通道超时：请直接在 iPhone「设置 → 蓝牙」点击「\(self.hostBluetoothName)」建立连接。")
                }
            }
        }
    }

    public func disconnect() {
        sendReleaseAllFramesSyncIfConnected()
        closeActiveChannels(preserveAdvertisingState: true)
        emitLog("已断开当前 Bluetooth HID 会话。")
    }

    // MARK: - HID Report Transmission (Non-blocking TX Queue)

    public func sendKeyboardReport(_ report: KeyboardReport) {
        txQueue.async { [weak self] in
            guard let self else { return }
            let channel: IOBluetoothL2CAPChannel? = self.withLock {
                self.latestKeyboardReport = report
                return self.interruptChannelOpen ? self.interruptChannel : nil
            }
            guard let channel else { return }
            self.transmitInterruptFrame(report.hidpInterruptFrame, reportID: .keyboard, on: channel)
        }
    }

    public func sendPointerReport(_ report: PointerReport) {
        txQueue.async { [weak self] in
            guard let self else { return }
            let channel: IOBluetoothL2CAPChannel? = self.withLock {
                self.latestPointerReport = report
                return self.interruptChannelOpen ? self.interruptChannel : nil
            }
            guard let channel else { return }
            self.transmitInterruptFrame(report.hidpInterruptFrame, reportID: .pointer, on: channel)
        }
    }

    public func sendConsumerReport(_ report: ConsumerReport) {
        txQueue.async { [weak self] in
            guard let self else { return }
            let channel: IOBluetoothL2CAPChannel? = self.withLock {
                self.latestConsumerReport = report
                return self.interruptChannelOpen ? self.interruptChannel : nil
            }
            guard let channel else { return }
            self.transmitInterruptFrame(report.hidpInterruptFrame, reportID: .consumer, on: channel)
        }
    }

    public func releaseAll() {
        txQueue.async { [weak self] in
            guard let self else { return }
            let channel: IOBluetoothL2CAPChannel? = self.withLock {
                self.latestKeyboardReport = .empty
                self.latestPointerReport = .empty
                self.latestConsumerReport = .empty
                return self.interruptChannelOpen ? self.interruptChannel : nil
            }
            guard let channel else { return }
            self.transmitInterruptFrame(KeyboardReport.empty.hidpInterruptFrame, reportID: .keyboard, on: channel)
            self.transmitInterruptFrame(PointerReport.empty.hidpInterruptFrame, reportID: .pointer, on: channel)
            self.transmitInterruptFrame(ConsumerReport.empty.hidpInterruptFrame, reportID: .consumer, on: channel)
        }
    }

    // MARK: - Incoming Device & L2CAP Notification Handlers

    @objc private func handleDeviceConnected(
        _ notification: IOBluetoothUserNotification?,
        device: IOBluetoothDevice?
    ) {
        guard let device else { return }
        let name = Self.resolvedDeviceName(device, fallbackAddress: device.addressString ?? "未知设备")
        logger.info("ACL device connected: \(name, privacy: .public)")
        emitLog("蓝牙设备已建立底层连接：\(name)，等待 HID 通道就绪...")
    }

    @objc private func handleIncomingL2CAPChannel(
        _ notification: IOBluetoothUserNotification?,
        channel: IOBluetoothL2CAPChannel?
    ) {
        guard let channel else { return }

        let psm = channel.psm
        let delegateStatus = channel.setDelegate(self)
        if delegateStatus != kIOReturnSuccess {
            emitLog(String(format: "为入站 L2CAP 通道 (PSM 0x%04X) 设置代理失败：0x%08X", psm, delegateStatus))
        }

        let device = channel.device
        let info = device.map { Self.makeDeviceInfo(from: $0, isConnected: true) }

        let (bothOrInterruptOpen, deviceNameForLog, alreadyConnected): (Bool, String, Bool) = withLock {
            if let device {
                self.activeRemoteDevice = device
            }
            if psm == Self.controlPSM {
                self.controlChannel = channel
                self.controlChannelOpen = true
            } else if psm == Self.interruptPSM {
                self.interruptChannel = channel
                self.interruptChannelOpen = true
            }
            let name = info?.name ?? self.activeRemoteDevice?.nameOrAddress ?? "未知设备"
            return (self.interruptChannelOpen, name, self.state.isConnected)
        }

        let hexPSM = String(format: "0x%04X", psm)
        logger.info("Incoming L2CAP channel PSM=\(hexPSM, privacy: .public) setDelegate=\(delegateStatus, privacy: .public) device=\(deviceNameForLog, privacy: .public)")
        emitLog("收到入站 L2CAP 通道 (PSM \(hexPSM))，来源：\(deviceNameForLog)")

        if bothOrInterruptOpen, let connectedDevice = info ?? activeDeviceInfo(isConnected: true) {
            transitionState(.connected(device: connectedDevice))
        } else if !alreadyConnected {
            transitionState(.connecting(deviceName: deviceNameForLog))
        }
    }

    // MARK: - IOBluetoothL2CAPChannelDelegate

    public func l2capChannelOpenComplete(_ l2capChannel: IOBluetoothL2CAPChannel!, status error: IOReturn) {
        guard let channel = l2capChannel else { return }
        let psm = channel.psm

        if error != kIOReturnSuccess {
            let shouldFallbackToIdleOrAdvertising: Bool = withLock {
                if channel === self.controlChannel || psm == Self.controlPSM {
                    self.controlChannel = nil
                    self.controlChannelOpen = false
                }
                if channel === self.interruptChannel || psm == Self.interruptPSM {
                    self.interruptChannel = nil
                    self.interruptChannelOpen = false
                }
                self.pendingOutgoingInterruptAfterControl = false
                return !self.controlChannelOpen && !self.interruptChannelOpen
            }

            emitLog(String(format: "L2CAP 通道打开失败 (PSM 0x%04X，状态码：0x%08X)。", psm, error))
            if shouldFallbackToIdleOrAdvertising {
                let err = ClassicBluetoothHIDError.channelOpenFailed(psm: psm, status: error)
                transitionState(.error(message: err.localizedDescription))
            }
            return
        }

        let (shouldOpenInterruptNow, remoteDevice, isReadyForReports): (Bool, IOBluetoothDevice?, Bool) = withLock {
            if let dev = channel.device {
                self.activeRemoteDevice = dev
            }
            var openInterrupt = false
            if psm == Self.controlPSM {
                self.controlChannel = channel
                self.controlChannelOpen = true
                if self.pendingOutgoingInterruptAfterControl && self.interruptChannel == nil {
                    self.pendingOutgoingInterruptAfterControl = false
                    openInterrupt = true
                }
            } else if psm == Self.interruptPSM {
                self.interruptChannel = channel
                self.interruptChannelOpen = true
            }
            return (openInterrupt, self.activeRemoteDevice, self.interruptChannelOpen)
        }

        emitLog(String(format: "L2CAP 通道已就绪 (PSM 0x%04X)。", psm))

        if shouldOpenInterruptNow, let device = remoteDevice {
            var outInterrupt: IOBluetoothL2CAPChannel?
            let retryStatus = device.openL2CAPChannelAsync(
                &outInterrupt,
                withPSM: Self.interruptPSM,
                delegate: self
            )
            if retryStatus == kIOReturnSuccess {
                withLock {
                    self.interruptChannel = outInterrupt
                }
                emitLog("Control 通道就绪，已发起 Interrupt L2CAP (0x0013) 连接。")
            } else {
                emitLog(String(format: "重试打开 Interrupt L2CAP (0x0013) 失败：0x%08X", retryStatus))
            }
        }

        if isReadyForReports, let deviceInfo = activeDeviceInfo(isConnected: true) {
            transitionState(.connected(device: deviceInfo))
            emitLog("Bluetooth HID 连接已建立：\(deviceInfo.name) (\(deviceInfo.address))。")
        }
    }

    @objc public func l2capChannelData(
        _ l2capChannel: IOBluetoothL2CAPChannel!,
        data dataPointer: UnsafeMutableRawPointer!,
        length dataLength: Int
    ) {
        guard let channel = l2capChannel, let dataPointer, dataLength > 0 else { return }

        let incomingBytes = Array(UnsafeRawBufferPointer(start: dataPointer, count: dataLength))
        let isControlChannel: Bool = withLock {
            channel === self.controlChannel || channel.psm == Self.controlPSM
        }

        guard isControlChannel else {
            // Interrupt channel host-to-device packets are typically keyboard LED status reports; ignore safely.
            return
        }

        let reqHex = incomingBytes.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")

        let response: [UInt8]? = withLock {
            self.protocolHandler.handleControlPacket(
                incomingBytes,
                currentKeyboard: self.latestKeyboardReport,
                currentPointer: self.latestPointerReport,
                currentConsumer: self.latestConsumerReport
            )
        }

        if let response, !response.isEmpty {
            let respHex = response.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")
            // Non-blocking heap-backed writeAsync immediately replies to iOS without deadlocking Main RunLoop.
            let status = writeRawBytes(response, on: channel)
            logger.info("HIDP Control rx=[\(reqHex, privacy: .public)] tx=[\(respHex, privacy: .public)] status=\(status, privacy: .public)")
            emitLog("HIDP 控制握手：收到 [\(reqHex)] → 回复 [\(respHex)] (状态=\(status))")
        } else {
            logger.info("HIDP Control rx=[\(reqHex, privacy: .public)] (no reply per spec)")
            emitLog("HIDP 控制指令：收到 [\(reqHex)]（协议无需回复）")
        }
    }

    @objc public func l2capChannelWriteComplete(
        _ l2capChannel: IOBluetoothL2CAPChannel!,
        refcon: UnsafeMutableRawPointer!,
        status error: IOReturn
    ) {
        if let refcon {
            refcon.deallocate()
        }
        if error != kIOReturnSuccess {
            logger.error("L2CAP writeComplete error=\(error, privacy: .public)")
        }
    }

    @objc public func l2capChannelClosed(_ l2capChannel: IOBluetoothL2CAPChannel!) {
        guard let channel = l2capChannel else { return }
        let psm = channel.psm

        let (peerChannelToClose, nextState): (IOBluetoothL2CAPChannel?, TransportConnectionState?) = withLock {
            var peerToClose: IOBluetoothL2CAPChannel?

            if channel === self.controlChannel || psm == Self.controlPSM {
                self.controlChannel = nil
                self.controlChannelOpen = false
            }
            if channel === self.interruptChannel || psm == Self.interruptPSM {
                self.interruptChannel = nil
                self.interruptChannelOpen = false
            }

            // If interrupt channel closed or both channels are gone, tear down the whole HID session cleanly.
            if !self.interruptChannelOpen {
                if let remainingControl = self.controlChannel {
                    peerToClose = remainingControl
                    self.controlChannel = nil
                    self.controlChannelOpen = false
                }
                self.pendingOutgoingInterruptAfterControl = false
                self.activeRemoteDevice = nil
                self.latestKeyboardReport = .empty
                self.latestPointerReport = .empty
                self.latestConsumerReport = .empty

                let fallback: TransportConnectionState = self.isAdvertising ? .advertising : .idle
                return (peerToClose, fallback)
            }

            return (nil, nil)
        }

        if let peerChannelToClose {
            peerChannelToClose.setDelegate(nil)
            _ = peerChannelToClose.close()
        }

        emitLog(String(format: "L2CAP 通道已关闭 (PSM 0x%04X)。", psm))

        if let nextState {
            transitionState(nextState)
        }
    }

    // MARK: - Private Helpers

    private func transmitInterruptFrame(
        _ frame: [UInt8],
        reportID: HIDReportID,
        on channel: IOBluetoothL2CAPChannel
    ) {
        let status = writeRawBytes(frame, on: channel)
        if status == kIOReturnSuccess {
            onPacketSent?(reportID)
        } else {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastWriteErrorLogUptime >= 2.0 {
                lastWriteErrorLogUptime = now
                emitLog(String(format: "HID 报告发送返回错误 (ReportID 0x%02X，状态码：0x%08X)。", reportID.rawValue, status))
            }
        }
    }

    private func writeRawBytes(_ bytes: [UInt8], on channel: IOBluetoothL2CAPChannel) -> IOReturn {
        guard !bytes.isEmpty, bytes.count <= Int(UInt16.max) else {
            return kIOReturnBadArgument
        }
        // Allocate a stable heap buffer owned until `l2capChannelWriteComplete` frees it via `refcon`.
        // This avoids BOTH stack use-after-free AND `writeSync` Main RunLoop deadlock!
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 1)
        bytes.withUnsafeBytes { src in
            if let srcBase = src.baseAddress {
                buffer.copyMemory(from: srcBase, byteCount: bytes.count)
            }
        }
        let status = channel.writeAsync(buffer, length: UInt16(bytes.count), refcon: buffer)
        if status != kIOReturnSuccess {
            buffer.deallocate()
        }
        return status
    }

    private func sendReleaseAllFramesSyncIfConnected() {
        let channel: IOBluetoothL2CAPChannel? = withLock {
            self.latestKeyboardReport = .empty
            self.latestPointerReport = .empty
            self.latestConsumerReport = .empty
            return self.interruptChannelOpen ? self.interruptChannel : nil
        }
        guard let channel else { return }

        _ = writeRawBytes(KeyboardReport.empty.hidpInterruptFrame, on: channel)
        _ = writeRawBytes(PointerReport.empty.hidpInterruptFrame, on: channel)
        _ = writeRawBytes(ConsumerReport.empty.hidpInterruptFrame, on: channel)
    }

    private func closeActiveChannels(preserveAdvertisingState: Bool) {
        let (ctrlCh, intrCh, fallbackState): (IOBluetoothL2CAPChannel?, IOBluetoothL2CAPChannel?, TransportConnectionState) = withLock {
            let c = self.controlChannel
            let i = self.interruptChannel
            self.controlChannel = nil
            self.interruptChannel = nil
            self.controlChannelOpen = false
            self.interruptChannelOpen = false
            self.pendingOutgoingInterruptAfterControl = false
            self.activeRemoteDevice = nil
            self.latestKeyboardReport = .empty
            self.latestPointerReport = .empty
            self.latestConsumerReport = .empty
            return (c, i, self.isAdvertising ? .advertising : .idle)
        }

        intrCh?.setDelegate(nil)
        ctrlCh?.setDelegate(nil)
        _ = intrCh?.close()
        _ = ctrlCh?.close()

        if preserveAdvertisingState {
            transitionState(fallbackState)
        }
    }

    private func republishSDPRecord(serviceName: String) {
        let sdpDictionary = SDPServiceRecordBuilder.buildCompositeHIDDictionary(
            serviceName: serviceName,
            descriptor: HIDDescriptor.compositeData
        )
        guard let newRecord = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: sdpDictionary) else {
            emitLog("更新设备名称时重新发布 SDP 失败，保持原有服务记录。")
            return
        }

        let oldRecord: IOBluetoothSDPServiceRecord? = withLock {
            let previous = self.sdpServiceRecord
            self.sdpServiceRecord = newRecord
            return previous
        }
        _ = oldRecord?.remove()
        emitLog("已更新 HID SDP 服务名称为：\(serviceName)")
    }

    private func applyComboClassOfDevice() {
        guard let controller = IOBluetoothHostController.default() else {
            emitLog("无法获取本机 IOBluetoothHostController，跳过 Class of Device 设置。")
            return
        }
        let status = controller.setClassOfDevice(
            Self.comboHIDClassOfDevice,
            forTimeInterval: Self.codDurationSeconds
        )
        if status != kIOReturnSuccess {
            emitLog(String(format: "设置 Class of Device (0x0025C0) 返回状态码：0x%08X", status))
        }
    }

    private func startCodRefreshTimer() {
        stopCodRefreshTimer()
        let timer = DispatchSource.makeTimerSource(queue: codTimerQueue)
        timer.schedule(
            deadline: .now() + Self.codRefreshIntervalSeconds,
            repeating: Self.codRefreshIntervalSeconds,
            leeway: .seconds(5)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let stillAdvertising = self.withLock { self.isAdvertising }
            guard stillAdvertising else { return }
            self.applyComboClassOfDevice()
        }
        withLock {
            self.codRefreshTimer = timer
        }
        timer.resume()
    }

    private func stopCodRefreshTimer() {
        let timer: DispatchSourceTimer? = withLock {
            let current = self.codRefreshTimer
            self.codRefreshTimer = nil
            return current
        }
        timer?.cancel()
    }

    private func activeDeviceInfo(isConnected: Bool) -> BluetoothDeviceInfo? {
        let device: IOBluetoothDevice? = withLock { self.activeRemoteDevice }
        guard let device else { return nil }
        return Self.makeDeviceInfo(from: device, isConnected: isConnected)
    }

    private func findBluetoothDevice(normalizedAddress: String, originalAddress: String) -> IOBluetoothDevice? {
        if let direct = IOBluetoothDevice(addressString: normalizedAddress) {
            return direct
        }
        if normalizedAddress != originalAddress, let fallback = IOBluetoothDevice(addressString: originalAddress) {
            return fallback
        }
        if let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            return paired.first { device in
                guard let addr = device.addressString else { return false }
                return Self.normalizeAddress(addr) == normalizedAddress
            }
        }
        return nil
    }

    private func transitionState(_ newState: TransportConnectionState) {
        let didChange: Bool = withLock {
            guard self.state != newState else { return false }
            self.state = newState
            return true
        }
        if didChange {
            onStateChanged?(newState)
        }
    }

    private func emitLog(_ message: String) {
        onDiagnosticLog?(message)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    // MARK: - Active Nearby Bluetooth Inquiry (Mac -> iPhone Discovery)

    /// Actively scans for nearby discoverable Bluetooth devices (e.g., an iPhone with Settings -> Bluetooth open).
    public func startDiscovery(durationSeconds: UInt8 = 12) {
        stopDiscovery()
        guard isBluetoothPoweredOn else {
            emitLog("扫描失败：本机蓝牙未开启。")
            return
        }

        withLock {
            self.discoveredByAddress.removeAll()
        }
        onDiscoveredDevicesChanged?([])

        guard let inquiry = IOBluetoothDeviceInquiry(delegate: self) else {
            emitLog("无法创建蓝牙设备扫描器。")
            return
        }
        inquiry.inquiryLength = durationSeconds
        inquiry.updateNewDeviceNames = true

        withLock {
            self.deviceInquiry = inquiry
        }

        let status = inquiry.start()
        if status == kIOReturnSuccess {
            onDiscoveryStateChanged?(true)
            emitLog("已启动附近蓝牙扫描（\(durationSeconds) 秒），请保持 iPhone 停留在「设置 → 蓝牙」页面。")
        } else {
            withLock { self.deviceInquiry = nil }
            onDiscoveryStateChanged?(false)
            emitLog("启动附近蓝牙扫描失败（IOReturn=\(status)）。")
        }
    }

    public func stopDiscovery() {
        let inquiry: IOBluetoothDeviceInquiry? = withLock {
            let current = self.deviceInquiry
            self.deviceInquiry = nil
            return current
        }
        _ = inquiry?.stop()
        onDiscoveryStateChanged?(false)
    }

    public func deviceInquiryStarted(_ sender: IOBluetoothDeviceInquiry!) {
        onDiscoveryStateChanged?(true)
    }

    public func deviceInquiryDeviceFound(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!) {
        guard let device else { return }
        recordDiscoveredDevice(device)
    }

    public func deviceInquiryDeviceNameUpdated(
        _ sender: IOBluetoothDeviceInquiry!,
        device: IOBluetoothDevice!,
        devicesRemaining: UInt32
    ) {
        guard let device else { return }
        recordDiscoveredDevice(device)
    }

    public func deviceInquiryComplete(_ sender: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool) {
        withLock {
            if self.deviceInquiry === sender {
                self.deviceInquiry = nil
            }
        }
        onDiscoveryStateChanged?(false)
        let count = withLock { self.discoveredByAddress.count }
        emitLog(aborted ? "已停止附近蓝牙扫描。" : "附近蓝牙扫描完成，共发现 \(count) 台设备。")
    }

    private func recordDiscoveredDevice(_ device: IOBluetoothDevice) {
        let info = Self.makeDeviceInfo(from: device, isConnected: device.isConnected())
        let sorted: [BluetoothDeviceInfo] = withLock {
            self.discoveredByAddress[info.id] = info
            return self.discoveredByAddress.values.sorted { lhs, rhs in
                if lhs.isLikelyIOS != rhs.isLikelyIOS { return lhs.isLikelyIOS }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
        onDiscoveredDevicesChanged?(sorted)
    }

    // MARK: - Device Metadata Helpers

    private static func makeDeviceInfo(from device: IOBluetoothDevice, isConnected: Bool) -> BluetoothDeviceInfo {
        let normalized = normalizeAddress(device.addressString ?? "00-00-00-00-00-00")
        let name = resolvedDeviceName(device, fallbackAddress: normalized)
        let likelyIOS = isLikelyIOSDevice(name: name, classOfDevice: device.classOfDevice)
        return BluetoothDeviceInfo(
            id: normalized,
            name: name,
            address: normalized,
            isConnected: isConnected,
            isLikelyIOS: likelyIOS
        )
    }

    private static func resolvedDeviceName(_ device: IOBluetoothDevice, fallbackAddress: String) -> String {
        if let name = device.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let nameOrAddress = device.nameOrAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !nameOrAddress.isEmpty {
            return nameOrAddress
        }
        return fallbackAddress
    }

    private static func normalizeAddress(_ address: String) -> String {
        address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "-")
            .uppercased()
    }

    /// Identifies likely iOS / iPadOS devices by Bluetooth Major Device Class (Phone = 0x02)
    /// or device name heuristics.
    private static func isLikelyIOSDevice(name: String, classOfDevice: BluetoothClassOfDevice) -> Bool {
        let majorDeviceClass = (classOfDevice >> 8) & 0x1F
        if majorDeviceClass == 0x02 { // Phone
            return true
        }
        let lower = name.lowercased()
        return lower.contains("iphone") || lower.contains("ipad") || lower.contains("ios") || lower.contains("ipod")
    }
}
