import AppKit
import BTScreenCore
import Foundation

// MARK: - Dual-Mode Shortcut Provisioning Result

/// Outcome of preparing an iOS/iPadOS `.shortcut` file for seamless file drop or clipboard paste.
public enum ShortcutProvisionResult: Sendable {
    /// Mac is signed into an Apple ID: `/usr/bin/shortcuts sign --mode anyone` dynamically signed
    /// a workflow with `endpointURL` baked directly in (zero import questions on iPhone).
    case dynamicSigned(fileURL: URL, kind: ShortcutKind)

    /// Mac has no Apple ID signed in (or `forceOfflineTemplate == true`): falls back to a pre-signed
    /// universal `.shortcut` bundle resource using `WFWorkflowImportQuestions` so the user or BLE keyboard
    /// enters `endpointURL` once upon import.
    case bundledSignedTemplate(fileURL: URL, kind: ShortcutKind, endpointURL: String)

    /// Neither dynamic signing nor bundled pre-signed `.shortcut` template was available; directs user
    /// to the local `/setup` web guide.
    case manualSetupPage(setupURL: String, endpointURL: String, reason: String)
}

/// Errors produced when building Apple Shortcuts workflow plists.
public enum ShortcutProvisionerError: LocalizedError, Sendable {
    case emptyEndpointURL
    case plistSerializationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyEndpointURL:
            return "快捷指令目标连接地址不能为空"
        case .plistSerializationFailed(let detail):
            return "生成快捷指令二进制 Plist 失败：\(detail)"
        }
    }
}

// MARK: - ShortcutProvisioner

/// Builds Apple Shortcuts workflows, performs Dual-Mode Apple `AEA1` signing / offline template fallback,
/// triggers AirDrop sharing, and encodes US-ANSI ASCII strings into BLE HID keystrokes.
public struct ShortcutProvisioner: Sendable {

    private static let aea1Magic = Data("AEA1".utf8)
    private static let minimumSignedByteSize = 100
    private static let signingTimeoutSeconds: TimeInterval = 8.0

    public static let importQuestionPrompt =
        "请输入 Mac 端 btScreen 专属连接地址（可点 Mac 端「蓝牙自动填入地址」自动输入）："

    public init() {}

    // MARK: - 1. Workflow Binary Plist Builder

    public static func buildWorkflowPlistData(
        kind: ShortcutKind,
        endpointURL: String,
        useImportQuestion: Bool
    ) throws -> Data {
        guard !endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ShortcutProvisionerError.emptyEndpointURL
        }

        let outputUUID = UUID().uuidString

        let action0: [String: Any] = [
            "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
            "WFWorkflowActionParameters": [
                "UUID": outputUUID,
                "WFURL": endpointURL
            ] as [String: Any]
        ]

        let actionOutputRef: [String: Any] = [
            "Value": [
                "OutputName": "URL的内容",
                "OutputUUID": outputUUID,
                "Type": "ActionOutput"
            ] as [String: Any],
            "WFSerializationType": "WFTextTokenAttachment"
        ]

        let action1: [String: Any]
        switch kind {
        case .fileDrop:
            action1 = [
                "WFWorkflowActionIdentifier": "is.workflow.actions.documentpicker.save",
                "WFWorkflowActionParameters": [
                    "WFInput": actionOutputRef,
                    "WFAskWhereToSave": false,
                    "WFSaveFileOverwrite": false
                ] as [String: Any]
            ]
        case .clipboardPaste:
            action1 = [
                "WFWorkflowActionIdentifier": "is.workflow.actions.setclipboard",
                "WFWorkflowActionParameters": [
                    "WFInput": actionOutputRef,
                    "WFLocalOnly": true
                ] as [String: Any]
            ]
        }

        let importQuestions: [[String: Any]]
        if useImportQuestion {
            importQuestions = [
                [
                    "ActionIndex": 0,
                    "Category": "Parameter",
                    "DefaultValue": endpointURL,
                    "ParameterKey": "WFURL",
                    "Text": Self.importQuestionPrompt
                ]
            ]
        } else {
            importQuestions = []
        }

