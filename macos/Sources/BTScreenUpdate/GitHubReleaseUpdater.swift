import AppKit
import BTScreenCore
import CryptoKit
import Foundation

// MARK: - Updater Errors

public enum GitHubUpdateError: LocalizedError, Equatable, Sendable {
    case invalidRepositorySlug(String)
    case invalidCurrentVersion(String)
    case httpStatusError(statusCode: Int, detail: String)
    case malformedReleasePayload
    case noDownloadableAsset
    case downloadInterrupted(String)
    case checksumMismatch(expected: String, actual: String)
    case archiveExtractionFailed(String)
    case appBundleNotFoundInArchive
    case bundleIdentifierMismatch(expected: String, actual: String)
    case codeSignatureVerificationFailed(String)
    case installationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRepositorySlug(let slug):
            return "GitHub 仓库配置格式无效：\(slug)（应为 owner/repo）"
        case .invalidCurrentVersion(let ver):
            return "当前应用版本号无法解析：\(ver)"
        case .httpStatusError(let code, let detail):
            if code == 403 {
                return "GitHub API 访问受限（HTTP 403，可能触发匿名请求频率限制，请稍后重试）"
            }
            return "请求 GitHub Releases 失败（HTTP \(code)\(detail.isEmpty ? "" : "：\(detail)")）"
        case .malformedReleasePayload:
            return "解析 GitHub Releases 响应数据失败"
        case .noDownloadableAsset:
            return "该版本尚未包含可直接下载的安装包附件，请前往 GitHub Release 页面查看"
        case .downloadInterrupted(let reason):
            return "下载更新包失败：\(reason)"
        case .checksumMismatch(let expected, let actual):
            return "安装包 SHA-256 校验未通过（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…），已安全中止升级"
        case .archiveExtractionFailed(let detail):
            return "解压更新归档失败：\(detail)"
        case .appBundleNotFoundInArchive:
            return "更新归档中未找到有效的 btScreen.app 应用包"
        case .bundleIdentifierMismatch(let expected, let actual):
            return "更新包 Bundle ID 不匹配（期望 \(expected)，实际 \(actual)），已拒绝安装"
        case .codeSignatureVerificationFailed(let detail):
            return "更新包代码签名校验未通过：\(detail)"
        case .installationFailed(let detail):
            return "安装更新失败：\(detail)"
        }
    }
}

// MARK: - Pluggable HTTP Client Protocol (Testable Offline)

public protocol UpdateHTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func downloadFile(
        for request: URLRequest,
        destinationURL: URL,
        onProgress: @escaping @Sendable (_ bytesReceived: Int64, _ totalBytes: Int64) -> Void
    ) async throws -> HTTPURLResponse
}

public struct URLSessionUpdateHTTPClient: UpdateHTTPClient {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 25
            config.timeoutIntervalForResource = 600
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubUpdateError.downloadInterrupted("非 HTTP 响应")
        }
        return (data, http)
    }

    public func downloadFile(
        for request: URLRequest,
        destinationURL: URL,
        onProgress: @escaping @Sendable (_ bytesReceived: Int64, _ totalBytes: Int64) -> Void
    ) async throws -> HTTPURLResponse {
        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubUpdateError.downloadInterrupted("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw GitHubUpdateError.httpStatusError(statusCode: http.statusCode, detail: "")
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        _ = fm.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)
        defer { try? handle.close() }

        let expectedLength = max(response.expectedContentLength, 0)
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var received: Int64 = 0
        var lastReportedBytes: Int64 = 0

        for try await byte in asyncBytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if received - lastReportedBytes >= 64 * 1024 {
                    lastReportedBytes = received
                    onProgress(received, expectedLength)
                }
            }
        }

        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
            buffer.removeAll(keepingCapacity: false)
        }
        onProgress(received, max(expectedLength, received))
        return http
    }
}

// MARK: - GitHub Release Check Outcome

