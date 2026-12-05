import Foundation
import CoreBluetooth
import Testing
import BTScreenCore
@testable import BTScreenBluetooth

@Suite("BLE Bulk Transfer GATT/L2CAP, Credit Flow Control & P0/P1 HID QoS Preemption Tests")
struct BLEBulkAndQoSTests {

    // MARK: - 1. CAPABILITY_PSM 21-Byte Wire Encoding & GATT Service Invariants

    @Test("CAPABILITY_PSM encodes and decodes exact 21-byte wire layout")
    func capabilityPSM21ByteEncoding() throws {
        let hostID = try #require(UUID(uuidString: "11223344-5566-7788-99AA-BBCCDDEEFF00"))
        let payload = BLEBulkCapabilityPayload(
            version: 1,
            maxPayload: 509,
            l2capPSM: 0x00C5,
            hostDeviceID: hostID
        )

        let encoded = payload.encode()
        #expect(encoded.count == 21)

        // [1B ver=1][2B BE maxPayload=509 (0x01FD)][2B BE l2capPSM=0x00C5][16B hostDeviceID]
        #expect(encoded[0] == 0x01)
        #expect(encoded[1] == 0x01)
        #expect(encoded[2] == 0xFD)
        #expect(encoded[3] == 0x00)
        #expect(encoded[4] == 0xC5)
        #expect(Array(encoded[5..<21]) == [
            0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
            0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x00
        ])

        let decoded = try #require(BLEBulkCapabilityPayload.decode(encoded))
        #expect(decoded == payload)

        // Reject truncated or unsupported-version payloads.
        #expect(BLEBulkCapabilityPayload.decode(encoded.prefix(20)) == nil)
        var badVersion = encoded
        badVersion[0] = 0x02
        #expect(BLEBulkCapabilityPayload.decode(badVersion) == nil)

        // Transport exposes matching 21-byte CAPABILITY_PSM & strict 0x1812-only advertising invariant.
        let transport = BLEHIDPeripheralTransport(deviceName: "btScreen QoS", hostDeviceID: hostID)
        #expect(transport.hasBulkCapablePeer == false)
        #expect(transport.isBulkReady(for: hostID.uuidString) == false)
        #expect(transport.publishedBulkL2CAPPSM == 0)
        #expect(transport.hidDispatchIntervalsSnapshotMs.isEmpty)
        #expect(transport.sendBulkRecord(Data([0xAA, 0xBB]), channelID: 0x01, to: nil) == false)

        let liveCap = try #require(BLEBulkCapabilityPayload.decode(transport.currentBulkCapabilityPayload()))
        #expect(liveCap.version == 1)
        #expect(liveCap.maxPayload == 509)
        #expect(liveCap.l2capPSM == 0)
        #expect(liveCap.hostDeviceID == hostID)

        // CRITICAL §3.1.1 invariant: B75C0001 must NEVER be placed in CBAdvertisementDataServiceUUIDsKey.
        #expect(BLEHIDPeripheralTransport.advertisedServiceUUIDs == [CBUUID(string: "1812")])
        #expect(!BLEHIDPeripheralTransport.advertisedServiceUUIDs.contains(BLEBulkServiceUUIDs.service))
    }

    @Test("Custom Bulk Transfer GATT Service builds all 4 encrypted characteristics cleanly")
    func customBulkGATTServiceDefinition() throws {
        let transport = BLEHIDPeripheralTransport(deviceName: "btScreen GATT")
        let service = transport.buildBulkTransferService()

        #expect(service.uuid == BLEBulkServiceUUIDs.service)
        #expect(service.isPrimary == true)

        let chars = try #require(service.characteristics as? [CBMutableCharacteristic])
        #expect(chars.count == 4)

        let byUUID = Dictionary(uniqueKeysWithValues: chars.map { ($0.uuid, $0) })

        let cap = try #require(byUUID[BLEBulkServiceUUIDs.capabilityPSM])
        #expect(cap.properties == .read)
        #expect(cap.permissions == .readEncryptionRequired)

        let downlink = try #require(byUUID[BLEBulkServiceUUIDs.bulkDownlink])
        #expect(downlink.properties == .notifyEncryptionRequired)

        let uplink = try #require(byUUID[BLEBulkServiceUUIDs.bulkUplink])
        #expect(uplink.properties == .writeWithoutResponse)
        #expect(uplink.permissions == .writeEncryptionRequired)

        let flow = try #require(byUUID[BLEBulkServiceUUIDs.flowControl])
        #expect(flow.properties == [.notifyEncryptionRequired, .writeWithoutResponse])
        #expect(flow.permissions == [.readEncryptionRequired, .writeEncryptionRequired])
    }

    // MARK: - 2. §5.3 Exact Wire Headers & Flow-Control PDUs

    @Test("8-byte fragment header and 6-byte flow-control PDU match §5.3 exact wire bytes")
    func wireFramingExactBytes() throws {
        let header = BLEBulkGATTFragmentHeader(
            flags: [.start, .ackReq],
            channelID: BLEBulkLogicalChannel.file.rawValue,
            recordSeq: 0x0102,
            fragIndex: 0x0003,
            fragTotal: 0x0010
        )
        let headerBytes = header.encode()
        #expect(Array(headerBytes) == [0x15, 0x02, 0x01, 0x02, 0x00, 0x03, 0x00, 0x10])
        #expect(BLEBulkGATTFragmentHeader.decode(headerBytes) == header)

        // Reject invalid version, fragTotal == 0, fragIndex >= fragTotal, and short slices.
        #expect(BLEBulkGATTFragmentHeader.decode(Data([0x21, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01])) == nil)
        #expect(BLEBulkGATTFragmentHeader.decode(Data([0x11, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])) == nil)
        #expect(BLEBulkGATTFragmentHeader.decode(Data([0x11, 0x00, 0x00, 0x01, 0x00, 0x02, 0x00, 0x02])) == nil)
        #expect(BLEBulkGATTFragmentHeader.decode(Data([0x11, 0x00, 0x00])) == nil)

        let grant = BLEBulkGATTFlowControlPDU.grantCredits(channelID: 0x02, credits: 4)
        #expect(Array(grant.encode()) == [0x01, 0x02, 0x00, 0x04, 0x00, 0x00])
        #expect(BLEBulkGATTFlowControlPDU.decode(grant.encode()) == grant)

        let nack = BLEBulkGATTFlowControlPDU.nackFrag(channelID: 0x01, recordSeq: 0x0009, missingFragIndex: 0x0004)
        #expect(Array(nack.encode()) == [0x02, 0x01, 0x00, 0x09, 0x00, 0x04])
        #expect(BLEBulkGATTFlowControlPDU.decode(nack.encode()) == nack)

        let pause = BLEBulkGATTFlowControlPDU.pauseForHID(channelID: 0x00, durationMs: 40)
        #expect(Array(pause.encode()) == [0x03, 0x00, 0x00, 0x28, 0x00, 0x00])
        #expect(BLEBulkGATTFlowControlPDU.decode(pause.encode()) == pause)

        #expect(BLEBulkGATTFlowControlPDU.decode(Data([0x99, 0x00, 0x00, 0x01, 0x00, 0x00])) == nil)
        #expect(BLEBulkGATTFlowControlPDU.decode(Data([0x01, 0x00, 0x00, 0x04])) == nil)
    }

    // MARK: - 3. Credit Window (W=16, +4 Every 4 PDUs) & Backpressure Pause/Resume

    @Test("Sliding-window credit flow control enforces W=16, +4 grant every 4 PDUs, and TX backpressure resume")
    func slidingWindowCreditAndBackpressure() throws {
        let peerID = "A1B2C3D4-E5F6-4789-ABCD-0123456789AB"
        let sender = BLEBulkSessionEngine()
        let receiver = BLEBulkSessionEngine()

        // Peer negotiates MTU=517 (maxUpdateValueLength=514) -> capped at 509 bytes (501B payload/frag).
        sender.setDownlinkSubscribed(true, for: peerID, maxUpdateValueLength: 514)
        receiver.setFlowControlSubscribed(true, for: peerID)
        #expect(sender.maxPayloadLength(for: peerID) == 509)

        // 12,500 bytes -> ceil(12500 / 501) = 25 fragments.
        let filePayload = makeDeterministicData(byteCount: 12_500, seed: 0x3A)
        let queuedCount = try #require(
            sender.enqueueOutboundRecord(filePayload, channelID: BLEBulkLogicalChannel.file.rawValue, for: peerID)
        )
        #expect(queuedCount == 25)
        #expect(sender.outboundCredits(for: peerID, channelID: BLEBulkLogicalChannel.file.rawValue) == 16)

        // Simulate TX backpressure (updateValue returns false): peeking without committing keeps fragment 0 & credits intact.
        let backpressuredFrag = try #require(sender.peekNextOutboundFragment(for: peerID))
        #expect(backpressuredFrag.fragIndex == 0)
        #expect(sender.outboundCredits(for: peerID, channelID: BLEBulkLogicalChannel.file.rawValue) == 16)
        #expect(sender.pendingOutboundFragmentCount(for: peerID, channelID: BLEBulkLogicalChannel.file.rawValue) == 25)

        // Resume TX: exactly W=16 fragments can be transmitted before credit exhaustion pauses channel 0x02.
        var firstWave: [BLEBulkSessionEngine.OutboundFragment] = []
        while let frag = sender.peekNextOutboundFragment(for: peerID) {
            #expect(frag.wireData.count <= 509)
            sender.markOutboundFragmentSent(frag)
            firstWave.append(frag)
        }
        #expect(firstWave.count == 16)
        #expect(firstWave.map(\.fragIndex) == Array(UInt16(0)..<16))
        #expect(sender.outboundCredits(for: peerID, channelID: BLEBulkLogicalChannel.file.rawValue) == 0)
        #expect(sender.pendingOutboundFragmentCount(for: peerID, channelID: BLEBulkLogicalChannel.file.rawValue) == 9)

        // Control channel (0x00) remains completely unblocked while File channel (0x02) waits on credits!
        let controlPayload = Data("ping-control-frame".utf8)
        #expect(sender.enqueueOutboundRecord(controlPayload, channelID: BLEBulkLogicalChannel.control.rawValue, for: peerID) == 1)
        let controlFrag = try #require(sender.peekNextOutboundFragment(for: peerID))
        #expect(controlFrag.channelID == BLEBulkLogicalChannel.control.rawValue)
        sender.markOutboundFragmentSent(controlFrag)
        #expect(sender.peekNextOutboundFragment(for: peerID) == nil)

        // Feed the 16 received file fragments into receiver: verify +4 credit grant emitted on every 4th PDU (indices 3, 7, 11, 15).
        var emittedGrants: [BLEBulkGATTFlowControlPDU] = []
        for (idx, frag) in firstWave.enumerated() {
            let res = receiver.ingestUplinkFragment(frag.wireData, from: peerID)
            #expect(res.completedRecord == nil)
            #expect(res.wasDuplicate == false)
            if (idx + 1) % 4 == 0 {
                #expect(res.flowControlPDUs == [.grantCredits(channelID: BLEBulkLogicalChannel.file.rawValue, credits: 4)])
                emittedGrants.append(contentsOf: res.flowControlPDUs)
            } else {
                #expect(res.flowControlPDUs.isEmpty)
            }
        }
        #expect(emittedGrants.count == 4)

        // Apply the first +4 grant -> sender transmits exactly 4 more fragments (16..19).
        let grantRes = sender.ingestFlowControlPDU(emittedGrants[0].encode(), from: peerID)
        #expect(grantRes.accepted == true)
        #expect(sender.outboundCredits(for: peerID, channelID: BLEBulkLogicalChannel.file.rawValue) == 4)

        var secondWave: [BLEBulkSessionEngine.OutboundFragment] = []
        while let frag = sender.peekNextOutboundFragment(for: peerID) {
            sender.markOutboundFragmentSent(frag)
            secondWave.append(frag)
        }
        #expect(secondWave.map(\.fragIndex) == [16, 17, 18, 19])
        #expect(sender.outboundCredits(for: peerID, channelID: BLEBulkLogicalChannel.file.rawValue) == 0)

        // Apply remaining grants and finish the last 5 fragments (20..24).
        for grant in emittedGrants.dropFirst() {
            sender.ingestFlowControlPDU(grant.encode(), from: peerID)
        }
        var finalWave: [BLEBulkSessionEngine.OutboundFragment] = []
        while let frag = sender.peekNextOutboundFragment(for: peerID) {
            sender.markOutboundFragmentSent(frag)
            finalWave.append(frag)
        }
        #expect(finalWave.map(\.fragIndex) == [20, 21, 22, 23, 24])

        var completedRecord: BLEBulkSessionEngine.ReassembledRecord?
        for frag in secondWave + finalWave {
            let res = receiver.ingestUplinkFragment(frag.wireData, from: peerID)
            if let done = res.completedRecord {
                completedRecord = done
            }
        }
        let assembled = try #require(completedRecord)
        #expect(assembled.channelID == BLEBulkLogicalChannel.file.rawValue)
        #expect(assembled.recordSeq == 0)
        #expect(assembled.data == filePayload)
    }

    // MARK: - 4. NACK_FRAG Selective Retransmission, Duplicate Suppression & 16 MiB Cap

    @Test("NACK_FRAG selectively retransmits from missingFragIndex without dropping record and receiver suppresses duplicates")
    func nackFragSelectiveRetransmission() throws {
        let peerID = "DEADBEEF-1111-2222-3333-444455556666"
        let sender = BLEBulkSessionEngine()
        let receiver = BLEBulkSessionEngine()

        // Use MTU=247 (maxUpdateValueLength=244 -> 236B body/frag) to exercise smaller MTU fragmentation.
        sender.setDownlinkSubscribed(true, for: peerID, maxUpdateValueLength: 244)
        #expect(sender.maxPayloadLength(for: peerID) == 244)

        let payload = makeDeterministicData(byteCount: 236 * 18 + 77, seed: 0x71) // 19 fragments
        let totalFrags = try #require(
            sender.enqueueOutboundRecord(payload, channelID: BLEBulkLogicalChannel.file.rawValue, for: peerID)
        )
        #expect(totalFrags == 19)

        // Send initial window of 16 fragments (0..15) so sender credits drop to 0.
        var sentFirstWindow: [BLEBulkSessionEngine.OutboundFragment] = []
        while let frag = sender.peekNextOutboundFragment(for: peerID) {
            sender.markOutboundFragmentSent(frag)
            sentFirstWindow.append(frag)
        }
        #expect(sentFirstWindow.count == 16)
        #expect(sender.outboundCredits(for: peerID, channelID: BLEBulkLogicalChannel.file.rawValue) == 0)

        // Simulate radio drop of fragments 5 and 6; deliver 0..4 and 7..15 to receiver.
        var nacksEmitted: [BLEBulkGATTFlowControlPDU] = []
        var grantsEmitted: [BLEBulkGATTFlowControlPDU] = []
        for frag in sentFirstWindow where frag.fragIndex != 5 && frag.fragIndex != 6 {
            let res = receiver.ingestUplinkFragment(frag.wireData, from: peerID)
            #expect(res.completedRecord == nil)
            for pdu in res.flowControlPDUs {
                if pdu.op == .nackFrag { nacksEmitted.append(pdu) }
                if pdu.op == .grantCredits { grantsEmitted.append(pdu) }
            }
        }

        // Receiver must detect gap at fragIndex=5 exactly once (no NACK spam on 8..15).
        #expect(nacksEmitted == [
            .nackFrag(channelID: BLEBulkLogicalChannel.file.rawValue, recordSeq: 0, missingFragIndex: 5)
        ])

        // Sender receives NACK_FRAG while credits == 0: must selectively retransmit from fragIndex 5 (NEVER 0..4)!
        let nackResult = sender.ingestFlowControlPDU(nacksEmitted[0].encode(), from: peerID)
        #expect(nackResult.accepted == true)
        #expect(nackResult.op == .nackFrag)
        #expect(nackResult.retransmittedCount == 11) // fragments 5..15

        var retransmitted: [BLEBulkSessionEngine.OutboundFragment] = []
        while let frag = sender.peekNextOutboundFragment(for: peerID) {
            #expect(frag.isRetransmit == true)
            #expect(frag.fragIndex >= 5)
            sender.markOutboundFragmentSent(frag)
            retransmitted.append(frag)
        }
        #expect(retransmitted.map(\.fragIndex) == Array(UInt16(5)...15))

        // Feed retransmitted fragments to receiver: 5 & 6 fill the gaps, 7..15 are suppressed as duplicates.
        var duplicateCount = 0
        for frag in retransmitted {
            let res = receiver.ingestUplinkFragment(frag.wireData, from: peerID)
            if res.wasDuplicate {
                duplicateCount += 1
                #expect(res.flowControlPDUs.isEmpty)
            } else {
                for pdu in res.flowControlPDUs where pdu.op == .grantCredits {
                    grantsEmitted.append(pdu)
                }
            }
        }
        #expect(duplicateCount == 9) // fragments 7..15

        // Apply earned credits and transmit final 3 fragments (16..18).
        for grant in grantsEmitted {
            sender.ingestFlowControlPDU(grant.encode(), from: peerID)
        }
        var tailFragments: [BLEBulkSessionEngine.OutboundFragment] = []
        while let frag = sender.peekNextOutboundFragment(for: peerID) {
            #expect(frag.isRetransmit == false)
            sender.markOutboundFragmentSent(frag)
            tailFragments.append(frag)
        }
        #expect(tailFragments.map(\.fragIndex) == [16, 17, 18])

        var finalRecord: BLEBulkSessionEngine.ReassembledRecord?
        for frag in tailFragments {
            let res = receiver.ingestUplinkFragment(frag.wireData, from: peerID)
            if let done = res.completedRecord {
                finalRecord = done
            }
        }
        let completed = try #require(finalRecord)
        #expect(completed.data == payload)

        // Late duplicate after record completion must be silently suppressed.
        let lateDup = receiver.ingestUplinkFragment(sentFirstWindow[0].wireData, from: peerID)
        #expect(lateDup.wasDuplicate == true)
        #expect(lateDup.completedRecord == nil)

        // Enforce 16 MiB (and configured) record cap on both outbound and inbound paths.
        let cappedEngine = BLEBulkSessionEngine(maxRecordBytes: 2048)
        cappedEngine.setDownlinkSubscribed(true, for: peerID, maxUpdateValueLength: 509)
        #expect(cappedEngine.enqueueOutboundRecord(Data(count: 2049), channelID: 0x02, for: peerID) == nil)
        var rejectedOversize = false
        for idx in UInt16(0)..<6 {
            let hdr = BLEBulkGATTFragmentHeader(
                flags: idx == 0 ? .start : [],
                channelID: 0x02,
                recordSeq: 1,
                fragIndex: idx,
                fragTotal: 6
            )
            var frag = hdr.encode()
            frag.append(Data(repeating: 0xEE, count: 500))
            let res = cappedEngine.ingestUplinkFragment(frag, from: peerID)
            if res.rejectedReason != nil {
                rejectedOversize = true
                break
            }
        }
        #expect(rejectedOversize == true)
    }

    // MARK: - 5. PAUSE_FOR_HID Pause Timer Handling

    @Test("PAUSE_FOR_HID pauses outbound bulk emission until the millisecond timer elapses")
    func pauseForHIDTimerEnforcement() throws {
        var fakeUptime: TimeInterval = 500.0
        let engine = BLEBulkSessionEngine(nowProvider: { fakeUptime })
        let peerID = "12345678-AAAA-BBBB-CCCC-000000000001"
        engine.setDownlinkSubscribed(true, for: peerID, maxUpdateValueLength: 509)

        let payload = makeDeterministicData(byteCount: 2000, seed: 0x19)
        #expect(engine.enqueueOutboundRecord(payload, channelID: BLEBulkLogicalChannel.clipboard.rawValue, for: peerID) == 4)

        // Transmit fragment 0 normally.
        let first = try #require(engine.peekNextOutboundFragment(for: peerID))
        #expect(first.fragIndex == 0)
        engine.markOutboundFragmentSent(first)

        // Peer sends PAUSE_FOR_HID(40 ms) at t = 500.000.
        let pausePDU = BLEBulkGATTFlowControlPDU.pauseForHID(durationMs: 40)
        let ingest = engine.ingestFlowControlPDU(pausePDU.encode(), from: peerID)
        #expect(ingest.accepted == true)
        #expect(ingest.op == .pauseForHID)
        #expect(ingest.pauseDurationMs == 40)

        // At t = 500.000, 500.020, 500.039 -> strictly paused.
        for offset in [0.000, 0.020, 0.039] {
            fakeUptime = 500.0 + offset
            #expect(engine.isPausedForHID(centralID: peerID) == true)
            #expect(engine.peekNextOutboundFragment(for: peerID) == nil)
            #expect(engine.hasAnyReadyOutbound() == false)
        }

        // At t = 500.040 -> pause expired; remaining fragments resume seamlessly.
        fakeUptime = 500.040
        #expect(engine.isPausedForHID(centralID: peerID) == false)
        let resumed = try #require(engine.peekNextOutboundFragment(for: peerID))
        #expect(resumed.fragIndex == 1)
    }

    // MARK: - 6. Encrypted L2CAP CoC Framing & Live Stream Round-Trip

    @Test("BLEL2CAPStreamSession frames [4B BE length][1B channelID][sealedRecord] cleanly over live streams")
    func l2capStreamSessionRoundTrip() throws {
        // Pure incremental framer checks (1-byte trickle + error rejection).
        var framer = BLEL2CAPRecordFramer(maxRecordBytes: 1024)
        let sample = Data("sealed-record-payload".utf8)
        let wire = BLEL2CAPRecordFramer.encode(channelID: BLEBulkLogicalChannel.clipboard.rawValue, sealedRecord: sample)
        // Expected length = 1 + sample.count
        let expectedLen = UInt32(1 + sample.count)
        #expect(wire[0] == UInt8((expectedLen >> 24) & 0xFF))
        #expect(wire[1] == UInt8((expectedLen >> 16) & 0xFF))
        #expect(wire[2] == UInt8((expectedLen >> 8) & 0xFF))
        #expect(wire[3] == UInt8(expectedLen & 0xFF))
        #expect(wire[4] == BLEBulkLogicalChannel.clipboard.rawValue)

        var trickled: [BLEL2CAPRecordFramer.DecodedFrame] = []
        for byte in wire {
            trickled.append(contentsOf: try framer.feed(Data([byte])))
        }
        #expect(trickled == [BLEL2CAPRecordFramer.DecodedFrame(channelID: 0x01, sealedRecord: sample)])

        #expect(throws: BLEL2CAPFramingError.emptyFrameBody) {
            var bad = BLEL2CAPRecordFramer()
            _ = try bad.feed(Data([0x00, 0x00, 0x00, 0x00]))
        }
        #expect(throws: BLEL2CAPFramingError.recordTooLarge(2048)) {
            var bad = BLEL2CAPRecordFramer(maxRecordBytes: 1024)
            let tooBig = UInt32(1 + 2048)
            _ = try bad.feed(Data([
                UInt8((tooBig >> 24) & 0xFF),
                UInt8((tooBig >> 16) & 0xFF),
                UInt8((tooBig >> 8) & 0xFF),
                UInt8(tooBig & 0xFF),
                0x02
            ]))
        }

        // Live full-duplex bound-stream round-trip across 3 logical channels (including 32 KB record).
        var aToBInput: InputStream?
        var aToBOutput: OutputStream?
        var bToAInput: InputStream?
        var bToAOutput: OutputStream?
        Stream.getBoundStreams(withBufferSize: 16_384, inputStream: &aToBInput, outputStream: &aToBOutput)
        Stream.getBoundStreams(withBufferSize: 16_384, inputStream: &bToAInput, outputStream: &bToAOutput)

        let sessionA = BLEL2CAPStreamSession(
            peerID: "PEER-A",
            psm: 0x0081,
            inputStream: try #require(bToAInput),
            outputStream: try #require(aToBOutput)
        )
        let sessionB = BLEL2CAPStreamSession(
            peerID: "PEER-B",
            psm: 0x0081,
            inputStream: try #require(aToBInput),
            outputStream: try #require(bToAOutput)
        )
        defer {
            sessionA.close()
            sessionB.close()
        }

        let lock = NSLock()
        var receivedOnB: [(UInt8, Data)] = []
        let expectedRecords: [(UInt8, Data)] = [
            (BLEBulkLogicalChannel.control.rawValue, makeDeterministicData(byteCount: 64, seed: 0x01)),
            (BLEBulkLogicalChannel.clipboard.rawValue, makeDeterministicData(byteCount: 4_096, seed: 0x02)),
            (BLEBulkLogicalChannel.file.rawValue, makeDeterministicData(byteCount: 32_768, seed: 0x03))
        ]
        let allReceived = DispatchSemaphore(value: 0)
        sessionB.onRecordReceived = { _, channelID, record in
            lock.lock()
            receivedOnB.append((channelID, record))
            let count = receivedOnB.count
            lock.unlock()
            if count == expectedRecords.count {
                allReceived.signal()
            }
        }

        sessionA.open()
        sessionB.open()
        #expect(sessionA.isOpen == true)
        #expect(sessionB.isOpen == true)

        for (channelID, record) in expectedRecords {
            #expect(sessionA.send(sealedRecord: record, channelID: channelID) == true)
        }

        let waitResult = allReceived.wait(timeout: .now() + .seconds(3))
        #expect(waitResult == .success)

        lock.lock()
        let snapshot = receivedOnB
        lock.unlock()
        #expect(snapshot.count == expectedRecords.count)
        for (got, expected) in zip(snapshot, expectedRecords) {
            #expect(got.0 == expected.0)
            #expect(got.1 == expected.1)
        }
    }

    // MARK: - 7. V-04 P0 (HID) vs P1 (BLE Bulk) Preemptive Anti-Starvation QoS Test (64 KB Bulk + Active HID)

    @Test("V-04 QoS preemption: P0 HID always preempts 64 KB P1 bulk with 0 dropped HID events and 100ms idle ramp-up")
    func p0HIDPreempts64KBP1BulkWithZeroDrops() throws {
        var fakeUptime: TimeInterval = 1000.0
        let peerID = "CAFEBABE-0000-4000-8000-112233445566"

        let sender = BLEBulkSessionEngine(nowProvider: { fakeUptime })
        let receiver = BLEBulkSessionEngine(nowProvider: { fakeUptime })
        let scheduler = BLEHIDBulkQoSScheduler(nowProvider: { fakeUptime })

        sender.setDownlinkSubscribed(true, for: peerID, maxUpdateValueLength: 509)
        receiver.setFlowControlSubscribed(true, for: peerID)

        // Queue a full 64 KB (65,536 B -> 131 fragments) P1 bulk payload.
        let bulk64KB = makeDeterministicData(byteCount: 65_536, seed: 0x9D)
        let totalBulkFrags = try #require(
            sender.enqueueOutboundRecord(bulk64KB, channelID: BLEBulkLogicalChannel.file.rawValue, for: peerID)
        )
        #expect(totalBulkFrags == 131)

        struct SimulatedHIDPacket: Equatable {
            let seq: Int
            let kind: HIDReportID
            let payload: Data
        }

        enum TransmittedEvent: Equatable {
            case hid(Int, HIDReportID)
            case bulk(UInt16)
        }

        var pendingHID: [SimulatedHIDPacket] = []
        var sentHIDPackets: [SimulatedHIDPacket] = []
        var reassembledRecord: BLEBulkSessionEngine.ReassembledRecord?

        // Helper that executes one 15ms BLE connection interval drain slice with a constrained TX buffer budget.
        func runConnectionIntervalSlice(txCapacity: Int) -> (events: [TransmittedEvent], summary: BLEHIDBulkQoSScheduler.DrainSliceSummary) {
            var remainingTX = txCapacity
            var sliceEvents: [TransmittedEvent] = []

            let summary = scheduler.runDrainSlice(
                at: fakeUptime,
                drainP0HID: {
                    var sent = 0
                    while !pendingHID.isEmpty && remainingTX > 0 {
                        let pkt = pendingHID.removeFirst()
                        remainingTX -= 1
                        sent += 1
                        scheduler.recordHIDDispatch(at: fakeUptime)
                        sentHIDPackets.append(pkt)
                        sliceEvents.append(.hid(pkt.seq, pkt.kind))
                    }
                    return (sentCount: sent, stillHasPending: !pendingHID.isEmpty)
                },
                drainFlowControl: { 0 },
                sendNextP1Bulk: { now in
                    guard let frag = sender.peekNextOutboundFragment(for: peerID, now: now) else {
                        return .noneReady
                    }
                    guard remainingTX > 0 else {
                        return .txBackpressure
                    }
                    remainingTX -= 1
                    sender.markOutboundFragmentSent(frag)
                    sliceEvents.append(.bulk(frag.fragIndex))

                    // Deliver immediately to receiver and feed back any +4 credit grants.
                    let inRes = receiver.ingestUplinkFragment(frag.wireData, from: peerID)
                    for pdu in inRes.flowControlPDUs {
                        sender.ingestFlowControlPDU(pdu.encode(), from: peerID, now: now)
                    }
                    if let done = inRes.completedRecord {
                        reassembledRecord = done
                    }
                    return .sent
                }
            )
            return (sliceEvents, summary)
        }

        // Phase A: 120 active HID bursts (mouse moves + keyboard keystrokes spaced every 8ms) while 64 KB bulk is queued.
        // Include deliberate TX-constrained slices (txCapacity = 2 when 3 HID packets are queued) to verify P0 blocks P1!
        var nextHIDSeq = 0
        for step in 0..<40 {
            fakeUptime += 0.008 // 8 ms per tick (< 20 ms V-04 P95 budget)

            // Inject 2 mouse pointer moves + 1 keyboard packet every step (120 total HID events).
            for _ in 0..<2 {
                scheduler.recordHIDActivity(at: fakeUptime)
                pendingHID.append(
                    SimulatedHIDPacket(
                        seq: nextHIDSeq,
                        kind: .pointer,
                        payload: Data(PointerReport(dx: 4, dy: -2).payloadBytes)
                    )
                )
                nextHIDSeq += 1
            }
            scheduler.recordHIDActivity(at: fakeUptime)
            let kbReport = (step % 2 == 0)
                ? KeyboardReport(keycodes: [0x04]) // 'a' down
                : KeyboardReport.empty             // release (0 sticky keys)
            pendingHID.append(
                SimulatedHIDPacket(
                    seq: nextHIDSeq,
                    kind: .keyboard,
                    payload: Data(kbReport.payloadBytes)
                )
            )
            nextHIDSeq += 1

            // Every 5th step, simulate tight BLE TX buffer (only 2 slots for 3 queued P0 packets) -> P1 MUST send 0!
            let isTightTX = (step % 5 == 0)
            let (events, summary) = runConnectionIntervalSlice(txCapacity: isTightTX ? 2 : 16)

            // Invariant 1: Every P0 HID event in the slice MUST appear strictly BEFORE any P1 bulk fragment.
            var sawBulkInSlice = false
            for event in events {
                switch event {
                case .hid:
                    #expect(sawBulkInSlice == false, "P0 HID packet appeared after a P1 bulk fragment in the same slice!")
                case .bulk:
                    sawBulkInSlice = true
                }
            }

            if isTightTX {
                // P0 remained pending due to TX capacity -> P1 MUST be completely preempted (0 bulk packets sent).
                #expect(summary.hidRemainsPending == true)
                #expect(summary.bulkSentCount == 0)
                // Flush the remaining 1 P0 packet on the next ready interrupt (+2ms).
                fakeUptime += 0.002
                let (followEvents, followSummary) = runConnectionIntervalSlice(txCapacity: 16)
                #expect(followSummary.hidRemainsPending == false)
                #expect(followSummary.hidSentCount == 1)
                // Active HID (< 100ms): P1 capped at <= 2 fragments per drain slice!
                #expect(followSummary.bulkSentCount <= 2)
                if case .hid = followEvents.first {
                    // Expected: P0 first
                } else {
                    Issue.record("Expected remaining P0 HID packet to drain before P1 bulk")
                }
            } else {
                // Active HID (< 100ms): ALL 3 P0 packets drain first, then P1 strictly capped at <= 2 fragments!
                #expect(summary.hidSentCount == 3)
                #expect(summary.hidRemainsPending == false)
                #expect(summary.bulkSentCount <= BLEHIDBulkQoSScheduler.maxBulkFragmentsWhileHIDActive)
            }
        }

        // Verify ZERO dropped HID events and strict FIFO preservation across all 120 HID packets.
        #expect(pendingHID.isEmpty)
        #expect(sentHIDPackets.count == 120)
        #expect(sentHIDPackets.map(\.seq) == Array(0..<120))

        // Verify V-04 HID dispatch interval histogram: P95 < 20 ms and bounded <= 256 entries.
        let intervals = scheduler.hidDispatchIntervalsSnapshotMs
        #expect(intervals.count == 119)
        let sortedIntervals = intervals.sorted()
        let p95Index = min(sortedIntervals.count - 1, Int(Double(sortedIntervals.count) * 0.95))
        #expect(sortedIntervals[p95Index] < 20.0)
        #expect((sortedIntervals.last ?? 0) < 40.0)

        // Phase B: Still inside 100ms HID window (+50ms after last HID) -> P1 remains capped at 2 fragments/slice.
        fakeUptime += 0.050
        #expect(scheduler.isHIDRecentlyActive(at: fakeUptime) == true)
        let (_, midSummary) = runConnectionIntervalSlice(txCapacity: 32)
        #expect(midSummary.bulkSentCount == 2)
        #expect(midSummary.bulkThrottledByHID == true)

        // Phase C: After >= 100ms HID idle (+60ms -> total 110ms idle) -> P1 unlocks to 100% credit-limited rate!
        fakeUptime += 0.060
        #expect(scheduler.isHIDRecentlyActive(at: fakeUptime) == false)
        let (_, idleSummary) = runConnectionIntervalSlice(txCapacity: 32)
        #expect(idleSummary.bulkSentCount > 2)
        #expect(idleSummary.bulkThrottledByHID == false)

        // Finish draining remaining 64 KB bulk fragments at full speed and verify byte-exact reassembly!
        var safetySlices = 0
        while reassembledRecord == nil && safetySlices < 50 {
            fakeUptime += 0.015
            _ = runConnectionIntervalSlice(txCapacity: 32)
            safetySlices += 1
        }

        let completed64KB = try #require(reassembledRecord)
        #expect(completed64KB.data == bulk64KB)
        #expect(sender.pendingOutboundFragmentCount(for: peerID) == 0)

        // Verify rolling histogram strictly caps at 256 entries even after 300+ HID dispatches.
        for _ in 0..<220 {
            fakeUptime += 0.004
            scheduler.recordHIDDispatch(at: fakeUptime)
        }
        #expect(scheduler.hidDispatchIntervalsSnapshotMs.count == BLEHIDBulkQoSScheduler.hidHistogramCapacity)
    }

    // MARK: - Helpers

    private func makeDeterministicData(byteCount: Int, seed: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        var state = UInt32(seed) &+ 0x9E37_79B9
        for i in 0..<byteCount {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[i] = UInt8((state >> 24) & 0xFF)
        }
        return Data(bytes)
    }
}
