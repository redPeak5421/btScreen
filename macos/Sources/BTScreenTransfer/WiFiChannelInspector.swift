import CoreWLAN
import Darwin
import Foundation

// MARK: - Wi-Fi STA Status & Single-Radio Zero-Drop Guard (§3.3.1, V-03)

/// Snapshot of macOS primary Wi-Fi STA association and radio channel characteristics.
///
/// Privacy rule: never reads or stores SSID/BSSID strings; inspects radio association,
/// channel number, frequency band, channel width, and BSD interface name only.
public struct WiFiSTAStatus: Equatable, Sendable {
    public let isAssociated: Bool
    public let channelNumber: Int?
    public let band: String?
    public let channelWidthMHz: Int?
    public let interfaceName: String?

    public init(
        isAssociated: Bool,
        channelNumber: Int? = nil,
        band: String? = nil,
        channelWidthMHz: Int? = nil,
        interfaceName: String? = nil
    ) {
        self.isAssociated = isAssociated
        self.channelNumber = channelNumber
        self.band = band
        self.channelWidthMHz = channelWidthMHz
        self.interfaceName = interfaceName
    }
}

/// Hard invariant decision governing whether macOS may initiate or join a Tier 3 ephemeral
/// Wi-Fi Direct channel without dropping the user's active Wi-Fi STA connection.
public enum SingleRadioGuardDecision: Equatable, Sendable {
    case allowed
    case blockedSingleRadioDropRisk(reason: String)

    /// STRICT INVARIANT (§1.2, §3.3.1):
    /// Whenever macOS is currently associated with a Wi-Fi STA (`localSTA.isAssociated == true`),
    /// joining an external WPA2 Wi-Fi Direct GO via `CWInterface` would disconnect the active STA
    /// and sever internet/VPN connectivity. Therefore Tier 3 MUST ALWAYS be blocked in that state.
    public static func evaluateTier3Upgrade(localSTA: WiFiSTAStatus) -> SingleRadioGuardDecision {
        guard !localSTA.isAssociated else {
            let ifaceLabel = localSTA.interfaceName ?? "Wi-Fi"
            let channelDetail: String
            if let channelNumber = localSTA.channelNumber {
                let bandSuffix = localSTA.band.map { " (\($0))" } ?? ""
                channelDetail = "信道 \(channelNumber)\(bandSuffix)"
            } else {
                channelDetail = "当前无线网络"
            }
            return .blockedSingleRadioDropRisk(
                reason: "macOS 单射频零断网红线拦截：\(ifaceLabel) 正在关联\(channelDetail)，禁止静默切网以免断开外网或企业 VPN。"
            )
        }
        return .allowed
    }
}

/// Safe, nil-tolerant inspector over Apple `CoreWLAN` (`CWWiFiClient`).
public enum WiFiChannelInspector {

    /// Returns the BSD interface name of the primary Wi-Fi interface (e.g. `"en0"`), or `nil`
    /// on headless/wired-only hosts without Wi-Fi hardware.
    public static var wifiInterfaceName: String? {
        CWWiFiClient.shared().interface()?.interfaceName
    }

    /// Queries the current macOS Wi-Fi STA status via `CoreWLAN`.
    /// Nil-safe in headless CI environments without Wi-Fi hardware and does not require
    /// Location Services (never reads SSID/BSSID).
    public static func currentSTAStatus() -> WiFiSTAStatus {
        guard let iface = CWWiFiClient.shared().interface() else {
            return WiFiSTAStatus(
                isAssociated: false,
                channelNumber: nil,
                band: nil,
                channelWidthMHz: nil,
                interfaceName: nil
            )
        }

        let ifName = iface.interfaceName
        let powerOn = iface.powerOn()
        let channel = iface.wlanChannel()
        let mode = iface.interfaceMode()

        let rawChannelNumber = channel?.channelNumber ?? 0
        let channelNumber: Int? = rawChannelNumber > 0 ? rawChannelNumber : nil

        let band: String? = channel.flatMap { Self.bandLabel(for: $0.channelBand) }
        let widthMHz: Int? = channel.flatMap { Self.widthMHz(for: $0.channelWidth) }

        let isAssociated = powerOn && (
            mode == .station
                || (channelNumber != nil && (iface.serviceActive() || iface.rssiValue() != 0 || iface.transmitRate() > 0))
        )

        return WiFiSTAStatus(
            isAssociated: isAssociated,
            channelNumber: isAssociated ? channelNumber : nil,
            band: isAssociated ? band : nil,
            channelWidthMHz: isAssociated ? widthMHz : nil,
            interfaceName: ifName
        )
    }

