import CryptoKit
import Foundation
import Testing
import BTScreenCore
import BTScreenUpdate

// MARK: - Deterministic In-Memory Mock HTTP Client

private final class MockUpdateHTTPClient: UpdateHTTPClient, @unchecked Sendable {
    struct MockRoute {
        let statusCode: Int
        let body: Data
    }

    private let lock = NSLock()
    private var routes: [String: MockRoute] = [:]
    private(set) var requestedURLs: [String] = []

    func registerJSON(url: String, statusCode: Int = 200, json: String) {
        lock.lock()
        routes[url] = MockRoute(statusCode: statusCode, body: Data(json.utf8))
        lock.unlock()
    }

    func registerBinary(url: String, statusCode: Int = 200, data: Data) {
        lock.lock()
        routes[url] = MockRoute(statusCode: statusCode, body: data)
        lock.unlock()
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let key = request.url?.absoluteString ?? ""
        let route: MockRoute? = {
            lock.lock()
            defer { lock.unlock() }
            requestedURLs.append(key)
            return routes[key]
        }()

        let resolved = route ?? MockRoute(statusCode: 404, body: Data("{\"message\":\"Not Found\"}".utf8))
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.github.com")!,
            statusCode: resolved.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (resolved.body, response)
    }

    func downloadFile(
        for request: URLRequest,
        destinationURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> HTTPURLResponse {
        let (payload, http) = try await data(for: request)
        guard (200...299).contains(http.statusCode) else {
            throw GitHubUpdateError.httpStatusError(statusCode: http.statusCode, detail: "")
        }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try payload.write(to: destinationURL, options: .atomic)
        let total = Int64(payload.count)
        onProgress(total / 2, total)
        onProgress(total, total)
        return http
    }
}

@Suite("BTScreenUpdate SemanticVersion, GitHub Releases API, SHA-256 & Self-Update Tests")
struct SoftwareUpdateTests {

    // MARK: - 1. SemanticVersion Parsing & Precedence

    @Test("SemanticVersion parses tags, strips v/build metadata, and enforces SemVer 2.0 precedence")
    func semanticVersionParsingAndOrdering() throws {
        let v120 = try #require(SemanticVersion(parsing: "v1.2.0"))
        let v130 = try #require(SemanticVersion(parsing: "V1.3.0"))
        let v130Short = try #require(SemanticVersion(parsing: "1.3"))
        let v130Build = try #require(SemanticVersion(parsing: "v1.3.0+build.42"))
        let v1100 = try #require(SemanticVersion(parsing: "v1.10.0"))
        let v130Alpha1 = try #require(SemanticVersion(parsing: "v1.3.0-alpha.1"))
        let v130Beta1 = try #require(SemanticVersion(parsing: "v1.3.0-beta.1"))
        let v130Beta2 = try #require(SemanticVersion(parsing: "v1.3.0-beta.2"))
        let v130Beta10 = try #require(SemanticVersion(parsing: "v1.3.0-beta.10"))

        #expect(v130 == v130Short)
        #expect(v130 == v130Build)
        #expect(v120 < v130)
        #expect(v130 < v1100)

        // Pre-release ordering & numeric vs stable precedence
        #expect(v130Alpha1 < v130Beta1)
        #expect(v130Beta1 < v130Beta2)
        #expect(v130Beta2 < v130Beta10)
        #expect(v130Beta10 < v130)
        #expect(v130Alpha1.isPrerelease)
        #expect(!v130.isPrerelease)

        // Malformed version tags must return nil
        #expect(SemanticVersion(parsing: "") == nil)
        #expect(SemanticVersion(parsing: "v") == nil)
        #expect(SemanticVersion(parsing: "latest") == nil)
        #expect(SemanticVersion(parsing: "1.2.x") == nil)
        #expect(SemanticVersion(parsing: "1.2.0-") == nil)
    }

    // MARK: - 2. SHA256SUMS Manifest & Inline Digest Parsing

