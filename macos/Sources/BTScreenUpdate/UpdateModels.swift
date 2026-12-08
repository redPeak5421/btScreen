import Foundation

// MARK: - Application Version & Repository Metadata

public enum BTScreenBuildInfo {
    public static let fallbackShortVersion = "1.4.0-rc.4"
    public static let fallbackBuildNumber = "11"
    public static let defaultBundleIdentifier = "com.btscreen.app"
    public static let defaultGitHubRepository = "redPeak5421/btScreen"
    public static let infoPlistGitHubRepoKey = "BTScreenGitHubRepo"

    public static var currentShortVersion: String {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return fallbackShortVersion
    }

    public static var currentBuildNumber: String {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return fallbackBuildNumber
    }

    public static var configuredGitHubRepository: String {
        if let raw = Bundle.main.object(forInfoDictionaryKey: infoPlistGitHubRepoKey) as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidRepositorySlug(trimmed) { return trimmed }
        }
        return defaultGitHubRepository
    }

    public static var isRunningFromAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    public static func isValidRepositorySlug(_ slug: String) -> Bool {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        return parts.allSatisfy { part in
            !part.isEmpty && part.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }
}

// MARK: - Semantic Version (SemVer 2.0 Compatible)

public struct SemanticVersion: Comparable, Equatable, Hashable, Codable, Sendable, CustomStringConvertible {
    public enum PrereleaseIdentifier: Comparable, Equatable, Hashable, Codable, Sendable {
        case numeric(Int)
        case alphanumeric(String)

        public static func < (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
            switch (lhs, rhs) {
            case (.numeric(let a), .numeric(let b)):
                return a < b
            case (.numeric, .alphanumeric):
                // Per SemVer 2.0.0 §11.4.1: numeric identifiers always have lower precedence than non-numeric.
                return true
            case (.alphanumeric, .numeric):
                return false
            case (.alphanumeric(let a), .alphanumeric(let b)):
                return a < b
            }
        }

        public var rawString: String {
            switch self {
            case .numeric(let n): return String(n)
            case .alphanumeric(let s): return s
            }
        }
    }

    public let major: Int
    public let minor: Int
    public let patch: Int
    public let extraCore: [Int]
    public let prerelease: [PrereleaseIdentifier]

