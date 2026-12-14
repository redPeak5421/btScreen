import Foundation

/// Transforms macOS trackpad / mouse pointer and scroll deltas into smooth, spec-clamped
/// Bluetooth HID relative pointer packets with sub-pixel accumulation and acceleration curves.
public final class TrackpadProcessor {
    /// Base pointer speed calibration factor (halved so `pointerSensitivity == 1.0` matches the comfortable 1x speed).
    public static let basePointerScale: Double = 0.5

    /// Base scroll speed calibration factor (halved so `scrollSensitivity == 1.0` matches the comfortable 1x speed).
    public static let baseScrollScale: Double = 0.5

    /// Continuous trackpad scroll pixels needed to emit one HID wheel step before baseScrollScale.
    private static let continuousScrollPixelsPerTick: Double = 8.0

    /// Maximum magnitude per HID Int8 report axis (matching HID descriptor Logical Min/Max -127..127).
    private static let maxAxisDelta: Int = 127

    private var settings: BTScreenSettings
    private var remainderX: Double = 0.0
    private var remainderY: Double = 0.0
    private var scrollAccumulatorV: Double = 0.0
    private var scrollAccumulatorH: Double = 0.0

    public init(settings: BTScreenSettings) {
        self.settings = settings
    }

    /// Updates sensitivity, acceleration curve, and scroll preferences live.
    public func updateSettings(_ settings: BTScreenSettings) {
        let oldSettings = self.settings
        self.settings = settings
        if oldSettings.phoneScrollDirection != settings.phoneScrollDirection
            || oldSettings.naturalScrolling != settings.naturalScrolling {
            scrollAccumulatorV = 0.0
        }
        if oldSettings.naturalScrolling != settings.naturalScrolling
            || !settings.enableHorizontalScroll {
            scrollAccumulatorH = 0.0
        }
    }

    /// Computes the sensitivity- and acceleration-scaled relative movement `(dx, dy)`
    /// using the exact same formula as `processMove`, without mutating sub-pixel remainders.
    public func scaledMoveDelta(dx: Double, dy: Double) -> (dx: Double, dy: Double) {
        guard dx.isFinite, dy.isFinite, dx != 0.0 || dy != 0.0 else {
            return (dx: 0.0, dy: 0.0)
        }
        let magnitude = hypot(dx, dy)
        let gain = accelerationGain(for: magnitude, curve: settings.accelerationCurve)
        let scale = settings.pointerSensitivity * Self.basePointerScale * gain
        return (dx: dx * scale, dy: dy * scale)
    }

    /// Applies pointer sensitivity and the configured acceleration curve, preserves sub-pixel
    /// remainders across calls, and splits large motions into multiple `-127...127` packets.
    public func processMove(dx: Double, dy: Double) -> [(dx: Int8, dy: Int8)] {
        guard dx.isFinite, dy.isFinite, dx != 0.0 || dy != 0.0 else { return [] }

        let scaled = scaledMoveDelta(dx: dx, dy: dy)
        remainderX += scaled.dx
        remainderY += scaled.dy

        let totalX = Int(trunc(remainderX))
        let totalY = Int(trunc(remainderY))

        remainderX -= Double(totalX)
        remainderY -= Double(totalY)

        return splitAxisPairs(totalA: totalX, totalB: totalY).map { (dx: $0.0, dy: $0.1) }
    }

    /// Converts continuous trackpad pixel scroll deltas or discrete mouse wheel ticks into
    /// HID vertical wheel / horizontal AC Pan steps, respecting target OS polarity, sensitivity,
    /// phone scroll direction, and horizontal scroll toggle.
    public func processScroll(
        deltaX: Double,
        deltaY: Double,
        isContinuous: Bool,
        targetOS: TargetOperatingSystem = .ios
    ) -> [(wheelV: Int8, wheelH: Int8)] {
        guard deltaX.isFinite, deltaY.isFinite else { return [] }

        let verticalPolarity: Double
        let horizontalPolarity: Double
        switch targetOS {
        case .ios:
            // macOS CGEvent deltaY < 0 means content moves UP; iOS BLE HID wheelV > 0 moves content UP.
            // Negating deltaY makes phone vertical scroll automatically follow Mac's live scroll direction.
            verticalPolarity = settings.phoneScrollDirection == .followMac ? -1.0 : 1.0
            horizontalPolarity = 1.0
        case .windows:
            verticalPolarity = settings.naturalScrolling ? 1.0 : -1.0
            horizontalPolarity = settings.naturalScrolling ? 1.0 : -1.0
        }

        let divisor: Double = isContinuous ? Self.continuousScrollPixelsPerTick : 1.0
        let baseFactor = (settings.scrollSensitivity * Self.baseScrollScale) / divisor

        scrollAccumulatorV += deltaY * baseFactor * verticalPolarity
        if settings.enableHorizontalScroll {
            scrollAccumulatorH += deltaX * baseFactor * horizontalPolarity
        } else {
            scrollAccumulatorH = 0.0
        }

        let totalV = Int(trunc(scrollAccumulatorV))
        let totalH = Int(trunc(scrollAccumulatorH))

        scrollAccumulatorV -= Double(totalV)
        scrollAccumulatorH -= Double(totalH)

        return splitAxisPairs(totalA: totalV, totalB: totalH).map { (wheelV: $0.0, wheelH: $0.1) }
    }

    /// Clears fractional vertical and horizontal scroll accumulators without disturbing pointer remainders.
    public func resetScrollAccumulators() {
        scrollAccumulatorV = 0.0
        scrollAccumulatorH = 0.0
    }

    /// Clears all fractional pointer and scroll accumulators.
    public func reset() {
        remainderX = 0.0
        remainderY = 0.0
        scrollAccumulatorV = 0.0
        scrollAccumulatorH = 0.0
    }

    // MARK: - Private Helpers

    private func accelerationGain(for speed: Double, curve: PointerAccelerationCurve) -> Double {
        switch curve {
        case .linear:
            return 1.0

        case .smooth:
            // Slightly gentle for micro-movements, smoothly accelerating for cross-screen flicks.
            let clamped = min(speed, 40.0)
            let gain = 0.65 + 0.35 * pow(clamped, 0.55)
            return min(gain, 3.2)

        case .precise:
            // Heavily damped low-speed region for clicking small iOS UI targets, with gradual ramp.
            if speed < 4.0 {
                return 0.40 + 0.075 * speed
            } else {
                let excess = min(speed - 4.0, 40.0)
                let gain = 0.70 + 0.22 * pow(excess, 0.65)
                return min(gain, 2.8)
            }
        }
    }

    /// Splits an arbitrary integer pair `(totalA, totalB)` into one or more `(-127...127)` chunks.
    private func splitAxisPairs(totalA: Int, totalB: Int) -> [(Int8, Int8)] {
        guard totalA != 0 || totalB != 0 else { return [] }

        var remainingA = totalA
        var remainingB = totalB
        var packets: [(Int8, Int8)] = []

        while remainingA != 0 || remainingB != 0 {
            let stepA = max(-Self.maxAxisDelta, min(Self.maxAxisDelta, remainingA))
            let stepB = max(-Self.maxAxisDelta, min(Self.maxAxisDelta, remainingB))
            packets.append((Int8(stepA), Int8(stepB)))
            remainingA -= stepA
            remainingB -= stepB
        }

        return packets
    }
}
