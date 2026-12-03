import Foundation

// MARK: - Virtual Display Geometry & Edge Routing Contracts

/// Axis-aligned rectangle in CoreGraphics global logical screen coordinates
/// (origin `(0, 0)` at top-left of primary display; `x` increases right, `y` increases down).
public struct DisplayRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { min(x, x + width) }
    public var maxX: Double { max(x, x + width) }
    public var minY: Double { min(y, y + height) }
    public var maxY: Double { max(y, y + height) }
    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }

    public func contains(x: Double, y: Double) -> Bool {
        x >= minX && x <= maxX && y >= minY && y <= maxY
    }
}

/// Resolved virtual display frame and connection state for a configured mobile device.
public struct VirtualDeviceDisplay: Equatable, Sendable, Identifiable {
    public let id: String
    public let alias: String
    public let isConnected: Bool
    public let placement: DeviceScreenPlacement
    public let frame: DisplayRect
    public let pointerWidth: Double
    public let pointerHeight: Double

    public init(
        id: String,
        alias: String,
        isConnected: Bool,
        placement: DeviceScreenPlacement,
        frame: DisplayRect,
        pointerWidth: Double? = nil,
        pointerHeight: Double? = nil
    ) {
        self.id = id
        self.alias = alias
        self.isConnected = isConnected
        self.placement = placement
        self.frame = frame
        let defaultPtr = placement.logicalPointerSize
        self.pointerWidth = pointerWidth ?? defaultPtr.width
        self.pointerHeight = pointerHeight ?? defaultPtr.height
    }
}

/// Routing decision produced by `VirtualDisplayRouter` when pointer movement crosses or stays within an edge.
public enum EdgeTransitionAction: Equatable, Sendable {
    case none
    case enterDevice(
        deviceID: String,
        initialVirtX: Double,
        initialVirtY: Double,
        anchorMacX: Double,
        anchorMacY: Double
    )
    case switchDevice(deviceID: String, initialVirtX: Double, initialVirtY: Double)
    case returnToMac(macX: Double, macY: Double)
}

/// Hit-test result when dragging a file on macOS near a connected device's shared screen edge.
public struct EdgeDragHoverHit: Equatable, Sendable {
    public let deviceID: String
    public let alias: String
    public let edge: ScreenEdge
    public let macEdgeRect: DisplayRect

    public init(deviceID: String, alias: String, edge: ScreenEdge, macEdgeRect: DisplayRect) {
        self.deviceID = deviceID
        self.alias = alias
        self.edge = edge
        self.macEdgeRect = macEdgeRect
    }
}

// MARK: - Virtual Display Router & Shadow Cursor Tracker

/// Computes the 2D multi-device arrangement around the Mac screen, tracks the local shadow cursor
/// on the active iOS/iPadOS screen with automatic boundary clamping calibration, and triggers
/// damped edge transitions between Mac and connected devices (including chained devices).
public final class VirtualDisplayRouter {
    private static let macEdgeProximityTolerance: Double = 3.0
    private static let enterPushWindowSeconds: TimeInterval = 0.45
    private static let deviceEntryInset: Double = 12.0
    private static let macCaptureAnchorInset: Double = 2.0
    private static let macReturnInset: Double = 6.0
    private static let fileDragEdgeThickness: Double = 14.0
    private static let adjacencyEpsilon: Double = 1.0

    private struct PushSample {
        let timestamp: TimeInterval
        var amount: Double
    }

    private enum EdgeNeighbor {
        case mac(macEdge: ScreenEdge, macSpanStart: Double, macSpanEnd: Double)
        case device(VirtualDeviceDisplay)
    }

    public let cornerDeadZone: Double
    public let enterPushThreshold: Double
    public let exitOvershootThreshold: Double

    public private(set) var macScreenRect: DisplayRect = DisplayRect(x: 0, y: 0, width: 1440, height: 900)
    public private(set) var deviceDisplays: [VirtualDeviceDisplay] = []
    public private(set) var activeDeviceID: String?
    public private(set) var shadowCursor: (x: Double, y: Double)?

    private var pushSamples: [PushSample] = []
    private var pushTargetDeviceID: String?
    private var pushTargetEdge: ScreenEdge?
    private var edgeOvershoot: [ScreenEdge: Double] = [:]

    public init(
        cornerDeadZone: Double = 36.0,
        enterPushThreshold: Double = 14.0,
        exitOvershootThreshold: Double = 36.0
    ) {
        self.cornerDeadZone = max(0.0, cornerDeadZone)
        self.enterPushThreshold = max(0.0, enterPushThreshold)
        self.exitOvershootThreshold = max(0.0, exitOvershootThreshold)
    }

    /// Normalized `(0...1, 0...1)` cursor position within the currently active device display, suitable for UI previews.
    public var activeNormalizedCursor: (u: Double, v: Double)? {
        guard let activeID = activeDeviceID,
              let cursor = shadowCursor,
              let display = deviceDisplays.first(where: { $0.id == activeID }),
              display.pointerWidth > 0,
              display.pointerHeight > 0 else {
            return nil
        }
        let u = Self.clamp(cursor.x / display.pointerWidth, min: 0.0, max: 1.0)
        let v = Self.clamp(cursor.y / display.pointerHeight, min: 0.0, max: 1.0)
        return (u: u, v: v)
    }

    // MARK: - Topology Configuration