    public init(
        major: Int,
        minor: Int = 0,
        patch: Int = 0,
        extraCore: [Int] = [],
        prerelease: [PrereleaseIdentifier] = []
    ) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.extraCore = extraCore
        self.prerelease = prerelease
    }

    /// Parses tags such as `"v1.3.0"`, `"V1.3.0-beta.2"`, `"1.4"`, or `"2.0.1+20261201"`.
    public init?(parsing rawString: String) {
        var cleaned = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        guard !cleaned.isEmpty else { return nil }

        // Strip optional build metadata (+...)
        if let plusIndex = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIndex])
        }

        let corePart: String
        let prereleasePart: String?
        if let dashIndex = cleaned.firstIndex(of: "-") {
            corePart = String(cleaned[..<dashIndex])
            let afterDash = String(cleaned[cleaned.index(after: dashIndex)...])
            guard !afterDash.isEmpty else { return nil }
            prereleasePart = afterDash
        } else {
            corePart = cleaned
            prereleasePart = nil
        }

        let rawSegments = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard !rawSegments.isEmpty else { return nil }

        var numbers: [Int] = []
        numbers.reserveCapacity(rawSegments.count)
        for seg in rawSegments {
            guard !seg.isEmpty, seg.allSatisfy(\.isWholeNumber), let val = Int(seg), val >= 0 else {
                return nil
            }
            numbers.append(val)
        }

        self.major = numbers[0]
        self.minor = numbers.count > 1 ? numbers[1] : 0
        self.patch = numbers.count > 2 ? numbers[2] : 0
        self.extraCore = numbers.count > 3 ? Array(numbers.dropFirst(3)) : []

        if let prereleasePart {
            let preTokens = prereleasePart.split(separator: ".", omittingEmptySubsequences: false)
            guard !preTokens.isEmpty else { return nil }
            var parsedPre: [PrereleaseIdentifier] = []
            parsedPre.reserveCapacity(preTokens.count)
            for token in preTokens {
                guard !token.isEmpty else { return nil }
                if token.allSatisfy(\.isWholeNumber), let n = Int(token) {
                    parsedPre.append(.numeric(n))
                } else {
                    parsedPre.append(.alphanumeric(String(token)))
                }
            }
            self.prerelease = parsedPre
        } else {
            self.prerelease = []
        }
    }

    public var isPrerelease: Bool {
        !prerelease.isEmpty
    }

    public var description: String {
        var base = "\(major).\(minor).\(patch)"
        for extra in extraCore {
            base += ".\(extra)"
        }
        if !prerelease.isEmpty {
            let pre = prerelease.map(\.rawString).joined(separator: ".")
            base += "-\(pre)"
        }
        return base
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        let maxExtra = max(lhs.extraCore.count, rhs.extraCore.count)
        for idx in 0..<maxExtra {
            let lVal = idx < lhs.extraCore.count ? lhs.extraCore[idx] : 0
            let rVal = idx < rhs.extraCore.count ? rhs.extraCore[idx] : 0
            if lVal != rVal { return lVal < rVal }
        }

        // Normal version has higher precedence than a pre-release version of the same core version.
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let minCount = min(lhs.prerelease.count, rhs.prerelease.count)
        for idx in 0..<minCount {
            if lhs.prerelease[idx] != rhs.prerelease[idx] {
                return lhs.prerelease[idx] < rhs.prerelease[idx]
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

// MARK: - GitHub Releases API Wire Models

public enum ReleaseAssetKind: String, Codable, Equatable, Sendable {
    case appZip
    case diskImage
    case installerPackage
    case checksumFile
    case other

    public var actionButtonLabel: String {
        switch self {
        case .appZip:
            return "立即下载并自动升级"
        case .diskImage:
            return "下载 DMG 安装镜像"
        case .installerPackage:
            return "下载 PKG 安装包"
        case .checksumFile, .other:
            return "前往 GitHub 下载"
        }
    }
}

public struct GitHubReleaseAsset: Codable, Equatable, Identifiable, Sendable {
    public let id: Int64
    public let name: String
    public let contentType: String
    public let size: Int64
    public let browserDownloadURL: URL
    public let digest: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case contentType = "content_type"
        case size
        case browserDownloadURL = "browser_download_url"
        case digest
    }

    public init(
        id: Int64,
        name: String,
        contentType: String = "application/octet-stream",
        size: Int64,
        browserDownloadURL: URL,
        digest: String? = nil
    ) {
        self.id = id
        self.name = name
        self.contentType = contentType
        self.size = size
        self.browserDownloadURL = browserDownloadURL
        self.digest = digest
    }

    public var kind: ReleaseAssetKind {
        let lower = name.lowercased()
        if lower == "sha256sums.txt"
            || lower == "sha256sums"
            || lower.hasSuffix(".sha256")
            || lower.hasSuffix(".sha256.txt")
            || (lower.contains("checksum") && lower.hasSuffix(".txt")) {
            return .checksumFile
        }
        if lower.hasSuffix(".zip") && !lower.hasSuffix(".dsym.zip") {
            return .appZip
        }
        if lower.hasSuffix(".dmg") {
            return .diskImage
        }
        if lower.hasSuffix(".pkg") {
            return .installerPackage
        }
        return .other
    }

    /// Extracts lowercase 64-hex SHA-256 string if GitHub provided `digest: "sha256:<hex>"`.
    public var inlineSHA256Hex: String? {
        guard let digest else { return nil }
        let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefix = "sha256:"
        guard trimmed.hasPrefix(prefix) else { return nil }
        let hex = String(trimmed.dropFirst(prefix.count))
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }
}

public struct GitHubRelease: Codable, Equatable, Sendable {
    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlURL: URL
    public let draft: Bool
    public let prerelease: Bool
    public let publishedAt: Date?
    public let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case draft
        case prerelease
        case publishedAt = "published_at"
        case assets
    }

    public init(
        tagName: String,
        name: String? = nil,
        body: String? = nil,
        htmlURL: URL,
        draft: Bool = false,
        prerelease: Bool = false,
        publishedAt: Date? = nil,
        assets: [GitHubReleaseAsset] = []
    ) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.htmlURL = htmlURL
        self.draft = draft
        self.prerelease = prerelease
        self.publishedAt = publishedAt
        self.assets = assets
    }

    public var parsedVersion: SemanticVersion? {
        if let v = SemanticVersion(parsing: tagName) {
            return v
        }
        if let name, let v = SemanticVersion(parsing: name) {
            return v
        }
        return nil
    }

    /// Selects the best macOS installation asset for `architecture` (`"arm64"` or `"x86_64"`),
    /// prioritizing `.zip` (for seamless in-place self-upgrade), followed by `.dmg` and `.pkg`.
    public func preferredInstallAsset(forArchitecture architecture: String = Self.currentArchitecture) -> GitHubReleaseAsset? {
        let archLower = architecture.lowercased()
        let foreignArchTokens: [String] = (archLower == "arm64")
            ? ["x86_64", "intel-only", "win", "linux", ".exe", ".deb", ".rpm", ".appimage"]
            : ["arm64-only", "aarch64-only", "apple-silicon-only", "win", "linux", ".exe", ".deb", ".rpm", ".appimage"]

        let installables = assets.filter { asset in
            switch asset.kind {
            case .appZip, .diskImage, .installerPackage:
                return true
            case .checksumFile, .other:
                return false
            }
        }
        guard !installables.isEmpty else { return nil }

        func score(_ asset: GitHubReleaseAsset) -> Int {
            let lower = asset.name.lowercased()
            // Reject explicitly foreign OS / foreign-only CPU artifacts
            for bad in foreignArchTokens where lower.contains(bad) {
                if bad == "x86_64" && lower.contains("universal") { continue }
                if bad == "x86_64" && lower.contains("arm64") { continue }
                return -1_000
            }

            var total = 0
            switch asset.kind {
            case .appZip:
                total += 300
            case .diskImage:
                total += 200
            case .installerPackage:
                total += 100
            case .checksumFile, .other:
                return -1_000
            }

            if lower.contains("btscreen") { total += 40 }
            if lower.contains("universal") { total += 30 }
            if lower.contains("macos") || lower.contains("darwin") { total += 20 }
            if archLower == "arm64" && (lower.contains("arm64") || lower.contains("aarch64")) {
                total += 25
            } else if archLower == "x86_64" && (lower.contains("x86_64") || lower.contains("intel")) {
                total += 25
            }
            return total
        }

        return installables
            .map { (asset: $0, points: score($0)) }
            .filter { $0.points > 0 }
            .max(by: { $0.points < $1.points })?
            .asset
    }

    public var checksumAsset: GitHubReleaseAsset? {
        assets.first { $0.kind == .checksumFile }
    }

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "universal"
        #endif
    }
}

