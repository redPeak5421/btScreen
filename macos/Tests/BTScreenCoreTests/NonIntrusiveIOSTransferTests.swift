import Foundation
import Testing
import BTScreenCore
@testable import BTScreenTransfer

private final class LockedEventRecorder<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        items.append(element)
        lock.unlock()
    }

    var snapshot: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private struct PullEvent: Equatable, Sendable {
    let kind: ShortcutKind
    let method: String
}

@Suite("Non-Intrusive iOS Transfer, Offline Base64 Clipboard, Candidate Enumerator & Single-Radio Guard Tests")
struct NonIntrusiveIOSTransferTests {

    // MARK: - 1. LocalTransferServer P2P Bind, Pull Activity Hook, Ticket Cancellation & .local URLs

    @Test("LocalTransferServer enables includePeerToPeer, fires onPullActivity on authenticated HEAD/GET, preserves original URLs, cancels temp zip, and emits .local preferred URLs")
    func localTransferServerP2PPullActivityAndCancellation() async throws {
        let pairKey = "p2p8k4m9w2x7q5z1"
        let server = LocalTransferServer(port: 0, pairKey: pairKey)
        defer { server.stop() }

        let statusRecorder = LockedEventRecorder<TransferStatus>()
        let pullRecorder = LockedEventRecorder<PullEvent>()

        server.onStatusChanged = { status in
            statusRecorder.append(status)
        }
        server.onPullActivity = { kind, method in
            pullRecorder.append(PullEvent(kind: kind, method: method))
        }

        let boundPort = try server.startIfNeeded()
        #expect(boundPort > 0)
        #expect(server.isRunning)
        #expect(server.isPeerToPeerEnabled)

        // Preferred URLs use Bonjour `.local` hostname while default `endpointURLString` remains backward compatible.
        let bonjourHost = server.bonjourHostName()
        let preferredFileURL = server.preferredShortcutEndpointURLString(for: .fileDrop)
        let preferredClipURL = server.preferredShortcutEndpointURLString(for: .clipboardPaste)
        let preferredSetupURL = server.preferredSetupPageURLString()
        #expect(preferredFileURL == "http://\(bonjourHost):\(boundPort)/pull/file?key=\(pairKey)")
        #expect(preferredClipURL == "http://\(bonjourHost):\(boundPort)/pull/clip?key=\(pairKey)")
        #expect(preferredSetupURL == "http://\(bonjourHost):\(boundPort)/setup?key=\(pairKey)")
        if bonjourHost.hasSuffix(".local") {
            #expect(preferredFileURL.contains(".local:\(boundPort)/pull/file"))
            #expect(preferredSetupURL.contains(".local:\(boundPort)/setup"))
        }

        // Prepare two temporary files so staging creates a temporary `.zip` archive in `/tmp`
        // while keeping the raw original URLs in `stagedOriginalFileURLs`.
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("btscreen-nonintrusive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileA = tempDir.appendingPathComponent("alpha.txt")
        let fileB = tempDir.appendingPathComponent("beta.txt")
        try Data("Alpha payload".utf8).write(to: fileA, options: .atomic)
        try Data("Beta payload".utf8).write(to: fileB, options: .atomic)

        let staged = try server.stageFiles([fileA, fileB], ttlSeconds: 60)
        #expect(staged.totalBytes > 0)
        #expect(server.stagedOriginalFileURLs == [fileA, fileB])

        let tempZipURL = try #require(server.stagedFileStreamURL)
        #expect(tempZipURL.pathExtension == "zip")
        #expect(FileManager.default.fileExists(atPath: tempZipURL.path))

        let session = URLSession(configuration: .ephemeral)
        let baseURL = "http://127.0.0.1:\(boundPort)"

        // Unauthenticated requests MUST return 403 and MUST NOT fire onPullActivity.
        let unauthURL = try #require(URL(string: "\(baseURL)/pull/file?key=invalid"))
        let (_, unauthResp) = try await session.data(from: unauthURL)
        let unauthHTTP = try #require(unauthResp as? HTTPURLResponse)
        #expect(unauthHTTP.statusCode == 403)
        #expect(pullRecorder.snapshot.isEmpty)

        // Authenticated HEAD /pull/file fires onPullActivity(.fileDrop, "HEAD") immediately.
        var headFileReq = URLRequest(url: try #require(URL(string: "\(baseURL)/pull/file?key=\(pairKey)")))
        headFileReq.httpMethod = "HEAD"
        let (_, headFileResp) = try await session.data(for: headFileReq)
        #expect((headFileResp as? HTTPURLResponse)?.statusCode == 200)

        // Cancel staged file ticket: must clear ticket, delete temp .zip (NOT originals), and reset status to .idle.
        server.cancelStagedTicket(for: .fileDrop)
        #expect(server.stagedOriginalFileURLs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tempZipURL.path))
        #expect(FileManager.default.fileExists(atPath: fileA.path))
        #expect(FileManager.default.fileExists(atPath: fileB.path))
        #expect(statusRecorder.snapshot.last == .idle)

        // Subsequent GET /pull/file still fires onPullActivity(.fileDrop, "GET") after auth, and returns 404 because ticket was cancelled.
        let getFileURL = try #require(URL(string: "\(baseURL)/pull/file?key=\(pairKey)"))
        let (_, cancelledFileResp) = try await session.data(from: getFileURL)
        #expect((cancelledFileResp as? HTTPURLResponse)?.statusCode == 404)

        // Stage clipboard text directly and test HEAD + GET on /pull/clip.
        let clipSummary = try server.stageClipboardText("line1\n\tline2", ttlSeconds: 60)
        #expect(clipSummary.plainASCIIFallback == "line1\n\tline2")
        #expect(clipSummary.offlineBase64Frame != nil)

        var headClipReq = URLRequest(url: try #require(URL(string: "\(baseURL)/pull/clip?key=\(pairKey)")))
        headClipReq.httpMethod = "HEAD"
        let (_, headClipResp) = try await session.data(for: headClipReq)
        #expect((headClipResp as? HTTPURLResponse)?.statusCode == 200)

        let getClipURL = try #require(URL(string: "\(baseURL)/pull/clip?key=\(pairKey)"))
        let (clipData, getClipResp) = try await session.data(from: getClipURL)
        #expect((getClipResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: clipData, encoding: .utf8) == "line1\n\tline2")

        // Verify exact authenticated pull activity sequence.
        let pulls = pullRecorder.snapshot
        #expect(pulls == [
            PullEvent(kind: .fileDrop, method: "HEAD"),
            PullEvent(kind: .fileDrop, method: "GET"),
            PullEvent(kind: .clipboardPaste, method: "HEAD"),
            PullEvent(kind: .clipboardPaste, method: "GET")
        ])

        // Stage another clipboard payload and confirm cancelStagedTicket resets waiting status cleanly.
        _ = try server.stageClipboardText("temporary-clip", ttlSeconds: 60)
        server.cancelStagedTicket(for: .clipboardPaste)
        #expect(statusRecorder.snapshot.last == .idle)
    }

    @Test("Plain ASCII fallback expands to 512 chars, preserves newline/tab, strips other control chars, and yields offlineBase64Frame for <= 500B UTF-8")
    func plainASCIIFallbackAndPasteboardDetailRules() throws {
        // Control characters other than \n and \t are stripped; \n and \t are preserved.
        let dirty = "hello\u{0000}\u{0007}\n\tworld\u{001B}\u{007F}!"
        let sanitized = LocalTransferServer.sanitizePlainASCIIFallback(dirty)
        #expect(sanitized == "hello\n\tworld!")

        // Exact 512-char boundary is accepted; 513 chars is rejected.
        let exact512 = String(repeating: "A", count: 512)
        let over512 = String(repeating: "A", count: 513)
        #expect(LocalTransferServer.sanitizePlainASCIIFallback(exact512) == exact512)
        #expect(LocalTransferServer.sanitizePlainASCIIFallback(over512) == nil)

        // Non-ASCII text returns nil for plainASCIIFallback, while offlineBase64Frame succeeds when <= 500 UTF-8 bytes.
        let server = LocalTransferServer(port: 0, pairKey: "clipkey123456789")
        defer { server.stop() }

        let chineseSample = "跨机离线剪贴板测试：支持中文与 Emoji 🚀"
        let chineseSummary = try server.stageClipboardText(chineseSample)
        #expect(chineseSummary.plainASCIIFallback == nil)
        let frame = try #require(chineseSummary.offlineBase64Frame)
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame(frame) == chineseSample)

        // 505 ASCII characters: plainASCIIFallback succeeds (<= 512), offlineBase64Frame is nil (> 500 bytes).
        let ascii505 = String(repeating: "z", count: 505)
        let asciiSummary = try server.stageClipboardText(ascii505)
        #expect(asciiSummary.plainASCIIFallback == ascii505)
        #expect(asciiSummary.offlineBase64Frame == nil)
    }

