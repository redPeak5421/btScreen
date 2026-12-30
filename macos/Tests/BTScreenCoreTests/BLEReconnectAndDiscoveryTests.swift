import Foundation
import Testing
import BTScreenCore
import BTScreenBluetooth

@Suite("BLE Reconnect, Cache Invalidation & Ghost Subscriber Tests")
struct BLEReconnectAndDiscoveryTests {

    private static let descriptorSchemaKey = "com.btscreen.hidDescriptor.v5.centrals"
    private static let descriptorBootIDKey = "com.btscreen.hidDescriptor.v5.bootID"
    private static let peerIdentityKey = "com.btscreen.blePeerIdentity.v1"

    // MARK: - 1. Boot-session descriptor cache invalidation

    @Test("invalidateDescriptorCacheIfRebooted clears stale centrals when boot ID changes and preserves them on same boot ID")
    func invalidateDescriptorCacheIfRebootedBehavior() throws {
        let suiteName = "com.btscreen.tests.bootInvalidation.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let peerA = UUID().uuidString
        let peerB = UUID().uuidString

        // Seed stale descriptor cache from a previous boot session
        defaults.set([peerA, peerB], forKey: Self.descriptorSchemaKey)
        defaults.set("1700000001", forKey: Self.descriptorBootIDKey)

        // Boot ID changed -> must clear stale descriptor cache and persist new boot ID
        let invalidated = BLEHIDPeripheralTransport.invalidateDescriptorCacheIfRebooted(
            defaults: defaults,
            currentBootID: "1700099999"
        )
        #expect(invalidated == true)
        #expect(defaults.stringArray(forKey: Self.descriptorSchemaKey) == nil)
        #expect(defaults.string(forKey: Self.descriptorBootIDKey) == "1700099999")

        // Peer A reads descriptor during the new boot session
        defaults.set([peerA], forKey: Self.descriptorSchemaKey)

        // Same boot ID -> must preserve descriptor cache and return false
        let invalidatedAgain = BLEHIDPeripheralTransport.invalidateDescriptorCacheIfRebooted(
            defaults: defaults,
            currentBootID: "1700099999"
        )
        #expect(invalidatedAgain == false)
        #expect(defaults.stringArray(forKey: Self.descriptorSchemaKey) == [peerA])

        // Verify live currentSystemBootIdentifier() returns a non-empty identifier
        let liveBootID = BLEHIDPeripheralTransport.currentSystemBootIdentifier()
        #expect(!liveBootID.isEmpty)
    }

    // MARK: - 2. Cached peer metadata purge on forgetPeer

    @Test("purgeCachedPeerMetadata removes target UUID case-insensitively from both caches while keeping other peers intact")
    func purgeCachedPeerMetadataCaseInsensitiveIsolation() throws {
        let suiteName = "com.btscreen.tests.purgeMetadata.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let targetUUID = try #require(UUID(uuidString: "11111111-2222-3333-4444-55555555AAAA"))
        let keepUUID = try #require(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEE9999"))

        // Store target in lowercase to verify case-insensitive cleanup
        defaults.set([targetUUID.uuidString.lowercased(), keepUUID.uuidString], forKey: Self.descriptorSchemaKey)

        let identityPayload: [String: Any] = [
            targetUUID.uuidString.lowercased(): [
                "targetOS": "ios",
                "formFactor": "iphone",
                "displayName": "My Phone",
                "updatedAt": 1700000000.0
            ],
            keepUUID.uuidString: [
                "targetOS": "windows",
                "formFactor": "windowsLaptop16",
                "displayName": "Work PC",
                "updatedAt": 1700000100.0
            ]
        ]
        let encoded = try JSONSerialization.data(withJSONObject: identityPayload)
        defaults.set(encoded, forKey: Self.peerIdentityKey)

        BLEHIDPeripheralTransport.purgeCachedPeerMetadata(for: targetUUID, defaults: defaults)

        // Descriptor cache must keep only keepUUID
        let remainingDescriptors = defaults.stringArray(forKey: Self.descriptorSchemaKey) ?? []
        #expect(remainingDescriptors == [keepUUID.uuidString])

        // Peer identity cache must remove targetUUID and keep keepUUID untouched
        let updatedData = try #require(defaults.data(forKey: Self.peerIdentityKey))
        let updatedDict = try #require(try JSONSerialization.jsonObject(with: updatedData) as? [String: Any])
        #expect(updatedDict.count == 1)
        #expect(updatedDict[targetUUID.uuidString.lowercased()] == nil)
        #expect(updatedDict[targetUUID.uuidString] == nil)
        let keptEntry = try #require(updatedDict[keepUUID.uuidString] as? [String: Any])
        #expect(keptEntry["displayName"] as? String == "Work PC")
        #expect(keptEntry["targetOS"] as? String == "windows")
    }

