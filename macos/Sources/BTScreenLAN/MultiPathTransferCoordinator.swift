import Combine
import Foundation
import Network
import BTScreenCore
import BTScreenTransfer

// MARK: - TransferStreamChannel Errors

public enum TransferStreamChannelError: Error, Equatable, LocalizedError, Sendable {
    case disconnected
    case sendFailed(String)
    case emptyRecord

    public var errorDescription: String? {
        switch self {
        case .disconnected:
            return "Transfer stream channel is disconnected"
        case .sendFailed(let reason):
            return "Transfer stream channel send failed: \(reason)"
        case .emptyRecord:
            return "Cannot transmit an empty sealed record"
        }
    }
}

// MARK: - TCPTransferStreamChannel (Tier 2 Direct Unicast / Thunderbolt Bridge)

/// `TransferStreamChannel` implementation backed by an Apple `Network.framework` TCP `NWConnection`.
/// Uses 4-byte big-endian length-prefixed `LANRecordFramer` framing and never mutates IP routing tables.
public final class TCPTransferStreamChannel: TransferStreamChannel, @unchecked Sendable {
    public let peerID: String
    public let metrics: TransferChannelMetrics

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var _isConnected: Bool = true
    private var framer = LANRecordFramer()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    public let inboundSealedRecords: AsyncThrowingStream<Data, Error>

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isConnected
    }

    public init(
        peerID: String,
        connection: NWConnection,
        bearer: TransferBearerKind = .lanDirectUnicast,
        queue: DispatchQueue = DispatchQueue(label: "com.btscreen.channel.tcp", qos: .userInteractive)
    ) {
        self.peerID = peerID
        self.connection = connection
        self.queue = queue
        self.metrics = TransferChannelMetrics(
            bearer: bearer,
            estimatedBytesPerSec: bearer == .usbThunderboltBridge ? 500_000_000 : 50_000_000,
            rttMilliseconds: bearer == .usbThunderboltBridge ? 0.5 : 2.0,
            maxChunkBytes: 64 * 1024,
            touchesWiFiRadio: bearer == .lanDirectUnicast || bearer == .ephemeralWifiDirectSCC,
            touchesIPRouting: false
        )

        var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        self.inboundSealedRecords = AsyncThrowingStream { cont in
            capturedContinuation = cont
        }
        self.continuation = capturedContinuation

        self.startReceiveLoop()
    }

    deinit {
        connection.cancel()
        continuation?.finish()
    }

    public func sendSealedRecord(_ sealedRecord: Data, priority: TransferQoSPriority) async throws {
        guard !sealedRecord.isEmpty else {
            throw TransferStreamChannelError.emptyRecord
        }
        guard isConnected else {
            throw TransferStreamChannelError.disconnected
        }

        let framed = try LANRecordFramer.frameRecord(sealedRecord)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: TransferStreamChannelError.sendFailed(error.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    public func teardown(reason: String) async {
        let cont: AsyncThrowingStream<Data, Error>.Continuation? = {
            lock.lock()
            defer { lock.unlock() }
            guard _isConnected else { return nil }
            _isConnected = false
            let c = continuation
            continuation = nil
            return c
        }()
        connection.cancel()
        cont?.finish()
    }

    private func startReceiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    let records: [Data] = try {
                        self.lock.lock()
                        defer { self.lock.unlock() }
                        self.framer.append(data)
                        return try self.framer.drainRecords()
                    }()
                    for record in records {
                        self.yieldInbound(record)
                    }
                } catch {
                    self.finishInbound(throwing: error)
                    return
                }
            }
            if let error {
                self.finishInbound(throwing: error)
                return
            }
            if isComplete {
                self.finishInbound(throwing: nil)
                return
            }
            if self.isConnected {
                self.startReceiveLoop()
            }
        }
    }

    private func yieldInbound(_ record: Data) {
        let cont: AsyncThrowingStream<Data, Error>.Continuation? = {
            lock.lock()
            defer { lock.unlock() }
            return continuation
        }()
        cont?.yield(record)
    }

    private func finishInbound(throwing error: Error?) {
        let cont: AsyncThrowingStream<Data, Error>.Continuation? = {
            lock.lock()
            defer { lock.unlock() }
            _isConnected = false
            let c = continuation
            continuation = nil
            return c
        }()
        if let error {
            cont?.finish(throwing: error)
        } else {
            cont?.finish()
        }
    }
}

