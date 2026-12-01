import Foundation
import BTScreenCore

/// Errors thrown by `SimulatedHIDTransport` when simulating device lookup failures.
public enum SimulatedHIDTransportError: LocalizedError, Sendable {
    case deviceNotFound(address: String)

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound(let address):
            return "未找到模拟蓝牙设备（地址：\(address)）。"
        }
    }
}

/// Offline virtual Bluetooth HID transport for testing and demonstrating the full btScreen
/// workflow (UI, floating HUD, trackpad preview, global hotkeys, and packet telemetry)
/// without pairing a physical iPhone or iPad.
public final class SimulatedHIDTransport: HIDTransport {

    // MARK: - Virtual Device Definition

    public static let virtualDeviceAddress = "00-11-22-33-44-55"
    public static let virtualDeviceName = "模拟测试 iPhone (离线演示)"

    public static let virtualDevice = BluetoothDeviceInfo(
        id: virtualDeviceAddress,
        name: virtualDeviceName,
        address: virtualDeviceAddress,
        isConnected: false,
        isLikelyIOS: true
    )

    // MARK: - HIDTransport Properties

    public private(set) var state: TransportConnectionState = .idle
    public var onStateChanged: ((TransportConnectionState) -> Void)?
    public var onDiagnosticLog: ((String) -> Void)?
    public var onPacketSent: ((HIDReportID) -> Void)?

    // MARK: - Privacy-Safe Telemetry & In-Memory Inspection

    public private(set) var sentKeyboardPacketCount: Int = 0
    public private(set) var sentPointerPacketCount: Int = 0
    public private(set) var sentConsumerPacketCount: Int = 0

    public private(set) var lastKeyboardReport: KeyboardReport = .empty
    public private(set) var lastPointerReport: PointerReport = .empty
    public private(set) var lastConsumerReport: ConsumerReport = .empty

    // MARK: - Internal State

    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.btscreen.bluetooth.simulated", qos: .userInteractive)
    private let connectionDelay: TimeInterval

    private var isAdvertising: Bool = false
    private var pendingConnectWorkItem: DispatchWorkItem?
    private var advertisedName: String

    // MARK: - Initialization

    public init(
        deviceName: String = "btScreen Keyboard & Trackpad",
        connectionDelay: TimeInterval = 0.35
    ) {
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.advertisedName = trimmed.isEmpty ? "btScreen Keyboard & Trackpad" : trimmed
        self.connectionDelay = max(0, connectionDelay)
    }

    deinit {
        pendingConnectWorkItem?.cancel()
    }

    public func updateDeviceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "btScreen Keyboard & Trackpad" : trimmed
        withLock {
            self.advertisedName = resolved
        }
        emitLog("[模拟传输] 已更新广播名称为：\(resolved)")
    }

    // MARK: - HIDTransport Protocol

    public func startAdvertising() throws {
        let (shouldTransition, name): (Bool, String) = withLock {
            self.isAdvertising = true
            return (!self.state.isConnected, self.advertisedName)
        }

        if shouldTransition {
            transitionState(.advertising)
        }
        emitLog("[模拟传输] 已开启虚拟 Bluetooth HID 广播（\(name)），可点击“\(Self.virtualDeviceName)”体验完整控制流程。")
    }

    public func stopAdvertising() {
        cancelPendingConnect()

        withLock {
            self.isAdvertising = false
            self.lastKeyboardReport = .empty
            self.lastPointerReport = .empty
            self.lastConsumerReport = .empty
        }

        transitionState(.idle)
        emitLog("[模拟传输] 已停止虚拟广播并重置连接状态。")
    }

    public func pairedDevices() -> [BluetoothDeviceInfo] {
        let connected = withLock { self.state.isConnected }
        return [
            BluetoothDeviceInfo(
                id: Self.virtualDeviceAddress,
                name: Self.virtualDeviceName,
                address: Self.virtualDeviceAddress,
                isConnected: connected,
                isLikelyIOS: true
            )
        ]
    }

    public func connect(to address: String) throws {
        let normalized = Self.normalizeAddress(address)
        guard normalized == Self.virtualDeviceAddress else {
            throw SimulatedHIDTransportError.deviceNotFound(address: address)
        }

        cancelPendingConnect()
        transitionState(.connecting(deviceName: Self.virtualDeviceName))
        emitLog("[模拟传输] 正在建立到 \(Self.virtualDeviceName) 的虚拟 HID L2CAP 通道...")

        let finishConnection: () -> Void = { [weak self] in
            guard let self else { return }
            let connectedDevice = BluetoothDeviceInfo(
                id: Self.virtualDeviceAddress,
                name: Self.virtualDeviceName,
                address: Self.virtualDeviceAddress,
                isConnected: true,
                isLikelyIOS: true
            )
            self.withLock {
                self.pendingConnectWorkItem = nil
            }
            self.transitionState(.connected(device: connectedDevice))
            self.emitLog("[模拟传输] 已连接 \(Self.virtualDeviceName)，键盘与触控板遥测通道就绪。")
        }

        if connectionDelay <= 0 {
            finishConnection()
            return
        }

        let workItem = DispatchWorkItem(block: finishConnection)
        withLock {
            self.pendingConnectWorkItem = workItem
        }
        workQueue.asyncAfter(deadline: .now() + connectionDelay, execute: workItem)
    }

    public func disconnect() {
        cancelPendingConnect()
        releaseAll()

        let nextState: TransportConnectionState = withLock {
            self.isAdvertising ? .advertising : .idle
        }
        transitionState(nextState)
        emitLog("[模拟传输] 已断开虚拟 HID 连接。")
    }

    public func sendKeyboardReport(_ report: KeyboardReport) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let connected = self.withLock { () -> Bool in
                guard self.state.isConnected else { return false }
                self.lastKeyboardReport = report
                self.sentKeyboardPacketCount += 1
                return true
            }
            if connected {
                self.onPacketSent?(.keyboard)
            }
        }
    }

    public func sendPointerReport(_ report: PointerReport) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let connected = self.withLock { () -> Bool in
                guard self.state.isConnected else { return false }
                self.lastPointerReport = report
                self.sentPointerPacketCount += 1
                return true
            }
            if connected {
                self.onPacketSent?(.pointer)
            }
        }
    }

    public func sendConsumerReport(_ report: ConsumerReport) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let connected = self.withLock { () -> Bool in
                guard self.state.isConnected else { return false }
                self.lastConsumerReport = report
                self.sentConsumerPacketCount += 1
                return true
            }
            if connected {
                self.onPacketSent?(.consumer)
            }
        }
    }

    public func releaseAll() {
        workQueue.async { [weak self] in
            guard let self else { return }
            let connected = self.withLock { () -> Bool in
                self.lastKeyboardReport = .empty
                self.lastPointerReport = .empty
                self.lastConsumerReport = .empty
                guard self.state.isConnected else { return false }
                self.sentKeyboardPacketCount += 1
                self.sentPointerPacketCount += 1
                self.sentConsumerPacketCount += 1
                return true
            }
            if connected {
                self.onPacketSent?(.keyboard)
                self.onPacketSent?(.pointer)
                self.onPacketSent?(.consumer)
            }
        }
    }

    // MARK: - Private Helpers

    private func cancelPendingConnect() {
        let item: DispatchWorkItem? = withLock {
            let current = self.pendingConnectWorkItem
            self.pendingConnectWorkItem = nil
            return current
        }
        item?.cancel()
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

    private static func normalizeAddress(_ address: String) -> String {
        address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "-")
            .uppercased()
    }
}