    /// Evaluates the single-radio zero-drop guard against the live host Wi-Fi interface.
    public static func evaluateTier3UpgradeForCurrentHost() -> SingleRadioGuardDecision {
        SingleRadioGuardDecision.evaluateTier3Upgrade(localSTA: currentSTAStatus())
    }

    private static func bandLabel(for band: CWChannelBand) -> String? {
        switch band {
        case .band2GHz:
            return "2.4ghz"
        case .band5GHz:
            return "5ghz"
        case .band6GHz:
            return "6ghz"
        case .bandUnknown:
            return nil
        @unknown default:
            return nil
        }
    }

    private static func widthMHz(for width: CWChannelWidth) -> Int? {
        switch width {
        case .width20MHz:
            return 20
        case .width40MHz:
            return 40
        case .width80MHz:
            return 80
        case .width160MHz:
            return 160
        case .widthUnknown:
            return nil
        @unknown default:
            return nil
        }
    }
}

// MARK: - Direct Interface Candidate Enumeration (§3.2)

/// Prioritized direct-connect endpoint advertised out-of-band via `0x16 EndpointCandidates`.
public struct DirectInterfaceCandidate: Equatable, Codable, Sendable {
    public static let kindUSBThunderboltLL = "usb_thunderbolt_ll"
    public static let kindWiredLANUnicast = "wired_lan_unicast"
    public static let kindWiFiLANUnicast = "wifi_lan_unicast"

    public let id: String
    public let kind: String
    public let ip: String
    public let port: UInt16
    public let transport: String
    public let scopeInterface: String?
    public let priority: Int
    public let mtu: Int

    public init(
        id: String,
        kind: String,
        ip: String,
        port: UInt16,
        transport: String = "tcp",
        scopeInterface: String? = nil,
        priority: Int,
        mtu: Int = 1500
    ) {
        self.id = id
        self.kind = kind
        self.ip = ip
        self.port = port
        self.transport = transport
        self.scopeInterface = scopeInterface
        self.priority = priority
        self.mtu = mtu
    }
}

/// Raw BSD interface address descriptor used for deterministic candidate classification and unit testing.
public struct RawNetworkInterfaceAddress: Equatable, Sendable {
    public let name: String
    public let ip: String
    public let isIPv6: Bool
    public let isUp: Bool
    public let isRunning: Bool
    public let isLoopback: Bool
    public let isPointToPoint: Bool
    public let mtu: Int

    public init(
        name: String,
        ip: String,
        isIPv6: Bool,
        isUp: Bool = true,
        isRunning: Bool = true,
        isLoopback: Bool = false,
        isPointToPoint: Bool = false,
        mtu: Int = 1500
    ) {
        self.name = name
        self.ip = ip
        self.isIPv6 = isIPv6
        self.isUp = isUp
        self.isRunning = isRunning
        self.isLoopback = isLoopback
        self.isPointToPoint = isPointToPoint
        self.mtu = mtu
    }
}

/// Enumerates and prioritizes direct LAN/USB/Thunderbolt network candidates while strictly
/// excluding VPN tunnels, loopback, private Apple P2P interfaces, and VM virtual switches.
public enum NetworkCandidateEnumerator {

    private static let deniedInterfacePrefixes: [String] = [
        "utun",
        "ipsec",
        "ppp",
        "lo",
        "awdl",
        "llw",
        "vmnet",
        "vmenet",
        "gif",
        "stf",
        "anpi",
        "ap",
        "pktap",
        "iptap"
    ]