// MARK: - BLEBulkTransferStreamChannel (Tier 1 Offline BLE 5.x Bulk GATT / L2CAP)

/// `TransferStreamChannel` implementation backed by Tier 1 BLE 5.x Custom Bulk GATT (`B75C0001`) or L2CAP CoC.
/// Strictly guarantees `touchesWiFiRadio == false` and `touchesIPRouting == false` (Hard Invariants #1 & #2).
public final class BLEBulkTransferStreamChannel: TransferStreamChannel, @unchecked Sendable {
    public let peerID: String
    public let metrics: TransferChannelMetrics

    private let lock = NSLock()
    private var _isConnected: Bool = true
    private let sendHandler: @Sendable (_ sealedRecord: Data, _ channelID: UInt8) -> Bool
    private let teardownHandler: (@Sendable (_ reason: String) -> Void)?
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    public let inboundSealedRecords: AsyncThrowingStream<Data, Error>

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isConnected
    }

    public init(
        peerID: String,
        isL2CAP: Bool = false,
        sendHandler: @escaping @Sendable (_ sealedRecord: Data, _ channelID: UInt8) -> Bool,
        teardownHandler: (@Sendable (_ reason: String) -> Void)? = nil
    ) {
        self.peerID = peerID
        self.sendHandler = sendHandler
        self.teardownHandler = teardownHandler
        self.metrics = TransferChannelMetrics(
            bearer: isL2CAP ? .bleL2CAP : .bleBulkGATT,
            estimatedBytesPerSec: isL2CAP ? 180_000 : 120_000,
            rttMilliseconds: isL2CAP ? 20.0 : 30.0,
            maxChunkBytes: 4096,
            touchesWiFiRadio: false,
            touchesIPRouting: false
        )

        var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        self.inboundSealedRecords = AsyncThrowingStream { cont in
            capturedContinuation = cont
        }
        self.continuation = capturedContinuation
    }

    deinit {
        continuation?.finish()
    }

    public func sendSealedRecord(_ sealedRecord: Data, priority: TransferQoSPriority) async throws {
        guard !sealedRecord.isEmpty else {
            throw TransferStreamChannelError.emptyRecord
        }
        guard isConnected else {
            throw TransferStreamChannelError.disconnected
        }
        let ok = sendHandler(sealedRecord, priority.bleBulkChannelID)
        guard ok else {
            throw TransferStreamChannelError.sendFailed("BLE bulk channel rejected outbound record")
        }
    }

    /// Delivers a complete reassembled sealed record from the BLE Bulk service into `inboundSealedRecords`.
    public func deliverInboundRecord(_ sealedRecord: Data) {
        let cont: AsyncThrowingStream<Data, Error>.Continuation? = {
            lock.lock()
            defer { lock.unlock() }
            guard _isConnected else { return nil }
            return continuation
        }()
        cont?.yield(sealedRecord)
    }

    public func teardown(reason: String) async {
        let cont: AsyncThrowingStream<Data, Error>.Continuation? = {
            lock.lock()
            defer { lock.unlock() }
            guard _isConnected else { return nil }
            _isConnected = false
            let c = continuation
            continuation = nil
            return c
        }()
        teardownHandler?(reason)
        cont?.finish()
    }
}

// MARK: - Waterfall Decision & Execution Results (§2.4 & §4.3)

/// Pure §2.4 payload-tier routing plan for Mac ⇄ Windows transfers.
public enum WindowsWaterfallPlan: Equatable, Sendable {
    case useExistingTier2(TransferBearerKind)
    case useTier1BLEDirectly(TransferBearerKind)
    case raceTier2ThenFallbackBLE
    case raceTier2ThenEvaluateTier3SCC(SingleRadioGuardDecision)
    case evaluateTier3SCC(SingleRadioGuardDecision)
    case unavailable(reason: String)
}

/// Outcome of executing a Mac ⇄ Windows transfer through `MultiPathTransferCoordinator`.
public struct WindowsTransferExecutionResult: Equatable, Sendable {
    public let dispatched: Bool
    public let payloadTier: TransferPayloadTier
    public let bearerUsed: TransferBearerKind?
    public let tier3GuardDecision: SingleRadioGuardDecision?
    public let fallbackHint: String?

