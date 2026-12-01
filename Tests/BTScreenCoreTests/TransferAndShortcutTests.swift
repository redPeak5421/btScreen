import Foundation
import Testing
import BTScreenCore
import BTScreenTransfer

private final class LockedStatusRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [TransferStatus] = []

    func append(_ status: TransferStatus) {
        lock.lock()
        entries.append(status)
        lock.unlock()
    }

    var snapshot: [TransferStatus] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

@Suite("BTScreenTransfer Ephemeral HTTP Server & Dual-Mode Shortcut Provisioner Tests")
struct TransferAndShortcutTests {

    // MARK: - 1. LocalTransferServer Security, HEAD, 64KB Streaming & Setup Page

    @Test("LocalTransferServer binds ephemeral port, enforces pairKey 403, preserves ticket on HEAD, streams file, and serves /setup")
    func localTransferServerEndToEndStreamingAndAuth() async throws {
        let pairKey = "k9m2xp74qw83tz56"
        let server = LocalTransferServer(port: 0, pairKey: pairKey)
        defer { server.stop() }

        let recorder = LockedStatusRecorder()
        server.onStatusChanged = { status in
            recorder.append(status)
        }

        let fakeShortcutBytes = Data("AEA1-mock-signed-shortcut-payload-bytes".utf8)
        server.setSignedShortcutProvider { kind in
            switch kind {
            case .fileDrop:
                return fakeShortcutBytes
            case .clipboardPaste:
                return fakeShortcutBytes
            }
        }

        let boundPort = try server.startIfNeeded()
        #expect(boundPort > 0)
        #expect(server.actualPort == boundPort)
        #expect(server.isRunning)

        // Create a 150 KB temporary file (> 2 * 64 KB chunks) to exercise multi-chunk disk streaming
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("btscreen-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleFileURL = tempDir.appendingPathComponent("演示文档-2026.bin")
        var expectedBytes = Data(count: 150 * 1024)
        for idx in 0..<expectedBytes.count {
            expectedBytes[idx] = UInt8((idx * 31 + 7) & 0xFF)
        }
        try expectedBytes.write(to: sampleFileURL, options: .atomic)

        let staged = try server.stageFiles([sampleFileURL], ttlSeconds: 60)
        #expect(staged.title == "演示文档-2026.bin")
        #expect(staged.totalBytes == Int64(expectedBytes.count))

        let session = URLSession(configuration: .ephemeral)
        let baseURL = "http://127.0.0.1:\(boundPort)"

        // 1. Missing or mismatched key MUST return 403 Forbidden on every endpoint
        for unauthorizedPath in [
            "/pull/file",
            "/pull/file?key=wrongkey",
            "/pull/clip?key=wrongkey",
            "/setup?key=wrongkey",
            "/shortcut/file.shortcut?key=wrongkey"
        ] {
            let url = try #require(URL(string: baseURL + unauthorizedPath))
            let (_, resp) = try await session.data(from: url)
            let http = try #require(resp as? HTTPURLResponse)
            #expect(http.statusCode == 403)
        }

        // 2. Valid X-BTScreen-Key header authentication also works
        var headerAuthReq = URLRequest(url: try #require(URL(string: "\(baseURL)/shortcut/file.shortcut")))
        headerAuthReq.setValue(pairKey, forHTTPHeaderField: "X-BTScreen-Key")
        let (shortcutData, shortcutResp) = try await session.data(for: headerAuthReq)
        let shortcutHTTP = try #require(shortcutResp as? HTTPURLResponse)
        #expect(shortcutHTTP.statusCode == 200)
        #expect(shortcutData == fakeShortcutBytes)

        // 3. HEAD /pull/file?key=... returns 200 & exact Content-Length WITHOUT consuming ticket
        var headReq = URLRequest(url: try #require(URL(string: "\(baseURL)/pull/file?key=\(pairKey)")))
        headReq.httpMethod = "HEAD"
        let (headBody, headResp) = try await session.data(for: headReq)
        let headHTTP = try #require(headResp as? HTTPURLResponse)
        #expect(headHTTP.statusCode == 200)
        #expect(headBody.isEmpty)
        #expect(headHTTP.value(forHTTPHeaderField: "Content-Length") == "\(expectedBytes.count)")
        #expect(!recorder.snapshot.contains(.completed(title: "演示文档-2026.bin")))

        // 4. GET /pull/file?key=... streams exact bytes and transitions status -> .completed
        let pullURL = try #require(URL(string: "\(baseURL)/pull/file?key=\(pairKey)"))
        let (downloadedBytes, pullResp) = try await session.data(from: pullURL)
        let pullHTTP = try #require(pullResp as? HTTPURLResponse)
        #expect(pullHTTP.statusCode == 200)
        #expect(downloadedBytes == expectedBytes)
        let contentDisposition = pullHTTP.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        #expect(contentDisposition.contains("filename*=UTF-8''"))

        // Wait briefly for server send-completion callback on connectionQueue to record .completed
        for _ in 0..<20 {
            if recorder.snapshot.contains(.completed(title: "演示文档-2026.bin")) {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let recordedStatuses = recorder.snapshot
        #expect(recordedStatuses.contains { status in
            if case .readyWaitingPull(let title, _) = status { return title == "演示文档-2026.bin" }
            return false
        })
        #expect(recordedStatuses.contains { status in
            if case .transferring(let title, let sent, let total) = status {
                return title == "演示文档-2026.bin" && sent > 0 && total == Int64(expectedBytes.count)
            }
            return false
        })
        #expect(recordedStatuses.contains(.completed(title: "演示文档-2026.bin")))

        // Re-pull within 15s grace period succeeds cleanly
        let (repullBytes, repullResp) = try await session.data(from: pullURL)
        let repullHTTP = try #require(repullResp as? HTTPURLResponse)
        #expect(repullHTTP.statusCode == 200)
        #expect(repullBytes == expectedBytes)

        // 5. GET /setup?key=... returns responsive offline HTML 200 OK
        let setupURL = try #require(URL(string: "\(baseURL)/setup?key=\(pairKey)"))
        let (setupData, setupResp) = try await session.data(from: setupURL)
        let setupHTTP = try #require(setupResp as? HTTPURLResponse)
        #expect(setupHTTP.statusCode == 200)
        #expect((setupHTTP.value(forHTTPHeaderField: "Content-Type") ?? "").contains("text/html"))
        let html = try #require(String(data: setupData, encoding: .utf8))
        #expect(html.contains("btScreen收文件"))
        #expect(html.contains("btScreen跨机粘贴"))
        #expect(html.contains("/pull/file?key=\(pairKey)"))
        #expect(html.contains("/pull/clip?key=\(pairKey)"))
        #expect(html.contains("shortcuts://create-shortcut"))

        // 6. No-Apple-ID / no-iCloud fallback: when signedShortcutProvider returns nil,
        // GET /shortcut/file.shortcut?key=... redirects cleanly to /setup?key=...&manual=1 (200 OK HTML)
        server.setSignedShortcutProvider { _ in nil }
        let fallbackShortcutURL = try #require(URL(string: "\(baseURL)/shortcut/file.shortcut?key=\(pairKey)"))
        let (fallbackData, fallbackResp) = try await session.data(from: fallbackShortcutURL)
        let fallbackHTTP = try #require(fallbackResp as? HTTPURLResponse)
        #expect(fallbackHTTP.statusCode == 200)
        let fallbackHTML = try #require(String(data: fallbackData, encoding: .utf8))
        #expect(fallbackHTML.contains("免 Apple ID"))
        #expect(fallbackHTML.contains("shortcuts://create-shortcut"))

        // 7. 5-Button Mouse report & ⌘+⇧+V crossDevicePaste macro verification
        let p4 = PointerReport(buttons: .button4)
        let p5 = PointerReport(buttons: .button5)
        #expect(p4.payloadBytes[0] == 0x08)
        #expect(p5.payloadBytes[0] == 0x10)

        var pasteSettings = BTScreenSettings.default
        pasteSettings.enableCrossDevicePaste = true
        let encoder = HIDReportEncoder(settings: pasteSettings)
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI, .leftShift]))
        let cmdShiftV = encoder.processEvent(.keyDown(macKeyCode: 0x09, modifiers: [.leftGUI, .leftShift]))
        #expect(cmdShiftV == [.keyboard(.empty), .macro(.crossDevicePaste)])
    }

    // MARK: - 2. ShortcutProvisioner Binary Workflow Plist Structure

    @Test("ShortcutProvisioner builds valid Apple Shortcuts binary plists for fileDrop & clipboardPaste in both modes")
    func shortcutWorkflowBinaryPlistStructure() throws {
        let sampleFileURL = "http://mac-pro.local:58220/pull/file?key=ab12cd34ef56gh78"
        let sampleClipURL = "http://mac-pro.local:58220/pull/clip?key=ab12cd34ef56gh78"

        for kind in ShortcutKind.allCases {
            let endpoint = (kind == .fileDrop) ? sampleFileURL : sampleClipURL

            for useQuestion in [false, true] {
                let data = try ShortcutProvisioner.buildWorkflowPlistData(
                    kind: kind,
                    endpointURL: endpoint,
                    useImportQuestion: useQuestion
                )

                // Binary plist starts with "bplist00"
                #expect(data.count > 120)
                #expect(String(data: data.prefix(6), encoding: .ascii) == "bplist")

                var format = PropertyListSerialization.PropertyListFormat.xml
                let rawObj = try PropertyListSerialization.propertyList(
                    from: data,
                    options: [],
                    format: &format
                )
                #expect(format == .binary)

                let dict = try #require(rawObj as? [String: Any])
                #expect(dict["WFWorkflowMinimumClientVersionString"] as? String == "900")
                #expect(dict["WFWorkflowMinimumClientVersion"] as? Int == 900)
                #expect(dict["WFWorkflowClientVersion"] as? String == "2302.0.4")

                let actions = try #require(dict["WFWorkflowActions"] as? [[String: Any]])
                #expect(actions.count == 2)

                // Action 0: Get Contents of URL
                #expect(actions[0]["WFWorkflowActionIdentifier"] as? String == "is.workflow.actions.downloadurl")
                let params0 = try #require(actions[0]["WFWorkflowActionParameters"] as? [String: Any])
                #expect(params0["WFURL"] as? String == endpoint)
                let outputUUID = try #require(params0["UUID"] as? String)
                #expect(!outputUUID.isEmpty)

                // Action 1: Save File or Copy to Clipboard referencing Action 0's OutputUUID
                let params1 = try #require(actions[1]["WFWorkflowActionParameters"] as? [String: Any])
                let wfInput = try #require(params1["WFInput"] as? [String: Any])
                #expect(wfInput["WFSerializationType"] as? String == "WFTextTokenAttachment")
                let attachmentVal = try #require(wfInput["Value"] as? [String: Any])
                #expect(attachmentVal["OutputUUID"] as? String == outputUUID)
                #expect(attachmentVal["Type"] as? String == "ActionOutput")

                switch kind {
                case .fileDrop:
                    #expect(actions[1]["WFWorkflowActionIdentifier"] as? String == "is.workflow.actions.documentpicker.save")
                    #expect(params1["WFAskWhereToSave"] as? Bool == false)
                    #expect(params1["WFSaveFileOverwrite"] as? Bool == false)
                case .clipboardPaste:
                    #expect(actions[1]["WFWorkflowActionIdentifier"] as? String == "is.workflow.actions.setclipboard")
                    #expect(params1["WFLocalOnly"] as? Bool == true)
                }

                // Import Questions check
                let questions = try #require(dict["WFWorkflowImportQuestions"] as? [[String: Any]])
                if useQuestion {
                    #expect(questions.count == 1)
                    #expect(questions[0]["ActionIndex"] as? Int == 0)
                    #expect(questions[0]["ParameterKey"] as? String == "WFURL")
                    #expect(questions[0]["DefaultValue"] as? String == endpoint)
                    #expect((questions[0]["Text"] as? String)?.isEmpty == false)
                } else {
                    #expect(questions.isEmpty)
                }
            }
        }
    }

    // MARK: - 3. US-ANSI ASCII -> BLE HID Keystroke Roundtrip

    @Test("ShortcutProvisioner.hidKeystrokesForASCII accurately encodes URLs and all 95 printable ASCII characters")
    func hidKeystrokesForASCIIRoundtrip() {
        let targetURL = "http://mac-pro.local:58220/pull/file?key=ab12_CD"
        let urlKeystrokes = ShortcutProvisioner.hidKeystrokesForASCII(targetURL)
        #expect(urlKeystrokes.count == targetURL.count)
        #expect(decodeUSANSIKeystrokes(urlKeystrokes) == targetURL)

        // Verify all 95 printable US-ANSI ASCII characters (0x20 ... 0x7E)
        let allPrintableASCII = String((0x20...0x7E).compactMap { UnicodeScalar($0).map(Character.init) })
        #expect(allPrintableASCII.count == 95)

        let allStrokes = ShortcutProvisioner.hidKeystrokesForASCII(allPrintableASCII)
        #expect(allStrokes.count == 95)
        for stroke in allStrokes {
            #expect(KeyCodeMap.hidUsage(forMacKeyCode: stroke.macKeyCode) != nil)
        }
        #expect(decodeUSANSIKeystrokes(allStrokes) == allPrintableASCII)
    }

    private func decodeUSANSIKeystrokes(_ strokes: [(macKeyCode: UInt16, modifiers: HIDModifiers)]) -> String {
        let unshifted: [UInt16: Character] = [
            0x00: "a", 0x0B: "b", 0x08: "c", 0x02: "d", 0x0E: "e", 0x03: "f",
            0x05: "g", 0x04: "h", 0x22: "i", 0x26: "j", 0x28: "k", 0x25: "l",
            0x2E: "m", 0x2D: "n", 0x1F: "o", 0x23: "p", 0x0C: "q", 0x0F: "r",
            0x01: "s", 0x11: "t", 0x20: "u", 0x09: "v", 0x0D: "w", 0x07: "x",
            0x10: "y", 0x06: "z",
            0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5",
            0x16: "6", 0x1A: "7", 0x1C: "8", 0x19: "9", 0x1D: "0",
            0x31: " ", 0x1B: "-", 0x18: "=", 0x21: "[", 0x1E: "]", 0x2A: "\\",
            0x29: ";", 0x27: "'", 0x32: "`", 0x2B: ",", 0x2F: ".", 0x2C: "/",
            0x24: "\n", 0x30: "\t"
        ]
        let shifted: [UInt16: Character] = [
            0x00: "A", 0x0B: "B", 0x08: "C", 0x02: "D", 0x0E: "E", 0x03: "F",
            0x05: "G", 0x04: "H", 0x22: "I", 0x26: "J", 0x28: "K", 0x25: "L",
            0x2E: "M", 0x2D: "N", 0x1F: "O", 0x23: "P", 0x0C: "Q", 0x0F: "R",
            0x01: "S", 0x11: "T", 0x20: "U", 0x09: "V", 0x0D: "W", 0x07: "X",
            0x10: "Y", 0x06: "Z",
            0x12: "!", 0x13: "@", 0x14: "#", 0x15: "$", 0x17: "%",
            0x16: "^", 0x1A: "&", 0x1C: "*", 0x19: "(", 0x1D: ")",
            0x1B: "_", 0x18: "+", 0x21: "{", 0x1E: "}", 0x2A: "|",
            0x29: ":", 0x27: "\"", 0x32: "~", 0x2B: "<", 0x2F: ">", 0x2C: "?"
        ]

        var chars: [Character] = []
        for s in strokes {
            let isShift = s.modifiers.contains(.leftShift) || s.modifiers.contains(.rightShift)
            if let ch = (isShift ? shifted[s.macKeyCode] : unshifted[s.macKeyCode]) {
                chars.append(ch)
            }
        }
        return String(chars)
    }
}