public enum UpdateCheckOutcome: Equatable, Sendable {
    case upToDate(currentVersion: SemanticVersion, note: String?)
    case updateAvailable(ReleaseUpdateCandidate)
}

// MARK: - GitHub Release Updater Service

public struct GitHubReleaseUpdater: Sendable {
    public let httpClient: any UpdateHTTPClient
    public let expectedBundleIdentifier: String
    public let architecture: String

    public init(
        httpClient: any UpdateHTTPClient = URLSessionUpdateHTTPClient(),
        expectedBundleIdentifier: String = BTScreenBuildInfo.defaultBundleIdentifier,
        architecture: String = GitHubRelease.currentArchitecture
    ) {
        self.httpClient = httpClient
        self.expectedBundleIdentifier = expectedBundleIdentifier
        self.architecture = architecture
    }

    // MARK: - 1. Check Latest Release on GitHub

    public func checkForUpdates(
        repository: String = BTScreenBuildInfo.configuredGitHubRepository,
        currentVersionString: String = BTScreenBuildInfo.currentShortVersion,
        channel: UpdateChannel
    ) async throws -> UpdateCheckOutcome {
        try await checkForUpdates(
            repository: repository,
            currentVersionString: currentVersionString,
            includePrereleases: channel.includesPrereleases
        )
    }

    public func checkForUpdates(
        repository: String = BTScreenBuildInfo.configuredGitHubRepository,
        currentVersionString: String = BTScreenBuildInfo.currentShortVersion,
        includePrereleases: Bool = false
    ) async throws -> UpdateCheckOutcome {
        let trimmedRepo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BTScreenBuildInfo.isValidRepositorySlug(trimmedRepo) else {
            throw GitHubUpdateError.invalidRepositorySlug(trimmedRepo)
        }
        guard let currentVersion = SemanticVersion(parsing: currentVersionString) else {
            throw GitHubUpdateError.invalidCurrentVersion(currentVersionString)
        }

        let releases = try await fetchCandidateReleases(
            repository: trimmedRepo,
            currentVersion: currentVersion.description,
            includePrereleases: includePrereleases
        )

        let eligible = releases
            .filter { !$0.draft && (includePrereleases || !$0.prerelease) }
            .compactMap { rel -> (release: GitHubRelease, version: SemanticVersion)? in
                guard let ver = rel.parsedVersion else { return nil }
                if !includePrereleases && ver.isPrerelease {
                    return nil
                }
                return (rel, ver)
            }
            .max { $0.version < $1.version }

        guard let best = eligible else {
            let hasOnlyPrereleases = !includePrereleases && releases.contains(where: { !$0.draft })
            let note: String
            if hasOnlyPrereleases {
                note = "暂无正式版，可切换「预览版 Pre」检查"
            } else if includePrereleases {
                note = "仓库暂无已发布的版本"
            } else {
                note = "仓库暂无已发布的正式版本"
            }
            return .upToDate(currentVersion: currentVersion, note: note)
        }

        guard best.version > currentVersion else {
            let note: String? = (!includePrereleases && best.version < currentVersion)
                ? "最新正式版为 v\(best.version)"
                : nil
            return .upToDate(currentVersion: currentVersion, note: note)
        }

        let rel = best.release
        let displayTitle: String = {
            if let name = rel.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name
            }
            return "btScreen \(rel.tagName)"
        }()
        let notes = (rel.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let candidate = ReleaseUpdateCandidate(
            version: best.version,
            tagName: rel.tagName,
            title: displayTitle,
            releaseNotes: notes.isEmpty ? "包含稳定性改进与体验优化。" : notes,
            htmlURL: rel.htmlURL,
            publishedAt: rel.publishedAt,
            isPrerelease: rel.prerelease || best.version.isPrerelease,
            primaryAsset: rel.preferredInstallAsset(forArchitecture: architecture),
            checksumAsset: rel.checksumAsset
        )
        return .updateAvailable(candidate)
    }