    public init(
        dispatched: Bool,
        payloadTier: TransferPayloadTier,
        bearerUsed: TransferBearerKind?,
        tier3GuardDecision: SingleRadioGuardDecision? = nil,
        fallbackHint: String? = nil
    ) {
        self.dispatched = dispatched
        self.payloadTier = payloadTier
        self.bearerUsed = bearerUsed
        self.tier3GuardDecision = tier3GuardDecision
        self.fallbackHint = fallbackHint
    }
}

/// Outcome of initiating a Mac ⇄ iOS file drop with the 1.5s Pull Watchdog + AirDrop direct memory.
public enum IOSFileDropDispatchOutcome: Equatable, Sendable {
    /// Two prior timeouts within 10 minutes activated `preferAirDropDirect`, invoking AirDrop in 0ms.
    case immediateAirDrop(launched: Bool)
    /// Staged on `LocalTransferServer` (`.local` + `includePeerToPeer`), pulsed Button 4, and armed watchdog.
    case stagedHTTPWaitingPull(title: String, totalBytes: Int64)
    /// Staging failed before transmission could begin.
    case failed(message: String)
}

/// Outcome of initiating a Mac ⇄ iOS cross-device paste (`⌘⇧V`) with the 1.5s Pull Watchdog.
public enum IOSClipboardDispatchOutcome: Equatable, Sendable {
    case stagedHTTPWaitingPull(StagedPasteboardSummary)
    case stagedHTTPNoConnectedPeer(StagedPasteboardSummary)
}

// MARK: - MultiPathTransferCoordinator

/// Central Multi-Path Transfer Fabric coordinator orchestrating:
/// 1. §2.4 Mac ⇄ Windows adaptive payload waterfall (`<=64KB` -> `64KB–5MB` -> `>5MB`, Tier 2 Happy Eyeballs,
///    Tier 1 BLE Bulk zero-Wi-Fi fallback, and Tier 3 SCC Single-Radio Zero-Drop Guard).
/// 2. §4.3 Mac ⇄ iOS 1.5s HTTP Pull Watchdog auto-fallback to native AirDrop (`awdl0`) and offline BLE HID
///    ASCII typing, with 10-minute 2-timeout `preferAirDropDirect` memory and instant reset on HTTP pull.
/// 3. Live `activeBearer` and localized Chinese channel label publication for `FileTransferView`.
@MainActor
public final class MultiPathTransferCoordinator: ObservableObject {

    /// Rolling window for consecutive HTTP pull timeout detection (`10 minutes`, §4.3).
    public static let airDropMemoryWindowSeconds: TimeInterval = 600.0
    /// Number of HTTP pull timeouts within `airDropMemoryWindowSeconds` that activates 0ms direct AirDrop.
    public static let consecutiveTimeoutsForDirectAirDrop: Int = 2

    /// Currently active (or most recently selected) physical/OS transfer bearer.
    @Published public private(set) var activeBearer: TransferBearerKind? = nil

    /// True once 2 iOS HTTP pull timeouts occur within 10 minutes; subsequent file drops launch AirDrop in 0ms
    /// until any successful HTTP pull resets this flag back to `false`.
    @Published public private(set) var preferAirDropDirect: Bool = false

    /// Rolling timestamps of recent iOS HTTP pull watchdog expirations within the 10-minute memory window.
    public private(set) var iosHTTPPullTimeoutTimestamps: [Date] = []

    /// Injectable AirDrop launcher (defaults to `ShortcutProvisioner.shareViaAirDrop(fileURLs:)`).
    public var airDropLauncher: ([URL]) -> Bool = { urls in
        ShortcutProvisioner.shareViaAirDrop(fileURLs: urls)
    }

    /// Configurable iOS HTTP pull watchdog deadline (default `1500ms` per §4.3).
    public var iosPullWatchdogDuration: Duration = .milliseconds(1500)

    /// Auto-shred lifetime for temporary clipboard PNG files handed to AirDrop (default `30s` per §4.3).
    public var tempClipboardPNGShredDelay: Duration = .seconds(30)

    /// Injectable Wi-Fi STA status provider for Tier 3 SCC Single-Radio Guard evaluation.
    public var wifiSTAStatusProvider: () -> WiFiSTAStatus = {
        WiFiChannelInspector.currentSTAStatus()
    }

    /// Injectable clock for deterministic 10-minute timeout-window testing.
    public var nowProvider: () -> Date = { Date() }