    /// Scans live host interfaces via `getifaddrs()` (`AF_INET` + `AF_INET6`, `IFF_UP & IFF_RUNNING`),
    /// filters VPN/virtual/system interfaces, and returns candidates sorted by descending priority.
    public static func enumerateDirectCandidates(
        tcpPort: UInt16,
        wifiInterfaceName: String? = WiFiChannelInspector.wifiInterfaceName
    ) -> [DirectInterfaceCandidate] {
        let rawInterfaces = collectLiveInterfaces()
        return classifyAndSort(
            rawInterfaces: rawInterfaces,
            tcpPort: tcpPort,
            wifiInterfaceName: wifiInterfaceName
        )
    }

    /// Pure deterministic classifier and sorter for direct interface candidates.
    ///
    /// Priority ranking (§3.2):
    /// - `100`: `usb_thunderbolt_ll` (`bridge*` / non-Wi-Fi `en*` `fe80::` with `scopeInterface` or `169.254.x.x`)
    /// - `80`: `wired_lan_unicast` (non-Wi-Fi `en*` / `bridge*` private IPv4 or IPv6 ULA `fc00::/7`)
    /// - `60`: `wifi_lan_unicast` (Wi-Fi `en*` private IPv4 or IPv6 ULA `fc00::/7`)
    public static func classifyAndSort(
        rawInterfaces: [RawNetworkInterfaceAddress],
        tcpPort: UInt16,
        wifiInterfaceName: String?
    ) -> [DirectInterfaceCandidate] {
        let normalizedWiFiName = wifiInterfaceName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        struct RankedCandidate {
            let candidate: DirectInterfaceCandidate
            let isBridge: Bool
            let isIPv6: Bool
            let interfaceName: String
        }

        var ranked: [RankedCandidate] = []
        var seenKeys = Set<String>()
        var idCounters: [String: Int] = [:]

        for raw in rawInterfaces {
            guard raw.isUp, raw.isRunning, !raw.isLoopback else { continue }

            let trimmedName = raw.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { continue }
            let lowerName = trimmedName.lowercased()

            if Self.isDeniedInterfaceName(lowerName) {
                continue
            }

            let isBridge = lowerName.hasPrefix("bridge")
            let isEthernetOrUSB = lowerName.hasPrefix("en")
            guard isBridge || isEthernetOrUSB else {
                continue
            }

            let cleanIP = Self.stripIPv6Zone(from: raw.ip)
            guard !cleanIP.isEmpty else { continue }
            if Self.isLoopbackOrUnspecifiedAddress(cleanIP, isIPv6: raw.isIPv6) {
                continue
            }

            let isWiFi = (normalizedWiFiName != nil && lowerName == normalizedWiFiName)
            let isLinkLocalV6 = raw.isIPv6 && Self.isIPv6LinkLocal(cleanIP)
            let isAPIPAV4 = !raw.isIPv6 && cleanIP.hasPrefix("169.254.")
            let isPrivateV4 = !raw.isIPv6 && Self.isPrivateIPv4(cleanIP)
            let isULAV6 = raw.isIPv6 && Self.isIPv6ULA(cleanIP)

            let kind: String
            let priority: Int
            let scopeInterface: String?

            if !isWiFi && (isLinkLocalV6 || isAPIPAV4) {
                kind = DirectInterfaceCandidate.kindUSBThunderboltLL
                priority = 100
                scopeInterface = isLinkLocalV6 ? trimmedName : nil
            } else if !isWiFi && (isPrivateV4 || isULAV6) {
                kind = DirectInterfaceCandidate.kindWiredLANUnicast
                priority = 80
                scopeInterface = nil
            } else if isWiFi && (isPrivateV4 || isULAV6) {
                kind = DirectInterfaceCandidate.kindWiFiLANUnicast
                priority = 60
                scopeInterface = nil
            } else {
                continue
            }

            let dedupeKey = "\(kind)|\(cleanIP.lowercased())|\(scopeInterface?.lowercased() ?? "")|\(tcpPort)|tcp"
            guard seenKeys.insert(dedupeKey).inserted else { continue }

            let baseID = "cand-\(lowerName)-\(raw.isIPv6 ? "v6" : "v4")"
            let occurrence = idCounters[baseID, default: 0]
            idCounters[baseID] = occurrence + 1
            let candidateID = occurrence == 0 ? baseID : "\(baseID)-\(occurrence)"

            let effectiveMTU = raw.mtu > 0 ? raw.mtu : 1500
            let candidate = DirectInterfaceCandidate(
                id: candidateID,
                kind: kind,
                ip: cleanIP,
                port: tcpPort,
                transport: "tcp",
                scopeInterface: scopeInterface,
                priority: priority,
                mtu: effectiveMTU
            )

            ranked.append(
                RankedCandidate(
                    candidate: candidate,
                    isBridge: isBridge,
                    isIPv6: raw.isIPv6,
                    interfaceName: lowerName
                )
            )
        }

        ranked.sort { lhs, rhs in
            if lhs.candidate.priority != rhs.candidate.priority {
                return lhs.candidate.priority > rhs.candidate.priority
            }
            if lhs.candidate.priority == 100 {
                // Prefer bridge* Thunderbolt Bridge over en*, and fe80:: over 169.254.x.x.
                if lhs.isBridge != rhs.isBridge {
                    return lhs.isBridge && !rhs.isBridge
                }
                if lhs.isIPv6 != rhs.isIPv6 {
                    return lhs.isIPv6 && !rhs.isIPv6
                }
            } else {
                // For private LAN unicast, prefer IPv4 before IPv6 ULA for deterministic tie-breaking.
                if lhs.isIPv6 != rhs.isIPv6 {
                    return !lhs.isIPv6 && rhs.isIPv6
                }
            }
            if lhs.interfaceName != rhs.interfaceName {
                return lhs.interfaceName < rhs.interfaceName
            }
            return lhs.candidate.ip < rhs.candidate.ip
        }

        return ranked.map(\.candidate)
    }