    private func fetchCandidateReleases(
        repository: String,
        currentVersion: String,
        includePrereleases: Bool
    ) async throws -> [GitHubRelease] {
        let decoder = Self.makeGitHubJSONDecoder()

        if !includePrereleases {
            let latestURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
            let latestReq = Self.makeAPIRequest(url: latestURL, currentVersion: currentVersion)
            let (data, http) = try await httpClient.data(for: latestReq)

            if http.statusCode == 200 {
                do {
                    let single = try decoder.decode(GitHubRelease.self, from: data)
                    return [single]
                } catch {
                    throw GitHubUpdateError.malformedReleasePayload
                }
            } else if http.statusCode == 404 {
                // GitHub returns 404 on /releases/latest when the repo exists but has 0 stable releases published yet.
                let listURL = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=5")!
                let listReq = Self.makeAPIRequest(url: listURL, currentVersion: currentVersion)
                let (listData, listHTTP) = try await httpClient.data(for: listReq)
                if listHTTP.statusCode == 200 {
                    return (try? decoder.decode([GitHubRelease].self, from: listData)) ?? []
                } else if listHTTP.statusCode == 404 {
                    throw GitHubUpdateError.httpStatusError(statusCode: 404, detail: "未找到仓库 \(repository)")
                } else {
                    throw GitHubUpdateError.httpStatusError(statusCode: listHTTP.statusCode, detail: "")
                }
            } else {
                throw GitHubUpdateError.httpStatusError(statusCode: http.statusCode, detail: "")
            }
        } else {
            let listURL = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=15")!
            let listReq = Self.makeAPIRequest(url: listURL, currentVersion: currentVersion)
            let (data, http) = try await httpClient.data(for: listReq)
            guard http.statusCode == 200 else {
                let detail = http.statusCode == 404 ? "未找到仓库 \(repository)" : ""
                throw GitHubUpdateError.httpStatusError(statusCode: http.statusCode, detail: detail)
            }
            do {
                return try decoder.decode([GitHubRelease].self, from: data)
            } catch {
                throw GitHubUpdateError.malformedReleasePayload
            }
        }
    }

    private static func makeAPIRequest(url: URL, currentVersion: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("btScreen/\(currentVersion) (macOS)", forHTTPHeaderField: "User-Agent")
        return req
    }