    /// Optional UI status message and privacy-safe diagnostic log callbacks.
    public var onStatusMessage: ((String) -> Void)?
    public var onLog: ((String) -> Void)?

    /// Localized Chinese channel badge label derived from `activeBearer` (e.g. `"雷电直连"`, `"跨网直连"`,
    /// `"蓝牙离线直传"`, `"USB / 点对点"`, `"隔空投送 AirDrop"`).
    public var activeChannelLabel: String? {
        activeBearer?.localizedDisplayLabel
    }

    private var fileWatchdogTask: Task<Void, Never>?
    private var clipWatchdogTask: Task<Void, Never>?
    private var fileWatchdogGeneration: UInt64 = 0
    private var clipWatchdogGeneration: UInt64 = 0
    private var pendingTempShredTasks: [UUID: Task<Void, Never>] = [:]

    public init() {}

    deinit {
        fileWatchdogTask?.cancel()
        clipWatchdogTask?.cancel()
        for task in pendingTempShredTasks.values {
            task.cancel()
        }
    }

    // MARK: - Active Bearer Tracking

    public func updateActiveBearer(_ bearer: TransferBearerKind?) {
        if activeBearer != bearer {
            activeBearer = bearer
        }
    }

    /// Cancels any active iOS pull watchdog timers (e.g. on shutdown or disconnect).
    public func cancelAllWatchdogs() {
        fileWatchdogGeneration &+= 1
        clipWatchdogGeneration &+= 1
        fileWatchdogTask?.cancel()
        fileWatchdogTask = nil
        clipWatchdogTask?.cancel()
        clipWatchdogTask = nil
    }

    // MARK: - §2.4 Mac ⇄ Windows Adaptive Payload Waterfall

    /// Pure deterministic §2.4 waterfall planner for Mac ⇄ Windows payloads.
    public nonisolated static func planWindowsTransfer(
        byteCount: UInt64,
        existingTier2Bearer: TransferBearerKind?,
        hasBLEBulk: Bool,
        bleBearer: TransferBearerKind = .bleBulkGATT,
        hasRemoteDirectCandidates: Bool,
        localSTA: WiFiSTAStatus
    ) -> WindowsWaterfallPlan {
        if let tier2 = existingTier2Bearer {
            return .useExistingTier2(tier2)
        }

        let tier = TransferPayloadTier.classify(byteCount: byteCount)
        switch tier {
        case .small:
            // <= 64 KiB: Tier 2 (if online) -> Tier 1 BLE Bulk directly (zero Wi-Fi probe overhead).
            if hasBLEBulk {
                return .useTier1BLEDirectly(bleBearer)
            }
            if hasRemoteDirectCandidates {
                return .raceTier2ThenFallbackBLE
            }
            return .unavailable(reason: "未检测到可用的局域网或蓝牙离线直传通道")

        case .medium:
            // 64 KiB – 5 MiB: Tier 2 -> 400ms Happy Eyeballs -> Tier 1 BLE Bulk fallback.
            if hasRemoteDirectCandidates {
                return .raceTier2ThenFallbackBLE
            }
            if hasBLEBulk {
                return .useTier1BLEDirectly(bleBearer)
            }
            return .unavailable(reason: "未检测到跨网候选地址或蓝牙离线通道")

        case .large:
            // > 5 MiB: Tier 2 -> 400ms Happy Eyeballs -> Tier 3 SCC Single-Radio Guard check -> fallback hint.
            let guardDecision = SingleRadioGuardDecision.evaluateTier3Upgrade(localSTA: localSTA)
            if hasRemoteDirectCandidates {
                return .raceTier2ThenEvaluateTier3SCC(guardDecision)
            }
            return .evaluateTier3SCC(guardDecision)
        }
    }