    @Test("SHA256ChecksumManifest parses GNU shasum, binary-star, and BSD checksum formats")
    func sha256ChecksumManifestParsing() {
        let hashZip = String(repeating: "a1", count: 32)
        let hashDmg = String(repeating: "b2", count: 32)
        let hashPkg = String(repeating: "c3", count: 32)

        let manifestText = """
        # Release Checksums
        \(hashZip)  btScreen-1.4.0-macOS-Universal.zip
        \(hashDmg) *dist/btScreen-1.4.0-macOS-Universal.dmg
        SHA256 (btScreen-1.4.0-macOS-Universal.pkg) = \(hashPkg.uppercased())
        invalid_line_ignored
        """

        let parsed = SHA256ChecksumManifest.parse(manifestText)
        #expect(parsed["btScreen-1.4.0-macOS-Universal.zip"] == hashZip)
        #expect(parsed["btScreen-1.4.0-macOS-Universal.dmg"] == hashDmg)
        #expect(parsed["btScreen-1.4.0-macOS-Universal.pkg"] == hashPkg)

        let assetWithDigest = GitHubReleaseAsset(
            id: 1,
            name: "btScreen-1.4.0-macOS-Universal.zip",
            size: 1024,
            browserDownloadURL: URL(string: "https://example.com/a.zip")!,
            digest: "sha256:\(hashZip.uppercased())"
        )
        #expect(assetWithDigest.inlineSHA256Hex == hashZip)
    }

    // MARK: - 3. Asset Prioritization & Architecture Matching

    @Test("GitHubRelease prefers Universal .zip over .dmg/.pkg and rejects dSYM / foreign OS assets")
    func releasePreferredAssetSelection() {
        let release = GitHubRelease(
            tagName: "v1.4.0",
            name: "btScreen v1.4.0",
            body: "New features",
            htmlURL: URL(string: "https://github.com/redPeak5421/btScreen/releases/tag/v1.4.0")!,
            assets: [
                GitHubReleaseAsset(
                    id: 1,
                    name: "SHA256SUMS.txt",
                    size: 256,
                    browserDownloadURL: URL(string: "https://example.com/SHA256SUMS.txt")!
                ),
                GitHubReleaseAsset(
                    id: 2,
                    name: "btScreen-1.4.0.dSYM.zip",
                    size: 4096,
                    browserDownloadURL: URL(string: "https://example.com/dsym.zip")!
                ),
                GitHubReleaseAsset(
                    id: 3,
                    name: "btScreen-1.4.0-macOS-Universal.dmg",
                    size: 2_000_000,
                    browserDownloadURL: URL(string: "https://example.com/app.dmg")!
                ),
                GitHubReleaseAsset(
                    id: 4,
                    name: "btScreen-1.4.0-macOS-Universal.zip",
                    size: 1_800_000,
                    browserDownloadURL: URL(string: "https://example.com/app.zip")!
                )
            ]
        )

        #expect(release.checksumAsset?.name == "SHA256SUMS.txt")
        let selectedArm = release.preferredInstallAsset(forArchitecture: "arm64")
        #expect(selectedArm?.name == "btScreen-1.4.0-macOS-Universal.zip")
        #expect(selectedArm?.kind == .appZip)
    }

    // MARK: - 4. GitHub API Check Logic (Update Available, Up-To-Date, Empty Releases 404 Fallback)