// MARK: - SHA256SUMS.txt Parser

public enum SHA256ChecksumManifest {
    /// Parses standard `shasum -a 256` (`<hex>  <filename>`) and BSD (`SHA256 (<filename>) = <hex>`) manifests.
    public static func parse(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n")

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }

            // BSD style: SHA256 (btScreen-1.3.0-macOS-Universal.zip) = 012345...
            if line.uppercased().hasPrefix("SHA256"),
               let openParen = line.firstIndex(of: "("),
               let closeParen = line.lastIndex(of: ")"),
               openParen < closeParen,
               let eqIndex = line[closeParen...].firstIndex(of: "=") {
                let file = line[line.index(after: openParen)..<closeParen].trimmingCharacters(in: .whitespaces)
                let hash = line[line.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces).lowercased()
                if !file.isEmpty, hash.count == 64, hash.allSatisfy(\.isHexDigit) {
                    map[(file as NSString).lastPathComponent] = hash
                }
                continue
            }

            // GNU / shasum style: <64-hex>  <filename> or <64-hex> *<filename>
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).trimmingCharacters(in: .whitespaces).lowercased()
            var filename = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if filename.hasPrefix("*") {
                filename.removeFirst()
            }
            guard hash.count == 64, hash.allSatisfy(\.isHexDigit), !filename.isEmpty else { continue }
            map[(filename as NSString).lastPathComponent] = hash
        }
        return map
    }
}

// MARK: - UI-Facing Update Candidate & Lifecycle State

public struct ReleaseUpdateCandidate: Equatable, Sendable {
    public let version: SemanticVersion
    public let tagName: String
    public let title: String
    public let releaseNotes: String
    public let htmlURL: URL
    public let publishedAt: Date?
    public let isPrerelease: Bool
    public let primaryAsset: GitHubReleaseAsset?
    public let checksumAsset: GitHubReleaseAsset?

    public init(
        version: SemanticVersion,
        tagName: String,
        title: String,
        releaseNotes: String,
        htmlURL: URL,
        publishedAt: Date?,
        isPrerelease: Bool,
        primaryAsset: GitHubReleaseAsset?,
        checksumAsset: GitHubReleaseAsset?
    ) {
        self.version = version
        self.tagName = tagName
        self.title = title
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.isPrerelease = isPrerelease
        self.primaryAsset = primaryAsset
        self.checksumAsset = checksumAsset
    }

    public var formattedAssetSize: String? {
        guard let bytes = primaryAsset?.size, bytes > 0 else { return nil }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1.0 {
            return String(format: "%.1f MB", mb)
        }
        return String(format: "%.0f KB", max(1.0, Double(bytes) / 1024.0))
    }
}

public struct PreparedUpdateArtifact: Equatable, Sendable {
    public enum Payload: Equatable, Sendable {
        case appBundle(appURL: URL, stagingRootURL: URL)
        case installerPackage(fileURL: URL, kind: ReleaseAssetKind, stagingRootURL: URL)
    }

    public let candidate: ReleaseUpdateCandidate
    public let payload: Payload
    public let verifiedSHA256: String?

    public init(candidate: ReleaseUpdateCandidate, payload: Payload, verifiedSHA256: String?) {
        self.candidate = candidate
        self.payload = payload
        self.verifiedSHA256 = verifiedSHA256
    }
}

public enum SoftwareUpdateStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String, checkedAt: Date, note: String? = nil)
    case updateAvailable(ReleaseUpdateCandidate)
    case downloading(candidate: ReleaseUpdateCandidate, bytesReceived: Int64, totalBytes: Int64)
    case verifying(candidate: ReleaseUpdateCandidate)
    case readyToInstall(PreparedUpdateArtifact)
    case installing(version: String)
    case failed(message: String)

    public var availableCandidate: ReleaseUpdateCandidate? {
        switch self {
        case .updateAvailable(let c), .downloading(let c, _, _), .verifying(let c):
            return c
        case .readyToInstall(let artifact):
            return artifact.candidate
        default:
            return nil
        }
    }

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }
}
