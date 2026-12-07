import Foundation
import CoreGraphics
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import BTScreenCore

/// Errors thrown while initializing or running macOS global input capture.
public enum InputCaptureError: LocalizedError, Equatable, Sendable {
    case accessibilityOrInputMonitoringDenied
    case eventTapCreationFailed

    public var errorDescription: String? {
        switch self {
        case .accessibilityOrInputMonitoringDenied:
            return "尚未授予「辅助功能」权限（当前仅支持 btScreen 窗口在前台时接管键鼠）。"
        case .eventTapCreationFailed:
            return "创建全局事件拦截器失败，请确认「辅助功能」已勾选后重试。"
        }
    }
}

/// macOS global + frontmost keyboard, shortcut, mouse, and trackpad capture engine.
///
/// Design highlights:
/// - Prefers `.cgSessionEventTap` on a dedicated `.userInteractive` background `CFRunLoop`
///   (works with Accessibility permission alone, unlike `.cghidEventTap` which drops keyboard
///   events unless Input Monitoring is also granted).
/// - Activates `btScreen` and pushes `PushSymbolicHotKeyMode(kHIHotKeyModeAllDisabled)` while
///   capturing so macOS `WindowServer` does NOT hijack `⌘Space`, `⌘Tab`, `⌃Space`, `F3`, `F4`, or `⌘H`.
/// - Installs an automatic `NSEvent` local monitor fallback while capturing: if `CGEventTap`
///   is active, upstream `return nil` prevents events from ever reaching the local monitor (zero
///   duplicates); if `CGEventTap` is unavailable (e.g. before TCC Accessibility is granted), the
///   local monitor seamlessly captures all keys, shortcuts, clicks, moves, and scrolls while
///   `btScreen` is frontmost without triggering AppKit menus (`⌘H`/`⌘Q`) or system error beeps.
/// - Privacy: never logs keystrokes, keycodes, or typed characters.
public final class MacInputCaptureEngine: InputCaptureBackend {

    // MARK: - Private Types

    /// Runtime-resolved CoreGraphics / SkyLight cursor control bridge.
    /// Enabling `"SetsCursorInBackground"` tells macOS WindowServer to honor `CGDisplayHideCursor`,
    /// `NSCursor.hide()`, and `CGAssociateMouseAndMouseCursorPosition(0)` even while `btScreen` stays
    /// cleanly in the background (so the Mac cursor is truly hidden & frozen AND our main window never pops up).
    private enum BackgroundCursorBridge {
        private typealias MainCIDFn = @convention(c) () -> UInt32
        private typealias SetPropFn = @convention(c) (UInt32, UInt32, CFString, CFTypeRef) -> CGError
        private typealias CursorVisibleFn = @convention(c) () -> boolean_t

        private static let cgHandle: UnsafeMutableRawPointer? = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            RTLD_LAZY
        )

        private static let mainConnectionIDFn: MainCIDFn? = {
            guard let handle = cgHandle, let sym = dlsym(handle, "CGSMainConnectionID") else { return nil }
            return unsafeBitCast(sym, to: MainCIDFn.self)
        }()

        private static let setConnectionPropertyFn: SetPropFn? = {
            guard let handle = cgHandle, let sym = dlsym(handle, "CGSSetConnectionProperty") else { return nil }
            return unsafeBitCast(sym, to: SetPropFn.self)
        }()

        private static let cursorIsVisibleFn: CursorVisibleFn? = {
            guard let handle = cgHandle, let sym = dlsym(handle, "CGCursorIsVisible") else { return nil }
            return unsafeBitCast(sym, to: CursorVisibleFn.self)
        }()

        static func enableBackgroundCursorControl() {
            guard let mainCID = mainConnectionIDFn, let setProp = setConnectionPropertyFn else { return }
            let cid = mainCID()
            guard cid != 0 else { return }
            _ = setProp(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        }

        static func isSystemCursorVisible() -> Bool? {
            guard let fn = cursorIsVisibleFn else { return nil }
            return fn() != 0
        }
    }

    private final class TapCallbackBox {
        weak var engine: MacInputCaptureEngine?

        init(engine: MacInputCaptureEngine) {
            self.engine = engine
        }
    }

    /// Transparent full-screen shield view that owns the macOS WindowServer cursor rectangle while
    /// capturing, guaranteeing an invisible cursor sprite even across app-activation transitions.
    private final class CaptureShieldView: NSView {
        static let invisibleCursor: NSCursor = {
            let size = NSSize(width: 16, height: 16)
            let image = NSImage(size: size)
            if let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 16,
                pixelsHigh: 16,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 16 * 4,
                bitsPerPixel: 32
            ) {
                if let ptr = rep.bitmapData {
                    memset(ptr, 0, 16 * 16 * 4)
                    // Set a single 1/255 alpha pixel (0.39% opacity — completely invisible to the eye)
                    // so Apple Silicon WindowServer never rejects the cursor bitmap as empty/blank.
                    ptr[3] = 1
                }
                image.addRepresentation(rep)
            }
            return NSCursor(image: image, hotSpot: NSPoint(x: 8, y: 8))
        }()

        private var trackingArea: NSTrackingArea?