    /// Computes a mobile device's docked footprint `(width, height)` in Mac logical screen points.
    /// When `macPhysicalSizeMM` is supplied (from `CGDisplayScreenSize`), the device rectangle is scaled
    /// to exact real-world physical millimeter proportions relative to the Mac monitor!
    public static func resolveDockedDeviceSizeInMacPoints(
        macScreen: DisplayRect,
        macPhysicalSizeMM: (width: Double, height: Double)?,
        placement: DeviceScreenPlacement
    ) -> (width: Double, height: Double) {
        if let mm = macPhysicalSizeMM,
           mm.width >= 80.0,
           mm.height >= 60.0,
           macScreen.width >= 200.0,
           macScreen.height >= 200.0 {
            let ptsPerMM = ((macScreen.width / mm.width) + (macScreen.height / mm.height)) * 0.5
            let phys = placement.physicalSizeMM
            let rawW = phys.width * ptsPerMM
            let rawH = phys.height * ptsPerMM
            guard rawW.isFinite, rawH.isFinite, rawW > 0, rawH > 0 else {
                return placement.logicalPointerSize
            }
            let minDim = 64.0
            let maxDim = max(macScreen.width, macScreen.height) * 3.5
            var w = rawW
            var h = rawH
            let largest = max(w, h)
            if largest > maxDim {
                let scale = maxDim / largest
                w *= scale
                h *= scale
            }
            let smallest = min(w, h)
            if smallest < minDim {
                let scale = minDim / smallest
                w = min(w * scale, maxDim)
                h = min(h * scale, maxDim)
            }
            return (width: w, height: h)
        }
        return placement.logicalPointerSize
    }

    /// Resolves global `DisplayRect` frames for all configured devices docked to `"mac"` or chained to other devices.
    /// Cyclic or missing anchors safely fall back to `"mac"`.
    public func configure(
        macScreen: DisplayRect,
        macPhysicalSizeMM: (width: Double, height: Double)? = nil,
        devices: [(id: String, alias: String, isConnected: Bool, placement: DeviceScreenPlacement)]
    ) {
        self.macScreenRect = macScreen

        var inputByID: [String: (id: String, alias: String, isConnected: Bool, placement: DeviceScreenPlacement)] = [:]
        for item in devices where inputByID[item.id] == nil {
            inputByID[item.id] = item
        }

        func anchorReachesMac(startingFrom anchorID: String, selfID: String) -> Bool {
            var current = anchorID
            var visited: Set<String> = [selfID]
            while current != DeviceScreenPlacement.macAnchorID {
                if visited.contains(current) {
                    return false
                }
                guard let parent = inputByID[current] else {
                    return false
                }
                visited.insert(current)
                current = parent.placement.anchorID
            }
            return true
        }

        var resolvedByID: [String: VirtualDeviceDisplay] = [:]
        var visiting: Set<String> = []

        func resolveDisplay(for id: String) -> VirtualDeviceDisplay? {
            if let cached = resolvedByID[id] {
                return cached
            }
            guard let entry = inputByID[id] else {
                return nil
            }

            var effectivePlacement = entry.placement
            effectivePlacement.offsetRatio = Self.clamp(effectivePlacement.offsetRatio, min: 0.0, max: 1.0)

            let anchorRect: DisplayRect
            if effectivePlacement.anchorID == DeviceScreenPlacement.macAnchorID {
                anchorRect = macScreen
            } else if visiting.contains(effectivePlacement.anchorID)
                        || !anchorReachesMac(startingFrom: effectivePlacement.anchorID, selfID: id) {
                effectivePlacement.anchorID = DeviceScreenPlacement.macAnchorID
                anchorRect = macScreen
            } else {
                visiting.insert(id)
                if let parentDisplay = resolveDisplay(for: effectivePlacement.anchorID) {
                    anchorRect = parentDisplay.frame
                } else {
                    effectivePlacement.anchorID = DeviceScreenPlacement.macAnchorID
                    anchorRect = macScreen
                }
                visiting.remove(id)
            }

            let dockedSize = Self.resolveDockedDeviceSizeInMacPoints(
                macScreen: macScreen,
                macPhysicalSizeMM: macPhysicalSizeMM,
                placement: effectivePlacement
            )
            let frame = Self.computeDockedFrame(
                anchor: anchorRect,
                placement: effectivePlacement,
                dockedSize: dockedSize
            )
            let ptrSize = effectivePlacement.logicalPointerSize
            let display = VirtualDeviceDisplay(
                id: entry.id,
                alias: entry.alias,
                isConnected: entry.isConnected,
                placement: effectivePlacement,
                frame: frame,
                pointerWidth: ptrSize.width,
                pointerHeight: ptrSize.height
            )
            resolvedByID[id] = display
            return display
        }

        var ordered: [VirtualDeviceDisplay] = []
        ordered.reserveCapacity(devices.count)
        for item in devices {
            if let resolved = resolveDisplay(for: item.id) {
                ordered.append(resolved)
            }
        }
        self.deviceDisplays = ordered

        if let currentActiveID = activeDeviceID {
            if let updatedActive = ordered.first(where: { $0.id == currentActiveID && $0.isConnected }) {
                if let cursor = shadowCursor {
                    shadowCursor = (
                        x: Self.clamp(cursor.x, min: 0.0, max: updatedActive.pointerWidth),
                        y: Self.clamp(cursor.y, min: 0.0, max: updatedActive.pointerHeight)
                    )
                } else {
                    shadowCursor = (
                        x: updatedActive.pointerWidth * 0.5,
                        y: updatedActive.pointerHeight * 0.5
                    )
                }
            } else {
                exitToMac()
            }
        }
    }

