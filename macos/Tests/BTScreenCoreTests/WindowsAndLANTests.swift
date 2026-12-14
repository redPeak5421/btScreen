import Foundation
import Testing
import BTScreenCore
import BTScreenLAN

@Suite("Windows Integration, Virtual Display Scaling, Shortcuts & LAN Wire Protocol Tests")
struct WindowsAndLANTests {

    private func isApprox(_ a: Double, _ b: Double, tolerance: Double = 1e-4) -> Bool {
        abs(a - b) <= tolerance
    }

    // MARK: - 1. Contracts & Backward-Compatible Settings JSON Decoding

    @Test("Legacy BTScreenSettings and DeviceScreenPlacement JSON decode cleanly with Windows defaults")
    func legacySettingsAndPlacementMigration() throws {
        let legacySettingsJSON = """
        {
            "pointerSensitivity": 1.25,
            "accelerationCurve": "smooth",
            "scrollSensitivity": 0.9,
            "naturalScrolling": true,
            "enableHorizontalScroll": true
        }
        """.data(using: .utf8)!

        let decodedSettings = try JSONDecoder().decode(BTScreenSettings.self, from: legacySettingsJSON)
        #expect(decodedSettings.pointerSensitivity == 1.25)
        #expect(decodedSettings.phoneScrollDirection == .followMac)
        #expect(decodedSettings.enableWindowsLANServer == true)
        #expect(decodedSettings.windowsLANPort == 58221)
        #expect(decodedSettings.windowsInputSwitchShortcut == .winSpace)

        var updated = decodedSettings
        updated.phoneScrollDirection = .inverted
        updated.enableWindowsLANServer = false
        updated.windowsLANPort = 59000
        updated.windowsInputSwitchShortcut = .ctrlSpace
        let roundTrippedSettings = try JSONDecoder().decode(
            BTScreenSettings.self,
            from: try JSONEncoder().encode(updated)
        )
        #expect(roundTrippedSettings == updated)

        // Legacy iOS placement JSON without targetOS or custom* dimensions
        let legacyPlacementJSON = """
        {
            "anchorID": "mac",
            "edge": "right",
            "offsetRatio": 0.5,
            "preset": "iphone",
            "isLandscape": false
        }
        """.data(using: .utf8)!

        let decodedPlacement = try JSONDecoder().decode(DeviceScreenPlacement.self, from: legacyPlacementJSON)
        #expect(decodedPlacement.targetOS == .ios)
        #expect(decodedPlacement.customWidthMM == nil)
        #expect(decodedPlacement.customHeightMM == nil)
        #expect(decodedPlacement.customLogicalWidth == nil)
        #expect(decodedPlacement.customLogicalHeight == nil)
        #expect(decodedPlacement.logicalPointerSize.width == 393.0)
        #expect(decodedPlacement.logicalPointerSize.height == 852.0)

        // Windows placement with custom EDID bounds prefers custom* values without swapping
        let customWinPlacement = DeviceScreenPlacement(
            anchorID: "mac",
            edge: .right,
            offsetRatio: 0.5,
            preset: .windowsMonitor27,
            isLandscape: true,
            targetOS: .windows,
            customWidthMM: 600.0,
            customHeightMM: 338.0,
            customLogicalWidth: 3840.0,
            customLogicalHeight: 2160.0
        )
        #expect(customWinPlacement.physicalSizeMM.width == 600.0)
        #expect(customWinPlacement.physicalSizeMM.height == 338.0)
        #expect(customWinPlacement.logicalPointerSize.width == 3840.0)
        #expect(customWinPlacement.logicalPointerSize.height == 2160.0)

        // SavedDeviceRecord targetOS helper delegates to placement.targetOS
        var record = SavedDeviceRecord(id: "win-1", alias: "Office PC", placement: customWinPlacement)
        #expect(record.targetOS == .windows)
        record.targetOS = .ios
        #expect(record.placement.targetOS == .ios)

        // Presets partitioning and labels
        #expect(DeviceFormFactorPreset.iosPresets == [.iphone, .ipad])
        #expect(DeviceFormFactorPreset.windowsPresets == [
            .windowsLaptop14, .windowsLaptop16, .windowsMonitor24, .windowsMonitor27
        ])
        #expect(DeviceFormFactorPreset.windowsMonitor27.isWindowsPreset == true)
        #expect(DeviceFormFactorPreset.iphone.isWindowsPreset == false)
        #expect(DeviceFormFactorPreset.windowsMonitor27.shortLabel == "27\"")
        #expect(TargetOperatingSystem.windows.isDesktop == true)
        #expect(TargetOperatingSystem.ios.isDesktop == false)

        // RemoteDisplayDescriptor snake_case JSON matches protocol/wire_v1.md
        let displayJSON = """
        {
            "id": "DISPLAY1",
            "name": "Dell U2723QE",
            "x": 0,
            "y": 0,
            "width": 2560,
            "height": 1440,
            "width_mm": 597.0,
            "height_mm": 336.0,
            "dpi_scale": 1.5,
            "is_primary": true
        }
        """.data(using: .utf8)!
        let desc = try JSONDecoder().decode(RemoteDisplayDescriptor.self, from: displayJSON)
        #expect(desc.id == "DISPLAY1")
        #expect(desc.widthMM == 597.0)
        #expect(desc.heightMM == 336.0)
        #expect(desc.dpiScale == 1.5)
        #expect(desc.isPrimary == true)

        // ConnectedHIDPeer defaults remain backward-compatible for BLE while supporting LAN
        let blePeer = ConnectedHIDPeer(id: "BLE-1", mouseSubscribed: true)
        #expect(blePeer.transportKind == .ble)
        #expect(blePeer.targetOS == .ios)
        #expect(blePeer.remoteDisplays.isEmpty)
        #expect(blePeer.displayName == nil)
    }

    // MARK: - 2. VirtualDisplayRouter Large-Monitor 1:1 Scaling & Remote Edge Return

    @Test("VirtualDisplayRouter renders 27-inch Windows monitor at true 1:1 physical scale without 0.92 clamp")
    func largeWindowsMonitorTruePhysicalScaleAndMonotonicSliding() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)

        // 16" MacBook Pro: 1728 × 1117 pt, 344.24 × 222.52 mm (~5.02 pt/mm)
        let mbpScreen = DisplayRect(x: 0, y: 0, width: 1728.0, height: 1117.0)
        let mbpMM = (width: 344.24, height: 222.52)

        let win27Placement = DeviceScreenPlacement(
            anchorID: "mac",
            edge: .right,
            offsetRatio: 0.5,
            preset: .windowsMonitor27,
            isLandscape: true,
            targetOS: .windows
        )

        let dockedSize = VirtualDisplayRouter.resolveDockedDeviceSizeInMacPoints(
            macScreen: mbpScreen,
            macPhysicalSizeMM: mbpMM,
            placement: win27Placement
        )

        // 597 mm * ~5.02 pt/mm ≈ 2997 pt (MUST exceed Mac width 1728, never truncated to 0.92 * 1728!)
        #expect(dockedSize.width > 2900.0 && dockedSize.width < 3100.0)
        #expect(dockedSize.height > 1640.0 && dockedSize.height < 1730.0)
        // Exact physical aspect ratio 597 / 336 preserved
        #expect(isApprox(dockedSize.width / dockedSize.height, 597.0 / 336.0, tolerance: 1e-3))

        // Verify monotonic sliding when child > anchor (offsetRatio 0.0 < 0.5 < 1.0 without direction reversal)
        func frameForRatio(_ ratio: Double) -> DisplayRect {
            var p = win27Placement
            p.offsetRatio = ratio
            router.configure(
                macScreen: mbpScreen,
                macPhysicalSizeMM: mbpMM,
                devices: [(id: "win-27", alias: "27\" Monitor", isConnected: true, placement: p)]
            )
            return router.deviceDisplays[0].frame
        }

        let topFrame = frameForRatio(0.0)
        let midFrame = frameForRatio(0.5)
        let botFrame = frameForRatio(1.0)

        #expect(topFrame.minY < midFrame.minY)
        #expect(midFrame.minY < botFrame.minY)
        #expect(isApprox(midFrame.midY, mbpScreen.midY, tolerance: 1e-3))
        // Full Mac height remains covered along the shared seam at all ratios
        #expect(topFrame.minY <= mbpScreen.minY && topFrame.maxY >= mbpScreen.maxY - 1e-3)
        #expect(botFrame.minY <= mbpScreen.minY + 1e-3 && botFrame.maxY >= mbpScreen.maxY)
    }

    @Test("VirtualDisplayRouter enterEdgeRatio and handleRemoteEdgeReturn round-trip seamlessly on oversized monitors")
    func remoteEdgeEntryAndReturnRoundTrip() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)
        let mbpScreen = DisplayRect(x: 0, y: 0, width: 1728.0, height: 1117.0)
        let mbpMM = (width: 344.24, height: 222.52)

        router.configure(
            macScreen: mbpScreen,
            macPhysicalSizeMM: mbpMM,
            devices: [
                (
                    id: "win-27",
                    alias: "Windows 27\"",
                    isConnected: true,
                    placement: DeviceScreenPlacement(
                        anchorID: "mac",
                        edge: .right,
                        offsetRatio: 0.5,
                        preset: .windowsMonitor27,
                        isLandscape: true,
                        targetOS: .windows
                    )
                )
            ]
        )

        // Enter Mac right edge at y = 260 -> remote entry edge is .left with physically aligned ratio
        guard let entry = router.enterEdgeRatio(for: "win-27", macX: 1726.0, macY: 260.0) else {
            Issue.record("Expected non-nil enterEdgeRatio for connected Windows monitor")
            return
        }
        #expect(entry.edge == .left)
        #expect(entry.ratio > 0.25 && entry.ratio < 0.40)

        // Windows reports ReturnEdge on its left edge at the exact same normalized ratio -> returns to y = 260 on Mac!
        router.enterDeviceExplicitly(deviceID: "win-27")
        let returned = router.handleRemoteEdgeReturn(
            deviceID: "win-27",
            edge: .left,
            normalizedRatio: entry.ratio
        )
        guard case .returnToMac(let macX, let macY) = returned else {
            Issue.record("Expected .returnToMac, got \(returned)")
            return
        }
        #expect(isApprox(macX, 1722.0, tolerance: 0.5))
        #expect(isApprox(macY, 260.0, tolerance: 0.5))
        #expect(router.activeDeviceID == nil)

        // Pushing off a dead-end remote edge (Windows right edge) does NOT falsely return to Mac
        router.enterDeviceExplicitly(deviceID: "win-27")
        #expect(router.handleRemoteEdgeReturn(deviceID: "win-27", edge: .right, normalizedRatio: 0.5) == .none)
    }

    // MARK: - 3. HIDReportEncoder Windows Shortcut Mappings & Zero Stuck Keys

    @Test("HIDReportEncoder maps all Windows shortcuts accurately with zero stuck keys")
    func windowsShortcutMappingsAndReleaseSafety() {
        let encoder = HIDReportEncoder(settings: .default)
        encoder.setTargetOS(.windows)
        #expect(encoder.targetOS == .windows)

        // 1. Bare ⌘ press/release never flashes Windows Start Menu (leftGUI deferred)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [.leftGUI])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        // 2. All 20 ⌘+<letter> shortcuts map to Ctrl+<letter> cleanly
        let mappedLetters: [(macCode: UInt16, hidCode: UInt8)] = [
            (0x08, 0x06), // C
            (0x09, 0x19), // V
            (0x07, 0x1B), // X
            (0x00, 0x04), // A
            (0x06, 0x1D), // Z
            (0x01, 0x16), // S
            (0x03, 0x09), // F
            (0x0D, 0x1A), // W
            (0x11, 0x17), // T
            (0x2D, 0x11), // N
            (0x0F, 0x15), // R
            (0x25, 0x0F), // L
            (0x23, 0x13), // P
            (0x0B, 0x05), // B
            (0x22, 0x0C), // I
            (0x20, 0x18), // U
            (0x28, 0x0E), // K
            (0x1F, 0x12), // O
            (0x05, 0x0A), // G
            (0x02, 0x07)  // D
        ]
        for pair in mappedLetters {
            _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
            let down = encoder.processEvent(.keyDown(macKeyCode: pair.macCode, modifiers: [.leftGUI]))
            #expect(down == [
                .keyboard(KeyboardReport(modifiers: [.leftControl], keycodes: [])),
                .keyboard(KeyboardReport(modifiers: [.leftControl], keycodes: [pair.hidCode]))
            ])
            _ = encoder.processEvent(.keyUp(macKeyCode: pair.macCode, modifiers: [.leftGUI]))
            _ = encoder.processEvent(.flagsChanged(modifiers: []))
            #expect(encoder.currentKeyboardReport == .empty)
        }

        // 3. ⌘+⇧+V triggers .crossDevicePaste when enabled, and maps to Ctrl+Shift+V when disabled
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI, .leftShift]))
        let crossPasteDown = encoder.processEvent(.keyDown(macKeyCode: 0x09, modifiers: [.leftGUI, .leftShift]))
        #expect(crossPasteDown == [.keyboard(.empty), .macro(.crossDevicePaste)])
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x09, modifiers: [.leftGUI, .leftShift]))
        _ = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(encoder.currentKeyboardReport == .empty)

        var noCrossPasteSettings = BTScreenSettings.default
        noCrossPasteSettings.enableCrossDevicePaste = false
        encoder.updateSettings(noCrossPasteSettings)
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI, .leftShift]))
        let shiftVDown = encoder.processEvent(.keyDown(macKeyCode: 0x09, modifiers: [.leftGUI, .leftShift]))
        #expect(shiftVDown.last == .keyboard(KeyboardReport(modifiers: [.leftControl, .leftShift], keycodes: [0x19])))
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x09, modifiers: [.leftGUI, .leftShift]))
        _ = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(encoder.currentKeyboardReport == .empty)
        encoder.updateSettings(.default)

        // 4. ⌘+Tab and ⌘+⇧+Tab -> stateful Alt+Tab (holds Left Alt across repeated Tab taps until ⌘ lifts)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [.leftGUI])).isEmpty)
        let tab1Down = encoder.processEvent(.keyDown(macKeyCode: 0x30, modifiers: [.leftGUI]))
        #expect(tab1Down == [
            .keyboard(KeyboardReport(modifiers: [.leftAlt], keycodes: [])),
            .keyboard(KeyboardReport(modifiers: [.leftAlt], keycodes: [0x2B]))
        ])
        let tab1Up = encoder.processEvent(.keyUp(macKeyCode: 0x30, modifiers: [.leftGUI]))
        #expect(tab1Up == [.keyboard(KeyboardReport(modifiers: [.leftAlt], keycodes: []))])
        let shiftTabDown = encoder.processEvent(.keyDown(macKeyCode: 0x30, modifiers: [.leftGUI, .leftShift]))
        #expect(shiftTabDown == [
            .keyboard(KeyboardReport(modifiers: [.leftAlt, .leftShift], keycodes: [])),
            .keyboard(KeyboardReport(modifiers: [.leftAlt, .leftShift], keycodes: [0x2B]))
        ])
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x30, modifiers: [.leftGUI]))
        let cmdReleased = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(cmdReleased == [.keyboard(.empty)])
        #expect(encoder.currentKeyboardReport == .empty)

        // 5. ⌘+Q -> Alt + F4 (0x3D)
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
        let cmdQDown = encoder.processEvent(.keyDown(macKeyCode: 0x0C, modifiers: [.leftGUI]))
        #expect(cmdQDown == [
            .keyboard(KeyboardReport(modifiers: [.leftAlt], keycodes: [])),
            .keyboard(KeyboardReport(modifiers: [.leftAlt], keycodes: [0x3D]))
        ])
        // Modifier released BEFORE keyUp (out-of-order release): must clear cleanly with zero stuck keys!
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])) == [.keyboard(.empty)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x0C, modifiers: [])).isEmpty)
        #expect(encoder.currentKeyboardReport == .empty)

        // 6. ⌘+⇧+Z -> Ctrl + Y (0x1C)
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI, .leftShift]))
        let redoDown = encoder.processEvent(.keyDown(macKeyCode: 0x06, modifiers: [.leftGUI, .leftShift]))
        #expect(redoDown.last == .keyboard(KeyboardReport(modifiers: [.leftControl], keycodes: [0x1C])))
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x06, modifiers: [.leftGUI, .leftShift]))
        _ = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(encoder.currentKeyboardReport == .empty)

        // 7. ⌘+← / ⌘+→ -> Home (0x4A) / End (0x4D), preserving Shift
        let homeDown = encoder.processEvent(.keyDown(macKeyCode: 0x7B, modifiers: [.leftGUI]))
        #expect(homeDown == [.keyboard(KeyboardReport(modifiers: [], keycodes: [0x4A]))])
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x7B, modifiers: [.leftGUI]))
        _ = encoder.processEvent(.flagsChanged(modifiers: []))

        let shiftEndDown = encoder.processEvent(.keyDown(macKeyCode: 0x7C, modifiers: [.leftGUI, .leftShift]))
        #expect(shiftEndDown.last == .keyboard(KeyboardReport(modifiers: [.leftShift], keycodes: [0x4D])))
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x7C, modifiers: [.leftGUI, .leftShift]))
        _ = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(encoder.currentKeyboardReport == .empty)

        // 8. ⌥+← / ⌥+→ -> Ctrl + ← (0x50) / Ctrl + → (0x4F), preserving Shift
        let wordLeftDown = encoder.processEvent(.keyDown(macKeyCode: 0x7B, modifiers: [.leftAlt]))
        #expect(wordLeftDown == [
            .keyboard(KeyboardReport(modifiers: [.leftControl], keycodes: [])),
            .keyboard(KeyboardReport(modifiers: [.leftControl], keycodes: [0x50]))
        ])
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x7B, modifiers: [.leftAlt]))
        _ = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(encoder.currentKeyboardReport == .empty)

        let selectWordRight = encoder.processEvent(.keyDown(macKeyCode: 0x7C, modifiers: [.leftAlt, .leftShift]))
        #expect(selectWordRight.last == .keyboard(KeyboardReport(modifiers: [.leftControl, .leftShift], keycodes: [0x4F])))
        _ = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(encoder.currentKeyboardReport == .empty)
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x7C, modifiers: [])).isEmpty)

        // 9. ⌘+Backspace -> ForwardDelete (0x4C)
        let cmdBksp = encoder.processEvent(.keyDown(macKeyCode: 0x33, modifiers: [.leftGUI]))
        #expect(cmdBksp == [.keyboard(KeyboardReport(modifiers: [], keycodes: [0x4C]))])
        _ = encoder.processEvent(.keyUp(macKeyCode: 0x33, modifiers: [.leftGUI]))
        _ = encoder.processEvent(.flagsChanged(modifiers: []))
        #expect(encoder.currentKeyboardReport == .empty)

        // 10. Macros on Windows: ⌘+Space / ⌥+Space -> .spotlight, ⌘+⇧+3/4 -> .screenshot, CapsLock / ⌃+Space -> .inputLanguageSwitch
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x31, modifiers: [.leftGUI])) == [.macro(.spotlight)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x31, modifiers: [.leftGUI])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x31, modifiers: [.leftAlt])) == [.macro(.spotlight)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x31, modifiers: [.leftAlt])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x14, modifiers: [.leftGUI, .leftShift])) == [.macro(.screenshot)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x14, modifiers: [.leftGUI, .leftShift])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x15, modifiers: [.leftGUI, .leftShift])) == [.macro(.screenshot)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x15, modifiers: [.leftGUI, .leftShift])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        #expect(encoder.processEvent(.capsLockToggle) == [.macro(.inputLanguageSwitch)])
        #expect(encoder.processEvent(.keyDown(macKeyCode: 0x31, modifiers: [.leftControl])) == [.macro(.inputLanguageSwitch)])
        #expect(encoder.processEvent(.keyUp(macKeyCode: 0x31, modifiers: [.leftControl])).isEmpty)
        #expect(encoder.processEvent(.flagsChanged(modifiers: [])).isEmpty)

        // Switching back to iOS preserves native iOS ⌘+C pass-through
        encoder.setTargetOS(.ios)
        _ = encoder.processEvent(.flagsChanged(modifiers: [.leftGUI]))
        let iosCopy = encoder.processEvent(.keyDown(macKeyCode: 0x08, modifiers: [.leftGUI]))
        #expect(iosCopy == [.keyboard(KeyboardReport(modifiers: [.leftGUI], keycodes: [0x06]))])
    }

    // MARK: - 4. TrackpadProcessor.scaledMoveDelta Alignment

    @Test("TrackpadProcessor.scaledMoveDelta matches processMove across all acceleration curves")
    func trackpadScaledMoveDeltaMatchesProcessMove() {
        for curve in PointerAccelerationCurve.allCases {
            var settings = BTScreenSettings.default
            settings.pointerSensitivity = 1.35
            settings.accelerationCurve = curve

            let processorA = TrackpadProcessor(settings: settings)
            let processorB = TrackpadProcessor(settings: settings)

            let samples: [(Double, Double)] = [
                (1.2, -0.8), (3.5, 2.1), (12.0, -7.5), (28.0, 15.0), (-0.4, 0.9)
            ]
            var scaledSumX = 0.0
            var scaledSumY = 0.0
            var packetSumX = 0
            var packetSumY = 0

            for (dx, dy) in samples {
                let s = processorA.scaledMoveDelta(dx: dx, dy: dy)
                scaledSumX += s.dx
                scaledSumY += s.dy

                let packets = processorB.processMove(dx: dx, dy: dy)
                packetSumX += packets.reduce(0) { $0 + Int($1.dx) }
                packetSumY += packets.reduce(0) { $0 + Int($1.dy) }
            }

            // Sub-pixel remainder stays strictly within (-1, +1) of scaledMoveDelta cumulative sum!
            #expect(abs(scaledSumX - Double(packetSumX)) < 1.0)
            #expect(abs(scaledSumY - Double(packetSumY)) < 1.0)
        }
    }

    // MARK: - 5. LANWireProtocol & LANCryptoSession Golden Vector Verification

    private struct GoldenVectorFile: Decodable {
        let schema_version: Int
        let protocol_version: Int
        let binary_frames: [GoldenBinaryFrame]
        let crypto_handshake: GoldenCryptoHandshake
    }

    private struct GoldenBinaryFrame: Decodable {
        let name: String
        let frame_type: UInt8
        let wire_hex: String
    }

    private struct GoldenCryptoHandshake: Decodable {
        let pairing_code: String
        let client_ephemeral_priv_hex: String
        let server_ephemeral_priv_hex: String
        let client_nonce_hex: String
        let server_nonce_hex: String
        let client_device_id_hex: String
        let server_device_id_hex: String
        let c2s_seq0_plaintext_hex: String
        let s2c_seq0_plaintext_hex: String
        let expected: GoldenCryptoExpected
    }

    private struct GoldenCryptoExpected: Decodable {
        let client_ephemeral_pub_hex: String?
        let server_ephemeral_pub_hex: String?
        let pair_secret_hex: String?
        let ecdh_shared_hex: String?
        let auth_key_hex: String?
        let c2s_key_hex: String?
        let s2c_key_hex: String?
        let ltk_hex: String?
        let client_hello_hex: String?
        let server_hello_hex: String?
        let server_mac_hex: String?
        let client_auth_hex: String?
        let client_mac_hex: String?
        let c2s_seq0_ciphertext_hex: String?
        let s2c_seq0_ciphertext_hex: String?
    }

    private static func loadGoldenVectors() throws -> GoldenVectorFile {
        let testFileURL = URL(fileURLWithPath: #filePath)
        // macos/Tests/BTScreenCoreTests/WindowsAndLANTests.swift -> repo root
        let repoRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let vectorURL = repoRoot.appendingPathComponent("protocol/test_vectors.json")
        let data = try Data(contentsOf: vectorURL)
        return try JSONDecoder().decode(GoldenVectorFile.self, from: data)
    }

    private static func hexDecode(_ hex: String) throws -> Data {
        let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(chars.count % 2 == 0)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var idx = 0
        while idx < chars.count {
            let pair = String(chars[idx...(idx + 1)])
            guard let byte = UInt8(pair, radix: 16) else {
                throw LANWireError.invalidPayload("invalid hex byte \(pair)")
            }
            bytes.append(byte)
            idx += 2
        }
        return Data(bytes)
    }

    private static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    @Test("LANWireProtocol and LANRecordFramer match all binary golden vectors in protocol/test_vectors.json")
    func wireProtocolGoldenVectorsAndFramer() throws {
        let vectors = try Self.loadGoldenVectors()
        #expect(vectors.protocol_version == Int(LANWireProtocolConstants.protocolVersion))
        #expect(vectors.binary_frames.count >= 16)

        // Every golden binary frame must decode cleanly and re-encode bit-for-bit identically!
        var combinedStream = Data()
        var expectedBodies: [Data] = []
        for vec in vectors.binary_frames {
            let raw = try Self.hexDecode(vec.wire_hex)
            let decoded = try LANWireFrame.decode(raw)
            #expect(decoded.frameType == vec.frame_type, "Frame type mismatch for \(vec.name)")
            let reencoded = try decoded.encode()
            #expect(Self.hexEncode(reencoded) == vec.wire_hex, "Re-encode mismatch for \(vec.name)")

            let framed = try LANRecordFramer.frameRecord(reencoded)
            combinedStream.append(framed)
            expectedBodies.append(reencoded)
        }

        // Verify incremental framing with awkward 3-byte chunk splits
        var framer = LANRecordFramer()
        var extracted: [Data] = []
        var cursor = combinedStream.startIndex
        while cursor < combinedStream.endIndex {
            let end = combinedStream.index(cursor, offsetBy: 3, limitedBy: combinedStream.endIndex) ?? combinedStream.endIndex
            framer.append(Data(combinedStream[cursor..<end]))
            extracted.append(contentsOf: try framer.drainRecords())
            cursor = end
        }
        #expect(extracted == expectedBodies)

        // Verify zero-length and oversized (>16 MiB) TCP records are strictly rejected
        var badZeroFramer = LANRecordFramer()
        badZeroFramer.append(Data([0x00, 0x00, 0x00, 0x00]))
        #expect(throws: LANWireError.invalidRecordLength(0)) {
            _ = try badZeroFramer.nextRecord()
        }

        var badHugeFramer = LANRecordFramer()
        badHugeFramer.append(Data([0x01, 0x00, 0x00, 0x01])) // 16 MiB + 1
        #expect(throws: LANWireError.invalidRecordLength(16_777_217)) {
            _ = try badHugeFramer.nextRecord()
        }

        // JSON frames round-trip check
        let info = LANDeviceInfoPayload(
            deviceID: UUID().uuidString,
            name: "MacBook Pro",
            os: "macos",
            displays: [
                RemoteDisplayDescriptor(
                    id: "DISPLAY1",
                    name: "Built-in",
                    x: 0,
                    y: 0,
                    width: 1728,
                    height: 1117,
                    widthMM: 344.24,
                    heightMM: 222.52,
                    dpiScale: 2.0,
                    isPrimary: true
                )
            ]
        )
        let encodedInfo = try LANWireFrame.deviceInfo(info).encode()
        #expect(try LANWireFrame.decode(encodedInfo) == .deviceInfo(info))
    }

    @Test("LANCryptoSession deterministic handshake and AEAD transport match protocol/test_vectors.json")
    func cryptoHandshakeAndEncryptedRecordsGoldenVector() throws {
        let vectors = try Self.loadGoldenVectors()
        let v = vectors.crypto_handshake

        let clientPriv = try Self.hexDecode(v.client_ephemeral_priv_hex)
        let serverPriv = try Self.hexDecode(v.server_ephemeral_priv_hex)
        let clientNonce = try Self.hexDecode(v.client_nonce_hex)
        let serverNonce = try Self.hexDecode(v.server_nonce_hex)
        guard let clientID = UUID(rawBytes16: try Self.hexDecode(v.client_device_id_hex)),
              let serverID = UUID(rawBytes16: try Self.hexDecode(v.server_device_id_hex)) else {
            Issue.record("Invalid UUID bytes in crypto_handshake golden vector")
            return
        }

        let pairSecret = LANCryptoPrimitives.derivePairSecret(pairingCode: v.pairing_code)
        #expect(pairSecret.count == 32)
        if let exp = v.expected.pair_secret_hex {
            #expect(Self.hexEncode(pairSecret) == exp)
        }

        let clientHandshake = try LANClientHandshake(
            clientDeviceID: clientID,
            mode: .pairWithCode,
            ephemeralPrivateKeyRaw: clientPriv,
            clientNonce: clientNonce
        )
        var serverHandshake = try LANServerHandshake(
            serverDeviceID: serverID,
            ephemeralPrivateKeyRaw: serverPriv,
            serverNonce: serverNonce
        )

        if let exp = v.expected.client_ephemeral_pub_hex {
            #expect(Self.hexEncode(clientHandshake.clientPublicKeyRaw) == exp)
        }
        if let exp = v.expected.server_ephemeral_pub_hex {
            #expect(Self.hexEncode(serverHandshake.serverPublicKeyRaw) == exp)
        }

        let clientHelloBytes = try clientHandshake.clientHello.encode()
        if let exp = v.expected.client_hello_hex {
            #expect(Self.hexEncode(clientHelloBytes) == exp)
        }

        // Flight 1 -> Server produces Flight 2
        let (serverHello, serverSchedule) = try serverHandshake.acceptClientHello(
            clientHandshake.clientHello,
            pairSecret: pairSecret
        )
        let serverHelloBytes = try serverHello.encode()
        if let exp = v.expected.server_hello_hex {
            #expect(Self.hexEncode(serverHelloBytes) == exp)
        }
        if let exp = v.expected.ecdh_shared_hex {
            #expect(Self.hexEncode(serverSchedule.ecdhShared) == exp)
        }
        if let exp = v.expected.auth_key_hex {
            #expect(Self.hexEncode(serverSchedule.authKey) == exp)
        }
        if let exp = v.expected.c2s_key_hex {
            #expect(Self.hexEncode(serverSchedule.c2sKey) == exp)
        }
        if let exp = v.expected.s2c_key_hex {
            #expect(Self.hexEncode(serverSchedule.s2cKey) == exp)
        }
        if let exp = v.expected.ltk_hex {
            #expect(Self.hexEncode(serverSchedule.ltk) == exp)
        }
        if let exp = v.expected.server_mac_hex {
            #expect(Self.hexEncode(serverSchedule.serverMAC) == exp)
        }

        // Wrong pairing code MUST fail constant-time server_mac check on client
        let wrongSecret = LANCryptoPrimitives.derivePairSecret(pairingCode: "000000")
        #expect(throws: LANCryptoError.invalidServerMAC) {
            _ = try clientHandshake.processServerHello(serverHello, pairSecret: wrongSecret)
        }

        // Flight 2 -> Client verifies ServerHello and produces Flight 3 + client session
        let (clientAuth, clientSession, clientSchedule) = try clientHandshake.processServerHello(
            serverHello,
            pairSecret: pairSecret
        )
        #expect(clientSchedule == serverSchedule)

        let clientAuthBytes = try clientAuth.encode()
        if let exp = v.expected.client_auth_hex {
            #expect(Self.hexEncode(clientAuthBytes) == exp)
        }
        if let exp = v.expected.client_mac_hex {
            #expect(Self.hexEncode(clientSchedule.clientMAC) == exp)
        }

        // Tampered ClientAuth MUST fail server verification
        var badMAC = clientAuth.clientMAC
        badMAC[0] ^= 0xFF
        #expect(throws: LANCryptoError.invalidClientMAC) {
            _ = try serverHandshake.verifyClientAuth(LANClientAuth(clientMAC: badMAC))
        }

        // Flight 3 -> Server verifies ClientAuth and yields server session
        let serverSession = try serverHandshake.verifyClientAuth(clientAuth)

        // Verify directional AEAD encryption/decryption at seq=0 for both directions
        let c2sPlain = try Self.hexDecode(v.c2s_seq0_plaintext_hex)
        let c2sCipher = try clientSession.encrypt(c2sPlain)
        if let exp = v.expected.c2s_seq0_ciphertext_hex {
            #expect(Self.hexEncode(c2sCipher) == exp)
        }
        #expect(try serverSession.decrypt(c2sCipher) == c2sPlain)

        let s2cPlain = try Self.hexDecode(v.s2c_seq0_plaintext_hex)
        let s2cCipher = try serverSession.encrypt(s2cPlain)
        if let exp = v.expected.s2c_seq0_ciphertext_hex {
            #expect(Self.hexEncode(s2cCipher) == exp)
        }
        #expect(try clientSession.decrypt(s2cCipher) == s2cPlain)

        #expect(clientSession.sendSequence == 1)
        #expect(clientSession.recvSequence == 1)
        #expect(serverSession.sendSequence == 1)
        #expect(serverSession.recvSequence == 1)

        // Replaying seq=0 ciphertext at seq=1 MUST fail Poly1305 AAD/nonce authentication
        #expect(throws: LANCryptoError.authenticationFailed) {
            _ = try serverSession.decrypt(c2sCipher)
        }

        // Bit-flipping ciphertext at seq=1 MUST fail Poly1305 authentication
        var nextCipher = try clientSession.encrypt(c2sPlain)
        nextCipher[0] ^= 0x01
        #expect(throws: LANCryptoError.authenticationFailed) {
            _ = try serverSession.decrypt(nextCipher)
        }
    }
}