    internal static func collectLiveInterfaces() -> [RawNetworkInterfaceAddress] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(firstAddr) }

        // First pass: capture per-interface MTU from AF_LINK entries.
        var mtuByName: [String: Int] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_LINK),
                  let dataPtr = current.pointee.ifa_data else {
                continue
            }
            let ifName = String(cString: current.pointee.ifa_name)
            let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
            if ifData.ifi_mtu > 0 {
                mtuByName[ifName] = Int(ifData.ifi_mtu)
            }
        }

        // Second pass: collect AF_INET and AF_INET6 interface addresses.
        var results: [RawNetworkInterfaceAddress] = []
        cursor = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr else { continue }
            let family = addr.pointee.sa_family
            guard family == sa_family_t(AF_INET) || family == sa_family_t(AF_INET6) else {
                continue
            }

            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let isPointToPoint = (flags & IFF_POINTOPOINT) != 0

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard status == 0 else { continue }

            let ifName = String(cString: current.pointee.ifa_name)
            let rawIP = String(cString: hostBuffer)
            results.append(
                RawNetworkInterfaceAddress(
                    name: ifName,
                    ip: rawIP,
                    isIPv6: family == sa_family_t(AF_INET6),
                    isUp: isUp,
                    isRunning: isRunning,
                    isLoopback: isLoopback,
                    isPointToPoint: isPointToPoint,
                    mtu: mtuByName[ifName] ?? 1500
                )
            )
        }

        return results
    }

    internal static func isDeniedInterfaceName(_ lowercasedName: String) -> Bool {
        deniedInterfacePrefixes.contains { lowercasedName.hasPrefix($0) }
    }

    internal static func stripIPv6Zone(from ip: String) -> String {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pct = trimmed.firstIndex(of: "%") {
            return String(trimmed[..<pct])
        }
        return trimmed
    }

    internal static func isIPv6LinkLocal(_ cleanIP: String) -> Bool {
        let lower = cleanIP.lowercased()
        guard lower.hasPrefix("fe") && lower.count >= 4 else { return false }
        let thirdIndex = lower.index(lower.startIndex, offsetBy: 2)
        let thirdChar = lower[thirdIndex]
        return thirdChar == "8" || thirdChar == "9" || thirdChar == "a" || thirdChar == "b"
    }

    internal static func isIPv6ULA(_ cleanIP: String) -> Bool {
        let lower = cleanIP.lowercased()
        return lower.hasPrefix("fc") || lower.hasPrefix("fd")
    }

    internal static func isPrivateIPv4(_ cleanIP: String) -> Bool {
        if cleanIP.hasPrefix("10.") || cleanIP.hasPrefix("192.168.") {
            return true
        }
        if cleanIP.hasPrefix("172.") {
            let parts = cleanIP.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }

    private static func isLoopbackOrUnspecifiedAddress(_ cleanIP: String, isIPv6: Bool) -> Bool {
        if isIPv6 {
            let lower = cleanIP.lowercased()
            return lower == "::1" || lower == "::" || lower == "0:0:0:0:0:0:0:1"
        } else {
            return cleanIP.hasPrefix("127.") || cleanIP == "0.0.0.0"
        }
    }
}