    /// Explicitly activates a target device (e.g. via hotkey or UI button) and centers its shadow cursor.
    public func enterDeviceExplicitly(deviceID: String) {
        activeDeviceID = deviceID
        if let display = deviceDisplays.first(where: { $0.id == deviceID }) {
            shadowCursor = (x: display.pointerWidth * 0.5, y: display.pointerHeight * 0.5)
        } else {
            shadowCursor = (
                x: DeviceFormFactorPreset.iphone.logicalWidth * 0.5,
                y: DeviceFormFactorPreset.iphone.logicalHeight * 0.5
            )
        }
        resetAccumulators()
    }

    /// Clears active device routing, shadow cursor, and all edge push/overshoot accumulators.
    public func exitToMac() {
        activeDeviceID = nil
        shadowCursor = nil
        resetAccumulators()
    }

    // MARK: - Uncaptured Mac Mouse Edge Push & File Drag Detection

    /// Evaluates uncaptured macOS mouse movement near `macScreenRect` boundaries and triggers `.enterDevice`
    /// once outward push within a `0.45s` rolling window meets `enterPushThreshold`.
    public func processUncapturedMacMouse(
        x: Double,
        y: Double,
        dx: Double,
        dy: Double,
        timestamp: TimeInterval
    ) -> EdgeTransitionAction {
        guard x.isFinite, y.isFinite, dx.isFinite, dy.isFinite, timestamp.isFinite else {
            return .none
        }

        if isInMacCornerDeadZone(x: x, y: y) {
            resetPushAccumulator()
            return .none
        }

        guard let hit = matchingMacEdgeDevice(
            x: x,
            y: y,
            maxDistance: Self.macEdgeProximityTolerance,
            dx: dx,
            dy: dy
        ) else {
            resetPushAccumulator()
            return .none
        }

        // Prune samples outside the 0.45s rolling window or from non-monotonic timestamps.
        pushSamples.removeAll { sample in
            timestamp < sample.timestamp || (timestamp - sample.timestamp) > Self.enterPushWindowSeconds
        }

        if pushTargetDeviceID != hit.display.id || pushTargetEdge != hit.macEdge {
            pushSamples.removeAll()
            pushTargetDeviceID = hit.display.id
            pushTargetEdge = hit.macEdge
        }

        let outwardDelta = Self.outwardComponent(dx: dx, dy: dy, toward: hit.macEdge)
        if outwardDelta > 0 {
            pushSamples.append(PushSample(timestamp: timestamp, amount: outwardDelta))
        } else if outwardDelta < 0 {
            reducePushSamples(by: -outwardDelta)
            return .none
        } else {
            return .none
        }

        let accumulatedPush = pushSamples.reduce(0.0) { $0 + $1.amount }
        guard accumulatedPush >= enterPushThreshold else {
            return .none
        }

        // Compute proportional entry point on the target device (12pt inset from its entry edge).
        let coordAlongEdge: Double = (hit.macEdge == .left || hit.macEdge == .right) ? y : x
        let frameStart: Double = (hit.macEdge == .left || hit.macEdge == .right) ? hit.display.frame.minY : hit.display.frame.minX
        let frameLength: Double = (hit.macEdge == .left || hit.macEdge == .right) ? hit.display.frame.height : hit.display.frame.width
        let ratio: Double
        if frameLength > 0 {
            ratio = Self.clamp((coordAlongEdge - frameStart) / frameLength, min: 0.0, max: 1.0)
        } else {
            let spanLength = max(hit.spanEnd - hit.spanStart, 1.0)
            ratio = Self.clamp((coordAlongEdge - hit.spanStart) / spanLength, min: 0.0, max: 1.0)
        }

        let devW = hit.display.pointerWidth
        let devH = hit.display.pointerHeight
        let entryInsetX = min(Self.deviceEntryInset, devW * 0.5)
        let entryInsetY = min(Self.deviceEntryInset, devH * 0.5)

        let initialVirtX: Double
        let initialVirtY: Double
        switch hit.macEdge {
        case .right:
            initialVirtX = entryInsetX
            initialVirtY = Self.clamp(ratio * devH, min: 0.0, max: devH)
        case .left:
            initialVirtX = max(0.0, devW - entryInsetX)
            initialVirtY = Self.clamp(ratio * devH, min: 0.0, max: devH)
        case .top:
            initialVirtX = Self.clamp(ratio * devW, min: 0.0, max: devW)
            initialVirtY = max(0.0, devH - entryInsetY)
        case .bottom:
            initialVirtX = Self.clamp(ratio * devW, min: 0.0, max: devW)
            initialVirtY = entryInsetY
        }

        let anchorInsetX = min(Self.macCaptureAnchorInset, macScreenRect.width * 0.5)
        let anchorInsetY = min(Self.macCaptureAnchorInset, macScreenRect.height * 0.5)
        let clampedMacX = Self.clamp(
            x,
            min: macScreenRect.minX + anchorInsetX,
            max: macScreenRect.maxX - anchorInsetX
        )
        let clampedMacY = Self.clamp(
            y,
            min: macScreenRect.minY + anchorInsetY,
            max: macScreenRect.maxY - anchorInsetY
        )

        let anchorMacX: Double
        let anchorMacY: Double
        switch hit.macEdge {
        case .right:
            anchorMacX = macScreenRect.maxX - anchorInsetX
            anchorMacY = clampedMacY
        case .left:
            anchorMacX = macScreenRect.minX + anchorInsetX
            anchorMacY = clampedMacY
        case .top:
            anchorMacX = clampedMacX
            anchorMacY = macScreenRect.minY + anchorInsetY
        case .bottom:
            anchorMacX = clampedMacX
            anchorMacY = macScreenRect.maxY - anchorInsetY
        }

        activeDeviceID = hit.display.id
        shadowCursor = (x: initialVirtX, y: initialVirtY)
        resetAccumulators()

        return .enterDevice(
            deviceID: hit.display.id,
            initialVirtX: initialVirtX,
            initialVirtY: initialVirtY,
            anchorMacX: anchorMacX,
            anchorMacY: anchorMacY
        )
    }