        override var acceptsFirstResponder: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.cursorUpdate, .mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: Self.invisibleCursor)
        }

        override func cursorUpdate(with event: NSEvent) {
            Self.invisibleCursor.set()
        }

        override func mouseEntered(with event: NSEvent) {
            Self.invisibleCursor.set()
        }

        override func mouseMoved(with event: NSEvent) {
            Self.invisibleCursor.set()
        }

        override func mouseDown(with event: NSEvent) {
            Self.invisibleCursor.set()
        }

        override func mouseUp(with event: NSEvent) {
            Self.invisibleCursor.set()
        }

        override func keyDown(with event: NSEvent) {}

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            true
        }
    }

    /// Transparent borderless non-activating key panel ensuring `btScreen` can own WindowServer
    /// keyboard focus AND cursor ownership while capturing WITHOUT activating `btScreen` or raising
    /// its normal dashboard window above other apps on screen.
    internal final class CaptureKeyFocusPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func keyDown(with event: NSEvent) {}
        override func performKeyEquivalent(with event: NSEvent) -> Bool { true }
    }

    /// Fixed-capacity ring buffer of recent `CGEventTimestamp` values already handled by the global
    /// `CGEventTap`, preventing any possibility of duplicate keystrokes if an event also reaches
    /// `NSEvent.addLocalMonitorForEvents`.
    internal struct TapEventTimestampDeduplicator: Sendable {
        private static let capacity = 16
        private var ring: [UInt64] = Array(repeating: 0, count: capacity)
        private var writeIndex: Int = 0

        internal init() {}

        internal mutating func record(_ timestamp: UInt64) {
            guard timestamp != 0 else { return }
            ring[writeIndex] = timestamp
            writeIndex = (writeIndex + 1) % Self.capacity
        }

        internal func contains(_ timestamp: UInt64) -> Bool {
            guard timestamp != 0 else { return false }
            return ring.contains(timestamp)
        }

        internal mutating func reset() {
            for idx in ring.indices {
                ring[idx] = 0
            }
            writeIndex = 0
        }
    }

    // MARK: - Constants

    private static let escapeKeyCode: UInt16 = 53
    private static let tabKeyCode: UInt16 = 0x30
    private static let capsLockKeyCode: UInt16 = 0x39
    private static let functionGlobeKeyCode: UInt16 = 0x3F
    private static let tripleEscapeWindowSeconds: TimeInterval = 1.2
    private static let capsLockDebounceSeconds: TimeInterval = 0.16
    private static let syntheticCmdTabUserData: Int64 = 0x4254_5343_5254_4142 // "BTSCRTAB"
    private static let syntheticCursorSyncUserData: Int64 = 0x4254_5343_5243_5552 // "BTSCRCUR"

    // Device-dependent modifier masks from <IOKit/hidsystem/IOLLEvent.h>
    private static let deviceLeftControlMask: UInt64  = 0x0000_0001
    private static let deviceLeftShiftMask: UInt64    = 0x0000_0002
    private static let deviceRightShiftMask: UInt64   = 0x0000_0004
    private static let deviceLeftCommandMask: UInt64  = 0x0000_0008
    private static let deviceRightCommandMask: UInt64 = 0x0000_0010
    private static let deviceLeftAltMask: UInt64      = 0x0000_0020
    private static let deviceRightAltMask: UInt64     = 0x0000_0040
    private static let deviceRightControlMask: UInt64 = 0x0000_2000

    /// IMPORTANT: Never include `NX_SYSDEFINED` (14) in the background `CGEventTap`!
    /// Calling `NSEvent(cgEvent:)` on a CapsLock `NX_SYSDEFINED` event from a background thread
    /// invokes HIToolbox TSM input-source APIs that assert `dispatch_assert_queue(main)` and crash.
    private static let monitoredEventMask: CGEventMask = {
        let eventTypes: [CGEventType] = [
            .keyDown,
            .keyUp,
            .flagsChanged,
            .mouseMoved,
            .leftMouseDown,
            .leftMouseUp,
            .leftMouseDragged,
            .rightMouseDown,
            .rightMouseUp,
            .rightMouseDragged,
            .otherMouseDown,
            .otherMouseUp,
            .otherMouseDragged,
            .scrollWheel
        ]
        return eventTypes.reduce(CGEventMask(0)) { partial, type in
            partial | (CGEventMask(1) << CGEventMask(type.rawValue))
        }
    }()

    // MARK: - Synchronization & Queues

    private let stateLock = NSLock()
    private let cursorLock = NSLock()
    private let eventDispatchQueue = DispatchQueue(
        label: "com.btscreen.input.dispatch",
        qos: .userInteractive
    )

    // MARK: - Guarded State (protected by `stateLock` / `cursorLock`)

    private var _isCapturing: Bool = false
    private var _lockCursorWhileCapturing: Bool
    private var _cursorDisassociated: Bool = false
    private var _cgCursorHideCount: Int = 0         // Protected by `cursorLock` (strictly balanced on exit)
    private var _appKitCursorHideCount: Int = 0     // Protected by `cursorLock` (main-thread NSCursor hide/unhide)
    private var _lastVisibilityRecheckUptime: TimeInterval = 0
    private var _preCaptureCursorOrigin: CGPoint?
    private var _parkedCursorPoint: CGPoint?
    private var _lastWarpUptime: TimeInterval = 0
    private var _lastWarpVector: CGPoint = .zero
    private var _hotkey: HotkeyCombo = .defaultToggle
    private var _switchDeviceHotkey: HotkeyCombo = .defaultSwitchDevice
    private var _enableTripleEsc: Bool = true
    private var _enableCmdTabPassThrough: Bool = true
    private var _escTimestamps: [TimeInterval] = []
    private var _lastCapsLockTimestamp: TimeInterval = 0
    private var _fnKeyDownSolo: Bool = false

    private var _onCaptureStateChanged: ((Bool, CaptureExitReason?) -> Void)?
    private var _onInputEvent: ((CapturedInputEvent) -> Void)?
    private var _onToggleHotkeyPressed: (() -> Void)?
    private var _onSwitchDeviceHotkeyPressed: (() -> Void)?
    private var _onUncapturedMouseMoved: ((_ location: CGPoint, _ dx: Double, _ dy: Double, _ isLeftDragging: Bool) -> Void)?
    private var _onUncapturedLeftMouseUp: ((_ location: CGPoint) -> Void)?

    private var _eventTap: CFMachPort?
    private var _runLoopSource: CFRunLoopSource?
    private var _tapRunLoop: CFRunLoop?
    private var _tapThread: Thread?
    private var _tapExitSemaphore: DispatchSemaphore?
    private var _callbackBox: TapCallbackBox?
    private var _tapCreatedWithAccessibility: Bool = false
    private var _tapCreatedWithListenEvent: Bool = false
    private var _tapKeyTimestampDeduplicator = TapEventTimestampDeduplicator()

    // Main-thread owned symbolic hotkey suppression, focus shield & local fallback
    private var _symbolicHotKeyToken: UnsafeMutableRawPointer?
    private var _localEventMonitor: Any?
    private var _captureFocusWindow: CaptureKeyFocusPanel?
    private var _previousFrontmostApp: NSRunningApplication?
    private var _wasMainWindowTopmostBeforeCapture: Bool = false
    private var _didStealActivationForFallback: Bool = false
    private var _windowAboveMainWindowNumber: Int? = nil
    private var _localCommandKeyTokens: [UInt16: UInt64] = [:]
    private var _localCommandTokenCounter: UInt64 = 0
    private var _appDeactivateObserver: NSObjectProtocol?
    private var _appDidBecomeActiveObserver: NSObjectProtocol?
    private var _workspaceAppActivateObserver: NSObjectProtocol?
    private var _cursorWatchdogTimer: Timer?

    // MARK: - Notification Observers

    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    // MARK: - Public Properties

    public private(set) var isCapturing: Bool {
        get { stateLock.withLock { _isCapturing } }
        set { stateLock.withLock { _isCapturing = newValue } }
    }

    public var onCaptureStateChanged: ((Bool, CaptureExitReason?) -> Void)? {
        get { stateLock.withLock { _onCaptureStateChanged } }
        set { stateLock.withLock { _onCaptureStateChanged = newValue } }
    }

    public var onInputEvent: ((CapturedInputEvent) -> Void)? {
        get { stateLock.withLock { _onInputEvent } }
        set { stateLock.withLock { _onInputEvent = newValue } }
    }

    public var onToggleHotkeyPressed: (() -> Void)? {
        get { stateLock.withLock { _onToggleHotkeyPressed } }
        set { stateLock.withLock { _onToggleHotkeyPressed = newValue } }
    }

    public var onSwitchDeviceHotkeyPressed: (() -> Void)? {
        get { stateLock.withLock { _onSwitchDeviceHotkeyPressed } }
        set { stateLock.withLock { _onSwitchDeviceHotkeyPressed = newValue } }
    }

    public var onUncapturedMouseMoved: ((_ location: CGPoint, _ dx: Double, _ dy: Double, _ isLeftDragging: Bool) -> Void)? {
        get { stateLock.withLock { _onUncapturedMouseMoved } }
        set { stateLock.withLock { _onUncapturedMouseMoved = newValue } }
    }

    public var onUncapturedLeftMouseUp: ((_ location: CGPoint) -> Void)? {
        get { stateLock.withLock { _onUncapturedLeftMouseUp } }
        set { stateLock.withLock { _onUncapturedLeftMouseUp = newValue } }
    }

    // MARK: - Lifecycle

    public init(lockCursorWhileCapturing: Bool = true) {
        self._lockCursorWhileCapturing = lockCursorWhileCapturing
        BackgroundCursorBridge.enableBackgroundCursorControl()
        installSystemSafetyObservers()
    }

    deinit {
        removeSystemSafetyObservers()
        stopMonitoring()
        setCursorHidden(false)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
    }

    // MARK: - Public API

    public func updateLockCursor(_ lock: Bool) {
        var shouldLockNow = false
        var shouldUnlockNow = false

        stateLock.withLock {
            _lockCursorWhileCapturing = lock
            if _isCapturing {
                if lock && !_cursorDisassociated {
                    _cursorDisassociated = true
                    let currentOrigin = _preCaptureCursorOrigin ?? Self.currentCGMouseLocation()
                    _preCaptureCursorOrigin = currentOrigin
                    _parkedCursorPoint = Self.safeInteriorParkPoint(near: currentOrigin)
                    shouldLockNow = true
                } else if !lock && _cursorDisassociated {
                    _cursorDisassociated = false
                    _parkedCursorPoint = nil
                    shouldUnlockNow = true
                }
            }
        }

        if shouldLockNow {
            engageHardwareCursorLock()
            runOnMain { [weak self] in
                guard let self else { return }
                if let win = self._captureFocusWindow {
                    self.configureFocusWindowGeometryAndMouseShield(win, lockCursor: true)
                    win.orderFrontRegardless()
                }
                self.enforceMainThreadCursorInvisible(true)
                self.startCursorLockWatchdogIfNeeded()
            }
        } else if shouldUnlockNow {
            releaseHardwareCursorLock(warpTo: nil)
            runOnMain { [weak self] in
                guard let self else { return }
                self.stopCursorLockWatchdog()
                if let win = self._captureFocusWindow {
                    self.configureFocusWindowGeometryAndMouseShield(win, lockCursor: false)
                }
                self.enforceMainThreadCursorInvisible(false)
            }
        }
    }

    /// Returns `true` only when the active `CGEventTap` was created while Accessibility was trusted
    /// AND Accessibility remains trusted now. On macOS 15–27, `CGEvent.tapCreate` returns a non-nil
    /// mouse-only `CFMachPort` even when Accessibility is denied, so `_eventTap != nil` alone is NOT
    /// sufficient proof that background keyboard events will be delivered.
    public var hasKeyboardCapableGlobalTap: Bool {
        let tapTrustedAtCreation: Bool = stateLock.withLock {
            guard let tap = _eventTap, CFMachPortIsValid(tap) else { return false }
            return _tapCreatedWithAccessibility
        }
        return tapTrustedAtCreation && AXIsProcessTrusted()
    }

    internal static func shouldRecreateEventTap(
        hasValidTap: Bool,
        createdWithAX: Bool,
        createdWithListen: Bool,
        liveAX: Bool,
        liveListen: Bool
    ) -> Bool {
        if !hasValidTap { return true }
        if liveAX && !createdWithAX { return true }
        if liveListen && !createdWithListen { return true }
        return false
    }

    internal static func appKitScreenPoint(
        fromCGPoint cgPoint: CGPoint,
        primaryDisplayHeight: CGFloat = CGDisplayBounds(CGMainDisplayID()).height
    ) -> NSPoint {
        NSPoint(x: cgPoint.x, y: primaryDisplayHeight - cgPoint.y)
    }

    public func refreshMonitoringIfPermissionsUpgraded() {
        let liveAX = AXIsProcessTrusted()
        let liveListen = CGPreflightListenEventAccess()
        let plan: (hotkey: HotkeyCombo, enableTripleEsc: Bool)? = stateLock.withLock {
            guard _tapThread != Thread.current else { return nil }
            let hasValidTap = _eventTap.map(CFMachPortIsValid) ?? false
            guard Self.shouldRecreateEventTap(
                hasValidTap: hasValidTap,
                createdWithAX: _tapCreatedWithAccessibility,
                createdWithListen: _tapCreatedWithListenEvent,
                liveAX: liveAX,
                liveListen: liveListen
            ) else {
                return nil
            }
            return (_hotkey, _enableTripleEsc)
        }
        if let plan {
            try? startMonitoring(hotkey: plan.hotkey, enableTripleEsc: plan.enableTripleEsc)
        }
    }

    public func startMonitoring(hotkey: HotkeyCombo, enableTripleEsc: Bool) throws {
        let liveAX = AXIsProcessTrusted()
        let liveListen = CGPreflightListenEventAccess()
        var existingTapToReuse: CFMachPort?

        stateLock.withLock {
            _hotkey = hotkey
            _enableTripleEsc = enableTripleEsc
            _escTimestamps.removeAll()
            if let tap = _eventTap, CFMachPortIsValid(tap),
               !Self.shouldRecreateEventTap(
                    hasValidTap: true,
                    createdWithAX: _tapCreatedWithAccessibility,
                    createdWithListen: _tapCreatedWithListenEvent,
                    liveAX: liveAX,
                    liveListen: liveListen
               ) {
                existingTapToReuse = tap
            }
        }

        if let tap = existingTapToReuse {
            CGEvent.tapEnable(tap: tap, enable: true)
            return
        }

        teardownEventTapOnly()

        let startupSemaphore = DispatchSemaphore(value: 0)
        let exitSemaphore = DispatchSemaphore(value: 0)
        let box = TapCallbackBox(engine: self)
        var startupError: InputCaptureError?

        let thread = Thread { [weak self] in
            let retainedBox = box
            let userInfo = Unmanaged.passUnretained(retainedBox).toOpaque()

            let axAtCreate = AXIsProcessTrusted()
            let listenAtCreate = CGPreflightListenEventAccess()
            let tap = Self.createEventTap(userInfo: userInfo)
            guard let eventTap = tap else {
                if !axAtCreate {
                    startupError = .accessibilityOrInputMonitoringDenied
                } else {
                    startupError = .eventTapCreationFailed
                }
                startupSemaphore.signal()
                exitSemaphore.signal()
                return
            }

            guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0),
                  let runLoop = CFRunLoopGetCurrent()
            else {
                CFMachPortInvalidate(eventTap)
                startupError = .eventTapCreationFailed
                startupSemaphore.signal()
                exitSemaphore.signal()
                return
            }

            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: eventTap, enable: true)

            if let engine = self {
                engine.stateLock.withLock {
                    engine._eventTap = eventTap
                    engine._runLoopSource = source
                    engine._tapRunLoop = runLoop
                    engine._tapExitSemaphore = exitSemaphore
                    engine._callbackBox = retainedBox
                    engine._tapCreatedWithAccessibility = axAtCreate
                    engine._tapCreatedWithListenEvent = listenAtCreate
                    engine._tapKeyTimestampDeduplicator.reset()
                }
            } else {
                CGEvent.tapEnable(tap: eventTap, enable: false)
                CFRunLoopRemoveSource(runLoop, source, .commonModes)
                CFMachPortInvalidate(eventTap)
                startupSemaphore.signal()
                exitSemaphore.signal()
                return
            }

            startupSemaphore.signal()
            CFRunLoopRun()

            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(eventTap)
            exitSemaphore.signal()
            withExtendedLifetime(retainedBox) {}
        }

        thread.name = "com.btscreen.input.capture"
        thread.qualityOfService = .userInteractive

        stateLock.withLock {
            _tapThread = thread
        }

        thread.start()
        startupSemaphore.wait()

        if let error = startupError {
            stateLock.withLock {
                _tapThread = nil
                _tapExitSemaphore = nil
                _callbackBox = nil
                _tapCreatedWithAccessibility = false
                _tapCreatedWithListenEvent = false
            }
            throw error
        }
    }

    public func stopMonitoring() {
        setCapturing(false, reason: nil)
        teardownEventTapOnly()
    }

    /// Stops and invalidates only the background `CGEventTap` thread/Mach port without ending an
    /// active capture session, so upgrading permissions never aborts capture mid-entry.
    private func teardownEventTapOnly() {
        var tapToStop: CFMachPort?
        var sourceToRemove: CFRunLoopSource?
        var runLoopToStop: CFRunLoop?
        var threadToWait: Thread?
        var exitSemaphore: DispatchSemaphore?

        stateLock.withLock {
            tapToStop = _eventTap
            sourceToRemove = _runLoopSource
            runLoopToStop = _tapRunLoop
            threadToWait = _tapThread
            exitSemaphore = _tapExitSemaphore

            _eventTap = nil
            _runLoopSource = nil
            _tapRunLoop = nil
            _tapThread = nil
            _tapExitSemaphore = nil
            _callbackBox = nil
            _tapCreatedWithAccessibility = false
            _tapCreatedWithListenEvent = false
            _tapKeyTimestampDeduplicator.reset()
            _escTimestamps.removeAll()
        }

        if let tap = tapToStop {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl = runLoopToStop, let source = sourceToRemove {
            CFRunLoopRemoveSource(rl, source, .commonModes)
        }
        if let tap = tapToStop {
            CFMachPortInvalidate(tap)
        }
        if let rl = runLoopToStop {
            CFRunLoopStop(rl)
        }

        if let sem = exitSemaphore, threadToWait != Thread.current {
            _ = sem.wait(timeout: .now() + 1.0)
        }
    }

    public func updateHotkey(_ hotkey: HotkeyCombo, enableTripleEsc: Bool) {
        stateLock.withLock {
            _hotkey = hotkey
            _enableTripleEsc = enableTripleEsc
            _escTimestamps.removeAll()
        }
    }

    public func updateSwitchDeviceHotkey(_ hotkey: HotkeyCombo) {
        stateLock.withLock {
            _switchDeviceHotkey = hotkey
        }
    }

    public var isCmdTabPassThroughEnabled: Bool {
        stateLock.withLock { _enableCmdTabPassThrough }
    }

    public func updateCmdTabPassThrough(_ enabled: Bool) {
        stateLock.withLock {
            _enableCmdTabPassThrough = enabled
        }
    }

    public func enterCaptureAtEdge(anchorPoint: CGPoint) {
        refreshMonitoringIfPermissionsUpgraded()
        stateLock.withLock {
            _preCaptureCursorOrigin = anchorPoint
            _parkedCursorPoint = Self.safeInteriorParkPoint(near: anchorPoint)
        }
        setCapturing(true, reason: nil)
    }

    public func exitCaptureWarpingCursor(to targetPoint: CGPoint, reason: CaptureExitReason = .edgeTransition) {
        setCapturingInternal(false, reason: reason, cmdTabShift: nil, explicitExitPoint: targetPoint, asyncCallback: false)
    }

    public func setCapturing(_ enabled: Bool, reason: CaptureExitReason?) {
        setCapturingInternal(enabled, reason: reason, cmdTabShift: nil, explicitExitPoint: nil, asyncCallback: false)
    }

    private func setCapturingInternal(
        _ enabled: Bool,
        reason: CaptureExitReason?,
        cmdTabShift: Bool?,
        explicitExitPoint: CGPoint?,
        asyncCallback: Bool
    ) {
        var didChange = false
        var stateCallback: ((Bool, CaptureExitReason?) -> Void)?
        var shouldLockCursor = false
        var restoreOrigin: CGPoint?

        stateLock.withLock {
            guard _isCapturing != enabled else {
                if !enabled {
                    if _cursorDisassociated {
                        _cursorDisassociated = false
                    }
                    restoreOrigin = explicitExitPoint ?? _preCaptureCursorOrigin
                    _preCaptureCursorOrigin = nil
                    _parkedCursorPoint = nil
                }
                return
            }

            _isCapturing = enabled
            _escTimestamps.removeAll()
            _fnKeyDownSolo = false
            didChange = true
            stateCallback = _onCaptureStateChanged

            if enabled {
                let origin = _preCaptureCursorOrigin ?? Self.currentCGMouseLocation()
                _preCaptureCursorOrigin = origin
                if _lockCursorWhileCapturing {
                    _cursorDisassociated = true
                    _parkedCursorPoint = _parkedCursorPoint ?? Self.safeInteriorParkPoint(near: origin)
                    shouldLockCursor = true
                } else {
                    _cursorDisassociated = false
                    _parkedCursorPoint = nil
                }
            } else {
                _cursorDisassociated = false
                restoreOrigin = explicitExitPoint ?? _preCaptureCursorOrigin
                _preCaptureCursorOrigin = nil
                _parkedCursorPoint = nil
            }
        }

        if !didChange {
            if !enabled {
                releaseHardwareCursorLock(warpTo: explicitExitPoint ?? restoreOrigin)
                runOnMain { [weak self] in
                    self?.enforceMainThreadCursorInvisible(false)
                }
            }
            return
        }

        if enabled {
            refreshMonitoringIfPermissionsUpgraded()
            if shouldLockCursor {
                engageHardwareCursorLock()
            }
        } else {
            releaseHardwareCursorLock(warpTo: restoreOrigin)
        }

        runOnMain { [weak self] in
            guard let self else { return }
            self.applyMainThreadCaptureHooks(enabled: enabled, reason: reason)
            if !enabled, reason == .cmdTabSwitch, let hasShift = cmdTabShift {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                    self?.postSyntheticCmdTab(hasShift: hasShift)
                }
            }
        }

        if let callback = stateCallback {
            if asyncCallback {
                eventDispatchQueue.async {
                    callback(enabled, reason)
                }
            } else {
                callback(enabled, reason)
            }
        }
    }

    private static func currentCGMouseLocation() -> CGPoint {
        if let cgLoc = CGEvent(source: nil)?.location {
            return cgLoc
        }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }

    /// Computes a safe interior point at least 72pt away from display edges on the active display containing `point`
    /// so the parked cursor never triggers Mac Dock auto-show, Stage Manager, Menu Bar, or Hot Corners while capturing.
    private static func safeInteriorParkPoint(near point: CGPoint) -> CGPoint {
        var displayID: CGDirectDisplayID = CGMainDisplayID()
        var matchCount: UInt32 = 0
        var matchedDisplay: CGDirectDisplayID = 0
        if CGGetDisplaysWithPoint(point, 1, &matchedDisplay, &matchCount) == .success, matchCount > 0 {
            displayID = matchedDisplay
        }
        let bounds = CGDisplayBounds(displayID)
        let margin: CGFloat = 72.0
        let minX = bounds.minX + min(margin, bounds.width * 0.25)
        let maxX = bounds.maxX - min(margin, bounds.width * 0.25)
        let minY = bounds.minY + min(margin, bounds.height * 0.25)
        let maxY = bounds.maxY - min(margin, bounds.height * 0.25)
        return CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
    }

    private static func zeroLocalWarpSuppressionIntervals() {
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0.0
        CGEventSource(stateID: .hidSystemState)?.localEventsSuppressionInterval = 0.0
    }

    private func engageHardwareCursorLock() {
        BackgroundCursorBridge.enableBackgroundCursorControl()
        Self.zeroLocalWarpSuppressionIntervals()
        let beforePos = Self.currentCGMouseLocation()
        let parkTarget: CGPoint? = stateLock.withLock {
            guard _isCapturing && _lockCursorWhileCapturing else { return nil }
            let target = _parkedCursorPoint ?? Self.safeInteriorParkPoint(near: beforePos)
            _parkedCursorPoint = target
            let jump = CGPoint(x: target.x - beforePos.x, y: target.y - beforePos.y)
            if hypot(jump.x, jump.y) > 1.0 {
                _lastWarpUptime = ProcessInfo.processInfo.systemUptime
                _lastWarpVector = jump
            }
            return target
        }
        guard let parkTarget else { return }

        setCursorHidden(true)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
        if hypot(parkTarget.x - beforePos.x, parkTarget.y - beforePos.y) > 1.0 {
            CGWarpMouseCursorPosition(parkTarget)
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
        }
    }

    private func releaseHardwareCursorLock(warpTo destination: CGPoint?) {
        BackgroundCursorBridge.enableBackgroundCursorControl()
        Self.zeroLocalWarpSuppressionIntervals()
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        if let destination {
            CGWarpMouseCursorPosition(destination)
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        }
        setCursorHidden(false)
    }

    /// Checks whether a mouse move delta is a synthetic jump injected by `CGWarpMouseCursorPosition`,
    /// immediately re-pins the hardware cursor if `WindowServer` ever reset disassociation (even 1.5pt drift),
    /// and re-hides the cursor whenever live `CGCursorIsVisible()` reports that macOS made it visible.
    private func filterWarpAndKeepCursorPinned(liveLocation: CGPoint?, dx: Double, dy: Double) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        var needsRepinTo: CGPoint?
        var needsVisibilityRepair = false
        var isSyntheticWarpJump = false

        stateLock.withLock {
            guard _isCapturing && _lockCursorWhileCapturing else { return }
            if now - _lastWarpUptime < 0.045 {
                let warpMag = hypot(_lastWarpVector.x, _lastWarpVector.y)
                let moveMag = hypot(dx, dy)
                let dot = dx * Double(_lastWarpVector.x) + dy * Double(_lastWarpVector.y)
                if warpMag > 2.0 && dot > 0 && moveMag >= max(4.0, Double(warpMag) * 0.45) {
                    isSyntheticWarpJump = true
                    _lastWarpUptime = 0
                    _lastWarpVector = .zero
                    return
                }
            }

            if let liveLocation, let parked = _parkedCursorPoint {
                let drift = hypot(liveLocation.x - parked.x, liveLocation.y - parked.y)
                if drift > 1.5 {
                    _lastWarpUptime = now
                    _lastWarpVector = CGPoint(x: parked.x - liveLocation.x, y: parked.y - liveLocation.y)
                    needsRepinTo = parked
                }
            }

            if now - _lastVisibilityRecheckUptime >= 0.20 {
                _lastVisibilityRecheckUptime = now
                needsVisibilityRepair = true
            }
        }

        if let target = needsRepinTo {
            BackgroundCursorBridge.enableBackgroundCursorControl()
            Self.zeroLocalWarpSuppressionIntervals()
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            CGWarpMouseCursorPosition(target)
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            setCursorHidden(true)
            needsVisibilityRepair = true
        }

        if needsVisibilityRepair {
            BackgroundCursorBridge.enableBackgroundCursorControl()
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            if BackgroundCursorBridge.isSystemCursorVisible() == true {
                setCursorHidden(true)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let stillLocked = self.stateLock.withLock {
                    self._isCapturing && self._lockCursorWhileCapturing
                }
                guard stillLocked else { return }
                if let win = self._captureFocusWindow {
                    win.orderFrontRegardless()
                    if !win.isKeyWindow {
                        if AXIsProcessTrusted() {
                            self.acquireNonActivatingPanelKeyFocusIfHitVerified(win)
                        } else {
                            self.forceActivateCaptureProcess()
                        }
                    }
                    if let shield = win.contentView {
                        win.invalidateCursorRects(for: shield)
                    }
                    if self._didStealActivationForFallback {
                        self.keepMainDashboardWindowBuriedIfNeeded(excluding: win)
                    }
                }
                self.setCursorHidden(true)
                self.enforceMainThreadCursorInvisible(true)
            }
        }

        return !isSyntheticWarpJump
    }

    private func setCursorHidden(_ shouldHide: Bool) {
        cursorLock.withLock {
            BackgroundCursorBridge.enableBackgroundCursorControl()
            if shouldHide {
                let currentlyVisible = BackgroundCursorBridge.isSystemCursorVisible() ?? (_cgCursorHideCount == 0)
                if _cgCursorHideCount == 0 || (currentlyVisible && _cgCursorHideCount < 8) {
                    if CGDisplayHideCursor(CGDirectDisplayID(0)) == .success {
                        _cgCursorHideCount += 1
                    }
                }
            } else {
                while _cgCursorHideCount > 0 {
                    _ = CGDisplayShowCursor(CGDirectDisplayID(0))
                    _cgCursorHideCount -= 1
                }
                // Safety net: never leave the user's Mac cursor hidden on exit if any external counter lingered.
                var safetyAttempts = 0
                while BackgroundCursorBridge.isSystemCursorVisible() == false && safetyAttempts < 4 {
                    _ = CGDisplayShowCursor(CGDirectDisplayID(0))
                    safetyAttempts += 1
                }
            }
        }
    }

    private func postSyntheticCursorSyncAtParkedPoint() {
        let parked = stateLock.withLock { _parkedCursorPoint } ?? Self.currentCGMouseLocation()
        guard let moveEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: parked,
            mouseButton: .left
        ) else {
            return
        }
        moveEvent.setIntegerValueField(.mouseEventDeltaX, value: 0)
        moveEvent.setIntegerValueField(.mouseEventDeltaY, value: 0)
        moveEvent.setIntegerValueField(.eventSourceUserData, value: Self.syntheticCursorSyncUserData)
        moveEvent.post(tap: .cgSessionEventTap)
    }

    private func enforceMainThreadCursorInvisible(_ invisible: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.enforceMainThreadCursorInvisible(invisible)
            }
            return
        }
        cursorLock.withLock {
            BackgroundCursorBridge.enableBackgroundCursorControl()
            if invisible {
                if _appKitCursorHideCount == 0 {
                    NSCursor.hide()
                    _appKitCursorHideCount = 1
                }
                CaptureShieldView.invisibleCursor.set()
            } else {
                while _appKitCursorHideCount > 0 {
                    NSCursor.unhide()
                    _appKitCursorHideCount -= 1
                }
                NSCursor.arrow.set()
            }
        }
    }

    private func triggerCmdTabPassThroughExit(hasShift: Bool) {
        setCapturingInternal(
            false,
            reason: .cmdTabSwitch,
            cmdTabShift: hasShift,
            explicitExitPoint: nil,
            asyncCallback: !Thread.isMainThread
        )
    }

    private func postSyntheticCmdTab(hasShift: Bool) {
        guard !isCapturing else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        var flags: CGEventFlags = .maskCommand
        if hasShift {
            flags.insert(.maskShift)
        }
        guard let tabDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(Self.tabKeyCode), keyDown: true),
              let tabUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(Self.tabKeyCode), keyDown: false)
        else {
            return
        }
        tabDown.flags = flags
        tabUp.flags = flags
        tabDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticCmdTabUserData)
        tabUp.setIntegerValueField(.eventSourceUserData, value: Self.syntheticCmdTabUserData)
        tabDown.post(tap: .cghidEventTap)
        tabUp.post(tap: .cghidEventTap)
    }

    private static func isCmdTabChord(keyCode: UInt16, modifiers: HIDModifiers) -> Bool {
        guard keyCode == tabKeyCode else { return false }
        let hasCommand = modifiers.contains(.leftGUI) || modifiers.contains(.rightGUI)
        let hasControlOrAlt = modifiers.contains(.leftControl)
            || modifiers.contains(.rightControl)
            || modifiers.contains(.leftAlt)
            || modifiers.contains(.rightAlt)
        return hasCommand && !hasControlOrAlt
    }

    // MARK: - Main-Thread Symbolic HotKey Suppression & Zero-TCC Local Fallback

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    /// Inspects the real on-screen normal-layer (`layer == 0`) window stack before capture starts so we:
    /// 1. Know which app visually owns the top normal window (even if MenuBarPopover temporarily became active),
    /// 2. Know the exact window number immediately above `btScreen`'s dashboard window so we can keep the
    ///    dashboard window buried in the background without ever popping up on screen!
    private func snapshotVisualWindowOrderBeforeCapture() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        _previousFrontmostApp = nil
        _wasMainWindowTopmostBeforeCapture = false
        _windowAboveMainWindowNumber = nil

        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var topNormalPID: pid_t? = nil
            var lastNormalWindowAboveMine: Int? = nil

            for entry in infoList {
                guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                      let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                      let winNum = entry[kCGWindowNumber as String] as? Int
                else {
                    continue
                }
                if topNormalPID == nil {
                    topNormalPID = ownerPID
                }
                if ownerPID == myPID {
                    if topNormalPID == myPID {
                        _wasMainWindowTopmostBeforeCapture = true
                    } else {
                        _windowAboveMainWindowNumber = lastNormalWindowAboveMine
                    }
                    break
                } else {
                    lastNormalWindowAboveMine = winNum
                }
            }

            if let topPID = topNormalPID, topPID != myPID {
                _previousFrontmostApp = NSRunningApplication(processIdentifier: topPID)
            }
        }

        if _previousFrontmostApp == nil,
           let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != myPID {
            _previousFrontmostApp = front
            _wasMainWindowTopmostBeforeCapture = false
        }
    }

    private func keepMainDashboardWindowBuriedIfNeeded(excluding focusWindow: NSWindow?) {
        guard !_wasMainWindowTopmostBeforeCapture else { return }
        for win in NSApplication.shared.windows where win !== focusWindow && win.level == .normal && win.isVisible {
            if let aboveNum = _windowAboveMainWindowNumber {
                win.order(.below, relativeTo: aboveNum)
            } else if _previousFrontmostApp != nil {
                win.orderBack(nil)
            }
        }
    }

    /// Grants WindowServer key focus directly to our non-activating `CaptureKeyFocusPanel` without
    /// activating `btScreen` or raising the normal dashboard window. Posts a synthetic click only
    /// when `WindowServer` itself confirms `panel` is the frontmost hit-test window at the parked point.
    private func acquireNonActivatingPanelKeyFocusIfHitVerified(_ panel: CaptureKeyFocusPanel) {
        let (capturing, locked, parked) = stateLock.withLock {
            (_isCapturing, _lockCursorWhileCapturing, _parkedCursorPoint)
        }
        guard capturing else { return }

        panel.orderFrontRegardless()
        if !panel.isKeyWindow {
            panel.makeKey()
        }
        if let shield = panel.contentView {
            panel.makeFirstResponder(shield)
            panel.invalidateCursorRects(for: shield)
        }

        guard !panel.isKeyWindow, locked, AXIsProcessTrusted() else { return }
        let targetCGPoint = parked ?? Self.currentCGMouseLocation()
        let appKitPoint = Self.appKitScreenPoint(fromCGPoint: targetCGPoint)
        guard panel.windowNumber > 0,
              NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: 0) == panel.windowNumber
        else {
            return
        }

        guard let down = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: targetCGPoint,
            mouseButton: .left
        ), let up = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseUp,
            mouseCursorPosition: targetCGPoint,
            mouseButton: .left
        ) else {
            return
        }
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticCursorSyncUserData)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticCursorSyncUserData)
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }

    private func forceActivateCaptureProcess() {
        _didStealActivationForFallback = true
        if NSApplication.shared.activationPolicy() != .regular {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        if let focusPanel = _captureFocusWindow {
            focusPanel.makeKeyAndOrderFront(nil)
            if let shield = focusPanel.contentView {
                focusPanel.makeFirstResponder(shield)
            }
            keepMainDashboardWindowBuriedIfNeeded(excluding: focusPanel)
        }
    }

    private func startCursorLockWatchdogIfNeeded() {
        stopCursorLockWatchdog()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.20, repeats: true) { [weak self] _ in
            guard let self else { return }
            let (stillLocked, parked) = self.stateLock.withLock {
                (self._isCapturing && self._lockCursorWhileCapturing, self._parkedCursorPoint)
            }
            guard stillLocked else {
                self.stopCursorLockWatchdog()
                return
            }
            BackgroundCursorBridge.enableBackgroundCursorControl()
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            if let parked {
                let livePos = Self.currentCGMouseLocation()
                if hypot(livePos.x - parked.x, livePos.y - parked.y) > 1.5 {
                    Self.zeroLocalWarpSuppressionIntervals()
                    self.stateLock.withLock {
                        self._lastWarpUptime = ProcessInfo.processInfo.systemUptime
                        self._lastWarpVector = CGPoint(x: parked.x - livePos.x, y: parked.y - livePos.y)
                    }
                    CGWarpMouseCursorPosition(parked)
                    CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
                }
            }
            if BackgroundCursorBridge.isSystemCursorVisible() == true {
                self.setCursorHidden(true)
            }
            if let win = self._captureFocusWindow {
                win.orderFrontRegardless()
                if !win.isKeyWindow {
                    if AXIsProcessTrusted() {
                        self.acquireNonActivatingPanelKeyFocusIfHitVerified(win)
                    } else {
                        self.forceActivateCaptureProcess()
                    }
                }
                if let shield = win.contentView {
                    win.invalidateCursorRects(for: shield)
                }
                if self._didStealActivationForFallback {
                    self.keepMainDashboardWindowBuriedIfNeeded(excluding: win)
                }
            }
            self.enforceMainThreadCursorInvisible(true)
        }
        RunLoop.main.add(timer, forMode: .common)
        _cursorWatchdogTimer = timer
    }

    private func stopCursorLockWatchdog() {
        _cursorWatchdogTimer?.invalidate()
        _cursorWatchdogTimer = nil
    }

    private func applyMainThreadCaptureHooks(enabled: Bool, reason: CaptureExitReason? = nil) {
        if enabled {
            BackgroundCursorBridge.enableBackgroundCursorControl()
            let shouldLockCursor = stateLock.withLock { _lockCursorWhileCapturing }
            let liveAX = AXIsProcessTrusted()
            let canRelyOnTapAlone = hasKeyboardCapableGlobalTap
                && CGPreflightListenEventAccess()
                && !IsSecureEventInputEnabled()

            snapshotVisualWindowOrderBeforeCapture()
            _didStealActivationForFallback = false

            let focusPanel = ensureCaptureFocusWindow(lockCursor: shouldLockCursor)
            focusPanel.orderFrontRegardless()
            focusPanel.makeKey()
            if let shield = focusPanel.contentView {
                focusPanel.makeFirstResponder(shield)
                focusPanel.invalidateCursorRects(for: shield)
            }

            if _symbolicHotKeyToken == nil {
                _symbolicHotKeyToken = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabled))
            }
            installLocalFallbackMonitorIfNeeded()
            installDeactivateGuardIfNeeded()

            if !liveAX {
                forceActivateCaptureProcess()
            }

            if shouldLockCursor {
                enforceMainThreadCursorInvisible(true)
                engageHardwareCursorLock()
                if liveAX {
                    acquireNonActivatingPanelKeyFocusIfHitVerified(focusPanel)
                }
                postSyntheticCursorSyncAtParkedPoint()
                startCursorLockWatchdogIfNeeded()

                // Re-assert cursor lock, invisibility, and non-activating panel key focus across
                // initial WindowServer settle frames without raising the main dashboard window.
                for delayMs in [20, 65, 150] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                        guard let self else { return }
                        let activeLock = self.stateLock.withLock { self._isCapturing && self._lockCursorWhileCapturing }
                        guard activeLock else { return }
                        BackgroundCursorBridge.enableBackgroundCursorControl()
                        if let win = self._captureFocusWindow {
                            win.orderFrontRegardless()
                            if AXIsProcessTrusted() {
                                self.acquireNonActivatingPanelKeyFocusIfHitVerified(win)
                            }
                            if delayMs >= 65 && !win.isKeyWindow {
                                let needsFallbackActivation = !self.hasKeyboardCapableGlobalTap
                                    || !CGPreflightListenEventAccess()
                                    || IsSecureEventInputEnabled()
                                if needsFallbackActivation {
                                    self.forceActivateCaptureProcess()
                                }
                            }
                            if let shield = win.contentView {
                                win.invalidateCursorRects(for: shield)
                            }
                            if self._didStealActivationForFallback {
                                self.keepMainDashboardWindowBuriedIfNeeded(excluding: win)
                            }
                        }
                        self.enforceMainThreadCursorInvisible(true)
                        self.engageHardwareCursorLock()
                        self.postSyntheticCursorSyncAtParkedPoint()
                    }
                }
            } else if !canRelyOnTapAlone && !focusPanel.isKeyWindow {
                forceActivateCaptureProcess()
            }
        } else {
            stopCursorLockWatchdog()
            removeDeactivateGuard()
            removeLocalFallbackMonitor()
            _localCommandKeyTokens.removeAll()

            if let token = _symbolicHotKeyToken {
                PopSymbolicHotKeyMode(token)
                _symbolicHotKeyToken = nil
            }

            let wasPanelKey = _captureFocusWindow?.isKeyWindow ?? false
            _captureFocusWindow?.resignKey()
            _captureFocusWindow?.orderOut(nil)
            enforceMainThreadCursorInvisible(false)

            let wasDashboardTop = _wasMainWindowTopmostBeforeCapture
            let stoleActivation = _didStealActivationForFallback
            _wasMainWindowTopmostBeforeCapture = false
            _didStealActivationForFallback = false
            _windowAboveMainWindowNumber = nil

            if reason == .cmdTabSwitch {
                // Keep focus neutral while user holds ⌘ so synthetic ⌘+Tab opens Dock's live App Switcher HUD.
                _previousFrontmostApp = nil
            } else if (stoleActivation || wasPanelKey), let prev = _previousFrontmostApp {
                _previousFrontmostApp = nil
                if !prev.isTerminated {
                    if stoleActivation {
                        NSApplication.shared.yieldActivation(to: prev)
                    }
                    prev.activate()
                }
            } else {
                _previousFrontmostApp = nil
                if stoleActivation && wasDashboardTop {
                    NSApplication.shared.windows.first { $0.isVisible && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    @MainActor
    internal static func makeFocusPanelForTesting(lockCursor: Bool) -> NSPanel {
        let engine = MacInputCaptureEngine(lockCursorWhileCapturing: lockCursor)
        return engine.createConfiguredFocusPanel(lockCursor: lockCursor)
    }

    private func createConfiguredFocusPanel(lockCursor: Bool) -> CaptureKeyFocusPanel {
        let panel = CaptureKeyFocusPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Sit above Dock, StatusBar, and closing MenuBarExtra popovers so CaptureShieldView owns
        // cursor hit-testing and non-activating keyboard focus without ever raising normal windows.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.worksWhenModal = true
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        let shieldView = CaptureShieldView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        shieldView.autoresizingMask = [.width, .height]
        panel.contentView = shieldView
        configureFocusWindowGeometryAndMouseShield(panel, lockCursor: lockCursor)
        return panel
    }

    private func ensureCaptureFocusWindow(lockCursor: Bool) -> CaptureKeyFocusPanel {
        if let existing = _captureFocusWindow {
            configureFocusWindowGeometryAndMouseShield(existing, lockCursor: lockCursor)
            return existing
        }
        let panel = createConfiguredFocusPanel(lockCursor: lockCursor)
        _captureFocusWindow = panel
        return panel
    }

    private func configureFocusWindowGeometryAndMouseShield(_ window: NSWindow, lockCursor: Bool) {
        if lockCursor {
            let unionFrame = NSScreen.screens.reduce(NSRect.null) { partial, screen in
                partial.union(screen.frame)
            }
            let resolvedFrame = unionFrame.isNull
                ? NSRect(x: 0, y: 0, width: 1920, height: 1080)
                : unionFrame
            // Alpha 0.008 (~2/255 in 8-bit RGBA backing store): visually imperceptible yet strictly above
            // Quartz's 1/255 transparency threshold (unlike 0.001 which quantizes to 0 and becomes click-through!).
            window.backgroundColor = NSColor(white: 0.0, alpha: 0.008)
            window.ignoresMouseEvents = false
            window.setFrame(resolvedFrame, display: false)
            if let shield = window.contentView {
                window.invalidateCursorRects(for: shield)
            }
        } else {
            window.backgroundColor = .clear
            window.ignoresMouseEvents = true
            if let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
                window.setFrame(NSRect(x: frame.midX, y: frame.maxY - 2, width: 1, height: 1), display: false)
            }
        }
    }

    private func installDeactivateGuardIfNeeded() {
        if _workspaceAppActivateObserver == nil {
            _workspaceAppActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                let activeLock = self.stateLock.withLock { self._isCapturing && self._lockCursorWhileCapturing }
                guard activeLock else { return }
                // Any foreground app switch in macOS can cause WindowServer to reset cursor association/visibility;
                // immediately re-assert background cursor lock + invisibility without stealing focus.
                BackgroundCursorBridge.enableBackgroundCursorControl()
                self.engageHardwareCursorLock()
                self.setCursorHidden(true)
                self.enforceMainThreadCursorInvisible(true)
                if let win = self._captureFocusWindow {
                    win.orderFrontRegardless()
                    if let shield = win.contentView {
                        win.invalidateCursorRects(for: shield)
                    }
                }
            }
        }

        if _appDidBecomeActiveObserver == nil {
            _appDidBecomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                let activeLock = self.stateLock.withLock { self._isCapturing && self._lockCursorWhileCapturing }
                guard activeLock else { return }
                if let win = self._captureFocusWindow {
                    win.orderFrontRegardless()
                    if self._didStealActivationForFallback {
                        if !win.isKeyWindow { win.makeKey() }
                        self.keepMainDashboardWindowBuriedIfNeeded(excluding: win)
                    }
                    if let shield = win.contentView {
                        win.invalidateCursorRects(for: shield)
                    }
                }
                self.enforceMainThreadCursorInvisible(true)
                self.engageHardwareCursorLock()
            }
        }

        guard _appDeactivateObserver == nil else { return }
        _appDeactivateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let (capturing, cursorLocked) = self.stateLock.withLock {
                (self._isCapturing, self._cursorDisassociated)
            }
            guard capturing else { return }
            if cursorLocked {
                BackgroundCursorBridge.enableBackgroundCursorControl()
                self.engageHardwareCursorLock()
                self.setCursorHidden(true)
                self.enforceMainThreadCursorInvisible(true)
                if let win = self._captureFocusWindow {
                    if AXIsProcessTrusted() {
                        self.acquireNonActivatingPanelKeyFocusIfHitVerified(win)
                    } else {
                        self.forceActivateCaptureProcess()
                    }
                }
            } else if !self.hasKeyboardCapableGlobalTap {
                // Without cursor lock or keyboard-capable CGEventTap, losing focus means we can no
                // longer capture keys — exit cleanly instead of leaving a misleading HUD on screen.
                self.setCapturing(false, reason: .permissionRevoked)
            }
        }
    }

    private func removeDeactivateGuard() {
        if let wsObs = _workspaceAppActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wsObs)
            _workspaceAppActivateObserver = nil
        }
        if let obs = _appDeactivateObserver {
            NotificationCenter.default.removeObserver(obs)
            _appDeactivateObserver = nil
        }
        if let activeObs = _appDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(activeObs)
            _appDidBecomeActiveObserver = nil
        }
    }

    private func installLocalFallbackMonitorIfNeeded() {
        guard _localEventMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .keyDown,
            .keyUp,
            .flagsChanged,
            .systemDefined,
            .mouseMoved,
            .leftMouseDown,
            .leftMouseUp,
            .leftMouseDragged,
            .rightMouseDown,
            .rightMouseUp,
            .rightMouseDragged,
            .otherMouseDown,
            .otherMouseUp,
            .otherMouseDragged,
            .scrollWheel
        ]
        _localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] nsEvent in
            guard let self else { return nsEvent }
            return self.handleLocalNSEvent(nsEvent)
        }
    }

    private func removeLocalFallbackMonitor() {
        if let monitor = _localEventMonitor {
            NSEvent.removeMonitor(monitor)
            _localEventMonitor = nil
        }
    }

    /// Fallback capture path when `CGEventTap` did not swallow the event (e.g. Accessibility not yet granted).
    /// Note: When `CGEventTap` IS active, it returns `nil` upstream so events never reach this monitor.
    private func handleLocalNSEvent(_ nsEvent: NSEvent) -> NSEvent? {
        if nsEvent.cgEvent?.getIntegerValueField(.eventSourceUserData) == MacInputInjector.injectedEventUserData {
            return nsEvent
        }
        let capturing = stateLock.withLock { _isCapturing }
        guard capturing else { return nsEvent }

        switch nsEvent.type {
        case .keyDown:
            if let cgTS = nsEvent.cgEvent?.timestamp, cgTS != 0,
               stateLock.withLock({ _tapKeyTimestampDeduplicator.contains(cgTS) }) {
                return nil
            }
            let keyCode = nsEvent.keyCode
            let modifiers = Self.hidModifiers(fromNSEventFlags: nsEvent.modifierFlags)
            let isRepeat = nsEvent.isARepeat

            let (matchedHotkey, toggleCallback, matchedSwitch, switchCallback, cmdTabPassThrough) = stateLock.withLock {
                () -> (Bool, (() -> Void)?, Bool, (() -> Void)?, Bool) in
                let mToggle = _hotkey.matches(keyCode: keyCode, modifiers: modifiers)
                let mSwitch = _switchDeviceHotkey.matches(keyCode: keyCode, modifiers: modifiers)
                return (
                    mToggle,
                    mToggle ? _onToggleHotkeyPressed : nil,
                    mSwitch,
                    mSwitch ? _onSwitchDeviceHotkeyPressed : nil,
                    _enableCmdTabPassThrough
                )
            }
            if matchedHotkey {
                if !isRepeat, let toggleCallback {
                    eventDispatchQueue.async { toggleCallback() }
                }
                return nil
            }
            if matchedSwitch {
                if !isRepeat, let switchCallback {
                    eventDispatchQueue.async { switchCallback() }
                }
                return nil
            }

            stateLock.withLock { _fnKeyDownSolo = false }

            if cmdTabPassThrough && Self.isCmdTabChord(keyCode: keyCode, modifiers: modifiers) {
                if isRepeat { return nil }
                let hasShift = modifiers.contains(.leftShift) || modifiers.contains(.rightShift)
                triggerCmdTabPassThroughExit(hasShift: hasShift)
                return nil
            }

            if keyCode == Self.escapeKeyCode && !isRepeat {
                if checkAndTriggerTripleEscapeExit() {
                    return nil
                }
            }

            // macOS AppKit suppresses `.keyUp` whenever `.command` (⌘) is held! Synthesize a clean
            // release after 65ms (and on ⌘ release) so ⌘+Space, ⌘+C, ⌘+V never leave stuck keys.
            if nsEvent.modifierFlags.contains(.command) {
                if isRepeat { return nil }
                _localCommandTokenCounter &+= 1
                let token = _localCommandTokenCounter
                _localCommandKeyTokens[keyCode] = token
                emitInputEvent(.keyDown(macKeyCode: keyCode, modifiers: modifiers))
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(65)) { [weak self] in
                    guard let self, self._localCommandKeyTokens[keyCode] == token else { return }
                    self._localCommandKeyTokens.removeValue(forKey: keyCode)
                    let liveMods = Self.hidModifiers(fromNSEventFlags: NSEvent.modifierFlags)
                    self.emitInputEvent(.keyUp(macKeyCode: keyCode, modifiers: liveMods))
                }
                return nil
            }

            emitInputEvent(.keyDown(macKeyCode: keyCode, modifiers: modifiers))
            return nil

        case .keyUp:
            if let cgTS = nsEvent.cgEvent?.timestamp, cgTS != 0,
               stateLock.withLock({ _tapKeyTimestampDeduplicator.contains(cgTS) }) {
                return nil
            }
            let keyCode = nsEvent.keyCode
            _localCommandKeyTokens.removeValue(forKey: keyCode)
            let modifiers = Self.hidModifiers(fromNSEventFlags: nsEvent.modifierFlags)
            emitInputEvent(.keyUp(macKeyCode: keyCode, modifiers: modifiers))
            return nil

        case .flagsChanged:
            if let cgTS = nsEvent.cgEvent?.timestamp, cgTS != 0,
               stateLock.withLock({ _tapKeyTimestampDeduplicator.contains(cgTS) }) {
                return nil
            }
            let keyCode = nsEvent.keyCode
            if keyCode == Self.capsLockKeyCode {
                handleCapsLockFlagEvent()
                return nil
            }
            if keyCode == Self.functionGlobeKeyCode {
                handleFunctionGlobeFlagEvent(isDown: nsEvent.modifierFlags.contains(.function))
                return nil
            }
            let modifiers = Self.hidModifiers(fromNSEventFlags: nsEvent.modifierFlags)
            if !nsEvent.modifierFlags.contains(.command), !_localCommandKeyTokens.isEmpty {
                let pendingKeys = Array(_localCommandKeyTokens.keys)
                _localCommandKeyTokens.removeAll()
                for pendingKey in pendingKeys {
                    emitInputEvent(.keyUp(macKeyCode: pendingKey, modifiers: modifiers))
                }
            }
            emitInputEvent(.flagsChanged(modifiers: modifiers))
            return nil

        case .systemDefined:
            if let (usage, isDown) = Self.extractMediaConsumerEvent(fromNSEvent: nsEvent) {
                emitInputEvent(.consumerKey(usage: usage, isDown: isDown))
                return nil
            }
            return nsEvent

        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if nsEvent.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.syntheticCursorSyncUserData {
                return nsEvent
            }
            let dx = Double(nsEvent.deltaX)
            let dy = Double(nsEvent.deltaY)
            let liveCG = Self.currentCGMouseLocation()
            if (dx != 0 || dy != 0), filterWarpAndKeepCursorPinned(liveLocation: liveCG, dx: dx, dy: dy) {
                emitInputEvent(.mouseMove(dx: dx, dy: dy))
            }
            return nil

        case .leftMouseDown:
            if nsEvent.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.syntheticCursorSyncUserData {
                return nsEvent
            }
            // If cursor is not locked, allow clicking btScreen's own UI buttons; when locked, forward to iPhone.
            let locked = stateLock.withLock { _cursorDisassociated }
            guard locked else { return nsEvent }
            emitInputEvent(.mouseButton(button: .left, isDown: true))
            return nil

        case .leftMouseUp:
            if nsEvent.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.syntheticCursorSyncUserData {
                return nsEvent
            }
            let locked = stateLock.withLock { _cursorDisassociated }
            guard locked else { return nsEvent }
            emitInputEvent(.mouseButton(button: .left, isDown: false))
            return nil

        case .rightMouseDown:
            emitInputEvent(.mouseButton(button: .right, isDown: true))
            return nil

        case .rightMouseUp:
            emitInputEvent(.mouseButton(button: .right, isDown: false))
            return nil

        case .otherMouseDown, .otherMouseUp:
            if nsEvent.buttonNumber == 2 {
                emitInputEvent(.mouseButton(button: .middle, isDown: nsEvent.type == .otherMouseDown))
            }
            return nil

        case .scrollWheel:
            let isContinuous = nsEvent.hasPreciseScrollingDeltas
            let dx = Double(nsEvent.scrollingDeltaX)
            let dy = Double(nsEvent.scrollingDeltaY)
            if dx != 0 || dy != 0 {
                emitInputEvent(.scroll(deltaX: dx, deltaY: dy, isContinuous: isContinuous))
            }
            return nil

        default:
            return nsEvent
        }
    }

    // MARK: - Event Tap Setup

    private static func createEventTap(userInfo: UnsafeMutableRawPointer) -> CFMachPort? {
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else {
                return Unmanaged.passUnretained(event)
            }
            let box = Unmanaged<TapCallbackBox>.fromOpaque(refcon).takeUnretainedValue()
            guard let engine = box.engine else {
                return Unmanaged.passUnretained(event)
            }
            return engine.handleTapEvent(type: type, event: event)
        }

        // IMPORTANT: Prefer `.cgSessionEventTap`! On macOS, `.cgSessionEventTap` delivers BOTH keyboard
        // and mouse events when Accessibility (`AXIsProcessTrusted`) is granted, whereas `.cghidEventTap`
        // silently filters out ALL keyboard events if Input Monitoring (`kTCCServiceListenEvent`) is off.
        if let sessionTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: monitoredEventMask,
            callback: callback,
            userInfo: userInfo
        ) {
            return sessionTap
        }

        return CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: monitoredEventMask,
            callback: callback,
            userInfo: userInfo
        )
    }

    // MARK: - Event Handling (Runs on Tap Background Thread)

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tap = stateLock.withLock { _eventTap }
            if let tap = tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Never re-intercept events injected by MacInputInjector (remote Windows -> Mac reverse control).
        if event.getIntegerValueField(.eventSourceUserData) == MacInputInjector.injectedEventUserData {
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticCmdTabUserData {
                return Unmanaged.passUnretained(event)
            }

            let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let modifiers = Self.hidModifiers(from: event.flags)
            let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

            let (matchedHotkey, toggleCallback, matchedSwitch, switchCallback, capturing, cmdTabPassThrough) = stateLock.withLock {
                () -> (Bool, (() -> Void)?, Bool, (() -> Void)?, Bool, Bool) in
                let mToggle = _hotkey.matches(keyCode: keyCode, modifiers: modifiers)
                let mSwitch = _switchDeviceHotkey.matches(keyCode: keyCode, modifiers: modifiers)
                return (
                    mToggle,
                    mToggle ? _onToggleHotkeyPressed : nil,
                    mSwitch,
                    mSwitch ? _onSwitchDeviceHotkeyPressed : nil,
                    _isCapturing,
                    _enableCmdTabPassThrough
                )
            }

            if matchedHotkey {
                stateLock.withLock { _tapKeyTimestampDeduplicator.record(event.timestamp) }
                if !isAutoRepeat, let toggleCallback = toggleCallback {
                    eventDispatchQueue.async {
                        toggleCallback()
                    }
                }
                return nil
            }

            if matchedSwitch {
                // While capturing OR when >=2 devices are connected, allow instant ⌃⌥⌘Tab primary device switch!
                if capturing {
                    stateLock.withLock { _tapKeyTimestampDeduplicator.record(event.timestamp) }
                    if !isAutoRepeat, let switchCallback = switchCallback {
                        eventDispatchQueue.async {
                            switchCallback()
                        }
                    }
                    return nil
                }
                if !isAutoRepeat, let switchCallback = switchCallback {
                    stateLock.withLock { _tapKeyTimestampDeduplicator.record(event.timestamp) }
                    eventDispatchQueue.async {
                        switchCallback()
                    }
                    return nil
                }
            }

            guard capturing else {
                return Unmanaged.passUnretained(event)
            }

            stateLock.withLock {
                _fnKeyDownSolo = false
                _tapKeyTimestampDeduplicator.record(event.timestamp)
            }

            if cmdTabPassThrough && Self.isCmdTabChord(keyCode: keyCode, modifiers: modifiers) {
                if isAutoRepeat { return nil }
                let hasShift = modifiers.contains(.leftShift) || modifiers.contains(.rightShift)
                triggerCmdTabPassThroughExit(hasShift: hasShift)
                return nil
            }

            if keyCode == Self.escapeKeyCode && !isAutoRepeat {
                if checkAndTriggerTripleEscapeExit() {
                    return nil
                }
            }

            emitInputEvent(.keyDown(macKeyCode: keyCode, modifiers: modifiers))
            return nil
        }

        if type == .keyUp && event.getIntegerValueField(.eventSourceUserData) == Self.syntheticCmdTabUserData {
            return Unmanaged.passUnretained(event)
        }

        if (type == .mouseMoved || type == .leftMouseDragged || type == .leftMouseDown || type == .leftMouseUp)
            && event.getIntegerValueField(.eventSourceUserData) == Self.syntheticCursorSyncUserData {
            return Unmanaged.passUnretained(event)
        }

        var uncapturedMoveCallback: ((_ location: CGPoint, _ dx: Double, _ dy: Double, _ isLeftDragging: Bool) -> Void)?
        var uncapturedLeftUpCallback: ((_ location: CGPoint) -> Void)?
        let capturing: Bool = stateLock.withLock {
            if _isCapturing {
                return true
            }
            if type == .mouseMoved || type == .leftMouseDragged {
                uncapturedMoveCallback = _onUncapturedMouseMoved
            } else if type == .leftMouseUp {
                uncapturedLeftUpCallback = _onUncapturedLeftMouseUp
            }
            return false
        }
        guard capturing else {
            if let uncapturedMoveCallback {
                let location = event.location
                let dx = event.getDoubleValueField(.mouseEventDeltaX)
                let dy = event.getDoubleValueField(.mouseEventDeltaY)
                let isDragging = (type == .leftMouseDragged)
                eventDispatchQueue.async {
                    uncapturedMoveCallback(location, dx, dy, isDragging)
                }
            } else if let uncapturedLeftUpCallback {
                let location = event.location
                eventDispatchQueue.async {
                    uncapturedLeftUpCallback(location)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .keyUp:
            stateLock.withLock { _tapKeyTimestampDeduplicator.record(event.timestamp) }
            let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let modifiers = Self.hidModifiers(from: event.flags)
            emitInputEvent(.keyUp(macKeyCode: keyCode, modifiers: modifiers))
            return nil

        case .flagsChanged:
            stateLock.withLock { _tapKeyTimestampDeduplicator.record(event.timestamp) }
            let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags

            if keyCode == Self.capsLockKeyCode {
                handleCapsLockFlagEvent()
                return nil
            }

            if keyCode == Self.functionGlobeKeyCode {
                handleFunctionGlobeFlagEvent(isDown: flags.contains(.maskSecondaryFn))
                return nil
            }

            let modifiers = Self.hidModifiers(from: flags)
            emitInputEvent(.flagsChanged(modifiers: modifiers))
            return nil

        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticCursorSyncUserData {
                return Unmanaged.passUnretained(event)
            }
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            if (dx != 0 || dy != 0), filterWarpAndKeepCursorPinned(liveLocation: event.location, dx: dx, dy: dy) {
                emitInputEvent(.mouseMove(dx: dx, dy: dy))
            }
            return nil

        case .leftMouseDown:
            emitInputEvent(.mouseButton(button: .left, isDown: true))
            return nil

        case .leftMouseUp:
            emitInputEvent(.mouseButton(button: .left, isDown: false))
            return nil

        case .rightMouseDown:
            emitInputEvent(.mouseButton(button: .right, isDown: true))
            return nil

        case .rightMouseUp:
            emitInputEvent(.mouseButton(button: .right, isDown: false))
            return nil

        case .otherMouseDown, .otherMouseUp:
            let buttonNumber = event.getIntegerValueField(.mouseEventButtonNumber)
            if buttonNumber == 2 {
                emitInputEvent(.mouseButton(button: .middle, isDown: type == .otherMouseDown))
            }
            return nil

        case .scrollWheel:
            let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let dx: Double
            let dy: Double
            if isContinuous {
                dy = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
                dx = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            } else {
                dy = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
                dx = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            }
            if dx != 0 || dy != 0 {
                emitInputEvent(.scroll(deltaX: dx, deltaY: dy, isContinuous: isContinuous))
            }
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleCapsLockFlagEvent() {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldEmit: Bool = stateLock.withLock {
            guard now - _lastCapsLockTimestamp > Self.capsLockDebounceSeconds else { return false }
            _lastCapsLockTimestamp = now
            return true
        }
        if shouldEmit {
            emitInputEvent(.capsLockToggle)
        }
    }

    private func handleFunctionGlobeFlagEvent(isDown: Bool) {
        let shouldTriggerSwitch: Bool = stateLock.withLock {
            if isDown {
                _fnKeyDownSolo = true
                return false
            } else {
                let wasSolo = _fnKeyDownSolo
                _fnKeyDownSolo = false
                return wasSolo
            }
        }
        if shouldTriggerSwitch {
            // Emit universal ⌃+Space input-method switch chord over HID Keyboard channel.
            emitInputEvent(.capsLockToggle)
        }
    }

    private func checkAndTriggerTripleEscapeExit() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        var triggered = false
        var stateCallback: ((Bool, CaptureExitReason?) -> Void)?

        var restoreOrigin: CGPoint?
        stateLock.withLock {
            guard _isCapturing && _enableTripleEsc else { return }
            _escTimestamps.removeAll { now - $0 > Self.tripleEscapeWindowSeconds }
            _escTimestamps.append(now)

            if _escTimestamps.count >= 3 {
                _escTimestamps.removeAll()
                _isCapturing = false
                _cursorDisassociated = false
                _fnKeyDownSolo = false
                restoreOrigin = _preCaptureCursorOrigin
                _preCaptureCursorOrigin = nil
                _parkedCursorPoint = nil
                triggered = true
                stateCallback = _onCaptureStateChanged
            }
        }

        if triggered {
            releaseHardwareCursorLock(warpTo: restoreOrigin)
            runOnMain { [weak self] in
                self?.applyMainThreadCaptureHooks(enabled: false, reason: .tripleEscape)
            }
            if let callback = stateCallback {
                eventDispatchQueue.async {
                    callback(false, .tripleEscape)
                }
            }
        }

        return triggered
    }

    private func emitInputEvent(_ inputEvent: CapturedInputEvent) {
        let callback = stateLock.withLock { _onInputEvent }
        guard let callback = callback else { return }
        eventDispatchQueue.async {
            callback(inputEvent)
        }
    }

    private static func extractMediaConsumerEvent(fromNSEvent nsEvent: NSEvent) -> (usage: UInt16, isDown: Bool)? {
        guard nsEvent.type == .systemDefined,
              nsEvent.subtype.rawValue == 8 // NX_SUBTYPE_AUX_CONTROL_BUTTONS
        else {
            return nil
        }
        let data1 = nsEvent.data1
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isRepeat = (keyFlags & 0x0001) != 0

        guard keyState == 0x0A || keyState == 0x0B else { return nil }
        if isRepeat && keyState == 0x0A { return nil }
        let isDown = (keyState == 0x0A)

        let usage: UInt16
        switch keyCode {
        case 0:       usage = 0x00E9 // Volume Increment
        case 1:       usage = 0x00EA // Volume Decrement
        case 7:       usage = 0x00E2 // Mute
        case 16:      usage = 0x00CD // Play/Pause
        case 17, 19:  usage = 0x00B5 // Scan Next Track
        case 18, 20:  usage = 0x00B6 // Scan Previous Track
        default:      return nil
        }
        return (usage, isDown)
    }

    // MARK: - Modifier Translation

    private static func hidModifiers(from flags: CGEventFlags) -> HIDModifiers {
        hidModifiers(rawBits: flags.rawValue,
                     hasControl: flags.contains(.maskControl),
                     hasShift: flags.contains(.maskShift),
                     hasAlt: flags.contains(.maskAlternate),
                     hasCommand: flags.contains(.maskCommand))
    }

    private static func hidModifiers(fromNSEventFlags flags: NSEvent.ModifierFlags) -> HIDModifiers {
        hidModifiers(rawBits: UInt64(flags.rawValue),
                     hasControl: flags.contains(.control),
                     hasShift: flags.contains(.shift),
                     hasAlt: flags.contains(.option),
                     hasCommand: flags.contains(.command))
    }

    private static func hidModifiers(
        rawBits: UInt64,
        hasControl: Bool,
        hasShift: Bool,
        hasAlt: Bool,
        hasCommand: Bool
    ) -> HIDModifiers {
        var modifiers: HIDModifiers = []

        if hasControl {
            let left = (rawBits & deviceLeftControlMask) != 0
            let right = (rawBits & deviceRightControlMask) != 0
            if left { modifiers.insert(.leftControl) }
            if right { modifiers.insert(.rightControl) }
            if !left && !right { modifiers.insert(.leftControl) }
        }

        if hasShift {
            let left = (rawBits & deviceLeftShiftMask) != 0
            let right = (rawBits & deviceRightShiftMask) != 0
            if left { modifiers.insert(.leftShift) }
            if right { modifiers.insert(.rightShift) }
            if !left && !right { modifiers.insert(.leftShift) }
        }

        if hasAlt {
            let left = (rawBits & deviceLeftAltMask) != 0
            let right = (rawBits & deviceRightAltMask) != 0
            if left { modifiers.insert(.leftAlt) }
            if right { modifiers.insert(.rightAlt) }
            if !left && !right { modifiers.insert(.leftAlt) }
        }

        if hasCommand {
            let left = (rawBits & deviceLeftCommandMask) != 0
            let right = (rawBits & deviceRightCommandMask) != 0
            if left { modifiers.insert(.leftGUI) }
            if right { modifiers.insert(.rightGUI) }
            if !left && !right { modifiers.insert(.leftGUI) }
        }

        return modifiers
    }

    // MARK: - System Sleep / Screen Lock Safety Listeners

    private func installSystemSafetyObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let workspaceNotifications: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification
        ]

        for name in workspaceNotifications {
            let token = workspaceCenter.addObserver(
                forName: name,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self = self else { return }
                if self.isCapturing {
                    self.setCapturing(false, reason: .systemSleepOrLock)
                }
            }
            workspaceObservers.append(token)
        }

        let screenLockToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            if self.isCapturing {
                self.setCapturing(false, reason: .systemSleepOrLock)
            }
        }
        distributedObservers.append(screenLockToken)
    }

    private func removeSystemSafetyObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            workspaceCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()

        let distributedCenter = DistributedNotificationCenter.default()
        for token in distributedObservers {
            distributedCenter.removeObserver(token)
        }
        distributedObservers.removeAll()
    }
}