    /// Routes and transmits clipboard UTF-8 text to a Windows peer following the §2.4 waterfall.
    public func sendClipboardTextToWindows(
        _ text: String,
        peerID: String,
        lanTransport: LANWindowsTransport,
        hasBLEBulk: Bool
    ) async -> WindowsTransferExecutionResult {
        let byteCount = UInt64(text.utf8.count)
        let tier = TransferPayloadTier.classify(byteCount: byteCount)
        let resolved = await resolveWindowsBearer(
            peerID: peerID,
            byteCount: byteCount,
            lanTransport: lanTransport,
            hasBLEBulk: hasBLEBulk
        )
        guard let bearer = resolved.bearer else {
            return WindowsTransferExecutionResult(
                dispatched: false,
                payloadTier: tier,
                bearerUsed: nil,
                tier3GuardDecision: resolved.guardDecision,
                fallbackHint: resolved.fallbackHint
            )
        }

        lanTransport.sendClipboardText(text, to: resolved.targetDeviceID)
        updateActiveBearer(bearer)
        return WindowsTransferExecutionResult(
            dispatched: true,
            payloadTier: tier,
            bearerUsed: bearer,
            tier3GuardDecision: resolved.guardDecision,
            fallbackHint: resolved.fallbackHint
        )
    }

    /// Routes and transmits a clipboard PNG image to a Windows peer following the §2.4 waterfall.
    /// When falling back to Tier 1 BLE Bulk, `LANWindowsTransport.sendClipboardPNG` automatically
    /// compresses the image via `PayloadCompression.compressClipboardImageForBLE`.
    public func sendClipboardPNGToWindows(
        _ pngData: Data,
        peerID: String,
        lanTransport: LANWindowsTransport,
        hasBLEBulk: Bool
    ) async -> WindowsTransferExecutionResult {
        let byteCount = UInt64(pngData.count)
        let tier = TransferPayloadTier.classify(byteCount: byteCount)
        let resolved = await resolveWindowsBearer(
            peerID: peerID,
            byteCount: byteCount,
            lanTransport: lanTransport,
            hasBLEBulk: hasBLEBulk
        )
        guard let bearer = resolved.bearer else {
            return WindowsTransferExecutionResult(
                dispatched: false,
                payloadTier: tier,
                bearerUsed: nil,
                tier3GuardDecision: resolved.guardDecision,
                fallbackHint: resolved.fallbackHint
            )
        }

        lanTransport.sendClipboardPNG(pngData, to: resolved.targetDeviceID)
        updateActiveBearer(bearer)
        return WindowsTransferExecutionResult(
            dispatched: true,
            payloadTier: tier,
            bearerUsed: bearer,
            tier3GuardDecision: resolved.guardDecision,
            fallbackHint: resolved.fallbackHint
        )
    }

    /// Routes and transmits one or more files to a Windows peer following the §2.4 waterfall.
    public func sendFilesToWindows(
        _ fileURLs: [URL],
        peerID: String,
        lanTransport: LANWindowsTransport,
        hasBLEBulk: Bool
    ) async -> WindowsTransferExecutionResult {
        let totalBytes = Self.totalRegularFileBytes(for: fileURLs)
        let tier = TransferPayloadTier.classify(byteCount: totalBytes)
        let resolved = await resolveWindowsBearer(
            peerID: peerID,
            byteCount: totalBytes,
            lanTransport: lanTransport,
            hasBLEBulk: hasBLEBulk
        )
        guard let bearer = resolved.bearer else {
            return WindowsTransferExecutionResult(
                dispatched: false,
                payloadTier: tier,
                bearerUsed: nil,
                tier3GuardDecision: resolved.guardDecision,
                fallbackHint: resolved.fallbackHint
            )
        }

        for url in fileURLs {
            lanTransport.sendFile(at: url, to: resolved.targetDeviceID)
        }
        updateActiveBearer(bearer)
        return WindowsTransferExecutionResult(
            dispatched: true,
            payloadTier: tier,
            bearerUsed: bearer,
            tier3GuardDecision: resolved.guardDecision,
            fallbackHint: resolved.fallbackHint
        )
    }