    /// Hit-tests whether a Mac file drag at `(x, y)` hovers within `14pt` of a connected device's shared Mac edge.
    public func detectEdgeFileDrag(x: Double, y: Double) -> EdgeDragHoverHit? {
        guard x.isFinite, y.isFinite else { return nil }
        guard !isInMacCornerDeadZone(x: x, y: y) else { return nil }

        let thickness = Self.fileDragEdgeThickness
        var bestMatch: (display: VirtualDeviceDisplay, edge: ScreenEdge, spanStart: Double, spanEnd: Double, distance: Double)?

        for display in deviceDisplays where display.isConnected {
            guard let shared = macSharedSpan(for: display) else { continue }
            guard let distance = edgePointDistanceIfWithin(
                x: x,
                y: y,
                macEdge: shared.edge,
                spanStart: shared.spanStart,
                spanEnd: shared.spanEnd,
                maxDistance: thickness
            ) else {
                continue
            }

            if let currentBest = bestMatch {
                if distance < currentBest.distance {
                    bestMatch = (display, shared.edge, shared.spanStart, shared.spanEnd, distance)
                }
            } else {
                bestMatch = (display, shared.edge, shared.spanStart, shared.spanEnd, distance)
            }
        }

        guard let match = bestMatch else { return nil }

        let stripW = min(thickness, macScreenRect.width)
        let stripH = min(thickness, macScreenRect.height)
        let spanLength = max(0.0, match.spanEnd - match.spanStart)

        let macEdgeRect: DisplayRect
        switch match.edge {
        case .right:
            macEdgeRect = DisplayRect(
                x: macScreenRect.maxX - stripW,
                y: match.spanStart,
                width: stripW,
                height: spanLength
            )
        case .left:
            macEdgeRect = DisplayRect(
                x: macScreenRect.minX,
                y: match.spanStart,
                width: stripW,
                height: spanLength
            )
        case .top:
            macEdgeRect = DisplayRect(
                x: match.spanStart,
                y: macScreenRect.minY,
                width: spanLength,
                height: stripH
            )
        case .bottom:
            macEdgeRect = DisplayRect(
                x: match.spanStart,
                y: macScreenRect.maxY - stripH,
                width: spanLength,
                height: stripH
            )
        }

        return EdgeDragHoverHit(
            deviceID: match.display.id,
            alias: match.display.alias,
            edge: match.edge,
            macEdgeRect: macEdgeRect
        )
    }

    // MARK: - Captured Relative Pointer Movement & Auto-Calibrating Shadow Cursor

