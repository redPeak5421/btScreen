import AppKit
import CoreGraphics
import Testing
@testable import BTScreenInput

@Suite("Background Keyboard Capture, Non-Activating Focus Panel & Tap Upgrade Tests")
struct BackgroundInputCaptureTests {

    @Test("shouldRecreateEventTap forces recreation when Accessibility or Input Monitoring upgrades")
    func testShouldRecreateEventTapOnPermissionUpgrade() {
        // Invalid or missing tap always requires creation
        #expect(MacInputCaptureEngine.shouldRecreateEventTap(
            hasValidTap: false,
            createdWithAX: false,
            createdWithListen: false,
            liveAX: false,
            liveListen: false
        ) == true)

        // Mouse-only tap created before Accessibility was granted MUST recreate once AX turns true
        #expect(MacInputCaptureEngine.shouldRecreateEventTap(
            hasValidTap: true,
            createdWithAX: false,
            createdWithListen: false,
            liveAX: true,
            liveListen: false
        ) == true)

        // Tap created with AX only MUST recreate once Input Monitoring also turns true
        #expect(MacInputCaptureEngine.shouldRecreateEventTap(
            hasValidTap: true,
            createdWithAX: true,
            createdWithListen: false,
            liveAX: true,
            liveListen: true
        ) == true)

        // Matching entitlement snapshot reuses existing tap without churn
        #expect(MacInputCaptureEngine.shouldRecreateEventTap(
            hasValidTap: true,
            createdWithAX: true,
            createdWithListen: false,
            liveAX: true,
            liveListen: false
        ) == false)

        #expect(MacInputCaptureEngine.shouldRecreateEventTap(
            hasValidTap: true,
            createdWithAX: true,
            createdWithListen: true,
            liveAX: true,
            liveListen: true
        ) == false)

        // Still denied -> do not spin-recreate mouse-only tap on every tick
        #expect(MacInputCaptureEngine.shouldRecreateEventTap(
            hasValidTap: true,
            createdWithAX: false,
            createdWithListen: false,
            liveAX: false,
            liveListen: false
        ) == false)
    }

    @Test("TapEventTimestampDeduplicator suppresses duplicates, ignores zero, and evicts oldest after capacity 16")
    func testTapEventTimestampDeduplicator() {
        var dedup = MacInputCaptureEngine.TapEventTimestampDeduplicator()

        // Zero timestamps are never treated as matches
        dedup.record(0)
        #expect(dedup.contains(0) == false)

        // Record 16 distinct non-zero timestamps
        for idx in 1...16 {
            let ts = UInt64(idx) * 1_000_000
            #expect(dedup.contains(ts) == false)
            dedup.record(ts)
            #expect(dedup.contains(ts) == true)
        }

        // 17th entry evicts the oldest (idx 1) while preserving idx 2..16
        let ts17: UInt64 = 17_000_000
        dedup.record(ts17)
        #expect(dedup.contains(1_000_000) == false)
        #expect(dedup.contains(2_000_000) == true)
        #expect(dedup.contains(ts17) == true)

        // Reset clears all entries
        dedup.reset()
        #expect(dedup.contains(2_000_000) == false)
        #expect(dedup.contains(ts17) == false)
    }

    @Test("appKitScreenPoint accurately flips CoreGraphics top-left Y to AppKit bottom-left Y")
    func testAppKitScreenPointConversion() {
        let converted = MacInputCaptureEngine.appKitScreenPoint(
            fromCGPoint: CGPoint(x: 400, y: 300),
            primaryDisplayHeight: 1080
        )
        #expect(converted.x == 400)
        #expect(converted.y == 780)

        let originTopLeft = MacInputCaptureEngine.appKitScreenPoint(
            fromCGPoint: CGPoint(x: 0, y: 0),
            primaryDisplayHeight: 900
        )
        #expect(originTopLeft.x == 0)
        #expect(originTopLeft.y == 900)
    }

    @Test("CaptureKeyFocusPanel configures non-activating borderless key-capable panel without stealing main window")
    @MainActor
    func testNonActivatingFocusPanelInvariants() {
        let lockedPanel = MacInputCaptureEngine.makeFocusPanelForTesting(lockCursor: true)
        #expect(lockedPanel.styleMask.contains(.nonactivatingPanel))
        #expect(lockedPanel.styleMask.contains(.borderless))
        #expect(lockedPanel.isFloatingPanel == true)
        #expect(lockedPanel.becomesKeyOnlyIfNeeded == false)
        #expect(lockedPanel.canBecomeKey == true)
        #expect(lockedPanel.canBecomeMain == false)
        #expect(lockedPanel.ignoresMouseEvents == false)
        #expect(lockedPanel.backgroundColor.alphaComponent >= 0.007)

        let unlockedPanel = MacInputCaptureEngine.makeFocusPanelForTesting(lockCursor: false)
        #expect(unlockedPanel.styleMask.contains(.nonactivatingPanel))
        #expect(unlockedPanel.canBecomeKey == true)
        #expect(unlockedPanel.canBecomeMain == false)
        #expect(unlockedPanel.ignoresMouseEvents == true)
    }
}