    private func resolveWindowsBearer(
        peerID: String,
        byteCount: UInt64,
        lanTransport: LANWindowsTransport,
        hasBLEBulk: Bool
    ) async -> (bearer: TransferBearerKind?, targetDeviceID: String, guardDecision: SingleRadioGuardDecision?, fallbackHint: String?) {
        let existingTier2: TransferBearerKind? = lanTransport.hasTCPPeer(peerID)
            ? (lanTransport.activeBearer(for: peerID) ?? .lanDirectUnicast)
            : nil
        let effectiveBLEBulk = hasBLEBulk || lanTransport.hasBLEBulkPeer(peerID)
        let bleBearer: TransferBearerKind = {
            if let active = lanTransport.activeBearer(for: peerID),
               active == .bleL2CAP || active == .bleBulkGATT {
                return active
            }
            return .bleBulkGATT
        }()
        let remoteCandidates = lanTransport.remoteCandidates(for: peerID)
        let localSTA = wifiSTAStatusProvider()

        let plan = Self.planWindowsTransfer(
            byteCount: byteCount,
            existingTier2Bearer: existingTier2,
            hasBLEBulk: effectiveBLEBulk,
            bleBearer: bleBearer,
            hasRemoteDirectCandidates: !remoteCandidates.isEmpty,
            localSTA: localSTA
        )

        switch plan {
        case .useExistingTier2(let bearer):
            return (bearer, peerID, nil, nil)

        case .useTier1BLEDirectly(let bearer):
            return (bearer, peerID, nil, nil)

        case .raceTier2ThenFallbackBLE:
            let ltk = lanTransport.knownLTK(for: peerID)
            if let winner = await lanTransport.raceDirectCandidates(
                remoteCandidates,
                ltk: ltk,
                budgetMs: 400,
                staggerMs: 50
            ) {
                return (winner.bearerKind, winner.peerID, nil, nil)
            }
            if effectiveBLEBulk {
                return (bleBearer, peerID, nil, nil)
            }
            return (nil, peerID, nil, "跨网直连探测超时且蓝牙离线通道未就绪")

        case .raceTier2ThenEvaluateTier3SCC(let guardDecision):
            let ltk = lanTransport.knownLTK(for: peerID)
            if let winner = await lanTransport.raceDirectCandidates(
                remoteCandidates,
                ltk: ltk,
                budgetMs: 400,
                staggerMs: 50
            ) {
                return (winner.bearerKind, winner.peerID, nil, nil)
            }
            let fb = resolveTier3Fallback(guardDecision: guardDecision, effectiveBLEBulk: effectiveBLEBulk, bleBearer: bleBearer)
            return (fb.bearer, peerID, fb.guardDecision, fb.fallbackHint)

        case .evaluateTier3SCC(let guardDecision):
            let fb = resolveTier3Fallback(guardDecision: guardDecision, effectiveBLEBulk: effectiveBLEBulk, bleBearer: bleBearer)
            return (fb.bearer, peerID, fb.guardDecision, fb.fallbackHint)

        case .unavailable(let reason):
            return (nil, peerID, nil, reason)
        }
    }

    private func resolveTier3Fallback(
        guardDecision: SingleRadioGuardDecision,
        effectiveBLEBulk: Bool,
        bleBearer: TransferBearerKind
    ) -> (bearer: TransferBearerKind?, guardDecision: SingleRadioGuardDecision?, fallbackHint: String?) {
        switch guardDecision {
        case .blockedSingleRadioDropRisk:
            let hint = effectiveBLEBulk
                ? "大文件（>5 MB）已触发单射频零断网守卫，禁止切网并自动降级为蓝牙离线直传（插 USB-C/雷电线可提速至 10 Gbps）"
                : "大文件（>5 MB）已触发单射频零断网守卫，不会断开当前 Mac Wi‑Fi；建议插 USB-C/雷电线直连或等待 WinAgent 跨网重连"
            return (effectiveBLEBulk ? bleBearer : nil, guardDecision, hint)

        case .allowed:
            let hint = effectiveBLEBulk
                ? "当前满足无断网 SCC 升级条件；若对端未启动临时热点，已继续经蓝牙离线通道传输"
                : "当前满足无断网 SCC 升级条件，等待 Windows 端建立同信道瞬态直连"
            return (effectiveBLEBulk ? bleBearer : nil, guardDecision, hint)
        }
    }

    // MARK: - §4.3 Mac ⇄ iOS 1.5s Pull Watchdog Auto-Fallback to Native AirDrop & Offline BLE HID

    /// Must be invoked whenever `LocalTransferServer.onPullActivity` reports an authenticated `HEAD`/`GET` pull.
    /// Cancels any active watchdog for `kind`, resets consecutive timeout memory, and clears `preferAirDropDirect`.
    public func handleIOSHTTPPullActivity(kind: ShortcutKind, method: String) {
        switch kind {
        case .fileDrop:
            fileWatchdogGeneration &+= 1
            fileWatchdogTask?.cancel()
            fileWatchdogTask = nil
        case .clipboardPaste:
            clipWatchdogGeneration &+= 1
            clipWatchdogTask?.cancel()
            clipWatchdogTask = nil
        }

        iosHTTPPullTimeoutTimestamps.removeAll()
        if preferAirDropDirect {
            preferAirDropDirect = false
        }
        updateActiveBearer(.iosLocalHTTP)
        onLog?("iOS 已通过 \(TransferBearerKind.iosLocalHTTP.localizedDisplayLabel) 拉取（\(kind.rawValue) \(method)），已取消回退看门狗并复位直达状态")
    }

