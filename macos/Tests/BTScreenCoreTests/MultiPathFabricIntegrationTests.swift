import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import BTScreenCore
import BTScreenBluetooth
import BTScreenLAN
import BTScreenTransfer

@Suite("Multi-Path Transfer Fabric Integration Tests (BLE Bulk, Happy Eyeballs, iOS 1.5s AirDrop Watchdog & V-02)")
struct MultiPathFabricIntegrationTests {

    // MARK: - Helpers

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T

        init(_ value: T) {
            self.value = value
        }

        func get() -> T {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ newValue: T) {
            lock.lock()
            value = newValue
            lock.unlock()
        }

        func mutate(_ body: (inout T) -> Void) {
            lock.lock()
            body(&value)
            lock.unlock()
        }
    }

    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeSyntheticOpaquePNG(width: Int = 240, height: Int = 180) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * bytesPerRow + x * 4
                pixels[idx]     = UInt8((x * 255) / max(1, width - 1))
                pixels[idx + 1] = UInt8((y * 255) / max(1, height - 1))
                pixels[idx + 2] = UInt8(((x + y) * 127) / max(1, width + height - 2))
                pixels[idx + 3] = 255
            }
        }
        let ctx = pixels.withUnsafeMutableBytes { raw -> CGContext? in
            CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        }
        guard let cgImage = ctx?.makeImage() else {
            return Data([0x89, 0x50, 0x4E, 0x47])
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return Data([0x89, 0x50, 0x4E, 0x47])
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    @MainActor
    private static func waitUntilMainActor(
        timeoutMs: Int = 3000,
        pollIntervalMs: Int = 10,
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(pollIntervalMs))
        }
        return condition()
    }

    private static func waitUntil(
        timeoutMs: Int = 3000,
        pollIntervalMs: Int = 10,
        _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(pollIntervalMs))
        }
        return condition()
    }

    /// Simulates a full-duplex BLE Bulk GATT pipe using §5.3 `BLEBulkFragmenter` & `BLEBulkReassembler`
    /// at a specific ATT MTU (`247` or `517`), preserving per-channel sequence numbers and zero Wi-Fi touch.
    private final class SimulatedBLEBulkLink: @unchecked Sendable {
        let attMTU: Int
        let maxPayloadPerPDU: Int
        private let lock = NSLock()
        private var hostSeqByChannel: [UInt8: UInt16] = [:]
        private var peerSeqByChannel: [UInt8: UInt16] = [:]
        private let hostReassembler = BLEBulkReassembler()
        private let peerReassembler = BLEBulkReassembler()
        private var totalHostPDUsSent: Int = 0
        private var totalPeerPDUsSent: Int = 0

        init(attMTU: Int) {
            self.attMTU = attMTU
            self.maxPayloadPerPDU = BLEBulkFragmenter.maxFragmentPayload(forATTMTU: attMTU)
        }

        var hostPDUCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return totalHostPDUsSent
        }

        func transmitFromHost(
            sealedRecord: Data,
            channelID: UInt8,
            peerID: String,
            deliverToPeer: @escaping @Sendable (_ peerID: String, _ channelID: UInt8, _ record: Data) -> Void
        ) -> Bool {
            let pdus: [Data]
            do {
                let seq: UInt16 = {
                    lock.lock()
                    defer { lock.unlock() }
                    let s = hostSeqByChannel[channelID, default: 0]
                    hostSeqByChannel[channelID] = s &+ 1
                    return s
                }()
                pdus = try BLEBulkFragmenter.fragment(
                    record: sealedRecord,
                    channelID: channelID,
                    recordSeq: seq,
                    maxPayloadPerPDU: maxPayloadPerPDU
                )
            } catch {
                return false
            }

            lock.lock()
            totalHostPDUsSent += pdus.count
            lock.unlock()

            for pdu in pdus {
                guard let outcome = try? peerReassembler.ingest(pdu: pdu) else { return false }
                if let completed = outcome.completedRecord {
                    deliverToPeer(peerID, completed.channelID, completed.record)
                }
            }
            return true
        }

        func transmitFromPeer(
            sealedRecord: Data,
            channelID: UInt8,
            hostID: String,
            deliverToHost: @escaping @Sendable (_ peerID: String, _ channelID: UInt8, _ record: Data) -> Void
        ) -> Bool {
            let pdus: [Data]
            do {
                let seq: UInt16 = {
                    lock.lock()
                    defer { lock.unlock() }
                    let s = peerSeqByChannel[channelID, default: 0]
                    peerSeqByChannel[channelID] = s &+ 1
                    return s
                }()
                pdus = try BLEBulkFragmenter.fragment(
                    record: sealedRecord,
                    channelID: channelID,
                    recordSeq: seq,
                    maxPayloadPerPDU: maxPayloadPerPDU
                )
            } catch {
                return false
            }

            lock.lock()
            totalPeerPDUsSent += pdus.count
            lock.unlock()

            for pdu in pdus {
                guard let outcome = try? hostReassembler.ingest(pdu: pdu) else { return false }
                if let completed = outcome.completedRecord {
                    deliverToHost(hostID, completed.channelID, completed.record)
                }
            }
            return true
        }
    }

    // MARK: - 1. End-to-End Encrypted Clipboard, LZ4 File Resume (57B FileAck) & V-06 Tamper Deletion over BLE Bulk

    @Test(
        "BLE Bulk end-to-end: encrypted clipboard text/image, LZ4 file + 57B FileAck(3) resume, tampered .part deletion, and Tier 3 guard",
        arguments: [247, 517]
    )
    func bleBulkEncryptedTransferResumeAndTamperGuard(attMTU: Int) async throws {
        let routesBefore = NetworkRouteSnapshot.capture()

        let tempRoot = try Self.makeTempDir("btscreen-fabric-ble-\(attMTU)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let hostDownloads = tempRoot.appendingPathComponent("host-dl", isDirectory: true)
        let peerDownloads = tempRoot.appendingPathComponent("peer-dl", isDirectory: true)
        try FileManager.default.createDirectory(at: hostDownloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: peerDownloads, withIntermediateDirectories: true)

        let hostSuite = "com.btscreen.test.host.\(UUID().uuidString)"
        let peerSuite = "com.btscreen.test.peer.\(UUID().uuidString)"
        let hostDefaults = UserDefaults(suiteName: hostSuite)!
        let peerDefaults = UserDefaults(suiteName: peerSuite)!
        defer {
            hostDefaults.removePersistentDomain(forName: hostSuite)
            peerDefaults.removePersistentDomain(forName: peerSuite)
        }

        let host = LANWindowsTransport(
            deviceName: "Mac-Host",
            port: 0,
            userDefaults: hostDefaults,
            downloadDirectoryOverride: hostDownloads
        )
        let peer = LANWindowsTransport(
            deviceName: "Win-Peer",
            port: 0,
            userDefaults: peerDefaults,
            downloadDirectoryOverride: peerDownloads
        )

        let peerID = UUID().uuidString
        let ltk = LANCryptoPrimitives.randomBytes(count: 32)
        var link = SimulatedBLEBulkLink(attMTU: attMTU)

        func attachBothSides() throws {
            let currentLink = link
            try host.attachBLEBulkPeer(peerID: peerID, ltk: ltk, role: .server, deviceName: "Win-Peer") { record, ch in
                currentLink.transmitFromHost(sealedRecord: record, channelID: ch, peerID: peerID) { id, channel, body in
                    peer.ingestBLEBulkRecord(from: id, channelID: channel, sealedRecord: body)
                }
            }
            try peer.attachBLEBulkPeer(peerID: peerID, ltk: ltk, role: .client, deviceName: "Mac-Host") { record, ch in
                currentLink.transmitFromPeer(sealedRecord: record, channelID: ch, hostID: peerID) { id, channel, body in
                    host.ingestBLEBulkRecord(from: id, channelID: channel, sealedRecord: body)
                }
            }
        }

        try attachBothSides()

        // Verify BLEBulkTransferStreamChannel conformance & zero-WiFi/zero-route invariants.
        let receivedOnStreamChannel = Box<Data?>(nil)
        let streamChannel = BLEBulkTransferStreamChannel(
            peerID: peerID,
            isL2CAP: false,
            sendHandler: { record, _ in
                receivedOnStreamChannel.set(record)
                return true
            }
        )
        #expect(streamChannel.metrics.bearer == .bleBulkGATT)
        #expect(streamChannel.metrics.touchesWiFiRadio == false)
        #expect(streamChannel.metrics.satisfiesZeroRouteInvariant == true)
        try await streamChannel.sendSealedRecord(Data([0xAA, 0xBB, 0xCC]), priority: .clipboard)
        #expect(receivedOnStreamChannel.get() == Data([0xAA, 0xBB, 0xCC]))
        await streamChannel.teardown(reason: "unit-test")
        #expect(streamChannel.isConnected == false)

        // (a) Encrypted Clipboard UTF-8 Text over BLE Bulk
        let receivedText = Box<String?>(nil)
        let receivedPNG = Box<Data?>(nil)
        peer.onRemoteClipboardReceived = { _, text, png in
            if let text { receivedText.set(text) }
            if let png { receivedPNG.set(png) }
        }

        let sampleClipboardText = "btScreen 蓝牙离线加密剪贴板验证 (MTU=\(attMTU)) — 零 Wi‑Fi 触碰!"
        host.sendClipboardText(sampleClipboardText, to: peerID)
        let gotText = await Self.waitUntil { receivedText.get() == sampleClipboardText }
        #expect(gotText == true)
        #expect(link.hostPDUCount >= 1)

        // (b) Encrypted Clipboard PNG Image (auto-compressed via PayloadCompression.compressClipboardImageForBLE)
        let rawScreenshotPNG = Self.makeSyntheticOpaquePNG(width: 240, height: 180)
        host.sendClipboardPNG(rawScreenshotPNG, to: peerID)
        let gotImage = await Self.waitUntil(timeoutMs: 4000) { (receivedPNG.get()?.isEmpty ?? true) == false }
        #expect(gotImage == true)
        if let decodedPNG = receivedPNG.get() {
            // Must arrive as valid PNG bytes after receiver transcoding
            #expect(decodedPNG.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        }

        // (c) LZ4-Compressed File Transfer + 57-byte FileAck(status=0x03) Mid-Transfer Resume!
        let compressibleLine = "{\"event\":\"btscreen_ble_bulk_lz4_resume\",\"status\":\"ok\",\"payload\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"}\n"
        let repeatedContent = String(repeating: compressibleLine, count: 900) // ~100 KB highly compressible JSON
        let sourceData = Data(repeatedContent.utf8)
        let sourceURL = tempRoot.appendingPathComponent("telemetry-log.json")
        try sourceData.write(to: sourceURL, options: .atomic)
        #expect(PayloadCompression.shouldCompressFile(filename: sourceURL.lastPathComponent) == true)

        let resumeTransferID = UUID()
        let partialBytes: UInt64 = 32 * 1024 // Interrupt after first 32 KiB (2 chunks over BLE)
        let expectedPartURL = peerDownloads.appendingPathComponent(".btscreen-part-\(resumeTransferID.uuidString)")

        host.sendFile(
            at: sourceURL,
            to: peerID,
            transferID: resumeTransferID,
            waitForResumeAckMs: 0,
            maxBytesToSend: partialBytes
        )

        let partCreated = await Self.waitUntil(timeoutMs: 4000) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: expectedPartURL.path),
                  let size = (attrs[.size] as? NSNumber)?.uint64Value else {
                return false
            }
            return size == partialBytes
        }
        #expect(partCreated == true)

        // Simulate mid-transfer disconnect & reconnect (preserving `.btscreen-part-<uuid>` on disk!).
        host.detachBLEBulkPeer(peerID: peerID)
        peer.detachBLEBulkPeer(peerID: peerID)
        let detached = await Self.waitUntil { !host.hasBLEBulkPeer(peerID) && !peer.hasBLEBulkPeer(peerID) }
        #expect(detached == true)
        #expect(FileManager.default.fileExists(atPath: expectedPartURL.path) == true)

        // Re-attach fresh BLE Bulk link & observe 57B FileAck(status=0x03) resume negotiation + completion!
        link = SimulatedBLEBulkLink(attMTU: attMTU)
        try attachBothSides()

        let observedAckStatuses = Box<[(UInt8, UInt64?)]>([])
        let completedFileURL = Box<URL?>(nil)
        host.onOutboundFileAckReceived = { _, tid, status, confirmedOffset in
            if tid == resumeTransferID {
                observedAckStatuses.mutate { $0.append((status, confirmedOffset)) }
            }
        }
        peer.onRemoteFileReceived = { _, savedURL in
            completedFileURL.set(savedURL)
        }

        host.resumeFile(at: sourceURL, transferID: resumeTransferID, to: peerID, negotiationTimeoutMs: 500)

        let resumedAndCompleted = await Self.waitUntil(timeoutMs: 5000) {
            completedFileURL.get() != nil
                && observedAckStatuses.get().contains(where: { $0.0 == LANWireProtocolConstants.fileAckStatusOK })
        }
        #expect(resumedAndCompleted == true)

        // Verify 57-byte FileAck(status=0x03) with exact confirmedOffset == partialBytes was received!
        let acks = observedAckStatuses.get()
        #expect(acks.contains(where: {
            $0.0 == LANWireProtocolConstants.fileAckStatusResumeAccepted && $0.1 == partialBytes
        }))
        #expect(acks.contains(where: { $0.0 == LANWireProtocolConstants.fileAckStatusOK }))

        // Verify reconstructed file matches original byte-for-byte & `.btscreen-part-*` was moved/removed.
        if let finalURL = completedFileURL.get() {
            let receivedData = try Data(contentsOf: finalURL)
            #expect(receivedData == sourceData)
        }
        #expect(FileManager.default.fileExists(atPath: expectedPartURL.path) == false)

        // (d) V-06 Tampered Chunk -> FileAck(status=0x02 checksum_mismatch) + IMMEDIATE `.btscreen-part-*` deletion!
        let tamperTransferID = UUID()
        let tamperPartURL = peerDownloads.appendingPathComponent(".btscreen-part-\(tamperTransferID.uuidString)")
        let tamperAckStatus = Box<UInt8?>(nil)
        host.onOutboundFileAckReceived = { _, tid, status, _ in
            if tid == tamperTransferID {
                tamperAckStatus.set(status)
            }
        }

        let honestPayload = Data("original-unmodified-secret-payload".utf8)
        let honestSHA = LANCryptoPrimitives.sha256Hex(of: honestPayload)
        var tamperedPayload = honestPayload
        tamperedPayload[0] ^= 0xFF // Flip 1 byte

        let tamperOffer = LANFileOfferPayload(
            transferID: tamperTransferID.uuidString,
            filename: "secret.txt",
            totalBytes: UInt64(honestPayload.count),
            sha256Hex: honestSHA
        )
        host.sendWireFrame(.fileOffer(tamperOffer), to: peerID)
        host.sendWireFrame(
            .fileChunk(transferID: tamperTransferID, seq: 0, isFinal: true, data: tamperedPayload, flags: 0),
            to: peerID
        )

        let gotMismatchAck = await Self.waitUntil(timeoutMs: 3000) {
            tamperAckStatus.get() == LANWireProtocolConstants.fileAckStatusChecksumMismatch
        }
        #expect(gotMismatchAck == true)
        #expect(FileManager.default.fileExists(atPath: tamperPartURL.path) == false)

        // (e) Tier 3 `0x17 ChannelUpgrade` Single-Radio Zero-Drop Guard (macOS Wi-Fi STA associated -> rejected_single_radio_drop)
        host.wifiSTAStatusProvider = {
            WiFiSTAStatus(
                isAssociated: true,
                channelNumber: 149,
                band: "5ghz",
                channelWidthMHz: 80,
                interfaceName: "en0"
            )
        }
        let receivedUpgradeAck = Box<LANChannelUpgradeAckBody?>(nil)
        peer.onChannelUpgradeEvent = { _, frame in
            if frame.action == .ack, let body = try? frame.decodeAckBody() {
                receivedUpgradeAck.set(body)
            }
        }
        let reqBody = LANChannelUpgradeReqBody(
            targetTier: "tier3_scc_wfd",
            transferID: UUID().uuidString,
            payloadBytes: 50 * 1024 * 1024,
            localSTAChannel: 149,
            localSTABand: "5ghz",
            canJoinWithoutDrop: true
        )
        let reqFrame = try LANChannelUpgradeFrame(req: reqBody, upgradeUUID: UUID())
        peer.sendChannelUpgrade(reqFrame, to: peerID)

        let gotGuardReject = await Self.waitUntil(timeoutMs: 3000) {
            receivedUpgradeAck.get()?.status == "rejected_single_radio_drop"
        }
        #expect(gotGuardReject == true)
        #expect(receivedUpgradeAck.get()?.sccLocked == false)

        // (f) 30s single-use OOB bootstrap token HKDF derivation & replay rejection
        let oobToken = host.issueOOBBootstrapToken(for: peerID, ttlSeconds: 30.0)
        #expect(oobToken.count == 32)
        let expectedSecret = LANWindowsTransport.deriveOOBBootstrapPairSecret(token: oobToken)
        #expect(expectedSecret.count == 32)
        #expect(host.consumeOOBBootstrapPairSecret(token: oobToken) == expectedSecret)
        #expect(host.consumeOOBBootstrapPairSecret(token: oobToken) == nil) // strictly single-use

        let expiredToken = host.issueOOBBootstrapToken(for: peerID, ttlSeconds: 5.0)
        #expect(host.consumeOOBBootstrapPairSecret(token: expiredToken, now: Date().addingTimeInterval(60.0)) == nil)

        // V-02 zero route mutation check
        let routesAfter = NetworkRouteSnapshot.capture()
        #expect(routesAfter == routesBefore)
    }

    // MARK: - 2. Tier 2 Happy Eyeballs Loopback Race Beating an Unreachable Candidate (< 250ms)

    @Test("Tier 2 Happy Eyeballs races staggered candidates, beats unreachable blackhole in <250ms, and advertises v1.1 DeviceInfo")
    func tier2HappyEyeballsBeatsUnreachableCandidate() async throws {
        let routesBefore = NetworkRouteSnapshot.capture()

        let serverSuite = "com.btscreen.test.ice.srv.\(UUID().uuidString)"
        let clientSuite = "com.btscreen.test.ice.cli.\(UUID().uuidString)"
        let serverDefaults = UserDefaults(suiteName: serverSuite)!
        let clientDefaults = UserDefaults(suiteName: clientSuite)!
        defer {
            serverDefaults.removePersistentDomain(forName: serverSuite)
            clientDefaults.removePersistentDomain(forName: clientSuite)
        }

        let server = LANWindowsTransport(deviceName: "Win-Server", port: 0, userDefaults: serverDefaults)
        let client = LANWindowsTransport(deviceName: "Mac-Client", port: 0, userDefaults: clientDefaults)
        defer {
            client.disconnect()
            server.disconnect()
            server.stopAdvertising()
        }

        let serverReceivedInfo = Box<LANDeviceInfoPayload?>(nil)
        server.onPeerDeviceInfoReceived = { _, info in
            serverReceivedInfo.set(info)
        }

        try server.startAdvertising()
        let serverReady = await Self.waitUntil(timeoutMs: 2500) {
            server.isListening && server.listeningPort > 0
        }
        #expect(serverReady == true)
        let boundPort = server.listeningPort

        // Verify IPv6 Link-Local fe80::%<scope> host resolution formatting.
        let scopedCandidate = LANDirectCandidate(
            id: "cand-ll",
            kind: DirectInterfaceCandidate.kindUSBThunderboltLL,
            ip: "fe80::1",
            port: boundPort,
            transport: "tcp",
            scopeHint: "lo0",
            priority: 100
        )
        #expect(LANWindowsTransport.resolvedHostString(for: scopedCandidate) == "fe80::1%lo0")

        // Candidate 1 (higher priority 100): RFC 5737 TEST-NET-1 blackhole (unreachable / stalls SYN).
        // Candidate 2 (priority 80): live loopback server — launches at +50ms stagger and wins immediately!
        let unreachableCandidate = LANDirectCandidate(
            id: "cand-blackhole",
            kind: DirectInterfaceCandidate.kindUSBThunderboltLL,
            ip: "192.0.2.1",
            port: 58299,
            transport: "tcp",
            priority: 100
        )
        let loopbackCandidate = LANDirectCandidate(
            id: "cand-loopback",
            kind: DirectInterfaceCandidate.kindWiredLANUnicast,
            ip: "127.0.0.1",
            port: boundPort,
            transport: "tcp",
            priority: 80
        )

        let raceResult = await client.raceDirectCandidates(
            [unreachableCandidate, loopbackCandidate],
            pairingCode: server.currentPairingCode,
            budgetMs: 400,
            staggerMs: 50
        )

        guard let winner = raceResult else {
            Issue.record("Expected loopback candidate to win Happy Eyeballs race")
            return
        }

        #expect(winner.winnerCandidate.id == "cand-loopback")
        #expect(winner.bearerKind == .lanDirectUnicast)
        #expect(winner.elapsedMilliseconds < 250.0)
        #expect(client.hasTCPPeer(winner.peerID) == true)

        // Verify client advertised Wire Protocol v1.1 protocol_minor=1 and capabilities in 0x10 DeviceInfo!
        let gotDeviceInfo = await Self.waitUntil(timeoutMs: 2000) { serverReceivedInfo.get() != nil }
        #expect(gotDeviceInfo == true)
        if let info = serverReceivedInfo.get() {
            #expect(info.protocolMinor == 1)
            for cap in ["ble_bulk_v1", "ice_oob_v1", "scc_upgrade_v1", "file_resume_v1", "lz4", "lzfse"] {
                #expect(info.supportsCapability(cap) == true)
            }
        }

        // Verify `0x16 EndpointCandidates` builder emits valid generation & Wi-Fi metadata,
        // and verify single-use 30s `oob_bootstrap_token` authenticates a fresh Tier 2 race without pairing code!
        let oobClientSuite = "com.btscreen.test.ice.oob.\(UUID().uuidString)"
        let oobClientDefaults = UserDefaults(suiteName: oobClientSuite)!
        defer { oobClientDefaults.removePersistentDomain(forName: oobClientSuite) }
        let oobClient = LANWindowsTransport(deviceName: "Mac-OOB-Client", port: 0, userDefaults: oobClientDefaults)
        defer { oobClient.disconnect() }

        let candidatesPayload = server.buildEndpointCandidatesPayload(for: oobClient.localDeviceUUID.uuidString)
        #expect(candidatesPayload.generationID >= 1)
        guard let tokenB64 = candidatesPayload.oobBootstrapTokenB64,
              let tokenBytes = Data(base64Encoded: tokenB64) else {
            Issue.record("Expected non-nil oob_bootstrap_token_b64 for unpaired peer")
            return
        }
        #expect(tokenBytes.count == 32)

        let oobRaceResult = await oobClient.raceDirectCandidates(
            [loopbackCandidate],
            oobBootstrapToken: tokenBytes,
            budgetMs: 400,
            staggerMs: 50
        )
        #expect(oobRaceResult != nil)
        #expect(oobRaceResult?.winnerCandidate.id == "cand-loopback")

        // V-02 zero route mutation check
        let routesAfter = NetworkRouteSnapshot.capture()
        #expect(routesAfter == routesBefore)
    }

    // MARK: - 3. iOS Pull Watchdog (250ms in test): HTTP Pull Cancel, AirDrop Fallback, 2-Timeout Direct Memory & Reset

    @Test("iOS Pull Watchdog: HTTP pull cancels watchdog, timeout triggers AirDrop with raw URLs & cancels ticket, 2 timeouts enable 0ms preferAirDropDirect, HTTP pull resets")
    @MainActor
    func iosPullWatchdogLifecycleAndPreferAirDropMemory() async throws {
        let routesBefore = NetworkRouteSnapshot.capture()

        let tempDir = try Self.makeTempDir("btscreen-fabric-ios-watchdog")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileA = tempDir.appendingPathComponent("design-doc.txt")
        let fileB = tempDir.appendingPathComponent("notes.md")
        try Data("btScreen multi-path file A".utf8).write(to: fileA)
        try Data("btScreen multi-path file B".utf8).write(to: fileB)
        let rawFiles = [fileA, fileB]

        let pairKey = "TESTPAIRKEY9988"
        let server = LocalTransferServer(port: 0, pairKey: pairKey)
        let port = try server.startIfNeeded()
        defer { server.stop() }
        #expect(port > 0)

        let coordinator = MultiPathTransferCoordinator()
        coordinator.iosPullWatchdogDuration = .milliseconds(250)
        coordinator.tempClipboardPNGShredDelay = .milliseconds(250)

        var airDropCalls = 0
        var lastAirDropURLs: [URL] = []
        var button4Pulses = 0

        coordinator.airDropLauncher = { urls in
            airDropCalls += 1
            lastAirDropURLs = urls
            return true
        }

        server.onPullActivity = { kind, method in
            Task { @MainActor in
                coordinator.handleIOSHTTPPullActivity(kind: kind, method: method)
            }
        }

        // (a) Authenticated HTTP pull arrives BEFORE 250ms watchdog -> cancels watchdog (`airDropCalls == 0`)!
        let outcomeA = coordinator.dispatchIOSFileDrop(
            fileURLs: rawFiles,
            transferServer: server,
            isPeerConnected: true,
            pulseButton4: { button4Pulses += 1 }
        )
        if case .stagedHTTPWaitingPull = outcomeA {
            // expected
        } else {
            Issue.record("Expected .stagedHTTPWaitingPull on first drop, got \(outcomeA)")
        }
        #expect(button4Pulses == 1)

        let pullURL = URL(string: "http://127.0.0.1:\(port)/pull/file?key=\(pairKey)")!
        let (_, response) = try await URLSession.shared.data(from: pullURL)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        // Wait well past 250ms watchdog deadline to verify watchdog was cleanly cancelled.
        try await Task.sleep(for: .milliseconds(380))
        #expect(airDropCalls == 0)
        #expect(coordinator.preferAirDropDirect == false)
        #expect(coordinator.iosHTTPPullTimeoutTimestamps.isEmpty)
        #expect(coordinator.activeBearer == .iosLocalHTTP)

        // (b) Timeout #1 (zero HTTP pull) -> cancels HTTP ticket & invokes AirDrop with RAW original URLs!
        let outcomeB = coordinator.dispatchIOSFileDrop(
            fileURLs: rawFiles,
            transferServer: server,
            isPeerConnected: true,
            pulseButton4: { button4Pulses += 1 }
        )
        if case .stagedHTTPWaitingPull = outcomeB {
            // expected
        } else {
            Issue.record("Expected .stagedHTTPWaitingPull on second drop, got \(outcomeB)")
        }
        #expect(server.stagedOriginalFileURLs == rawFiles)

        try await Task.sleep(for: .milliseconds(420))
        #expect(airDropCalls == 1)
        #expect(lastAirDropURLs == rawFiles) // Raw original URLs (NOT a temp .zip!)
        #expect(server.stagedOriginalFileURLs.isEmpty == true) // HTTP ticket cancelled cleanly
        #expect(coordinator.activeBearer == .iosAirDropFallback)
        #expect(coordinator.iosHTTPPullTimeoutTimestamps.count == 1)
        #expect(coordinator.preferAirDropDirect == false)

        // (c) Timeout #2 within 10 minutes -> activates `preferAirDropDirect = true`!
        _ = coordinator.dispatchIOSFileDrop(
            fileURLs: rawFiles,
            transferServer: server,
            isPeerConnected: true,
            pulseButton4: { button4Pulses += 1 }
        )
        try await Task.sleep(for: .milliseconds(420))
        #expect(airDropCalls == 2)
        #expect(coordinator.iosHTTPPullTimeoutTimestamps.count == 2)
        #expect(coordinator.preferAirDropDirect == true)

        // 3rd drop MUST fire AirDrop immediately in 0ms without pulsing Button 4 or staging HTTP!
        let pulsesBeforeImmediate = button4Pulses
        let startInstant = ContinuousClock.now
        let immediateOutcome = coordinator.dispatchIOSFileDrop(
            fileURLs: rawFiles,
            transferServer: server,
            isPeerConnected: true,
            pulseButton4: { button4Pulses += 1 }
        )
        let immediateElapsed = startInstant.duration(to: .now)
        #expect(immediateOutcome == .immediateAirDrop(launched: true))
        #expect(airDropCalls == 3)
        #expect(button4Pulses == pulsesBeforeImmediate)
        #expect(immediateElapsed < .milliseconds(100))

        // Subsequent authenticated HTTP pull resets `preferAirDropDirect = false` and clears timeout counter!
        _ = try server.stageFiles([fileA])
        let (_, resetResp) = try await URLSession.shared.data(from: pullURL)
        #expect((resetResp as? HTTPURLResponse)?.statusCode == 200)
        // Yield briefly so MainActor Task inside onPullActivity runs
        let resetDone = await Self.waitUntilMainActor(timeoutMs: 1000) { !coordinator.preferAirDropDirect }
        #expect(resetDone == true)
        #expect(coordinator.preferAirDropDirect == false)
        #expect(coordinator.iosHTTPPullTimeoutTimestamps.isEmpty)

        // (d) iOS Clipboard Paste Watchdog: (1) ASCII offline BLE HID fallback, (2) Image temp PNG + AirDrop + shred!
        let asciiSummary = try server.stageClipboardText("hello_offline_ble_hid\nline2\tval=42")
        var typedOfflineASCII: String?
        _ = coordinator.dispatchIOSClipboardPaste(
            staged: asciiSummary,
            transferServer: server,
            isPeerConnected: true,
            pulseButton5: {},
            typePlainASCIIFallback: { text in typedOfflineASCII = text }
        )
        try await Task.sleep(for: .milliseconds(420))
        #expect(typedOfflineASCII == "hello_offline_ble_hid\nline2\tval=42")
        #expect(ShortcutProvisioner.hidKeystrokesForASCII(typedOfflineASCII ?? "").count == (typedOfflineASCII ?? "").count)

        let pngBytes = Self.makeSyntheticOpaquePNG(width: 64, height: 64)
        let pngSummary = try server.stageClipboardPNG(pngBytes)
        let airDropBeforePNG = airDropCalls
        _ = coordinator.dispatchIOSClipboardPaste(
            staged: pngSummary,
            transferServer: server,
            isPeerConnected: true,
            pulseButton5: {},
            typePlainASCIIFallback: { _ in }
        )
        try await Task.sleep(for: .milliseconds(420))
        #expect(airDropCalls == airDropBeforePNG + 1)
        #expect(lastAirDropURLs.count == 1)
        let tempClipPNGURL = lastAirDropURLs[0]
        #expect(tempClipPNGURL.pathExtension == "png")

        // Verify temporary clipboard PNG is auto-deleted after `tempClipboardPNGShredDelay` (250ms in test).
        let shredded = await Self.waitUntil(timeoutMs: 1500) {
            !FileManager.default.fileExists(atPath: tempClipPNGURL.path)
        }
        #expect(shredded == true)

        coordinator.cancelAllWatchdogs()

        // V-02 zero route mutation check
        let routesAfter = NetworkRouteSnapshot.capture()
        #expect(routesAfter == routesBefore)
    }

    // MARK: - 4. §2.4 Windows Waterfall Planner & Tier 3 Single-Radio Zero-Drop Guard Policy

    @Test("MultiPathTransferCoordinator §2.4 waterfall enforces <=64KB BLE fast path, 64KB-5MB Happy Eyeballs -> BLE, and >5MB single-radio guard")
    func windowsWaterfallPolicyAndLocalizedLabels() {
        let associatedWiFi = WiFiSTAStatus(isAssociated: true, channelNumber: 149, band: "5ghz", channelWidthMHz: 80, interfaceName: "en0")
        let offlineWiFi = WiFiSTAStatus(isAssociated: false)

        // Small (<= 64 KiB) without TCP -> goes directly to Tier 1 BLE without Wi-Fi probing.
        let smallPlan = MultiPathTransferCoordinator.planWindowsTransfer(
            byteCount: 4_096,
            existingTier2Bearer: nil,
            hasBLEBulk: true,
            hasRemoteDirectCandidates: true,
            localSTA: associatedWiFi
        )
        #expect(smallPlan == .useTier1BLEDirectly(.bleBulkGATT))

        // Medium (64 KiB – 5 MiB) with candidates -> races Tier 2 then falls back to BLE.
        let mediumPlan = MultiPathTransferCoordinator.planWindowsTransfer(
            byteCount: 1_500_000,
            existingTier2Bearer: nil,
            hasBLEBulk: true,
            hasRemoteDirectCandidates: true,
            localSTA: associatedWiFi
        )
        #expect(mediumPlan == .raceTier2ThenFallbackBLE)

        // Large (> 5 MiB) when macOS Wi-Fi STA is associated -> single-radio guard MUST block silent Wi-Fi drop!
        let largeBlockedPlan = MultiPathTransferCoordinator.planWindowsTransfer(
            byteCount: 25 * 1024 * 1024,
            existingTier2Bearer: nil,
            hasBLEBulk: true,
            hasRemoteDirectCandidates: false,
            localSTA: associatedWiFi
        )
        if case .evaluateTier3SCC(.blockedSingleRadioDropRisk) = largeBlockedPlan {
            // expected
        } else {
            Issue.record("Expected blockedSingleRadioDropRisk for >5MB on associated Wi-Fi STA, got \(largeBlockedPlan)")
        }

        // Large (> 5 MiB) when macOS Wi-Fi STA is NOT associated -> Tier 3 SCC allowed.
        let largeAllowedPlan = MultiPathTransferCoordinator.planWindowsTransfer(
            byteCount: 25 * 1024 * 1024,
            existingTier2Bearer: nil,
            hasBLEBulk: true,
            hasRemoteDirectCandidates: false,
            localSTA: offlineWiFi
        )
        #expect(largeAllowedPlan == .evaluateTier3SCC(.allowed))

        // Verify localized Chinese bearer display labels match specification.
        #expect(TransferBearerKind.usbThunderboltBridge.localizedDisplayLabel == "雷电直连")
        #expect(TransferBearerKind.lanDirectUnicast.localizedDisplayLabel == "跨网直连")
        #expect(TransferBearerKind.bleBulkGATT.localizedDisplayLabel == "蓝牙离线直传")
        #expect(TransferBearerKind.iosLocalHTTP.localizedDisplayLabel == "USB / 点对点")
        #expect(TransferBearerKind.iosAirDropFallback.localizedDisplayLabel == "隔空投送 AirDrop")
    }
}