    /// Updates `shadowCursor` on the active device, clamping with zero overshoot on dead-end boundaries
    /// (auto-calibrating against iOS's physical pointer clamp) and triggering `.returnToMac` or `.switchDevice`
    /// once outward overshoot into an adjacent target reaches `exitOvershootThreshold`.
    public func processCapturedRelativeMove(dx: Double, dy: Double) -> EdgeTransitionAction {
        guard dx.isFinite, dy.isFinite else { return .none }
        guard let activeID = activeDeviceID,
              let activeDisplay = deviceDisplays.first(where: { $0.id == activeID }) else {
            return .none
        }

        let width = activeDisplay.pointerWidth
        let height = activeDisplay.pointerHeight
        let current = shadowCursor ?? (x: width * 0.5, y: height * 0.5)

        let rawX = current.x + dx
        let rawY = current.y + dy
        let clampedX = Self.clamp(rawX, min: 0.0, max: width)
        let clampedY = Self.clamp(rawY, min: 0.0, max: height)

        // Horizontal boundary evaluation & auto-calibration
        if rawX < 0.0 {
            edgeOvershoot[.right] = 0.0
            if resolveNeighbor(for: activeDisplay, on: .left, localX: 0.0, localY: clampedY) != nil {
                edgeOvershoot[.left, default: 0.0] += -rawX
            } else {
                edgeOvershoot[.left] = 0.0
            }
        } else if rawX > width {
            edgeOvershoot[.left] = 0.0
            if resolveNeighbor(for: activeDisplay, on: .right, localX: width, localY: clampedY) != nil {
                edgeOvershoot[.right, default: 0.0] += (rawX - width)
            } else {
                edgeOvershoot[.right] = 0.0
            }
        } else {
            if clampedX > 0.0 || resolveNeighbor(for: activeDisplay, on: .left, localX: 0.0, localY: clampedY) == nil {
                edgeOvershoot[.left] = 0.0
            }
            if clampedX < width || resolveNeighbor(for: activeDisplay, on: .right, localX: width, localY: clampedY) == nil {
                edgeOvershoot[.right] = 0.0
            }
        }

        // Vertical boundary evaluation & auto-calibration
        if rawY < 0.0 {
            edgeOvershoot[.bottom] = 0.0
            if resolveNeighbor(for: activeDisplay, on: .top, localX: clampedX, localY: 0.0) != nil {
                edgeOvershoot[.top, default: 0.0] += -rawY
            } else {
                edgeOvershoot[.top] = 0.0
            }
        } else if rawY > height {
            edgeOvershoot[.top] = 0.0
            if resolveNeighbor(for: activeDisplay, on: .bottom, localX: clampedX, localY: height) != nil {
                edgeOvershoot[.bottom, default: 0.0] += (rawY - height)
            } else {
                edgeOvershoot[.bottom] = 0.0
            }
        } else {
            if clampedY > 0.0 || resolveNeighbor(for: activeDisplay, on: .top, localX: clampedX, localY: 0.0) == nil {
                edgeOvershoot[.top] = 0.0
            }
            if clampedY < height || resolveNeighbor(for: activeDisplay, on: .bottom, localX: clampedX, localY: height) == nil {
                edgeOvershoot[.bottom] = 0.0
            }
        }

        shadowCursor = (x: clampedX, y: clampedY)

        // Check if any active edge crossed exitOvershootThreshold (preferring largest overshoot on diagonal pushes).
        let crossedEdge = ScreenEdge.allCases
            .compactMap { edge -> (edge: ScreenEdge, overshoot: Double)? in
                let value = edgeOvershoot[edge, default: 0.0]
                return value >= exitOvershootThreshold ? (edge, value) : nil
            }
            .max(by: { $0.overshoot < $1.overshoot })?
            .edge

        guard let exitEdge = crossedEdge,
              let neighbor = resolveNeighbor(for: activeDisplay, on: exitEdge, localX: clampedX, localY: clampedY) else {
            return .none
        }

        switch neighbor {
        case .mac(let macEdge, let spanStart, let spanEnd):
            let ratio: Double
            switch macEdge {
            case .left, .right:
                ratio = height > 0 ? Self.clamp(clampedY / height, min: 0.0, max: 1.0) : 0.5
            case .top, .bottom:
                ratio = width > 0 ? Self.clamp(clampedX / width, min: 0.0, max: 1.0) : 0.5
            }
            let (returnX, returnY) = computeMacReturnPoint(
                from: activeDisplay,
                macEdge: macEdge,
                spanStart: spanStart,
                spanEnd: spanEnd,
                normalizedRatio: ratio
            )

            exitToMac()
            return .returnToMac(macX: returnX, macY: returnY)

        case .device(let targetDisplay):
            let (nextVirtX, nextVirtY) = computeDeviceSwitchPoint(
                from: activeDisplay,
                to: targetDisplay,
                exitEdge: exitEdge,
                localX: clampedX,
                localY: clampedY
            )

            activeDeviceID = targetDisplay.id
            shadowCursor = (x: nextVirtX, y: nextVirtY)
            resetAccumulators()
            return .switchDevice(
                deviceID: targetDisplay.id,
                initialVirtX: nextVirtX,
                initialVirtY: nextVirtY
            )
        }
    }

    // MARK: - Remote Edge Alignment (LAN Agent Zero-Drift Seam Sync)

    /// Returns the remote device's entry edge and normalized ratio (`0.0...1.0`) along that edge
    /// corresponding to a Mac pointer coordinate `(macX, macY)` on the shared seam with `deviceID`.
    public func enterEdgeRatio(
        for deviceID: String,
        macX: Double,
        macY: Double
    ) -> (edge: ScreenEdge, ratio: Double)? {
        guard macX.isFinite, macY.isFinite,
              let display = deviceDisplays.first(where: { $0.id == deviceID }),
              let shared = macSharedSpan(for: display) else {
            return nil
        }

        let remoteEntryEdge = shared.edge.opposite
        let coordAlongEdge: Double = (shared.edge == .left || shared.edge == .right) ? macY : macX
        let frameStart: Double = (shared.edge == .left || shared.edge == .right) ? display.frame.minY : display.frame.minX
        let frameLength: Double = (shared.edge == .left || shared.edge == .right) ? display.frame.height : display.frame.width

        let ratio: Double
        if frameLength > 0 {
            ratio = Self.clamp((coordAlongEdge - frameStart) / frameLength, min: 0.0, max: 1.0)
        } else {
            let spanLength = max(shared.spanEnd - shared.spanStart, 1.0)
            ratio = Self.clamp((coordAlongEdge - shared.spanStart) / spanLength, min: 0.0, max: 1.0)
        }
        return (edge: remoteEntryEdge, ratio: ratio)
    }