    /// Dispatches an iOS file drop with 0ms direct AirDrop memory and 1.5s Pull Watchdog auto-fallback (§4.3).
    @discardableResult
    public func dispatchIOSFileDrop(
        fileURLs: [URL],
        transferServer: LocalTransferServer,
        isPeerConnected: Bool,
        pulseButton4: () -> Void
    ) -> IOSFileDropDispatchOutcome {
        guard !fileURLs.isEmpty else {
            return .failed(message: "未选择任何待发送文件")
        }

        // Fast-path: 2 consecutive HTTP timeouts within 10 minutes -> 0ms instant AirDrop!
        if preferAirDropDirect {
            updateActiveBearer(.iosAirDropFallback)
            let launched = airDropLauncher(fileURLs)
            onStatusMessage?(
                launched
                    ? "已直达原生隔空投送（AirDrop，0ms 免等待）：请在手机确认接收"
                    : "隔空投送当前不可用，请检查手机隔空投送权限"
            )
            onLog?("命中跨网记忆（preferAirDropDirect），0ms 直达原生 AirDrop（\(fileURLs.count) 项）")
            return .immediateAirDrop(launched: launched)
        }

        do {
            let staged = try transferServer.stageFiles(fileURLs)
            updateActiveBearer(.iosLocalHTTP)

            if isPeerConnected {
                pulseButton4()
                let rawOriginalURLs = transferServer.stagedOriginalFileURLs.isEmpty
                    ? fileURLs
                    : transferServer.stagedOriginalFileURLs
                armFilePullWatchdog(
                    originalFileURLs: rawOriginalURLs,
                    transferServer: transferServer
                )
            }
            return .stagedHTTPWaitingPull(title: staged.title, totalBytes: staged.totalBytes)
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }

    /// Dispatches an iOS cross-device paste (`⌘⇧V`) with 1.5s Pull Watchdog auto-fallback:
    /// - Image timeout -> write temp PNG (auto-shredded after 30s) and invoke `airDropLauncher([tempPNG])`
    /// - ASCII timeout (`<= 512` chars) -> cancel HTTP ticket and type via BLE HID keystrokes (`hidKeystrokesForASCII`)
    @discardableResult
    public func dispatchIOSClipboardPaste(
        staged: StagedPasteboardSummary,
        transferServer: LocalTransferServer,
        isPeerConnected: Bool,
        pulseButton5: () -> Void,
        typePlainASCIIFallback: @escaping @MainActor (String) -> Void
    ) -> IOSClipboardDispatchOutcome {
        updateActiveBearer(.iosLocalHTTP)

        guard isPeerConnected else {
            return .stagedHTTPNoConnectedPeer(staged)
        }

        pulseButton5()
        armClipboardPullWatchdog(
            staged: staged,
            transferServer: transferServer,
            typePlainASCIIFallback: typePlainASCIIFallback
        )
        return .stagedHTTPWaitingPull(staged)
    }

    // MARK: - Private Watchdog & Timeout Memory Helpers

    private func armFilePullWatchdog(
        originalFileURLs: [URL],
        transferServer: LocalTransferServer
    ) {
        fileWatchdogGeneration &+= 1
        let generation = fileWatchdogGeneration
        fileWatchdogTask?.cancel()

        let duration = iosPullWatchdogDuration
        fileWatchdogTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.fileWatchdogGeneration == generation else { return }
            self.fileWatchdogTask = nil

            self.recordIOSHTTPPullTimeout()
            transferServer.cancelStagedTicket(for: .fileDrop)
            self.updateActiveBearer(.iosAirDropFallback)
            let launched = self.airDropLauncher(originalFileURLs)

            let directSuffix = self.preferAirDropDirect ? "（已记住跨网状态，后续将 0ms 直达 AirDrop）" : ""
            self.onStatusMessage?(
                launched
                    ? "1.5 秒未检测到直连拉取，已自动切换至原生隔空投送 AirDrop\(directSuffix)"
                    : "1.5 秒未检测到直连拉取，尝试拉起隔空投送未成功，请检查手机隔空投送设置"
            )
            self.onLog?("iOS 文件拉取超时，已取消 HTTP 票据并自动回退原生 AirDrop（原始文件 \(originalFileURLs.count) 项）")
        }
    }

