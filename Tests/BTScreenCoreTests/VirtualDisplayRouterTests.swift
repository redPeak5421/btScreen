import Foundation
import Testing
import BTScreenCore

@Suite("VirtualDisplayRouter Topology, Shadow Cursor & Edge Transition Tests")
struct VirtualDisplayRouterTests {
    private let macScreen = DisplayRect(x: 0, y: 0, width: 1440, height: 900)

    private func isApprox(_ a: Double, _ b: Double, tolerance: Double = 1e-6) -> Bool {
        abs(a - b) <= tolerance
    }

    // MARK: - 1. Corner Dead-Zone Protection

    @Test("Corner dead-zone (36pt) protects all four Mac screen corners from accidental transition")
    func cornerDeadZoneProtectsAllFourCorners() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)
        router.configure(
            macScreen: macScreen,
            devices: [
                (
                    id: "right-top",
                    alias: "Right Top iPhone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .right, offsetRatio: 0.0, preset: .iphone)
                ),
                (
                    id: "right-bottom",
                    alias: "Right Bottom iPhone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .right, offsetRatio: 1.0, preset: .iphone)
                ),
                (
                    id: "left-top",
                    alias: "Left Top iPhone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .left, offsetRatio: 0.0, preset: .iphone)
                ),
                (
                    id: "left-bottom",
                    alias: "Left Bottom iPhone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .left, offsetRatio: 1.0, preset: .iphone)
                )
            ]
        )

        // All 4 corners within 36pt must return .none even when outward push exceeds 14pt
        #expect(router.processUncapturedMacMouse(x: 1439.5, y: 12.0, dx: 25.0, dy: 0.0, timestamp: 1.0) == .none)
        #expect(router.processUncapturedMacMouse(x: 1439.5, y: 888.0, dx: 25.0, dy: 0.0, timestamp: 1.1) == .none)
        #expect(router.processUncapturedMacMouse(x: 0.5, y: 10.0, dx: -25.0, dy: 0.0, timestamp: 1.2) == .none)
        #expect(router.processUncapturedMacMouse(x: 0.5, y: 890.0, dx: -25.0, dy: 0.0, timestamp: 1.3) == .none)
        #expect(router.activeDeviceID == nil)

        // Moving outside the 36pt corner dead-zone (y = 40 >= 36) transitions cleanly
        let entered = router.processUncapturedMacMouse(x: 1439.5, y: 40.0, dx: 20.0, dy: 0.0, timestamp: 1.4)
        if case .enterDevice(let deviceID, _, _, _, _) = entered {
            #expect(deviceID == "right-top")
        } else {
            Issue.record("Expected .enterDevice outside 36pt corner dead-zone, got \(entered)")
        }
    }

    // MARK: - 2. Mac -> Right iPhone Push-Through Damping & Entry Coordinates

    @Test("Mac -> Right iPhone enforces 14pt / 0.45s push damping and computes exact entry & anchor coordinates")
    func macToRightIPhoneDampingAndEntryCoordinates() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)
        router.configure(
            macScreen: macScreen,
            devices: [
                (
                    id: "iphone-main",
                    alias: "主力 iPhone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .right, offsetRatio: 0.5, preset: .iphone)
                )
            ]
        )

        #expect(router.deviceDisplays.count == 1)
        #expect(router.deviceDisplays[0].frame == DisplayRect(x: 1440, y: 24, width: 393, height: 852))

        // 1. Interior Mac movement away from the right edge is ignored
        #expect(router.processUncapturedMacMouse(x: 800.0, y: 450.0, dx: 40.0, dy: 0.0, timestamp: 10.0) == .none)

        // 2. Partial outward push (8pt < 14pt) does not trigger capture yet
        #expect(router.processUncapturedMacMouse(x: 1439.5, y: 450.0, dx: 8.0, dy: 0.0, timestamp: 10.10) == .none)
        #expect(router.activeDeviceID == nil)

        // 3. After > 0.45s pause, previous 8pt push expires from rolling window
        #expect(router.processUncapturedMacMouse(x: 1439.5, y: 450.0, dx: 8.0, dy: 0.0, timestamp: 10.70) == .none)
        #expect(router.activeDeviceID == nil)

        // 4. Additional 7pt push within 0.45s reaches 15pt >= 14pt and enters the device
        let action = router.processUncapturedMacMouse(x: 1439.5, y: 450.0, dx: 7.0, dy: 0.0, timestamp: 10.85)
        guard case .enterDevice(let deviceID, let virtX, let virtY, let anchorX, let anchorY) = action else {
            Issue.record("Expected .enterDevice, got \(action)")
            return
        }

        #expect(deviceID == "iphone-main")
        #expect(isApprox(virtX, 12.0))
        #expect(isApprox(virtY, 426.0))   // 450 is midpoint of 24...876 -> 426 is midpoint of 0...852
        #expect(isApprox(anchorX, 1438.0)) // 2pt inside 1440
        #expect(isApprox(anchorY, 450.0))

        #expect(router.activeDeviceID == "iphone-main")
        if let cursor = router.shadowCursor, let norm = router.activeNormalizedCursor {
            #expect(isApprox(cursor.x, 12.0))
            #expect(isApprox(cursor.y, 426.0))
            #expect(isApprox(norm.u, 12.0 / 393.0))
            #expect(isApprox(norm.v, 0.5))
        } else {
            Issue.record("Expected active shadowCursor and activeNormalizedCursor after entry")
        }
    }

    // MARK: - 3. Non-Exit Edge Auto-Calibration & Proportional Return to Mac

    @Test("Dead-end edge clamps with zero overshoot auto-calibration while docked edge overshoots back to Mac proportionally")
    func deadEndEdgeClampingAutoCalibrationAndProportionalMacReturn() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)
        router.configure(
            macScreen: macScreen,
            devices: [
                (
                    id: "iphone-main",
                    alias: "主力 iPhone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .right, offsetRatio: 0.5, preset: .iphone)
                )
            ]
        )

        router.enterDeviceExplicitly(deviceID: "iphone-main")
        #expect(router.activeDeviceID == "iphone-main")
        #expect(router.shadowCursor?.x == 196.5)
        #expect(router.shadowCursor?.y == 426.0)

        // Slam repeatedly into the dead-end right edge (x = 393)
        #expect(router.processCapturedRelativeMove(dx: 500.0, dy: 0.0) == .none)
        #expect(router.processCapturedRelativeMove(dx: 300.0, dy: 0.0) == .none)
        #expect(router.shadowCursor?.x == 393.0)

        // Auto-calibration: reversing left by 13pt immediately moves cursor to 380.0 with zero dead travel
        #expect(router.processCapturedRelativeMove(dx: -13.0, dy: 0.0) == .none)
        #expect(router.shadowCursor?.x == 380.0)

        // Move to 75% height (y = 639.0 of 852.0) and flush against left edge (x = 0.0)
        #expect(router.processCapturedRelativeMove(dx: -380.0, dy: 213.0) == .none)
        #expect(router.shadowCursor?.x == 0.0)
        #expect(router.shadowCursor?.y == 639.0)

        // Sub-threshold overshoot (20pt < 36pt) keeps device captured
        #expect(router.processCapturedRelativeMove(dx: -20.0, dy: 0.0) == .none)
        #expect(router.activeDeviceID == "iphone-main")

        // Pulling inward resets overshoot and moves cursor immediately inside screen
        #expect(router.processCapturedRelativeMove(dx: 5.0, dy: 0.0) == .none)
        #expect(router.shadowCursor?.x == 5.0)

        // Overshoot across two events: 25pt (5 -> 0 + 20 overshoot) + 18pt = 38pt >= 36pt -> return to Mac
        #expect(router.processCapturedRelativeMove(dx: -25.0, dy: 0.0) == .none)
        let exitAction = router.processCapturedRelativeMove(dx: -18.0, dy: 0.0)
        guard case .returnToMac(let macX, let macY) = exitAction else {
            Issue.record("Expected .returnToMac after 38pt left overshoot, got \(exitAction)")
            return
        }

        // 75% along iPhone (639 / 852) maps onto shared Mac span 24...876 -> 24 + 639 = 663, inset 6pt from right (1434)
        #expect(isApprox(macX, 1434.0))
        #expect(isApprox(macY, 663.0))
        #expect(router.activeDeviceID == nil)
        #expect(router.shadowCursor == nil)
        #expect(router.activeNormalizedCursor == nil)
    }

    // MARK: - 4. Left, Top, and Bottom Placements

    @Test("Left, Top, and Bottom Mac placements enter and return with symmetric coordinates")
    func leftTopAndBottomPlacementsRoundTrip() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)

        // 1. Left placement: frame = (-393, 24, 393, 852)
        router.configure(
            macScreen: macScreen,
            devices: [(id: "dev-left", alias: "Left Phone", isConnected: true, placement: .init(anchorID: "mac", edge: .left, offsetRatio: 0.5, preset: .iphone))]
        )
        #expect(router.deviceDisplays[0].frame == DisplayRect(x: -393, y: 24, width: 393, height: 852))

        let enterLeft = router.processUncapturedMacMouse(x: 1.0, y: 450.0, dx: -16.0, dy: 0.0, timestamp: 1.0)
        #expect(enterLeft == .enterDevice(deviceID: "dev-left", initialVirtX: 381.0, initialVirtY: 426.0, anchorMacX: 2.0, anchorMacY: 450.0))

        // Return right from dev-left (381 + 50 = 431 -> 38pt overshoot >= 36pt)
        let returnFromLeft = router.processCapturedRelativeMove(dx: 50.0, dy: 0.0)
        #expect(returnFromLeft == .returnToMac(macX: 6.0, macY: 450.0))

        // 2. Top placement: frame = (523.5, -852, 393, 852)
        router.configure(
            macScreen: macScreen,
            devices: [(id: "dev-top", alias: "Top Phone", isConnected: true, placement: .init(anchorID: "mac", edge: .top, offsetRatio: 0.5, preset: .iphone))]
        )
        #expect(router.deviceDisplays[0].frame == DisplayRect(x: 523.5, y: -852, width: 393, height: 852))

        let enterTop = router.processUncapturedMacMouse(x: 720.0, y: 1.0, dx: 0.0, dy: -16.0, timestamp: 2.0)
        #expect(enterTop == .enterDevice(deviceID: "dev-top", initialVirtX: 196.5, initialVirtY: 840.0, anchorMacX: 720.0, anchorMacY: 2.0))

        // Return down from dev-top (840 + 50 = 890 -> 38pt overshoot >= 36pt)
        let returnFromTop = router.processCapturedRelativeMove(dx: 0.0, dy: 50.0)
        #expect(returnFromTop == .returnToMac(macX: 720.0, macY: 6.0))

        // 3. Bottom placement: frame = (523.5, 900, 393, 852)
        router.configure(
            macScreen: macScreen,
            devices: [(id: "dev-bottom", alias: "Bottom Phone", isConnected: true, placement: .init(anchorID: "mac", edge: .bottom, offsetRatio: 0.5, preset: .iphone))]
        )
        #expect(router.deviceDisplays[0].frame == DisplayRect(x: 523.5, y: 900, width: 393, height: 852))

        let enterBottom = router.processUncapturedMacMouse(x: 720.0, y: 899.0, dx: 0.0, dy: 16.0, timestamp: 3.0)
        #expect(enterBottom == .enterDevice(deviceID: "dev-bottom", initialVirtX: 196.5, initialVirtY: 12.0, anchorMacX: 720.0, anchorMacY: 898.0))

        // Return up from dev-bottom (12 - 50 = -38 -> 38pt overshoot >= 36pt)
        let returnFromBottom = router.processCapturedRelativeMove(dx: 0.0, dy: -50.0)
        #expect(returnFromBottom == .returnToMac(macX: 720.0, macY: 894.0))
    }

    // MARK: - 5. Chained Phone 1 -> Phone 2 Transition & Cyclic Anchor Fallback

    @Test("Chained Phone 1 -> Phone 2 switches seamlessly in both directions and falls back safely on anchor cycles")
    func chainedDeviceToDeviceTransitionAndCycleSafety() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)
        router.configure(
            macScreen: macScreen,
            devices: [
                (
                    id: "phone-1",
                    alias: "Phone 1",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .right, offsetRatio: 0.5, preset: .iphone)
                ),
                (
                    id: "phone-2",
                    alias: "Phone 2",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "phone-1", edge: .right, offsetRatio: 0.5, preset: .iphone)
                )
            ]
        )

        #expect(router.deviceDisplays[0].frame == DisplayRect(x: 1440, y: 24, width: 393, height: 852))
        #expect(router.deviceDisplays[1].frame == DisplayRect(x: 1833, y: 24, width: 393, height: 852))

        router.enterDeviceExplicitly(deviceID: "phone-1")
        // Move to right edge of Phone 1 at y = 300
        #expect(router.processCapturedRelativeMove(dx: 196.5, dy: -126.0) == .none)
        #expect(router.shadowCursor?.x == 393.0)
        #expect(router.shadowCursor?.y == 300.0)

        // Push right 40pt (>= 36pt) from Phone 1 into Phone 2
        let toPhone2 = router.processCapturedRelativeMove(dx: 40.0, dy: 0.0)
        #expect(toPhone2 == .switchDevice(deviceID: "phone-2", initialVirtX: 12.0, initialVirtY: 300.0))
        #expect(router.activeDeviceID == "phone-2")
        #expect(router.shadowCursor?.x == 12.0)
        #expect(router.shadowCursor?.y == 300.0)

        // Phone 2's outer right edge has no neighbor -> clamps strictly at 393
        #expect(router.processCapturedRelativeMove(dx: 500.0, dy: 0.0) == .none)
        #expect(router.shadowCursor?.x == 393.0)

        // Push left across Phone 2 back into Phone 1 (393 -> 0, then 40pt overshoot)
        #expect(router.processCapturedRelativeMove(dx: -393.0, dy: 0.0) == .none)
        let backToPhone1 = router.processCapturedRelativeMove(dx: -40.0, dy: 0.0)
        #expect(backToPhone1 == .switchDevice(deviceID: "phone-1", initialVirtX: 381.0, initialVirtY: 300.0))
        #expect(router.activeDeviceID == "phone-1")

        // Verify cyclic and missing anchor IDs safely fall back to "mac" without infinite recursion
        router.configure(
            macScreen: macScreen,
            devices: [
                (id: "cyc-a", alias: "Cycle A", isConnected: true, placement: .init(anchorID: "cyc-b", edge: .right)),
                (id: "cyc-b", alias: "Cycle B", isConnected: true, placement: .init(anchorID: "cyc-a", edge: .left)),
                (id: "orphan", alias: "Orphan", isConnected: true, placement: .init(anchorID: "non-existent", edge: .bottom))
            ]
        )
        #expect(router.deviceDisplays.allSatisfy { $0.placement.anchorID == DeviceScreenPlacement.macAnchorID })
    }

    // MARK: - 6. Offline Device Ignored

    @Test("Offline devices are ignored during Mac edge push and device-to-device transitions")
    func offlineDeviceIgnoredDuringEdgePushAndChainedMove() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)

        // 1. Offline device docked directly to Mac right edge
        router.configure(
            macScreen: macScreen,
            devices: [
                (
                    id: "offline-phone",
                    alias: "Offline iPhone",
                    isConnected: false,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .right, offsetRatio: 0.5, preset: .iphone)
                )
            ]
        )

        #expect(router.processUncapturedMacMouse(x: 1439.5, y: 450.0, dx: 30.0, dy: 0.0, timestamp: 1.0) == .none)
        #expect(router.activeDeviceID == nil)
        #expect(router.detectEdgeFileDrag(x: 1435.0, y: 450.0) == nil)

        // 2. Online Phone 1 chained to Offline Phone 2: pushing toward Phone 2 clamps instead of switching
        router.configure(
            macScreen: macScreen,
            devices: [
                (
                    id: "phone-online",
                    alias: "Online Phone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .right, offsetRatio: 0.5, preset: .iphone)
                ),
                (
                    id: "phone-offline",
                    alias: "Offline Chained Phone",
                    isConnected: false,
                    placement: DeviceScreenPlacement(anchorID: "phone-online", edge: .right, offsetRatio: 0.5, preset: .iphone)
                )
            ]
        )

        router.enterDeviceExplicitly(deviceID: "phone-online")
        #expect(router.processCapturedRelativeMove(dx: 600.0, dy: 0.0) == .none)
        #expect(router.activeDeviceID == "phone-online")
        #expect(router.shadowCursor?.x == 393.0)
    }

    // MARK: - 7. Edge File Drag Hover Detection

    @Test("detectEdgeFileDrag matches connected Mac edge within 14pt outside corner dead-zones")
    func detectEdgeFileDragHitTesting() {
        let router = VirtualDisplayRouter(cornerDeadZone: 36.0, enterPushThreshold: 14.0, exitOvershootThreshold: 36.0)
        router.configure(
            macScreen: macScreen,
            devices: [
                (
                    id: "phone-right",
                    alias: "主力 iPhone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .right, offsetRatio: 0.5, preset: .iphone)
                ),
                (
                    id: "phone-bottom-left",
                    alias: "测试 iPhone",
                    isConnected: true,
                    placement: DeviceScreenPlacement(anchorID: "mac", edge: .bottom, offsetRatio: 0.0, preset: .iphone)
                )
            ]
        )

        // 1. Within 14pt of right edge along phone-right's span (24...876)
        let rightHit = router.detectEdgeFileDrag(x: 1430.0, y: 450.0)
        #expect(rightHit == EdgeDragHoverHit(
            deviceID: "phone-right",
            alias: "主力 iPhone",
            edge: .right,
            macEdgeRect: DisplayRect(x: 1426.0, y: 24.0, width: 14.0, height: 852.0)
        ))
        #expect(rightHit?.macEdgeRect.contains(x: 1430.0, y: 450.0) == true)

        // 2. Farther than 14pt from right edge -> nil
        #expect(router.detectEdgeFileDrag(x: 1420.0, y: 450.0) == nil)

        // 3. Inside 36pt top-right corner dead-zone -> nil
        #expect(router.detectEdgeFileDrag(x: 1435.0, y: 28.0) == nil)

        // 4. Within 14pt of bottom edge inside phone-bottom-left's span (0...393, outside 36pt left corner)
        let bottomHit = router.detectEdgeFileDrag(x: 200.0, y: 892.0)
        #expect(bottomHit?.deviceID == "phone-bottom-left")
        #expect(bottomHit?.edge == .bottom)

        // 5. Along bottom edge but outside phone-bottom-left's horizontal span (x = 900 > 393) -> nil
        #expect(router.detectEdgeFileDrag(x: 900.0, y: 892.0) == nil)
    }
}