// MARK: - V-02 Default Route Invariance Snapshot

/// Captures macOS default IPv4 and IPv6 routing table entries via `/usr/sbin/netstat -rn`
/// for V-02 zero-route-mutation assertions.
public struct NetworkRouteSnapshot: Equatable, Sendable {
    public let defaultIPv4Routes: [String]
    public let defaultIPv6Routes: [String]

    public init(defaultIPv4Routes: [String], defaultIPv6Routes: [String]) {
        self.defaultIPv4Routes = defaultIPv4Routes
        self.defaultIPv6Routes = defaultIPv6Routes
    }

    /// Runs `/usr/sbin/netstat -rn` safely (numeric only, zero DNS lookups) and parses
    /// stable default IPv4 and IPv6 route rows (excluding volatile `Expire` counters).
    public static func capture() -> NetworkRouteSnapshot {
        let netstatPath = "/usr/sbin/netstat"
        guard FileManager.default.isExecutableFile(atPath: netstatPath) else {
            return NetworkRouteSnapshot(defaultIPv4Routes: [], defaultIPv6Routes: [])
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: netstatPath)
        process.arguments = ["-rn"]
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return NetworkRouteSnapshot(defaultIPv4Routes: [], defaultIPv6Routes: [])
        }

        // Drain stdout before waitUntilExit() so large routing tables never deadlock on pipe buffers.
        let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              let output = String(data: outputData, encoding: .utf8) else {
            return NetworkRouteSnapshot(defaultIPv4Routes: [], defaultIPv6Routes: [])
        }

        return parse(netstatOutput: output)
    }

    /// Deterministic parser for macOS `netstat -rn` output.
    public static func parse(netstatOutput: String) -> NetworkRouteSnapshot {
        enum Section {
            case none
            case ipv4
            case ipv6
        }

        var section: Section = .none
        var ipv4Defaults: [String] = []
        var ipv6Defaults: [String] = []

        for rawLine in netstatOutput.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed == "Internet:" {
                section = .ipv4
                continue
            }
            if trimmed == "Internet6:" {
                section = .ipv6
                continue
            }
            if trimmed.hasPrefix("Destination") || trimmed.hasPrefix("Routing tables") {
                continue
            }

            let columns = trimmed.split(whereSeparator: \.isWhitespace)
            guard columns.count >= 4, columns[0] == "default" else {
                continue
            }

            // Capture stable [Destination, Gateway, Flags, Netif], ignoring volatile Expire column.
            let normalizedRow = columns.prefix(4).map(String.init).joined(separator: " ")
            switch section {
            case .ipv4:
                ipv4Defaults.append(normalizedRow)
            case .ipv6:
                ipv6Defaults.append(normalizedRow)
            case .none:
                break
            }
        }

        return NetworkRouteSnapshot(
            defaultIPv4Routes: ipv4Defaults,
            defaultIPv6Routes: ipv6Defaults
        )
    }
}