    private func armClipboardPullWatchdog(
        staged: StagedPasteboardSummary,
        transferServer: LocalTransferServer,
        typePlainASCIIFallback: @escaping @MainActor (String) -> Void
    ) {
        clipWatchdogGeneration &+= 1
        let generation = clipWatchdogGeneration
        clipWatchdogTask?.cancel()

        let duration = iosPullWatchdogDuration
        clipWatchdogTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.clipWatchdogGeneration == generation else { return }
            self.clipWatchdogTask = nil

            self.recordIOSHTTPPullTimeout()
            transferServer.cancelStagedTicket(for: .clipboardPaste)

            // (a) Staged clipboard image -> temp PNG (auto-deleted after 30s) -> AirDrop!
            if let pngData = staged.imagePNGData, !pngData.isEmpty {
                self.updateActiveBearer(.iosAirDropFallback)
                if let tempURL = self.writeTemporaryClipboardPNG(pngData) {
                    let launched = self.airDropLauncher([tempURL])
                    self.scheduleTempFileShred(at: tempURL)
                    self.onStatusMessage?(
                        launched
                            ? "剪贴板截图未命中直连拉取，已自动通过原生隔空投送（AirDrop）发送"
                            : "剪贴板截图未命中直连拉取，拉起隔空投送失败"
                    )
                    self.onLog?("iOS 截图剪贴板拉取超时，已生成临时 PNG（30 秒自动销毁）并回退原生 AirDrop")
                } else {
                    self.onStatusMessage?("生成临时截图文件失败，无法回退隔空投送")
                }
                return
            }

            // (b) Staged plain ASCII (<= 512 chars) -> 100% offline BLE HID direct keystroke typing!
            if let ascii = staged.plainASCIIFallback, !ascii.isEmpty {
                self.updateActiveBearer(.bleBulkGATT)
                typePlainASCIIFallback(ascii)
                self.onStatusMessage?("未命中直连拉取，已自动切换纯蓝牙离线键盘直打（\(ascii.count) 字符）")
                self.onLog?("iOS 文本剪贴板拉取超时，已取消 HTTP 票据并回退纯蓝牙离线 HID 输入")
                return
            }

            // (c) Non-ASCII text fallback hint (user can install `btScreen离线剪贴板` shortcut from Advanced).
            self.onStatusMessage?("手机未拉取跨网剪贴板：可插 USB 充电线直连，或在「高级设置」导出离线蓝牙剪贴板快捷指令")
            self.onLog?("iOS 非 ASCII 剪贴板拉取超时，已取消 HTTP 票据并提示离线替代方案")
        }
    }

    private func recordIOSHTTPPullTimeout() {
        let now = nowProvider()
        let cutoff = now.addingTimeInterval(-Self.airDropMemoryWindowSeconds)
        iosHTTPPullTimeoutTimestamps.removeAll { $0 < cutoff }
        iosHTTPPullTimeoutTimestamps.append(now)
        if iosHTTPPullTimeoutTimestamps.count >= Self.consecutiveTimeoutsForDirectAirDrop {
            preferAirDropDirect = true
        }
    }

    private func writeTemporaryClipboardPNG(_ pngData: Data) -> URL? {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("btscreen-clip-\(UUID().uuidString).png")
        do {
            try pngData.write(to: tempURL, options: .atomic)
            return tempURL
        } catch {
            return nil
        }
    }

    private func scheduleTempFileShred(at url: URL) {
        let taskID = UUID()
        let delay = tempClipboardPNGShredDelay
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                try? FileManager.default.removeItem(at: url)
                return
            }
            try? FileManager.default.removeItem(at: url)
            self?.pendingTempShredTasks.removeValue(forKey: taskID)
        }
        pendingTempShredTasks[taskID] = task
    }

    private static func totalRegularFileBytes(for fileURLs: [URL]) -> UInt64 {
        var total: UInt64 = 0
        for url in fileURLs {
            if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
               let size = values.fileSize, size > 0 {
                total &+= UInt64(size)
            }
        }
        return total
    }
}
