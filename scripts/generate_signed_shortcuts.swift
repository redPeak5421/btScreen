#!/usr/bin/env swift
import Foundation

enum TemplateKind: String, CaseIterable {
    case fileDrop = "file"
    case clipboardPaste = "clip"

    var outputFileName: String {
        switch self {
        case .fileDrop:
            return "btscreen_file.shortcut"
        case .clipboardPaste:
            return "btscreen_clip.shortcut"
        }
    }

    var defaultEndpointURL: String {
        switch self {
        case .fileDrop:
            return "http://mac.local:58220/pull/file?key="
        case .clipboardPaste:
            return "http://mac.local:58220/pull/clip?key="
        }
    }
}

func buildUniversalShortcutPlist(kind: TemplateKind) throws -> Data {
    let outputUUID = UUID().uuidString
    let defaultURL = kind.defaultEndpointURL

    let action0: [String: Any] = [
        "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
        "WFWorkflowActionParameters": [
            "UUID": outputUUID,
            "WFURL": defaultURL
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

    let importQuestions: [[String: Any]] = [
        [
            "ActionIndex": 0,
            "Category": "Parameter",
            "DefaultValue": defaultURL,
            "ParameterKey": "WFURL",
            "Text": "请输入 Mac 端 btScreen 专属连接地址（可点 Mac 端「蓝牙自动填入地址」自动输入）："
        ]
    ]

    let root: [String: Any] = [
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

    return try PropertyListSerialization.data(
        fromPropertyList: root,
        format: .binary,
        options: 0
    )
}

func isValidAEA1SignedFile(at url: URL) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path),
          let attrs = try? fm.attributesOfItem(atPath: url.path),
          let size = (attrs[.size] as? NSNumber)?.intValue,
          size > 100,
          let handle = try? FileHandle(forReadingFrom: url) else {
        return false
    }
    defer { try? handle.close() }
    guard let magic = try? handle.read(upToCount: 4) else {
        return false
    }
    return magic == Data("AEA1".utf8)
}

func signShortcutTemplate(kind: TemplateKind, outputDir: URL) -> Bool {
    let fm = FileManager.default
    let shortcutsTool = URL(fileURLWithPath: "/usr/bin/shortcuts")
    guard fm.isExecutableFile(atPath: shortcutsTool.path) else {
        fputs("[WARN] /usr/bin/shortcuts not found; skipping pre-signed \(kind.outputFileName).\n", stderr)
        return false
    }

    let unsignedURL = URL(fileURLWithPath: "/tmp/btscreen-template-unsigned-\(kind.rawValue)-\(UUID().uuidString).shortcut")
    let signedURL = outputDir.appendingPathComponent(kind.outputFileName)
    defer { try? fm.removeItem(at: unsignedURL) }

    do {
        let plistData = try buildUniversalShortcutPlist(kind: kind)
        try plistData.write(to: unsignedURL, options: .atomic)
    } catch {
        fputs("[WARN] Failed to write unsigned plist for \(kind.outputFileName): \(error.localizedDescription)\n", stderr)
        return false
    }

    try? fm.removeItem(at: signedURL)

    let process = Process()
    process.executableURL = shortcutsTool
    process.arguments = [
        "sign",
        "--mode", "anyone",
        "--input", unsignedURL.path,
        "--output", signedURL.path
    ]
    process.standardOutput = FileHandle.nullDevice
    let errPipe = Pipe()
    process.standardError = errPipe

    final class TimeoutBox: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func setTimedOut() { lock.lock(); flag = true; lock.unlock() }
        var isTimedOut: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    }

    let timeoutBox = TimeoutBox()
    let watchdog = DispatchWorkItem {
        if process.isRunning {
            timeoutBox.setTimedOut()
            process.terminate()
        }
    }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10.0, execute: watchdog)

    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        watchdog.cancel()
        try? fm.removeItem(at: signedURL)
        fputs("[WARN] Failed to launch /usr/bin/shortcuts for \(kind.outputFileName): \(error.localizedDescription)\n", stderr)
        return false
    }
    watchdog.cancel()

    if !timeoutBox.isTimedOut && process.terminationStatus == 0 && isValidAEA1SignedFile(at: signedURL) {
        print("==> Signed universal template: \(signedURL.path)")
        return true
    }

    try? fm.removeItem(at: signedURL)
    let stderrData = (try? errPipe.fileHandleForReading.read(upToCount: 512)) ?? Data()
    let stderrText = String(data: stderrData, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let reason = timeoutBox.isTimedOut
        ? "timed out after 10s"
        : (stderrText.isEmpty ? "exit status \(process.terminationStatus) (no Apple ID signed in or offline)" : stderrText)
    fputs("[WARN] Could not pre-sign \(kind.outputFileName) (\(reason)). Build will continue using runtime dynamic signing / web setup fallback.\n", stderr)
    return false
}

let args = CommandLine.arguments
let outputDirPath: String
if args.count >= 2 && !args[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    outputDirPath = args[1]
} else {
    outputDirPath = FileManager.default.currentDirectoryPath + "/build/Shortcuts"
}

let outputDirURL = URL(fileURLWithPath: outputDirPath, isDirectory: true)
do {
    try FileManager.default.createDirectory(at: outputDirURL, withIntermediateDirectories: true)
} catch {
    fputs("[WARN] Could not create shortcuts output directory \(outputDirURL.path): \(error.localizedDescription)\n", stderr)
    exit(0)
}

var signedCount = 0
for kind in TemplateKind.allCases {
    if signShortcutTemplate(kind: kind, outputDir: outputDirURL) {
        signedCount += 1
    }
}

if signedCount == TemplateKind.allCases.count {
    print("==> Successfully generated \(signedCount) Apple-signed universal .shortcut templates in \(outputDirURL.path)")
} else {
    print("==> Generated \(signedCount)/\(TemplateKind.allCases.count) pre-signed .shortcut templates (non-fatal).")
}
exit(0)