    /// Processes an authoritative `ReturnEdge` report from a remote LAN agent (e.g. Windows),
    /// returning a pixel-aligned `.returnToMac(macX:macY:)` or chained `.switchDevice(...)` action.
    public func handleRemoteEdgeReturn(
        deviceID: String,
        edge: ScreenEdge,
        normalizedRatio: Double
    ) -> EdgeTransitionAction {
        guard normalizedRatio.isFinite,
              let display = deviceDisplays.first(where: { $0.id == deviceID }) else {
            return .none
        }

        let ratio = Self.clamp(normalizedRatio, min: 0.0, max: 1.0)
        let localX: Double
        let localY: Double
        switch edge {
        case .left:
            localX = 0.0
            localY = ratio * display.pointerHeight
        case .right:
            localX = display.pointerWidth
            localY = ratio * display.pointerHeight
        case .top:
            localX = ratio * display.pointerWidth
            localY = 0.0
        case .bottom:
            localX = ratio * display.pointerWidth
            localY = display.pointerHeight
        }

        guard let neighbor = resolveNeighbor(for: display, on: edge, localX: localX, localY: localY) else {
            return .none
        }

        switch neighbor {
        case .mac(let macEdge, let spanStart, let spanEnd):
            let (returnX, returnY) = computeMacReturnPoint(
                from: display,
                macEdge: macEdge,
                spanStart: spanStart,
                spanEnd: spanEnd,
                normalizedRatio: ratio
            )
            exitToMac()
            return .returnToMac(macX: returnX, macY: returnY)

        case .device(let targetDisplay):
            let (nextVirtX, nextVirtY) = computeDeviceSwitchPoint(
                from: display,
                to: targetDisplay,
                exitEdge: edge,
                localX: localX,
                localY: localY
            )
            activeDeviceID = targetDisplay.id
            shadowCursor = (x: nextVirtX, y: nextVirtY)
            resetAccumulators()
            return .switchDevice(
                deviceID: targetDisplay.id,
                initialVirtX: nextVirtX,
                initialVirtY: nextVirtY
            )
        }
    }

    // MARK: - Private Geometry Helpers

    private func computeMacReturnPoint(
        from display: VirtualDeviceDisplay,
        macEdge: ScreenEdge,
        spanStart: Double,
        spanEnd: Double,
        normalizedRatio: Double
    ) -> (x: Double, y: Double) {
        let ratio = Self.clamp(normalizedRatio, min: 0.0, max: 1.0)
        let insetX = min(Self.macReturnInset, macScreenRect.width * 0.5)
        let insetY = min(Self.macReturnInset, macScreenRect.height * 0.5)

        switch macEdge {
        case .right:
            let mappedY = display.frame.height > 0
                ? display.frame.minY + ratio * display.frame.height
                : spanStart + ratio * (spanEnd - spanStart)
            return (
                x: macScreenRect.maxX - insetX,
                y: Self.clamp(mappedY, min: macScreenRect.minY + insetY, max: macScreenRect.maxY - insetY)
            )
        case .left:
            let mappedY = display.frame.height > 0
                ? display.frame.minY + ratio * display.frame.height
                : spanStart + ratio * (spanEnd - spanStart)
            return (
                x: macScreenRect.minX + insetX,
                y: Self.clamp(mappedY, min: macScreenRect.minY + insetY, max: macScreenRect.maxY - insetY)
            )
        case .top:
            let mappedX = display.frame.width > 0
                ? display.frame.minX + ratio * display.frame.width
                : spanStart + ratio * (spanEnd - spanStart)
            return (
                x: Self.clamp(mappedX, min: macScreenRect.minX + insetX, max: macScreenRect.maxX - insetX),
                y: macScreenRect.minY + insetY
            )
        case .bottom:
            let mappedX = display.frame.width > 0
                ? display.frame.minX + ratio * display.frame.width
                : spanStart + ratio * (spanEnd - spanStart)
            return (
                x: Self.clamp(mappedX, min: macScreenRect.minX + insetX, max: macScreenRect.maxX - insetX),
                y: macScreenRect.maxY - insetY
            )
        }
    }

    private func computeDeviceSwitchPoint(
        from activeDisplay: VirtualDeviceDisplay,
        to targetDisplay: VirtualDeviceDisplay,
        exitEdge: ScreenEdge,
        localX: Double,
        localY: Double
    ) -> (x: Double, y: Double) {
        let width = activeDisplay.pointerWidth
        let height = activeDisplay.pointerHeight
        let fracX = width > 0 ? Self.clamp(localX / width, min: 0.0, max: 1.0) : 0.5
        let fracY = height > 0 ? Self.clamp(localY / height, min: 0.0, max: 1.0) : 0.5
        let globalX = activeDisplay.frame.minX + fracX * activeDisplay.frame.width
        let globalY = activeDisplay.frame.minY + fracY * activeDisplay.frame.height
        let targetW = targetDisplay.pointerWidth
        let targetH = targetDisplay.pointerHeight
        let entryInsetX = min(Self.deviceEntryInset, targetW * 0.5)
        let entryInsetY = min(Self.deviceEntryInset, targetH * 0.5)

        let targetFracX = targetDisplay.frame.width > 0
            ? Self.clamp((globalX - targetDisplay.frame.minX) / targetDisplay.frame.width, min: 0.0, max: 1.0)
            : 0.5
        let targetFracY = targetDisplay.frame.height > 0
            ? Self.clamp((globalY - targetDisplay.frame.minY) / targetDisplay.frame.height, min: 0.0, max: 1.0)
            : 0.5

        switch exitEdge {
        case .right:
            return (x: entryInsetX, y: targetFracY * targetH)
        case .left:
            return (x: max(0.0, targetW - entryInsetX), y: targetFracY * targetH)
        case .bottom:
            return (x: targetFracX * targetW, y: entryInsetY)
        case .top:
            return (x: targetFracX * targetW, y: max(0.0, targetH - entryInsetY))
        }
    }

    private func resetAccumulators() {
        resetPushAccumulator()
        edgeOvershoot.removeAll(keepingCapacity: true)
    }

    private func resetPushAccumulator() {
        pushSamples.removeAll(keepingCapacity: true)
        pushTargetDeviceID = nil
        pushTargetEdge = nil
    }