    @Test("GitHubReleaseUpdater detects newer release, recognizes up-to-date, and handles 0-release repo gracefully")
    func checkForUpdatesScenarios() async throws {
        let mockHTTP = MockUpdateHTTPClient()
        let repo = "redPeak5421/btScreen"

        let releaseJSON = """
        {
          "tag_name": "v1.4.0",
          "name": "btScreen v1.4.0",
          "body": "- 新增 GitHub Releases 自动升级\\n- 修复多屏体验",
          "html_url": "https://github.com/redPeak5421/btScreen/releases/tag/v1.4.0",
          "draft": false,
          "prerelease": false,
          "published_at": "2026-12-01T10:00:00Z",
          "assets": [
            {
              "id": 101,
              "name": "btScreen-1.4.0-macOS-Universal.zip",
              "content_type": "application/zip",
              "size": 2097152,
              "browser_download_url": "https://github.com/redPeak5421/btScreen/releases/download/v1.4.0/btScreen-1.4.0-macOS-Universal.zip"
            }
          ]
        }
        """
        mockHTTP.registerJSON(url: "https://api.github.com/repos/\(repo)/releases/latest", json: releaseJSON)

        let updater = GitHubReleaseUpdater(httpClient: mockHTTP, architecture: "arm64")

        // 1. Current v1.3.0 < remote v1.4.0 -> updateAvailable
        let newerOutcome = try await updater.checkForUpdates(repository: repo, currentVersionString: "1.3.0")
        guard case .updateAvailable(let candidate) = newerOutcome else {
            Issue.record("Expected .updateAvailable for 1.3.0 -> 1.4.0, got \(newerOutcome)")
            return
        }
        #expect(candidate.version == SemanticVersion(major: 1, minor: 4, patch: 0))
        #expect(candidate.primaryAsset?.name == "btScreen-1.4.0-macOS-Universal.zip")
        #expect(candidate.formattedAssetSize == "2.0 MB")

        // 2. Current v1.4.0 == remote v1.4.0 -> upToDate
        let equalOutcome = try await updater.checkForUpdates(repository: repo, currentVersionString: "1.4.0")
        #expect(equalOutcome == .upToDate(currentVersion: SemanticVersion(major: 1, minor: 4, patch: 0), note: nil))

        // 3. Repo exists but has 0 published releases yet (/releases/latest -> 404, /releases?per_page=5 -> [])
        let emptyRepo = "redPeak5421/emptyRepo"
        mockHTTP.registerJSON(
            url: "https://api.github.com/repos/\(emptyRepo)/releases/latest",
            statusCode: 404,
            json: "{\"message\":\"Not Found\"}"
        )
        mockHTTP.registerJSON(
            url: "https://api.github.com/repos/\(emptyRepo)/releases?per_page=5",
            statusCode: 200,
            json: "[]"
        )
        let zeroReleasesOutcome = try await updater.checkForUpdates(repository: emptyRepo, currentVersionString: "1.3.0")
        if case .upToDate(let cur, let note) = zeroReleasesOutcome {
            #expect(cur == SemanticVersion(major: 1, minor: 3, patch: 0))
            #expect(note != nil)
        } else {
            Issue.record("Expected graceful .upToDate when repo has 0 releases, got \(zeroReleasesOutcome)")
        }
    }

    // MARK: - 5. End-to-End Download, SHA-256 Verification, Bundle Codesign & Atomic Swap Script

