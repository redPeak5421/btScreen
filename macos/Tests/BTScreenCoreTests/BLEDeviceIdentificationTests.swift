import Foundation
import Testing
import BTScreenCore
import BTScreenBluetooth

@Suite("BLE Peer OS Auto-Detection, Alias Healing & Identity Persistence Tests")
struct BLEDeviceIdentificationTests {

    // MARK: - 1. Contracts & Codable Backward Compatibility

    @Test("ConnectedHIDPeer and SavedDeviceRecord preserve backward-compatible defaults and JSON decoding")
    func contractAndSettingsBackwardCompatibility() throws {
        let defaultPeer = ConnectedHIDPeer(id: "00000000-0000-0000-0000-00000000A4DB")
        #expect(defaultPeer.hasResolvedOS == false)
        #expect(defaultPeer.detectedFormFactor == nil)
        #expect(defaultPeer.targetOS == .ios)
        #expect(defaultPeer.shortCode == "A4DB")

        let resolvedWinPeer = ConnectedHIDPeer(
            id: "00000000-0000-0000-0000-00000000A4DB",
            mouseSubscribed: true,
            keyboardSubscribed: true,
            targetOS: .windows,
            displayName: "DESKTOP-A4DB",
            hasResolvedOS: true,
            detectedFormFactor: .windowsLaptop16
        )
        #expect(resolvedWinPeer.hasResolvedOS == true)
        #expect(resolvedWinPeer.detectedFormFactor == .windowsLaptop16)
        #expect(resolvedWinPeer.targetOS == .windows)
        #expect(resolvedWinPeer.displayName == "DESKTOP-A4DB")

        // Legacy SavedDeviceRecord JSON without userOverrodeTargetOS must decode cleanly as false
        let legacyJSON = """
        {
            "id": "00000000-0000-0000-0000-00000000A4DB",
            "alias": "iPhone 2 (A4DB)",
            "syncEnabled": true,
            "lastConnectedAt": 0,
            "placement": {
                "anchorID": "mac",
                "edge": "left",
                "offsetRatio": 0.5,
                "preset": "windowsLaptop16",
                "isLandscape": true,
                "targetOS": "windows"
            }
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(SavedDeviceRecord.self, from: legacyJSON)
        #expect(decoded.userOverrodeTargetOS == false)
        #expect(decoded.alias == "iPhone 2 (A4DB)")
        #expect(decoded.placement.targetOS == .windows)

        var mutated = decoded
        mutated.userOverrodeTargetOS = true
        let roundTripped = try JSONDecoder().decode(
            SavedDeviceRecord.self,
            from: try JSONEncoder().encode(mutated)
        )
        #expect(roundTripped.userOverrodeTargetOS == true)

        // Headless BLEHIDPeripheralTransport init must not touch CoreBluetooth daemon
        let transport = BLEHIDPeripheralTransport(deviceName: "btScreen Test")
        #expect(transport.connectedPeers.isEmpty)
        #expect(transport.state == .idle)
    }

    // MARK: - 2. BLEPeerClassifier Positive & Neutral Cases

    @Test("BLEPeerClassifier detects iPhone via ANCS and AMS services")
    func classifierDetectsIPhoneViaANCSAndAMS() {
        let ancs = BLEPeerClassifier.classify(
            peripheralName: "iPhone 17 Pro",
            serviceUUIDs: [BLEPeerClassifier.ancsServiceUUID, "180A"],
            didCompleteServiceDiscovery: true
        )
        #expect(ancs.targetOS == .ios)
        #expect(ancs.formFactor == .iphone)
        #expect(ancs.cleanDisplayName == "iPhone 17 Pro")
        #expect(ancs.isConfident == true)

        let ams = BLEPeerClassifier.classify(
            peripheralName: "iPhone",
            serviceUUIDs: [BLEPeerClassifier.amsServiceUUID.lowercased()],
            didCompleteServiceDiscovery: true
        )
        #expect(ams.targetOS == .ios)
        #expect(ams.formFactor == .iphone)
        #expect(ams.cleanDisplayName == nil) // bare generic "iPhone" sanitized so shortCode disambiguation is kept
        #expect(ams.isConfident == true)
    }

    @Test("BLEPeerClassifier detects Apple iPad from DIS modelNumber iPad16,3")
    func classifierDetectsIPadModelNumber() {
        let result = BLEPeerClassifier.classify(
            peripheralName: nil,
            manufacturer: "Apple Inc.",
            modelNumber: "iPad16,3",
            serviceUUIDs: [BLEPeerClassifier.ancsServiceUUID],
            didCompleteServiceDiscovery: true
        )
        #expect(result.targetOS == .ios)
        #expect(result.formFactor == .ipad)
        #expect(result.cleanDisplayName == nil)
        #expect(result.isConfident == true)
    }

    @Test("BLEPeerClassifier detects Windows PC via GAP Appearance Computer category (0x0080...0x008F)", arguments: [
        UInt16(0x0080),
        UInt16(0x0081),
        UInt16(0x0083),
        UInt16(0x008F)
    ])
    func classifierDetectsWindowsViaGAPAppearance(appearance: UInt16) {
        let result = BLEPeerClassifier.classify(
            peripheralName: nil,
            gapAppearance: appearance,
            serviceUUIDs: [],
            didCompleteServiceDiscovery: false
        )
        #expect(result.targetOS == .windows)
        #expect(result.formFactor == .windowsLaptop16)
        #expect(result.isConfident == true)
    }

    @Test("BLEPeerClassifier detects Windows PC via hostname patterns and bonded computer list", arguments: [
        "DESKTOP-A4DB",
        "LAPTOP-9981",
        "WIN-OFFICE01",
        "Surface Laptop 6",
        "CHENG-PC",
        "Dev-Workstation"
    ])
    func classifierDetectsWindowsHostnamePatterns(hostname: String) {
        let result = BLEPeerClassifier.classify(
            peripheralName: hostname,
            serviceUUIDs: [],
            didCompleteServiceDiscovery: false
        )
        #expect(result.targetOS == .windows)
        #expect(result.formFactor == .windowsLaptop16)
        #expect(result.cleanDisplayName == hostname)
        #expect(result.isConfident == true)
    }

    @Test("BLEPeerClassifier cross-checks bonded IOBluetooth computer and phone names")
    func classifierCrossChecksBondedDeviceClasses() {
        let bondedPC = BLEPeerClassifier.classify(
            peripheralName: "StudioRig",
            bondedComputerNames: ["StudioRig"]
        )
        #expect(bondedPC.targetOS == .windows)
        #expect(bondedPC.formFactor == .windowsLaptop16)
        #expect(bondedPC.cleanDisplayName == "StudioRig")
        #expect(bondedPC.isConfident == true)

        let bondedPhone = BLEPeerClassifier.classify(
            peripheralName: "PocketPhone",
            bondedPhoneNames: ["PocketPhone"]
        )
        #expect(bondedPhone.targetOS == .ios)
        #expect(bondedPhone.formFactor == .iphone)
        #expect(bondedPhone.cleanDisplayName == "PocketPhone")
        #expect(bondedPhone.isConfident == true)
    }

    @Test("BLEPeerClassifier detects Windows when GATT service discovery completes without ANCS/AMS")
    func classifierDetectsWindowsOnNoANCSGATTCompletion() {
        let result = BLEPeerClassifier.classify(
            peripheralName: "ThinkPad X1",
            serviceUUIDs: ["1800", "180A"],
            didCompleteServiceDiscovery: true
        )
        #expect(result.targetOS == .windows)
        #expect(result.formFactor == .windowsLaptop16)
        #expect(result.cleanDisplayName == "ThinkPad X1")
        #expect(result.isConfident == true)
    }

    @Test("BLEPeerClassifier detects Windows on early keyboard LED write unless Apple iOS signal is present")
    func classifierDetectsWindowsOnEarlyLEDWrite() {
        let windowsLED = BLEPeerClassifier.classify(
            receivedEarlyKeyboardLEDWrite: true
        )
        #expect(windowsLED.targetOS == .windows)
        #expect(windowsLED.formFactor == .windowsLaptop16)
        #expect(windowsLED.isConfident == true)

        // Apple ANCS still takes precedence if both signals somehow appear
        let appleWins = BLEPeerClassifier.classify(
            serviceUUIDs: [BLEPeerClassifier.ancsServiceUUID],
            receivedEarlyKeyboardLEDWrite: true
        )
        #expect(appleWins.targetOS == .ios)
        #expect(appleWins.formFactor == .iphone)
        #expect(appleWins.isConfident == true)
    }

    @Test("BLEPeerClassifier returns non-confident neutral result when evidence is ambiguous")
    func classifierAmbiguousNeutralInput() {
        let neutral = BLEPeerClassifier.classify(
            peripheralName: "  \0 ",
            manufacturer: nil,
            modelNumber: nil,
            gapAppearance: nil,
            serviceUUIDs: [],
            didCompleteServiceDiscovery: false,
            receivedEarlyKeyboardLEDWrite: false
        )
        #expect(neutral.isConfident == false)
        #expect(neutral.formFactor == nil)
        #expect(neutral.cleanDisplayName == nil)

        // Raw MAC address or placeholder name should be cleaned to nil while staying non-confident
        let macOnly = BLEPeerClassifier.classify(peripheralName: "AA:BB:CC:DD:EE:FF")
        #expect(macOnly.isConfident == false)
        #expect(macOnly.cleanDisplayName == nil)
    }

    // MARK: - 3. Auto-Generated Alias Matching & Consistency Healing

    @Test("isAutoGeneratedDeviceAlias matches auto-generated names and rejects custom aliases", arguments: [
        ("iPhone 2 (A4DB)", true),
        ("iPhone (A4DB)", true),
        ("iPad 1 (0F12)", true),
        ("Windows (A4DB)", true),
        ("Windows 3 (beef)", true),
        ("设备 (A4DB)", true),
        ("设备 2 (1234)", true),
        ("iPhone", true),
        ("iPad", true),
        ("Windows", true),
        ("设备", true),
        ("我的办公机", false),
        ("iPhone 17 Pro", false),
        ("DESKTOP-A4DB", false),
        ("Windows 11", false),
        ("iPhone (work)", false)
    ])
    func autoGeneratedAliasMatching(alias: String, expected: Bool) {
        #expect(SavedDeviceRecord.isAutoGeneratedDeviceAlias(alias) == expected)
    }

    @Test("Healing converts misnamed iPhone 2 (A4DB) with Windows targetOS into Windows (A4DB) or real hostname while preserving custom aliases")
    func healMisnamedWindowsDeviceAndPreserveCustomAliases() {
        let winID = "00000000-0000-0000-0000-00000000A4DB"
        let customID = "00000000-0000-0000-0000-00000000C0DE"
        let iphoneID = "00000000-0000-0000-0000-000000001717"

        // 1. Offline / displayName == nil healing: "iPhone 2 (A4DB)" -> "Windows (A4DB)" + fixes non-Windows preset
        var records = [
            SavedDeviceRecord(
                id: winID,
                alias: "iPhone 2 (A4DB)",
                placement: DeviceScreenPlacement(
                    edge: .left,
                    offsetRatio: 0.5,
                    preset: .iphone,
                    isLandscape: false,
                    targetOS: .windows
                )
            ),
            SavedDeviceRecord(
                id: customID,
                alias: "我的办公机",
                placement: DeviceScreenPlacement(
                    edge: .right,
                    offsetRatio: 0.5,
                    preset: .windowsLaptop16,
                    isLandscape: true,
                    targetOS: .windows
                )
            ),
            SavedDeviceRecord(
                id: iphoneID,
                alias: "iPhone 17 Pro",
                placement: DeviceScreenPlacement(
                    edge: .bottom,
                    offsetRatio: 0.5,
                    preset: .iphone,
                    isLandscape: false,
                    targetOS: .ios
                )
            )
        ]

        let healedOffline = SavedDeviceRecord.healConsistency(records: &records, onlinePeers: [])
        #expect(healedOffline == true)
        #expect(records[0].alias == "Windows (A4DB)")
        #expect(records[0].placement.preset == .windowsLaptop16)
        #expect(records[0].placement.isLandscape == true)
        #expect(records[1].alias == "我的办公机")
        #expect(records[2].alias == "iPhone 17 Pro")

        // 2. Online real hostname upgrade: auto-generated "Windows (A4DB)" -> "DESKTOP-A4DB", custom "我的办公机" untouched
        let onlinePeers = [
            ConnectedHIDPeer(
                id: winID,
                mouseSubscribed: true,
                keyboardSubscribed: true,
                targetOS: .windows,
                displayName: "DESKTOP-A4DB",
                hasResolvedOS: true,
                detectedFormFactor: .windowsLaptop16
            ),
            ConnectedHIDPeer(
                id: customID,
                mouseSubscribed: true,
                keyboardSubscribed: true,
                targetOS: .windows,
                displayName: "WORK-PC-99",
                hasResolvedOS: true,
                detectedFormFactor: .windowsLaptop16
            )
        ]

        let healedOnline = SavedDeviceRecord.healConsistency(records: &records, onlinePeers: onlinePeers)
        #expect(healedOnline == true)
        #expect(records[0].alias == "DESKTOP-A4DB")
        #expect(records[1].alias == "我的办公机")
        #expect(records[2].alias == "iPhone 17 Pro")
    }

    @Test("Reconciliation starts unresolved BLE peer as neutral 设备 (shortCode), then upgrades cleanly on resolution and disambiguates collisions")
    func livePeerReconciliationLifecycleAndCollisionDisambiguation() {
        let peerAID = "00000000-0000-0000-0000-00000000A4DB"
        let peerBID = "00000000-0000-0000-0000-00000000B5EC"
        let overriddenID = "00000000-0000-0000-0000-00000000D00D"

        var records: [SavedDeviceRecord] = [
            SavedDeviceRecord(
                id: overriddenID,
                alias: "iPhone (D00D)",
                placement: DeviceScreenPlacement(edge: .top, preset: .iphone, isLandscape: false, targetOS: .ios),
                userOverrodeTargetOS: true
            )
        ]

        // Step 1: Brand-new unresolved BLE peer connects -> must NOT be named "iPhone 2 (A4DB)"
        let unresolvedA = ConnectedHIDPeer(
            id: peerAID,
            mouseSubscribed: true,
            keyboardSubscribed: true,
            transportKind: .ble,
            targetOS: .ios,
            displayName: nil,
            hasResolvedOS: false
        )
        let step1 = SavedDeviceRecord.reconcile(records: &records, with: [unresolvedA])
        #expect(step1.didMutate == true)
        let recA1 = records.first(where: { $0.id == peerAID })
        #expect(recA1?.alias == "设备 (A4DB)")

        // Step 2: Reverse GATT resolves peer A as Windows with real hostname "DESKTOP-WORK"
        let resolvedA = ConnectedHIDPeer(
            id: peerAID,
            mouseSubscribed: true,
            keyboardSubscribed: true,
            transportKind: .ble,
            targetOS: .windows,
            displayName: "DESKTOP-WORK",
            hasResolvedOS: true,
            detectedFormFactor: .windowsLaptop16
        )
        let overriddenPeer = ConnectedHIDPeer(
            id: overriddenID,
            mouseSubscribed: true,
            keyboardSubscribed: true,
            transportKind: .ble,
            targetOS: .windows,
            displayName: nil,
            hasResolvedOS: true,
            detectedFormFactor: .windowsLaptop16
        )
        _ = SavedDeviceRecord.reconcile(records: &records, with: [resolvedA, overriddenPeer])
        let recA2 = records.first(where: { $0.id == peerAID })
        #expect(recA2?.placement.targetOS == .windows)
        #expect(recA2?.placement.preset == .windowsLaptop16)
        #expect(recA2?.placement.isLandscape == true)
        #expect(recA2?.alias == "DESKTOP-WORK")

        // User-overridden record keeps its manual targetOS (.ios)
        let recOverridden = records.first(where: { $0.id == overriddenID })
        #expect(recOverridden?.placement.targetOS == .ios)
        #expect(recOverridden?.alias == "iPhone (D00D)")

        // Step 3: Second peer B connects with identical real hostname "DESKTOP-WORK" -> disambiguates with (B5EC)
        let resolvedB = ConnectedHIDPeer(
            id: peerBID,
            mouseSubscribed: true,
            keyboardSubscribed: true,
            transportKind: .ble,
            targetOS: .windows,
            displayName: "DESKTOP-WORK",
            hasResolvedOS: true,
            detectedFormFactor: .windowsLaptop16
        )
        _ = SavedDeviceRecord.reconcile(records: &records, with: [resolvedA, resolvedB])
        let recB = records.first(where: { $0.id == peerBID })
        #expect(recB?.alias == "DESKTOP-WORK (B5EC)")
    }

    @Test("Healing fixes Windows alias on iOS record and upgrades iPhone preset to iPad on iPad detection")
    func reverseHealingAndIPadPresetUpgrade() {
        let ipadID = "00000000-0000-0000-0000-00000000F001"
        var records = [
            SavedDeviceRecord(
                id: ipadID,
                alias: "Windows (F001)",
                placement: DeviceScreenPlacement(
                    edge: .right,
                    preset: .windowsLaptop16,
                    isLandscape: true,
                    targetOS: .ios
                )
            )
        ]

        let ipadPeer = ConnectedHIDPeer(
            id: ipadID,
            mouseSubscribed: true,
            keyboardSubscribed: true,
            transportKind: .ble,
            targetOS: .ios,
            displayName: nil,
            hasResolvedOS: true,
            detectedFormFactor: .ipad
        )

        _ = SavedDeviceRecord.reconcile(records: &records, with: [ipadPeer])
        #expect(records[0].placement.targetOS == .ios)
        #expect(records[0].placement.preset == .ipad)
        #expect(records[0].placement.isLandscape == false)
        #expect(records[0].alias == "iPad (F001)")
    }
}