    @Test("USB and link-local address filter keeps en*/bridge* 169.254.x.x and fe80:: while excluding VPN/system interfaces")
    func usbAndLinkLocalAddressFiltering() {
        let synthetic: [RawNetworkInterfaceAddress] = [
            RawNetworkInterfaceAddress(name: "lo0", ip: "127.0.0.1", isIPv6: false, isLoopback: true),
            RawNetworkInterfaceAddress(name: "utun4", ip: "fe80::9999%utun4", isIPv6: true),
            RawNetworkInterfaceAddress(name: "awdl0", ip: "fe80::aaaa%awdl0", isIPv6: true),
            RawNetworkInterfaceAddress(name: "en0", ip: "192.168.50.121", isIPv6: false),
            RawNetworkInterfaceAddress(name: "en5", ip: "169.254.42.19", isIPv6: false),
            RawNetworkInterfaceAddress(name: "en5", ip: "fe80::1c2d:3eff:fe4f:5a6b%en5", isIPv6: true),
            RawNetworkInterfaceAddress(name: "bridge0", ip: "fe80::2a1b:3cff:fe4d:5e6f%bridge0", isIPv6: true),
            RawNetworkInterfaceAddress(name: "en6", ip: "169.254.88.1", isIPv6: false, isRunning: false)
        ]

        let addresses = LocalTransferServer.filterUSBAndLinkLocalAddresses(from: synthetic)
        #expect(addresses == [
            "fe80::2a1b:3cff:fe4d:5e6f%bridge0",
            "fe80::1c2d:3eff:fe4f:5a6b%en5",
            "169.254.42.19"
        ])
    }

    // MARK: - 2. Offline Base64 Clipboard Frame (`BTS1:<Base64>:<CRC16>`), Binary Plist & HID Keystrokes

    @Test("BTS1 offline clipboard frame encodes/decodes UTF-8, verifies CRC16-CCITT, rejects tampering and >500B payloads")
    func offlineClipboardFrameEncodeDecodeAndValidation() throws {
        // Verify standard CRC-16/CCITT-FALSE check vector ("123456789" -> 0x29B1).
        #expect(ShortcutProvisioner.crc16CCITT(Data("123456789".utf8)) == 0x29B1)

        // Round-trip Unicode + Chinese + emoji + multiline text.
        let text = "你好 btScreen！\nLine 2\tTab 🚀 100%"
        let frame = try #require(ShortcutProvisioner.encodeOfflineClipboardFrame(text))
        #expect(frame.hasPrefix("BTS1:"))
        let parts = frame.split(separator: ":", omittingEmptySubsequences: false)
        #expect(parts.count == 3)
        #expect(parts[0] == "BTS1")
        #expect(parts[2].count == 4)
        #expect(String(parts[2]) == String(parts[2]).uppercased())
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame(frame) == text)

        // Exact 500-byte boundary succeeds; 501-byte payload is rejected.
        let exact500 = String(repeating: "x", count: 500)
        let exact500Frame = try #require(ShortcutProvisioner.encodeOfflineClipboardFrame(exact500))
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame(exact500Frame) == exact500)

        let over500ASCII = String(repeating: "x", count: 501)
        #expect(ShortcutProvisioner.encodeOfflineClipboardFrame(over500ASCII) == nil)

        // 167 Chinese characters = 501 UTF-8 bytes -> rejected; 166 chars = 498 bytes -> accepted.
        let chinese498 = String(repeating: "汉", count: 166)
        let chinese501 = String(repeating: "汉", count: 167)
        #expect(chinese498.utf8.count == 498)
        #expect(chinese501.utf8.count == 501)
        #expect(ShortcutProvisioner.encodeOfflineClipboardFrame(chinese498) != nil)
        #expect(ShortcutProvisioner.encodeOfflineClipboardFrame(chinese501) == nil)
        #expect(ShortcutProvisioner.encodeOfflineClipboardFrame("") == nil)

        // Tamper 1 character in Base64 payload -> CRC mismatch -> rejected.
        var tamperedPayload = Array(parts[1])
        tamperedPayload[0] = (tamperedPayload[0] == "A") ? "B" : "A"
        let tamperedPayloadFrame = "BTS1:\(String(tamperedPayload)):\(parts[2])"
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame(tamperedPayloadFrame) == nil)

        // Tamper 1 character in CRC16 -> rejected.
        var tamperedCRC = Array(parts[2])
        tamperedCRC[3] = (tamperedCRC[3] == "0") ? "1" : "0"
        let tamperedCRCFrame = "BTS1:\(parts[1]):\(String(tamperedCRC))"
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame(tamperedCRCFrame) == nil)

        // Wrong prefix, extra segment, truncated CRC, and invalid UTF-8 bytes all rejected.
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame("BTS2:\(parts[1]):\(parts[2])") == nil)
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame("\(frame):extra") == nil)
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame("BTS1:\(parts[1]):123") == nil)

        let invalidUTF8Base64 = Data([0xFF, 0xFE, 0xFD]).base64EncodedString()
        let invalidUTF8CRC = String(format: "%04X", ShortcutProvisioner.crc16CCITT(Data(invalidUTF8Base64.utf8)))
        #expect(ShortcutProvisioner.decodeOfflineClipboardFrame("BTS1:\(invalidUTF8Base64):\(invalidUTF8CRC)") == nil)
    }

    @Test("ShortcutProvisioner builds valid 5-action binary plist for offline Base64 clipboard shortcut")
    func offlineBase64ClipboardShortcutBinaryPlist() throws {
        let plistData = try ShortcutProvisioner.buildOfflineBase64ClipboardShortcutPlistData()
        #expect(plistData.count > 200)
        #expect(String(data: plistData.prefix(6), encoding: .ascii) == "bplist")

        var format = PropertyListSerialization.PropertyListFormat.xml
        let rawObj = try PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: &format
        )
        #expect(format == .binary)

        let dict = try #require(rawObj as? [String: Any])
        let actions = try #require(dict["WFWorkflowActions"] as? [[String: Any]])
        #expect(actions.count == 5)

        // Action 0: Ask for Input (Text)
        #expect(actions[0]["WFWorkflowActionIdentifier"] as? String == "is.workflow.actions.ask")
        let params0 = try #require(actions[0]["WFWorkflowActionParameters"] as? [String: Any])
        #expect(params0["WFInputType"] as? String == "Text")
        let askUUID = try #require(params0["UUID"] as? String)

        // Action 1: Split Text (":") consuming Action 0 output
        #expect(actions[1]["WFWorkflowActionIdentifier"] as? String == "is.workflow.actions.text.split")
        let params1 = try #require(actions[1]["WFWorkflowActionParameters"] as? [String: Any])
        #expect(params1["WFTextSeparator"] as? String == "Custom")
        #expect(params1["WFTextCustomSeparator"] as? String == ":")
        let splitUUID = try #require(params1["UUID"] as? String)
        let splitInputVal = try #require((params1["text"] as? [String: Any])?["Value"] as? [String: Any])
        #expect(splitInputVal["OutputUUID"] as? String == askUUID)

        // Action 2: Get Item at Index (2) consuming Action 1 output
        #expect(actions[2]["WFWorkflowActionIdentifier"] as? String == "is.workflow.actions.getitemfromlist")
        let params2 = try #require(actions[2]["WFWorkflowActionParameters"] as? [String: Any])
        #expect(params2["WFItemSpecifier"] as? String == "Item At Index")
        #expect(params2["WFItemIndex"] as? Int == 2)
        let itemUUID = try #require(params2["UUID"] as? String)
        let itemInputVal = try #require((params2["WFInput"] as? [String: Any])?["Value"] as? [String: Any])
        #expect(itemInputVal["OutputUUID"] as? String == splitUUID)

        // Action 3: Base64 Decode consuming Action 2 output
        #expect(actions[3]["WFWorkflowActionIdentifier"] as? String == "is.workflow.actions.base64encode")
        let params3 = try #require(actions[3]["WFWorkflowActionParameters"] as? [String: Any])
        #expect(params3["WFEncodeMode"] as? String == "Decode")
        let decodeUUID = try #require(params3["UUID"] as? String)
        let decodeInputVal = try #require((params3["WFInput"] as? [String: Any])?["Value"] as? [String: Any])
        #expect(decodeInputVal["OutputUUID"] as? String == itemUUID)

        // Action 4: Set Clipboard (Local Only) consuming Action 3 output
        #expect(actions[4]["WFWorkflowActionIdentifier"] as? String == "is.workflow.actions.setclipboard")
        let params4 = try #require(actions[4]["WFWorkflowActionParameters"] as? [String: Any])
        #expect(params4["WFLocalOnly"] as? Bool == true)
        let clipInputVal = try #require((params4["WFInput"] as? [String: Any])?["Value"] as? [String: Any])
        #expect(clipInputVal["OutputUUID"] as? String == decodeUUID)
    }

    @Test("ShortcutProvisioner.hidKeystrokesForASCII maps newline to HID Return (0x28), tab to HID Tab (0x2B), and preserves all 95 printable ASCII characters")
    func hidKeystrokesForASCIINewlineTabAndPrintable() {
        let strokes = ShortcutProvisioner.hidKeystrokesForASCII("A\nB\tC\r\nD\u{0007}")
        #expect(strokes.count == 7)

        // '\n' -> macKeyCode 0x24 -> USB HID 0x28 (Return)
        #expect(strokes[1].macKeyCode == 0x24)
        #expect(strokes[1].modifiers.isEmpty)
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: strokes[1].macKeyCode) == 0x28)

        // '\t' -> macKeyCode 0x30 -> USB HID 0x2B (Tab)
        #expect(strokes[3].macKeyCode == 0x30)
        #expect(strokes[3].modifiers.isEmpty)
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: strokes[3].macKeyCode) == 0x2B)

        // '\r\n' -> single Return keystroke (USB HID 0x28)
        #expect(strokes[5].macKeyCode == 0x24)
        #expect(KeyCodeMap.hidUsage(forMacKeyCode: strokes[5].macKeyCode) == 0x28)

        // All 95 printable ASCII chars remain mapped with valid HID usages.
        let allPrintable = String((0x20...0x7E).compactMap { UnicodeScalar($0).map(Character.init) })
        let printableStrokes = ShortcutProvisioner.hidKeystrokesForASCII(allPrintable)
        #expect(printableStrokes.count == 95)
        for stroke in printableStrokes {
            #expect(KeyCodeMap.hidUsage(forMacKeyCode: stroke.macKeyCode) != nil)
        }
    }

    // MARK: - 3. Single-Radio Zero-Drop Guard & CoreWLAN Inspector (§3.3.1, V-03)

    @Test("SingleRadioGuardDecision ALWAYS blocks Tier 3 upgrade when macOS Wi-Fi STA is associated and allows only when unassociated")
    func singleRadioGuardStrictInvariant() {
        let associatedCases: [WiFiSTAStatus] = [
            WiFiSTAStatus(isAssociated: true, channelNumber: 149, band: "5ghz", channelWidthMHz: 80, interfaceName: "en0"),
            WiFiSTAStatus(isAssociated: true, channelNumber: 6, band: "2.4ghz", channelWidthMHz: 20, interfaceName: "en0"),
            WiFiSTAStatus(isAssociated: true, channelNumber: 37, band: "6ghz", channelWidthMHz: 160, interfaceName: "en0"),
            WiFiSTAStatus(isAssociated: true, channelNumber: nil, band: nil, channelWidthMHz: nil, interfaceName: nil)
        ]

        for status in associatedCases {
            let decision = SingleRadioGuardDecision.evaluateTier3Upgrade(localSTA: status)
            if case .blockedSingleRadioDropRisk(let reason) = decision {
                #expect(!reason.isEmpty)
            } else {
                Issue.record("Expected .blockedSingleRadioDropRisk for associated STA: \(status)")
            }
        }

        let unassociatedOffline = WiFiSTAStatus(
            isAssociated: false,
            channelNumber: nil,
            band: nil,
            channelWidthMHz: nil,
            interfaceName: "en0"
        )
        #expect(SingleRadioGuardDecision.evaluateTier3Upgrade(localSTA: unassociatedOffline) == .allowed)

        let headlessNoWiFi = WiFiSTAStatus(
            isAssociated: false,
            channelNumber: nil,
            band: nil,
            channelWidthMHz: nil,
            interfaceName: nil
        )
        #expect(SingleRadioGuardDecision.evaluateTier3Upgrade(localSTA: headlessNoWiFi) == .allowed)

        // Live CoreWLAN probe must never crash even on headless CI hosts without Wi-Fi hardware.
        let liveStatus = WiFiChannelInspector.currentSTAStatus()
        let liveDecision = WiFiChannelInspector.evaluateTier3UpgradeForCurrentHost()
        if liveStatus.isAssociated {
            if case .blockedSingleRadioDropRisk = liveDecision {
                #expect(true)
            } else {
                Issue.record("Live associated Wi-Fi MUST be blocked by SingleRadioGuardDecision")
            }
        } else {
            #expect(liveDecision == .allowed)
        }
    }

    // MARK: - 4. NetworkCandidateEnumerator VPN Filtering & Deterministic Priority Ranking (§3.2)

    @Test("NetworkCandidateEnumerator strictly filters VPN/virtual/system interfaces and sorts usb_thunderbolt_ll (100) > wired (80) > wifi (60)")
    func candidateEnumeratorFilteringAndSorting() throws {
        let rawInterfaces: [RawNetworkInterfaceAddress] = [
            // Denied VPN / tunnel / loopback / Apple P2P / VM interfaces — MUST ALL be filtered out.
            RawNetworkInterfaceAddress(name: "utun0", ip: "10.8.0.2", isIPv6: false),
            RawNetworkInterfaceAddress(name: "utun4", ip: "fd7a:115c:a1e0::1", isIPv6: true),
            RawNetworkInterfaceAddress(name: "ipsec0", ip: "192.168.100.2", isIPv6: false),
            RawNetworkInterfaceAddress(name: "ppp0", ip: "10.0.0.5", isIPv6: false),
            RawNetworkInterfaceAddress(name: "lo0", ip: "127.0.0.1", isIPv6: false, isLoopback: true),
            RawNetworkInterfaceAddress(name: "awdl0", ip: "fe80::1234%awdl0", isIPv6: true),
            RawNetworkInterfaceAddress(name: "llw0", ip: "fe80::5678%llw0", isIPv6: true),
            RawNetworkInterfaceAddress(name: "vmnet1", ip: "192.168.200.1", isIPv6: false),
            RawNetworkInterfaceAddress(name: "vmenet0", ip: "192.168.64.1", isIPv6: false),
            // Inactive interface — MUST be filtered out.
            RawNetworkInterfaceAddress(name: "en7", ip: "10.20.9.9", isIPv6: false, isRunning: false),
            // Wi-Fi en0: private IPv4 (priority 60), IPv6 ULA (priority 60), and fe80:: (MUST NOT be priority 100!).
            RawNetworkInterfaceAddress(name: "en0", ip: "192.168.50.121", isIPv6: false, mtu: 1500),
            RawNetworkInterfaceAddress(name: "en0", ip: "fd00:abcd::12", isIPv6: true, mtu: 1500),
            RawNetworkInterfaceAddress(name: "en0", ip: "fe80::aa:bb%en0", isIPv6: true, mtu: 1500),
            // Wired non-Wi-Fi Ethernet en2 (priority 80).
            RawNetworkInterfaceAddress(name: "en2", ip: "10.20.1.55", isIPv6: false, mtu: 1500),
            RawNetworkInterfaceAddress(name: "en2", ip: "fd00:1234::55", isIPv6: true, mtu: 1500),
            // USB/Thunderbolt link-local (priority 100): bridge0 fe80:: + en4 169.254.x.x.
            RawNetworkInterfaceAddress(name: "en4", ip: "169.254.142.19", isIPv6: false, mtu: 1500),
            RawNetworkInterfaceAddress(name: "bridge0", ip: "fe80::1c2d:3eff:fe4f:5a6b%bridge0", isIPv6: true, mtu: 9000)
        ]

        let candidates = NetworkCandidateEnumerator.classifyAndSort(
            rawInterfaces: rawInterfaces,
            tcpPort: 58221,
            wifiInterfaceName: "en0"
        )

        // Strictly 6 valid candidates: 2 usb_thunderbolt_ll, 2 wired_lan_unicast, 2 wifi_lan_unicast.
        #expect(candidates.count == 6)

        // Verify zero VPN/system/virtual interfaces leaked.
        let forbiddenPrefixes = ["utun", "ipsec", "ppp", "lo", "awdl", "llw", "vmnet", "vmenet"]
        for cand in candidates {
            for prefix in forbiddenPrefixes {
                #expect(!cand.id.contains(prefix))
                #expect(!(cand.scopeInterface?.hasPrefix(prefix) ?? false))
            }
            #expect(cand.port == 58221)
            #expect(cand.transport == "tcp")
        }

        // Verify exact priority ordering: 100 > 100 > 80 > 80 > 60 > 60.
        #expect(candidates.map(\.priority) == [100, 100, 80, 80, 60, 60])
        #expect(candidates.map(\.kind) == [
            DirectInterfaceCandidate.kindUSBThunderboltLL,
            DirectInterfaceCandidate.kindUSBThunderboltLL,
            DirectInterfaceCandidate.kindWiredLANUnicast,
            DirectInterfaceCandidate.kindWiredLANUnicast,
            DirectInterfaceCandidate.kindWiFiLANUnicast,
            DirectInterfaceCandidate.kindWiFiLANUnicast
        ])

        // Thunderbolt Bridge fe80:: comes first with explicit scopeInterface & 9000 MTU.
        #expect(candidates[0].ip == "fe80::1c2d:3eff:fe4f:5a6b")
        #expect(candidates[0].scopeInterface == "bridge0")
        #expect(candidates[0].mtu == 9000)

        // USB APIPA 169.254.142.19 comes second with nil scopeInterface.
        #expect(candidates[1].ip == "169.254.142.19")
        #expect(candidates[1].scopeInterface == nil)

        // Wired Ethernet IPv4 (10.20.1.55) before IPv6 ULA, followed by Wi-Fi en0.
        #expect(candidates[2].ip == "10.20.1.55")
        #expect(candidates[3].ip == "fd00:1234::55")
        #expect(candidates[4].ip == "192.168.50.121")
        #expect(candidates[5].ip == "fd00:abcd::12")

        // Verify Codable JSON round-trip.
        let encoded = try JSONEncoder().encode(candidates)
        let decoded = try JSONDecoder().decode([DirectInterfaceCandidate].self, from: encoded)
        #expect(decoded == candidates)

        // Live host enumeration must also never include denied interfaces.
        let liveCandidates = NetworkCandidateEnumerator.enumerateDirectCandidates(tcpPort: 58221)
        for cand in liveCandidates {
            for prefix in forbiddenPrefixes {
                #expect(!cand.id.contains("-\(prefix)"))
                #expect(!(cand.scopeInterface?.lowercased().hasPrefix(prefix) ?? false))
            }
        }
    }

    // MARK: - 5. V-02 NetworkRouteSnapshot Zero Default Route Mutation

    @Test("NetworkRouteSnapshot parses netstat -rn default IPv4/IPv6 routes stably and verifies V-02 zero route mutation across server lifecycle")
    func networkRouteSnapshotParsingAndV02Invariance() async throws {
        let sampleNetstatA = """
        Routing tables

        Internet:
        Destination        Gateway            Flags               Netif Expire
        default            192.168.50.1       UGScg                 en0       
        default            link#39            UCSIg               utun4   1200
        192.168.50.1       4:d9:f5:a0:33:f0   UHLWIir               en0   1190

        Internet6:
        Destination                             Gateway                                 Flags               Netif Expire
        default                                 fe80::%utun0                            UGcIg               utun0   999
        ::1                                     ::1                                     UHL                   lo0
        """
        let sampleNetstatB = """
        Routing tables

        Internet:
        Destination        Gateway            Flags               Netif Expire
        default            192.168.50.1       UGScg                 en0       
        default            link#39            UCSIg               utun4    850
        192.168.50.1       4:d9:f5:a0:33:f0   UHLWIir               en0    420

        Internet6:
        Destination                             Gateway                                 Flags               Netif Expire
        default                                 fe80::%utun0                            UGcIg               utun0   111
        ::1                                     ::1                                     UHL                   lo0
        """

        let parsedA = NetworkRouteSnapshot.parse(netstatOutput: sampleNetstatA)
        let parsedB = NetworkRouteSnapshot.parse(netstatOutput: sampleNetstatB)
        #expect(parsedA == parsedB)
        #expect(parsedA.defaultIPv4Routes == [
            "default 192.168.50.1 UGScg en0",
            "default link#39 UCSIg utun4"
        ])
        #expect(parsedA.defaultIPv6Routes == [
            "default fe80::%utun0 UGcIg utun0"
        ])

        // Live V-02 invariance check: start P2P LocalTransferServer, enumerate interfaces, inspect Wi-Fi,
        // stage & cancel tickets, stop server — default IPv4/IPv6 routes MUST have zero mutation!
        let before = NetworkRouteSnapshot.capture()

        let server = LocalTransferServer(port: 0, pairKey: "v02routeauditkey")
        let port = try server.startIfNeeded()
        #expect(port > 0)
        #expect(server.isPeerToPeerEnabled)
        _ = server.enumerateUSBAndLinkLocalAddresses()
        _ = NetworkCandidateEnumerator.enumerateDirectCandidates(tcpPort: port)
        _ = WiFiChannelInspector.currentSTAStatus()
        _ = try server.stageClipboardText("v02-check")
        server.cancelStagedTicket(for: .clipboardPaste)
        server.stop()

        let after = NetworkRouteSnapshot.capture()
        #expect(before == after)
    }
}