    @Test("GitHubReleaseUpdater verifies SHA-256 & ad-hoc codesign, rejects tampered hash, and executes atomic swap")
    func downloadVerifyAndAtomicSwapEndToEnd() async throws {
        let fm = FileManager.default
        let workRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("btscreen-updater-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workRoot) }

        // Build a genuine minimal signed `btScreen.app` v1.4.0 inside workRoot
        let builtAppURL = try Self.createMinimalSignedAppBundle(
            in: workRoot.appendingPathComponent("source", isDirectory: true),
            bundleID: "com.btscreen.app",
            version: "1.4.0"
        )

        let zipURL = workRoot.appendingPathComponent("btScreen-1.4.0-macOS-Universal.zip")
        try Self.runProcess("/usr/bin/ditto", arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", builtAppURL.path, zipURL.path])
        let zipData = try Data(contentsOf: zipURL)
        let zipSHA256 = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()

        let downloadEndpoint = "https://objects.githubusercontent.com/btScreen-1.4.0-macOS-Universal.zip"
        let checksumEndpoint = "https://objects.githubusercontent.com/SHA256SUMS.txt"

        let mockHTTP = MockUpdateHTTPClient()
        mockHTTP.registerBinary(url: downloadEndpoint, data: zipData)
        mockHTTP.registerJSON(
            url: checksumEndpoint,
            json: "\(zipSHA256)  btScreen-1.4.0-macOS-Universal.zip\n"
        )

        let candidate = ReleaseUpdateCandidate(
            version: SemanticVersion(major: 1, minor: 4, patch: 0),
            tagName: "v1.4.0",
            title: "btScreen v1.4.0",
            releaseNotes: "Signed release archive test",
            htmlURL: URL(string: "https://github.com/redPeak5421/btScreen/releases/tag/v1.4.0")!,
            publishedAt: Date(),
            isPrerelease: false,
            primaryAsset: GitHubReleaseAsset(
                id: 1,
                name: "btScreen-1.4.0-macOS-Universal.zip",
                size: Int64(zipData.count),
                browserDownloadURL: URL(string: downloadEndpoint)!
            ),
            checksumAsset: GitHubReleaseAsset(
                id: 2,
                name: "SHA256SUMS.txt",
                size: 96,
                browserDownloadURL: URL(string: checksumEndpoint)!
            )
        )

        let updater = GitHubReleaseUpdater(httpClient: mockHTTP, expectedBundleIdentifier: "com.btscreen.app")

        // 1. Valid SHA-256 + valid codesign -> succeeds and extracts playable .app
        let artifact = try await updater.downloadAndPrepare(
            candidate: candidate,
            currentVersion: "1.3.0",
            onProgress: { _, _ in }
        )
        #expect(artifact.verifiedSHA256 == zipSHA256)

        guard case .appBundle(let stagedAppURL, let stagingRootURL) = artifact.payload else {
            Issue.record("Expected .appBundle payload")
            return
        }
        #expect(fm.fileExists(atPath: stagedAppURL.appendingPathComponent("Contents/MacOS/btScreen").path))

        // 2. Test the POSIX atomic swap shell script against a mock old v1.3.0 installation (excluding `/usr/bin/open`)
        let installDir = workRoot.appendingPathComponent("Applications", isDirectory: true)
        let targetAppURL = try Self.createMinimalSignedAppBundle(
            in: installDir,
            bundleID: "com.btscreen.app",
            version: "1.3.0"
        )
        let rawScript = GitHubReleaseUpdater.makeAtomicSwapShellScript()
            .replacingOccurrences(of: "/usr/bin/open \"$TARGET_APP\"", with: "true")
        let scriptURL = workRoot.appendingPathComponent("test_swap.sh")
        try rawScript.write(to: scriptURL, atomically: true, encoding: .utf8)

        // Pass non-existent PID 999999 so loop finishes immediately and performs swap
        try Self.runProcess(
            "/bin/sh",
            arguments: [scriptURL.path, "999999", stagedAppURL.path, targetAppURL.path, stagingRootURL.path]
        )

        let swappedPlistData = try Data(contentsOf: targetAppURL.appendingPathComponent("Contents/Info.plist"))
        let swappedPlist = try #require(
            PropertyListSerialization.propertyList(from: swappedPlistData, format: nil) as? [String: Any]
        )
        #expect(swappedPlist["CFBundleShortVersionString"] as? String == "1.4.0")
        #expect(!fm.fileExists(atPath: stagingRootURL.path), "Staging root must be cleaned up after swap")

        // 3. Tampered SHA256SUMS.txt MUST throw checksumMismatch
        let wrongHash = String(repeating: "f0", count: 32)
        mockHTTP.registerJSON(
            url: checksumEndpoint,
            json: "\(wrongHash)  btScreen-1.4.0-macOS-Universal.zip\n"
        )

        await #expect(throws: GitHubUpdateError.checksumMismatch(expected: wrongHash, actual: zipSHA256)) {
            _ = try await updater.downloadAndPrepare(
                candidate: candidate,
                currentVersion: "1.3.0",
                onProgress: { _, _ in }
            )
        }
    }

    // MARK: - Test Helpers

    private static func createMinimalSignedAppBundle(
        in directory: URL,
        bundleID: String,
        version: String
    ) throws -> URL {
        let fm = FileManager.default
        let appURL = directory.appendingPathComponent("btScreen.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        let execURL = macOSDir.appendingPathComponent("btScreen", isDirectory: false)
        try "#!/bin/sh\nexit 0\n".write(to: execURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: execURL.path)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleName": "btScreen",
            "CFBundleDisplayName": "btScreen",
            "CFBundleExecutable": "btScreen",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "4"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: appURL.appendingPathComponent("Contents/Info.plist"), options: .atomic)

        try runProcess("/usr/bin/codesign", arguments: ["--force", "--deep", "--sign", "-", "--identifier", bundleID, appURL.path])
        return appURL
    }

    private static func runProcess(_ executablePath: String, arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
    }
}