    private func reducePushSamples(by amount: Double) {
        var remaining = amount
        while remaining > 0, let last = pushSamples.last {
            if last.amount <= remaining {
                remaining -= last.amount
                pushSamples.removeLast()
            } else {
                pushSamples[pushSamples.count - 1].amount -= remaining
                remaining = 0
            }
        }
    }

    private func isInMacCornerDeadZone(x: Double, y: Double) -> Bool {
        guard cornerDeadZone > 0 else { return false }
        let nearLeft = x < macScreenRect.minX + cornerDeadZone
        let nearRight = x > macScreenRect.maxX - cornerDeadZone
        let nearTop = y < macScreenRect.minY + cornerDeadZone
        let nearBottom = y > macScreenRect.maxY - cornerDeadZone
        return (nearLeft || nearRight) && (nearTop || nearBottom)
    }

    /// Returns the Mac screen edge and overlapping coordinate range `(spanStart, spanEnd)` if `display` is docked to
    /// or flush against `macScreenRect`.
    private func macSharedSpan(for display: VirtualDeviceDisplay) -> (edge: ScreenEdge, spanStart: Double, spanEnd: Double)? {
        if let span = Self.sharedEdgeSpan(from: macScreenRect, to: display.frame) {
            return span
        }
        if display.placement.anchorID == DeviceScreenPlacement.macAnchorID {
            let edge = display.placement.edge
            switch edge {
            case .left, .right:
                let start = max(macScreenRect.minY, display.frame.minY)
                let end = min(macScreenRect.maxY, display.frame.maxY)
                return end > start
                    ? (edge, start, end)
                    : (edge, macScreenRect.minY, macScreenRect.maxY)
            case .top, .bottom:
                let start = max(macScreenRect.minX, display.frame.minX)
                let end = min(macScreenRect.maxX, display.frame.maxX)
                return end > start
                    ? (edge, start, end)
                    : (edge, macScreenRect.minX, macScreenRect.maxX)
            }
        }
        return nil
    }

    private func edgePointDistanceIfWithin(
        x: Double,
        y: Double,
        macEdge: ScreenEdge,
        spanStart: Double,
        spanEnd: Double,
        maxDistance: Double
    ) -> Double? {
        switch macEdge {
        case .right:
            let dist = abs(x - macScreenRect.maxX)
            guard dist <= maxDistance, y >= spanStart, y <= spanEnd else { return nil }
            return dist
        case .left:
            let dist = abs(x - macScreenRect.minX)
            guard dist <= maxDistance, y >= spanStart, y <= spanEnd else { return nil }
            return dist
        case .top:
            let dist = abs(y - macScreenRect.minY)
            guard dist <= maxDistance, x >= spanStart, x <= spanEnd else { return nil }
            return dist
        case .bottom:
            let dist = abs(y - macScreenRect.maxY)
            guard dist <= maxDistance, x >= spanStart, x <= spanEnd else { return nil }
            return dist
        }
    }

    private func matchingMacEdgeDevice(
        x: Double,
        y: Double,
        maxDistance: Double,
        dx: Double,
        dy: Double
    ) -> (display: VirtualDeviceDisplay, macEdge: ScreenEdge, spanStart: Double, spanEnd: Double)? {
        var fallbackCandidate: (display: VirtualDeviceDisplay, macEdge: ScreenEdge, spanStart: Double, spanEnd: Double)?

        for display in deviceDisplays where display.isConnected {
            guard let shared = macSharedSpan(for: display) else { continue }
            guard edgePointDistanceIfWithin(
                x: x,
                y: y,
                macEdge: shared.edge,
                spanStart: shared.spanStart,
                spanEnd: shared.spanEnd,
                maxDistance: maxDistance
            ) != nil else {
                continue
            }

            if Self.outwardComponent(dx: dx, dy: dy, toward: shared.edge) > 0 {
                return (display, shared.edge, shared.spanStart, shared.spanEnd)
            }
            if fallbackCandidate == nil {
                fallbackCandidate = (display, shared.edge, shared.spanStart, shared.spanEnd)
            }
        }

        return fallbackCandidate
    }