    // MARK: - 3. Valid BLE peer UUID extraction

    @Test("extractValidBLEPeerUUIDs deduplicates case-insensitively, skips non-UUID/LAN IDs, excludes active peers, and preserves order")
    func extractValidBLEPeerUUIDsFilteringAndOrder() throws {
        let uuidA = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000A1"))
        let uuidB = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000B2"))
        let uuidC = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000C3"))
        let activeUUID = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000DD"))

        let inputIDs = [
            "lan:192.168.1.42",
            "",
            "  ",
            activeUUID.uuidString,
            uuidB.uuidString.lowercased(),
            "not-a-uuid",
            "  \(uuidA.uuidString)  ",
            uuidB.uuidString.uppercased(), // duplicate of uuidB in different case
            activeUUID.uuidString.lowercased(), // duplicate of active peer
            uuidC.uuidString,
            "192.168.0.10:9876"
        ]

        let extracted = BLEHIDPeripheralTransport.extractValidBLEPeerUUIDs(
            from: inputIDs,
            excluding: [activeUUID]
        )

        #expect(extracted == [uuidB, uuidA, uuidC])
    }

    // MARK: - 4. Ghost subscriber detection & grace window

    @Test("computeStaleSubscriberUUIDs evicts ghost subscribers past grace window while protecting recent and live peers")
    func computeStaleSubscriberUUIDsEvictionAndGracePeriod() throws {
        let liveReportPeer = UUID()
        let liveBootPeer = UUID()
        let staleReportPeer = UUID()
        let staleBootMousePeer = UUID()
        let staleBootKeyboardPeer = UUID()
        let graceWindowPeer = UUID()
        let missingTimestampPeer = UUID()

        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let stale = BLEHIDPeripheralTransport.computeStaleSubscriberUUIDs(
            trackedReportSubscribers: [
                liveReportPeer: [1, 2],
                staleReportPeer: [2],
                graceWindowPeer: [1],
                missingTimestampPeer: [3]
            ],
            trackedBootMouse: [liveBootPeer, staleBootMousePeer],
            trackedBootKeyboard: [staleBootKeyboardPeer],
            liveSubscribedCentralIDs: [liveReportPeer, liveBootPeer],
            connectedAt: [
                liveReportPeer: now.addingTimeInterval(-60.0),
                liveBootPeer: now.addingTimeInterval(-60.0),
                staleReportPeer: now.addingTimeInterval(-1.0),       // exactly at 1.0s threshold -> stale
                staleBootMousePeer: now.addingTimeInterval(-15.0),   // well past grace -> stale
                staleBootKeyboardPeer: now.addingTimeInterval(-2.5), // past grace -> stale
                graceWindowPeer: now.addingTimeInterval(-0.6)        // inside 1.0s grace -> protected
                // missingTimestampPeer omitted -> defaults to .distantPast -> stale
            ],
            now: now,
            graceInterval: 1.0
        )

        #expect(stale == Set([
            staleReportPeer,
            staleBootMousePeer,
            staleBootKeyboardPeer,
            missingTimestampPeer
        ]))
        #expect(!stale.contains(liveReportPeer))
        #expect(!stale.contains(liveBootPeer))
        #expect(!stale.contains(graceWindowPeer))
    }
}