        let workflowDict: [String: Any] = [
            "WFWorkflowMinimumClientVersionString": "900",
            "WFWorkflowMinimumClientVersion": 900,
            "WFWorkflowClientVersion": "2302.0.4",
            "WFWorkflowIcon": [
                "WFWorkflowIconStartColor": 463_140_863,
                "WFWorkflowIconGlyphNumber": 59_771
            ] as [String: Any],
            "WFWorkflowTypes": [
                "NCWidget",
                "ActionExtension"
            ],
            "WFWorkflowInputContentItemClasses": [
                "WFAppStoreAppContentItem",
                "WFGenericFileContentItem",
                "WFImageContentItem",
                "WFStringContentItem",
                "WFURLContentItem"
            ],
            "WFWorkflowImportQuestions": importQuestions,
            "WFWorkflowActions": [action0, action1]
        ]

        do {
            return try PropertyListSerialization.data(
                fromPropertyList: workflowDict,
                format: .binary,
                options: 0
            )
        } catch {
            throw ShortcutProvisionerError.plistSerializationFailed(error.localizedDescription)
        }
    }

    public func buildWorkflowPlistData(
        kind: ShortcutKind,
        endpointURL: String,
        useImportQuestion: Bool
    ) throws -> Data {
        try Self.buildWorkflowPlistData(
            kind: kind,
            endpointURL: endpointURL,
            useImportQuestion: useImportQuestion
        )
    }

    // MARK: - 2. Dual-Mode Shortcut Preparation

    public static func prepareShortcut(
        kind: ShortcutKind,
        endpointURL: String,
        forceOfflineTemplate: Bool = false
    ) async -> ShortcutProvisionResult {
        var dynamicFailReason = "已启用离线预签名快捷指令模板模式"

        if !forceOfflineTemplate {
            let signOutcome = await Task.detached(priority: .userInitiated) {
                Self.signDynamicWorkflowSync(kind: kind, endpointURL: endpointURL)
            }.value

            switch signOutcome {
            case .success(let signedFileURL):
                return .dynamicSigned(fileURL: signedFileURL, kind: kind)
            case .failure(let error):
                dynamicFailReason = error.localizedDescription
            }
        }

        if let templateURL = locateBundledSignedTemplate(for: kind) {
            return .bundledSignedTemplate(
                fileURL: templateURL,
                kind: kind,
                endpointURL: endpointURL
            )
        }

        let setupURL = deriveSetupURL(fromEndpointURL: endpointURL)
        return .manualSetupPage(
            setupURL: setupURL,
            endpointURL: endpointURL,
            reason: dynamicFailReason
        )
    }

    public func prepareShortcut(
        kind: ShortcutKind,
        endpointURL: String,
        forceOfflineTemplate: Bool = false
    ) async -> ShortcutProvisionResult {
        await Self.prepareShortcut(
            kind: kind,
            endpointURL: endpointURL,
            forceOfflineTemplate: forceOfflineTemplate
        )
    }

    /// Synchronous helper usable inside `LocalTransferServer.setSignedShortcutProvider` to serve
    /// either a dynamically signed `.shortcut` or a bundled pre-signed `AEA1` `.shortcut` over HTTP.
    public static func signedShortcutData(
        kind: ShortcutKind,
        endpointURL: String,
        forceOfflineTemplate: Bool = false
    ) -> Data? {
        if !forceOfflineTemplate {
            if case .success(let signedURL) = signDynamicWorkflowSync(kind: kind, endpointURL: endpointURL) {
                defer {
                    try? FileManager.default.removeItem(at: signedURL.deletingLastPathComponent())
                    try? FileManager.default.removeItem(at: signedURL)
                }
                if let data = try? Data(contentsOf: signedURL), !data.isEmpty {
                    return data
                }
            }
        }
        if let templateURL = locateBundledSignedTemplate(for: kind),
           let data = try? Data(contentsOf: templateURL),
           !data.isEmpty {
            return data
        }
        return nil
    }

    /// Verifies that `fileURL` exists, exceeds 100 bytes, and starts with the 4-byte `"AEA1"` Apple Encrypted Archive header.
    public static func isValidSignedShortcut(at fileURL: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path),
              let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              let byteSize = (attrs[.size] as? NSNumber)?.intValue,
              byteSize > minimumSignedByteSize,
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return false
        }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 4), prefix == aea1Magic else {
            return false
        }
        return true
    }

    /// Searches `Bundle.main` (`Resources/Shortcuts/`) and `./build/Shortcuts/` for a pre-signed `AEA1` `.shortcut`.
    public static func locateBundledSignedTemplate(for kind: ShortcutKind) -> URL? {
        let fileName = kind.resourceFileName
        var candidates: [URL] = []

        if let subURL = Bundle.main.url(forResource: fileName, withExtension: nil, subdirectory: "Shortcuts") {
            candidates.append(subURL)
        }
        if let resourceRoot = Bundle.main.resourceURL {
            candidates.append(resourceRoot.appendingPathComponent("Shortcuts").appendingPathComponent(fileName))
            candidates.append(resourceRoot.appendingPathComponent(fileName))
        }
        if let rootURL = Bundle.main.url(forResource: fileName, withExtension: nil) {
            candidates.append(rootURL)
        }

        let cwdURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        candidates.append(cwdURL.appendingPathComponent("build/Shortcuts").appendingPathComponent(fileName))
        candidates.append(cwdURL.appendingPathComponent("Resources/Shortcuts").appendingPathComponent(fileName))

        for candidate in candidates {
            if isValidSignedShortcut(at: candidate) {
                return candidate
            }
        }
        return nil
    }

    private struct DynamicSigningFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func signDynamicWorkflowSync(
        kind: ShortcutKind,
        endpointURL: String
    ) -> Result<URL, Error> {
        let fm = FileManager.default
        let shortcutsBinary = URL(fileURLWithPath: "/usr/bin/shortcuts")
        guard fm.isExecutableFile(atPath: shortcutsBinary.path) else {
            return .failure(DynamicSigningFailure(message: "系统未包含 /usr/bin/shortcuts 签名工具"))
        }

        let plistData: Data
        do {
            plistData = try buildWorkflowPlistData(
                kind: kind,
                endpointURL: endpointURL,
                useImportQuestion: false
            )
        } catch {
            return .failure(error)
        }

        let uuid = UUID().uuidString
        let inURL = URL(fileURLWithPath: "/tmp/btscreen-unsigned-\(kind.rawValue)-\(uuid).shortcut")
        let rawOutURL = URL(fileURLWithPath: "/tmp/btscreen-signed-raw-\(kind.rawValue)-\(uuid).shortcut")
        defer {
            try? fm.removeItem(at: inURL)
        }

        do {
            try plistData.write(to: inURL, options: .atomic)
        } catch {
            return .failure(DynamicSigningFailure(message: "写入临时待签名文件失败"))
        }

        let process = Process()
        process.executableURL = shortcutsBinary
        process.arguments = [
            "sign",
            "--mode", "anyone",
            "--input", inURL.path,
            "--output", rawOutURL.path
        ]
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe

        final class TimeoutFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func markTimedOut() {
                lock.lock()
                value = true
                lock.unlock()
            }
            var isTimedOut: Bool {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let timeoutFlag = TimeoutFlag()
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                timeoutFlag.markTimedOut()
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + signingTimeoutSeconds,
            execute: watchdog
        )

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            watchdog.cancel()
            try? fm.removeItem(at: rawOutURL)
            return .failure(DynamicSigningFailure(message: "调用 shortcuts 签名进程失败"))
        }
        watchdog.cancel()

        guard !timeoutFlag.isTimedOut,
              process.terminationStatus == 0,
              isValidSignedShortcut(at: rawOutURL) else {
            try? fm.removeItem(at: rawOutURL)
            if timeoutFlag.isTimedOut {
                return .failure(DynamicSigningFailure(message: "快捷指令动态签名超时（可能未登录 Apple ID 或网络受限）"))
            }
            let errBytes = (try? stderrPipe.fileHandleForReading.read(upToCount: 256)) ?? Data()
            let errText = String(data: errBytes, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = errText.isEmpty ? "本机可能未登录 Apple ID" : errText
            return .failure(DynamicSigningFailure(message: "动态签名不可用（\(detail)）"))
        }

        // Place under a clean directory with the user-facing shortcut name so AirDrop imports with the exact title.
        let namedDir = URL(fileURLWithPath: "/tmp/btscreen-signed-\(uuid)", isDirectory: true)
        let namedFileURL = namedDir.appendingPathComponent("\(kind.shortcutDisplayName).shortcut")
        do {
            try fm.createDirectory(at: namedDir, withIntermediateDirectories: true)
            try fm.moveItem(at: rawOutURL, to: namedFileURL)
            return .success(namedFileURL)
        } catch {
            return .success(rawOutURL)
        }
    }

    private static func deriveSetupURL(fromEndpointURL endpointURL: String) -> String {
        guard var components = URLComponents(string: endpointURL) else {
            return endpointURL
        }
        components.path = "/setup"
        return components.string ?? endpointURL
    }

    // MARK: - 3. AirDrop Sharing

    @MainActor
    public static func shareViaAirDrop(fileURLs: [URL]) -> Bool {
        let validFiles = fileURLs.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
        guard !validFiles.isEmpty,
              let service = NSSharingService(named: .sendViaAirDrop) else {
            return false
        }
        let items: [Any] = validFiles.map { $0 as NSURL }
        if service.canPerform(withItems: items) {
            service.perform(withItems: items)
            return true
        }
        service.perform(withItems: items)
        return true
    }

    // MARK: - 4. US-ANSI ASCII -> BLE HID Keystroke Encoder

    /// Maps every printable US-ANSI ASCII character (`0x20`...`0x7E`, plus `\n`/`\r`/`\t`)
    /// to `(macKeyCode: UInt16, modifiers: HIDModifiers)` matching `KeyCodeMap`.
    public static func hidKeystrokesForASCII(_ text: String) -> [(macKeyCode: UInt16, modifiers: HIDModifiers)] {
        var result: [(macKeyCode: UInt16, modifiers: HIDModifiers)] = []
        result.reserveCapacity(text.count)

        for ch in text {
            if ch == "\r\n" || ch == "\n" || ch == "\r" {
                result.append((macKeyCode: 0x24, modifiers: []))
                continue
            }
            if ch == "\t" {
                result.append((macKeyCode: 0x30, modifiers: []))
                continue
            }
            if let mapped = asciiCharacterMap[ch] {
                result.append(mapped)
            }
        }

        return result
    }

    private static let asciiCharacterMap: [Character: (macKeyCode: UInt16, modifiers: HIDModifiers)] = {
        let shift: HIDModifiers = [.leftShift]
        let none: HIDModifiers = []

        var table: [Character: (macKeyCode: UInt16, modifiers: HIDModifiers)] = [:]
        table.reserveCapacity(96)

        let letters: [(Character, Character, UInt16)] = [
            ("a", "A", 0x00),
            ("b", "B", 0x0B),
            ("c", "C", 0x08),
            ("d", "D", 0x02),
            ("e", "E", 0x0E),
            ("f", "F", 0x03),
            ("g", "G", 0x05),
            ("h", "H", 0x04),
            ("i", "I", 0x22),
            ("j", "J", 0x26),
            ("k", "K", 0x28),
            ("l", "L", 0x25),
            ("m", "M", 0x2E),
            ("n", "N", 0x2D),
            ("o", "O", 0x1F),
            ("p", "P", 0x23),
            ("q", "Q", 0x0C),
            ("r", "R", 0x0F),
            ("s", "S", 0x01),
            ("t", "T", 0x11),
            ("u", "U", 0x20),
            ("v", "V", 0x09),
            ("w", "W", 0x0D),
            ("x", "X", 0x07),
            ("y", "Y", 0x10),
            ("z", "Z", 0x06)
        ]

        for (lower, upper, code) in letters {
            table[lower] = (code, none)
            table[upper] = (code, shift)
        }

        let numberRow: [(Character, Character, UInt16)] = [
            ("1", "!", 0x12),
            ("2", "@", 0x13),
            ("3", "#", 0x14),
            ("4", "$", 0x15),
            ("5", "%", 0x17),
            ("6", "^", 0x16),
            ("7", "&", 0x1A),
            ("8", "*", 0x1C),
            ("9", "(", 0x19),
            ("0", ")", 0x1D)
        ]

        for (digit, symbol, code) in numberRow {
            table[digit] = (code, none)
            table[symbol] = (code, shift)
        }

        table[" "] = (0x31, none)

        let punctuation: [(Character, Character, UInt16)] = [
            ("-", "_", 0x1B),
            ("=", "+", 0x18),
            ("[", "{", 0x21),
            ("]", "}", 0x1E),
            ("\\", "|", 0x2A),
            (";", ":", 0x29),
            ("'", "\"", 0x27),
            ("`", "~", 0x32),
            (",", "<", 0x2B),
            (".", ">", 0x2F),
            ("/", "?", 0x2C)
        ]

        for (normal, shifted, code) in punctuation {
            table[normal] = (code, none)
            table[shifted] = (code, shift)
        }

        return table
    }()
}