    /// Resolves what neighbor (if any) lies across `edge` of `activeDisplay` at local point `(localX, localY)`.
    private func resolveNeighbor(
        for activeDisplay: VirtualDeviceDisplay,
        on edge: ScreenEdge,
        localX: Double,
        localY: Double
    ) -> EdgeNeighbor? {
        // 1. If this device is directly anchored to `"mac"` and `edge` is its docked side facing `"mac"`,
        //    allow returning to Mac anywhere along that side so the cursor can never get trapped in a corner.
        if activeDisplay.placement.anchorID == DeviceScreenPlacement.macAnchorID,
           edge == activeDisplay.placement.edge.opposite {
            let macEdge = activeDisplay.placement.edge
            if let shared = macSharedSpan(for: activeDisplay) {
                return .mac(macEdge: shared.edge, macSpanStart: shared.spanStart, macSpanEnd: shared.spanEnd)
            }
            switch macEdge {
            case .left, .right:
                return .mac(macEdge: macEdge, macSpanStart: macScreenRect.minY, macSpanEnd: macScreenRect.maxY)
            case .top, .bottom:
                return .mac(macEdge: macEdge, macSpanStart: macScreenRect.minX, macSpanEnd: macScreenRect.maxX)
            }
        }

        let fracX = activeDisplay.pointerWidth > 0 ? Self.clamp(localX / activeDisplay.pointerWidth, min: 0.0, max: 1.0) : 0.5
        let fracY = activeDisplay.pointerHeight > 0 ? Self.clamp(localY / activeDisplay.pointerHeight, min: 0.0, max: 1.0) : 0.5
        let globalX = activeDisplay.frame.minX + fracX * activeDisplay.frame.width
        let globalY = activeDisplay.frame.minY + fracY * activeDisplay.frame.height
        let globalAlongEdge = (edge == .left || edge == .right) ? globalY : globalX

        // 2. Check connected VirtualDeviceDisplay neighbors sharing this edge at the overlapping span.
        for candidate in deviceDisplays where candidate.isConnected && candidate.id != activeDisplay.id {
            guard let shared = Self.sharedEdgeSpan(from: activeDisplay.frame, to: candidate.frame),
                  shared.edge == edge else {
                continue
            }
            if globalAlongEdge >= shared.spanStart - Self.adjacencyEpsilon,
               globalAlongEdge <= shared.spanEnd + Self.adjacencyEpsilon {
                return .device(candidate)
            }
        }

        // 3. Check if a chained device's frame geometrically touches `macScreenRect` along `edge`.
        if let macTouch = Self.sharedEdgeSpan(from: activeDisplay.frame, to: macScreenRect),
           macTouch.edge == edge,
           globalAlongEdge >= macTouch.spanStart - Self.adjacencyEpsilon,
           globalAlongEdge <= macTouch.spanEnd + Self.adjacencyEpsilon {
            return .mac(
                macEdge: edge.opposite,
                macSpanStart: macTouch.spanStart,
                macSpanEnd: macTouch.spanEnd
            )
        }

        return nil
    }

    private static func alignedAxisOrigin(
        anchorMin: Double,
        anchorLength: Double,
        childLength: Double,
        ratio: Double
    ) -> Double {
        let clampedRatio = clamp(ratio, min: 0.0, max: 1.0)
        if anchorLength >= childLength {
            // 0.0 -> top/left aligned (anchorMin), 0.5 -> centered, 1.0 -> bottom/right aligned
            return anchorMin + (anchorLength - childLength) * clampedRatio
        } else {
            // child > anchor: slide monotonically from highest/leftmost (anchorMax - childLength) at 0.0,
            // through centered at 0.5, to lowest/rightmost (anchorMin) at 1.0 while keeping full overlap.
            return anchorMin + (anchorLength - childLength) * (1.0 - clampedRatio)
        }
    }

    private static func computeDockedFrame(
        anchor: DisplayRect,
        placement: DeviceScreenPlacement,
        dockedSize: (width: Double, height: Double)
    ) -> DisplayRect {
        let width = dockedSize.width
        let height = dockedSize.height
        let ratio = clamp(placement.offsetRatio, min: 0.0, max: 1.0)

        switch placement.edge {
        case .left:
            return DisplayRect(
                x: anchor.minX - width,
                y: alignedAxisOrigin(anchorMin: anchor.minY, anchorLength: anchor.height, childLength: height, ratio: ratio),
                width: width,
                height: height
            )
        case .right:
            return DisplayRect(
                x: anchor.maxX,
                y: alignedAxisOrigin(anchorMin: anchor.minY, anchorLength: anchor.height, childLength: height, ratio: ratio),
                width: width,
                height: height
            )
        case .top:
            return DisplayRect(
                x: alignedAxisOrigin(anchorMin: anchor.minX, anchorLength: anchor.width, childLength: width, ratio: ratio),
                y: anchor.minY - height,
                width: width,
                height: height
            )
        case .bottom:
            return DisplayRect(
                x: alignedAxisOrigin(anchorMin: anchor.minX, anchorLength: anchor.width, childLength: width, ratio: ratio),
                y: anchor.maxY,
                width: width,
                height: height
            )
        }
    }

    /// Returns which edge of `source` touches `target` and their shared interval `(spanStart, spanEnd)` along that edge.
    private static func sharedEdgeSpan(
        from source: DisplayRect,
        to target: DisplayRect
    ) -> (edge: ScreenEdge, spanStart: Double, spanEnd: Double)? {
        if abs(target.minX - source.maxX) <= adjacencyEpsilon {
            let start = max(source.minY, target.minY)
            let end = min(source.maxY, target.maxY)
            if end > start { return (.right, start, end) }
        }
        if abs(target.maxX - source.minX) <= adjacencyEpsilon {
            let start = max(source.minY, target.minY)
            let end = min(source.maxY, target.maxY)
            if end > start { return (.left, start, end) }
        }
        if abs(target.maxY - source.minY) <= adjacencyEpsilon {
            let start = max(source.minX, target.minX)
            let end = min(source.maxX, target.maxX)
            if end > start { return (.top, start, end) }
        }
        if abs(target.minY - source.maxY) <= adjacencyEpsilon {
            let start = max(source.minX, target.minX)
            let end = min(source.maxX, target.maxX)
            if end > start { return (.bottom, start, end) }
        }
        return nil
    }

    private static func outwardComponent(dx: Double, dy: Double, toward edge: ScreenEdge) -> Double {
        switch edge {
        case .right:  return dx
        case .left:   return -dx
        case .top:    return -dy
        case .bottom: return dy
        }
    }

    private static func clamp(_ value: Double, min lower: Double, max upper: Double) -> Double {
        guard lower <= upper else { return (lower + upper) * 0.5 }
        return Swift.min(Swift.max(value, lower), upper)
    }
}