    private static func makeGitHubJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            let isoFractional = ISO8601DateFormatter()
            isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = isoFractional.date(from: str) { return d }
            let isoStandard = ISO8601DateFormatter()
            isoStandard.formatOptions = [.withInternetDateTime]
            if let d = isoStandard.date(from: str) { return d }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date: \(str)")
        }
        return decoder
    }

    // MARK: - 2. Download, SHA-256 Verify, Extract & Codesign Verify

    public func downloadAndPrepare(
        candidate: ReleaseUpdateCandidate,
        currentVersion: String = BTScreenBuildInfo.currentShortVersion,
        onProgress: @escaping @Sendable (_ bytesReceived: Int64, _ totalBytes: Int64) -> Void,
        onVerifying: @escaping @Sendable () -> Void = {}
    ) async throws -> PreparedUpdateArtifact {
        guard let asset = candidate.primaryAsset else {
            throw GitHubUpdateError.noDownloadableAsset
        }

        let fm = FileManager.default
        let stagingRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("btscreen-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        do {
            let safeAssetFilename = (asset.name as NSString).lastPathComponent
            let archiveFileURL = stagingRoot.appendingPathComponent(safeAssetFilename, isDirectory: false)

            var downloadReq = URLRequest(url: asset.browserDownloadURL)
            downloadReq.httpMethod = "GET"
            downloadReq.setValue("btScreen/\(currentVersion) (macOS)", forHTTPHeaderField: "User-Agent")

            _ = try await httpClient.downloadFile(
                for: downloadReq,
                destinationURL: archiveFileURL,
                onProgress: onProgress
            )
            try Task.checkCancellation()
            onVerifying()

            // Resolve expected SHA-256 checksum from inline GitHub digest OR companion SHA256SUMS.txt asset
            let expectedHash = try await resolveExpectedSHA256(
                for: asset,
                checksumAsset: candidate.checksumAsset,
                currentVersion: currentVersion
            )

            let actualHash = try Self.computeFileSHA256Hex(at: archiveFileURL)
            let verifiedSHA256: String?
            if let expectedHash {
                guard actualHash.lowercased() == expectedHash.lowercased() else {
                    throw GitHubUpdateError.checksumMismatch(expected: expectedHash, actual: actualHash)
                }
                verifiedSHA256 = actualHash
            } else {
                verifiedSHA256 = actualHash
            }

            switch asset.kind {
            case .appZip:
                let extractDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
                try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
                try Self.extractZipArchive(at: archiveFileURL, into: extractDir)
                try? fm.removeItem(at: archiveFileURL)

                guard let extractedAppURL = Self.locateAppBundle(in: extractDir) else {
                    throw GitHubUpdateError.appBundleNotFoundInArchive
                }

                try Self.validateExtractedAppBundle(
                    at: extractedAppURL,
                    expectedBundleID: expectedBundleIdentifier
                )

                return PreparedUpdateArtifact(
                    candidate: candidate,
                    payload: .appBundle(appURL: extractedAppURL, stagingRootURL: stagingRoot),
                    verifiedSHA256: verifiedSHA256
                )

            case .diskImage, .installerPackage:
                Self.stripQuarantineAttribute(at: archiveFileURL)
                return PreparedUpdateArtifact(
                    candidate: candidate,
                    payload: .installerPackage(
                        fileURL: archiveFileURL,
                        kind: asset.kind,
                        stagingRootURL: stagingRoot
                    ),
                    verifiedSHA256: verifiedSHA256
                )

            case .checksumFile, .other:
                throw GitHubUpdateError.noDownloadableAsset
            }
        } catch {
            try? fm.removeItem(at: stagingRoot)
            throw error
        }
    }

    private func resolveExpectedSHA256(
        for asset: GitHubReleaseAsset,
        checksumAsset: GitHubReleaseAsset?,
        currentVersion: String
    ) async throws -> String? {
        if let inline = asset.inlineSHA256Hex {
            return inline
        }
        guard let checksumAsset else {
            return nil
        }

        var req = URLRequest(url: checksumAsset.browserDownloadURL)
        req.httpMethod = "GET"
        req.setValue("btScreen/\(currentVersion) (macOS)", forHTTPHeaderField: "User-Agent")

        guard let (data, http) = try? await httpClient.data(for: req),
              (200...299).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let table = SHA256ChecksumManifest.parse(text)
        return table[(asset.name as NSString).lastPathComponent]
    }

    // MARK: - 3. Cryptographic & Bundle Validation Helpers

    public static func computeFileSHA256Hex(at fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func extractZipArchive(at zipURL: URL, into destinationDir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zipURL.path, destinationDir.path]
        process.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw GitHubUpdateError.archiveExtractionFailed(error.localizedDescription)
        }

        guard process.terminationStatus == 0 else {
            let errData = (try? errPipe.fileHandleForReading.read(upToCount: 512)) ?? Data()
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw GitHubUpdateError.archiveExtractionFailed(
                errMsg.isEmpty ? "ditto 退出码 \(process.terminationStatus)" : errMsg
            )
        }
    }

    public static func locateAppBundle(in rootDir: URL) -> URL? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for case let candidateURL as URL in enumerator {
            if candidateURL.pathExtension.lowercased() == "app" {
                return candidateURL
            }
        }
        return nil
    }

    public static func validateExtractedAppBundle(at appURL: URL, expectedBundleID: String) throws {
        let fm = FileManager.default
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard fm.fileExists(atPath: plistURL.path),
              let plistData = try? Data(contentsOf: plistURL),
              let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any]
        else {
            throw GitHubUpdateError.appBundleNotFoundInArchive
        }

        let actualBundleID = (plist["CFBundleIdentifier"] as? String) ?? ""
        guard actualBundleID == expectedBundleID else {
            throw GitHubUpdateError.bundleIdentifierMismatch(expected: expectedBundleID, actual: actualBundleID)
        }

        let execName = (plist["CFBundleExecutable"] as? String) ?? "btScreen"
        let execURL = appURL.appendingPathComponent("Contents/MacOS/\(execName)", isDirectory: false)
        guard fm.isExecutableFile(atPath: execURL.path) else {
            throw GitHubUpdateError.appBundleNotFoundInArchive
        }

        stripQuarantineAttribute(at: appURL)
        try verifyCodeSignature(at: appURL)
    }

    public static func stripQuarantineAttribute(at targetURL: URL) {
        let xattrURL = URL(fileURLWithPath: "/usr/bin/xattr")
        guard FileManager.default.isExecutableFile(atPath: xattrURL.path) else { return }
        let proc = Process()
        proc.executableURL = xattrURL
        proc.arguments = ["-dr", "com.apple.quarantine", targetURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    public static func verifyCodeSignature(at appURL: URL) throws {
        let codesignURL = URL(fileURLWithPath: "/usr/bin/codesign")
        guard FileManager.default.isExecutableFile(atPath: codesignURL.path) else { return }

        let proc = Process()
        proc.executableURL = codesignURL
        proc.arguments = ["--verify", "--deep", "--strict", appURL.path]
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            throw GitHubUpdateError.codeSignatureVerificationFailed(error.localizedDescription)
        }

        guard proc.terminationStatus == 0 else {
            let errData = (try? errPipe.fileHandleForReading.read(upToCount: 512)) ?? Data()
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw GitHubUpdateError.codeSignatureVerificationFailed(
                errText.isEmpty ? "codesign 退出码 \(proc.terminationStatus)" : errText
            )
        }
    }

    // MARK: - 4. Atomic Self-Replacement & Relaunch Script

    /// Resolves the target `.app` installation path on macOS:
    /// - If running inside a writable `.app` outside `/Volumes/` (e.g. `/Applications/btScreen.app` or `~/Applications/btScreen.app`), updates in place.
    /// - Otherwise (e.g. running from a read-only DMG `/Volumes/...` or CLI debug binary), targets `/Applications/btScreen.app`.
    public static func resolveInstallDestinationAppURL(bundleURL: URL = Bundle.main.bundleURL) -> URL {
        let standardized = bundleURL.standardizedFileURL
        if standardized.pathExtension.lowercased() == "app",
           !standardized.path.hasPrefix("/Volumes/") {
            return standardized
        }
        return URL(fileURLWithPath: "/Applications/btScreen.app", isDirectory: true)
    }

    /// Generates a safe positional-argument POSIX `/bin/sh` script that waits for PID `$1` to terminate,
    /// atomically swaps `$2` (new `.app`) into `$3` (destination `.app`) with rollback safety, cleans up `$4`,
    /// and relaunches `$3` via `/usr/bin/open`.
    public static func makeAtomicSwapShellScript() -> String {
        """
        #!/bin/sh
        set -eu

        OLD_PID="$1"
        STAGED_APP="$2"
        TARGET_APP="$3"
        WORK_DIR="$4"
        BACKUP_APP="${TARGET_APP}.previous-backup"

        # 1. Wait up to 15 seconds for running btScreen process to exit cleanly
        i=0
        while kill -0 "$OLD_PID" 2>/dev/null; do
            i=$((i + 1))
            if [ "$i" -ge 60 ]; then
                kill -TERM "$OLD_PID" 2>/dev/null || true
                sleep 0.5
                break
            fi
            sleep 0.25
        done

        # Stop any lingering Cmd+Tab helper stubs before swapping the bundle
        pkill -x BTScreenDeviceStub 2>/dev/null || true

        # 2. Atomic swap with automatic rollback if ditto fails
        rm -rf "$BACKUP_APP"
        if [ -d "$TARGET_APP" ]; then
            mv "$TARGET_APP" "$BACKUP_APP"
        fi

        if /usr/bin/ditto "$STAGED_APP" "$TARGET_APP"; then
            rm -rf "$BACKUP_APP"
            rm -rf "$WORK_DIR"
            /usr/bin/open "$TARGET_APP"
            exit 0
        else
            rm -rf "$TARGET_APP"
            if [ -d "$BACKUP_APP" ]; then
                mv "$BACKUP_APP" "$TARGET_APP"
            fi
            exit 1
        fi
        """
    }

    @MainActor
    public static func applyPreparedUpdateAndRelaunch(
        _ artifact: PreparedUpdateArtifact,
        destinationAppURL: URL = resolveInstallDestinationAppURL(),
        beforeTerminate: @MainActor () -> Void
    ) throws {
        switch artifact.payload {
        case .installerPackage(let fileURL, _, _):
            // Open .dmg or .pkg directly via macOS LaunchServices
            if !NSWorkspace.shared.open(fileURL) {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            }

        case .appBundle(let stagedAppURL, let stagingRootURL):
            let fm = FileManager.default
            let parentDir = destinationAppURL.deletingLastPathComponent()
            let pidString = String(ProcessInfo.processInfo.processIdentifier)

            let scriptURL = stagingRootURL.appendingPathComponent("apply_update.sh", isDirectory: false)
            try makeAtomicSwapShellScript().write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: scriptURL.path)

            if fm.isWritableFile(atPath: parentDir.path) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                proc.arguments = [
                    scriptURL.path,
                    pidString,
                    stagedAppURL.path,
                    destinationAppURL.path,
                    stagingRootURL.path
                ]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice

                do {
                    try proc.run()
                } catch {
                    throw GitHubUpdateError.installationFailed(error.localizedDescription)
                }

                beforeTerminate()
                NSApplication.shared.terminate(nil)
            } else {
                // Destination (e.g. /Applications under a standard non-admin user) requires elevation:
                // invoke AppleScript `with administrator privileges` synchronously for the file copy, then relaunch.
                let escapedScript = Self.shellSingleQuote(scriptURL.path)
                let escapedStaged = Self.shellSingleQuote(stagedAppURL.path)
                let escapedTarget = Self.shellSingleQuote(destinationAppURL.path)
                let escapedWork = Self.shellSingleQuote(stagingRootURL.path)
                // Pass PID 999999999 to skip waiting inside elevated subshell after we copy, or background it cleanly:
                let shellCmd = "/bin/sh \(escapedScript) \(pidString) \(escapedStaged) \(escapedTarget) \(escapedWork) >/dev/null 2>&1 &"
                let appleScriptSource = "do shell script \(Self.appleScriptStringLiteral(shellCmd)) with administrator privileges"

                let osa = Process()
                osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                osa.arguments = ["-e", appleScriptSource]
                osa.standardOutput = FileHandle.nullDevice
                let errPipe = Pipe()
                osa.standardError = errPipe

                do {
                    try osa.run()
                    osa.waitUntilExit()
                } catch {
                    throw GitHubUpdateError.installationFailed(error.localizedDescription)
                }

                guard osa.terminationStatus == 0 else {
                    let errBytes = (try? errPipe.fileHandleForReading.read(upToCount: 256)) ?? Data()
                    let errStr = String(data: errBytes, encoding: .utf8) ?? ""
                    if errStr.contains("-128") || errStr.localizedCaseInsensitiveContains("canceled") {
                        throw GitHubUpdateError.installationFailed("已取消管理员授权")
                    }
                    throw GitHubUpdateError.installationFailed("需要管理员权限写入 \(parentDir.path)")
                }

                beforeTerminate()
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private static func shellSingleQuote(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptStringLiteral(_ raw: String) -> String {
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
