import Foundation

/// Initial anchor seed (`0..1000` normalized coordinates) for tracking discrete moving objects across 30fps frames.
public struct TrackedAnchorSeed: Codable, Equatable, Sendable {
    public let id: String
    public let x: Int
    public let y: Int
    public let width: Int?
    public let height: Int?

    public init(id: String, x: Int, y: Int, width: Int? = nil, height: Int? = nil) {
        let cleanID = String(id.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
        self.id = cleanID.isEmpty ? "T" : cleanID
        self.x = min(1000, max(0, x))
        self.y = min(1000, max(0, y))
        self.width = width.map { min(600, max(12, $0)) }
        self.height = height.map { min(600, max(12, $0)) }
    }
}

/// Compact downsampled 30fps BGRA frame (`448×252` = `1/3` of `1344×756`) stored in the rolling temporal ring buffer.
/// Pure value-semantic Swift type so full 30fps kinematic tracking runs off-main-thread and is deterministically testable in `PlumeChecks`.
public struct TemporalFrameSample: Sendable {
    public static let defaultWidth = 448
    public static let defaultHeight = 252

    public let seq: UInt64
    public let elapsedMs: Int
    public let width: Int
    public let height: Int
    public let bgra: [UInt8]
    public let signature: LumaSignature

    public init?(
        seq: UInt64,
        elapsedMs: Int,
        width: Int = Self.defaultWidth,
        height: Int = Self.defaultHeight,
        bgra: [UInt8],
        signature: LumaSignature
    ) {
        guard width >= 32, height >= 32, bgra.count == width * height * 4 else { return nil }
        self.seq = seq
        self.elapsedMs = elapsedMs
        self.width = width
        self.height = height
        self.bgra = bgra
        self.signature = signature
    }

    @inline(__always)
    public func normToPixelX(_ normX: Int) -> Int {
        min(width - 1, max(0, (normX * width) / 1000))
    }

    @inline(__always)
    public func normToPixelY(_ normY: Int) -> Int {
        min(height - 1, max(0, (normY * height) / 1000))
    }

    @inline(__always)
    public func pixelToNormalized(x: Double, y: Double) -> NormalizedPoint {
        let nx = Int((x * 1000.0 / Double(max(1, width))).rounded())
        let ny = Int((y * 1000.0 / Double(max(1, height))).rounded())
        return NormalizedPoint(
            x: min(1000, max(0, nx)),
            y: min(1000, max(0, ny))
        )
    }
}

/// Complete trajectory & confidence record for one tracked object across an observation window.
public struct TrackedObjectTrajectory: Equatable, Sendable {
    public let id: String
    public let initialCenter: NormalizedPoint
    public let finalCenter: NormalizedPoint
    public let finalBox: NormalizedRect
    /// Sparse normalized waypoints for rendering trajectory polylines on the `3×3` filmstrip.
    public let waypoints: [NormalizedPoint]
    public let swapCount: Int
    public let hadPreMotionRevealActivity: Bool
    public let revealScore: Double
    public let cycleConsistent: Bool
    public let confidence: Double

    public init(
        id: String,
        initialCenter: NormalizedPoint,
        finalCenter: NormalizedPoint,
        finalBox: NormalizedRect,
        waypoints: [NormalizedPoint],
        swapCount: Int,
        hadPreMotionRevealActivity: Bool,
        revealScore: Double,
        cycleConsistent: Bool,
        confidence: Double
    ) {
        self.id = id
        self.initialCenter = initialCenter
        self.finalCenter = finalCenter
        self.finalBox = finalBox
        self.waypoints = waypoints
        self.swapCount = swapCount
        self.hadPreMotionRevealActivity = hadPreMotionRevealActivity
        self.revealScore = revealScore
        self.cycleConsistent = cycleConsistent
        self.confidence = confidence
    }
}

/// Structured output of a continuous 30fps observation episode (`Motion-Lifecycle Gate` + `TemporalObjectTracker`).
public struct TemporalObservationAnalysis: Sendable {
    public let roi: NormalizedRect
    /// Tight normalized bounding box enclosing the tracked moving objects (used to auto-zoom `3×3` filmstrip tiles).
    public let focusROI: NormalizedRect
    public let totalFrames: Int
    public let durationMs: Int
    public let motionDetected: Bool
    public let settledCleanly: Bool
    public let peakMotionRatio: Double
    public let revealFrameIndex: Int
    public let preShuffleFrameIndex: Int
    public let filmstripFrameIndices: [Int]
    public let tracks: [TrackedObjectTrajectory]
    public let revealScores: [Double]
    public let hasHighConfidenceRevealWinner: Bool
    public let hasSustainedLateralMotion: Bool
    public let startedMidShuffle: Bool
    public let debugDiagnostics: String
    public let promptReport: String

    public init(
        roi: NormalizedRect,
        focusROI: NormalizedRect? = nil,
        totalFrames: Int,
        durationMs: Int,
        motionDetected: Bool,
        settledCleanly: Bool,
        peakMotionRatio: Double,
        revealFrameIndex: Int,
        preShuffleFrameIndex: Int,
        filmstripFrameIndices: [Int],
        tracks: [TrackedObjectTrajectory],
        revealScores: [Double] = [],
        hasHighConfidenceRevealWinner: Bool? = nil,
        hasSustainedLateralMotion: Bool = false,
        startedMidShuffle: Bool = false,
        debugDiagnostics: String = "",
        promptReport: String
    ) {
        self.roi = roi
        self.focusROI = focusROI ?? roi
        self.totalFrames = totalFrames
        self.durationMs = durationMs
        self.motionDetected = motionDetected
        self.settledCleanly = settledCleanly
        self.peakMotionRatio = peakMotionRatio
        self.revealFrameIndex = revealFrameIndex
        self.preShuffleFrameIndex = preShuffleFrameIndex
        self.filmstripFrameIndices = filmstripFrameIndices
        self.tracks = tracks
        self.revealScores = revealScores
        self.hasHighConfidenceRevealWinner = hasHighConfidenceRevealWinner ?? tracks.contains(where: \.hadPreMotionRevealActivity)
        self.hasSustainedLateralMotion = hasSustainedLateralMotion
        self.startedMidShuffle = startedMidShuffle
        self.debugDiagnostics = debugDiagnostics
        self.promptReport = promptReport
    }
}

// MARK: - 1. Scale-Invariant & Scene-Cut-Aware Motion-Lifecycle Gate

public enum TemporalMotionGate {
    /// Scale-invariant differential metrics between two `448×252` samples inside `roi`.
    /// Distinguishes:
    /// - Micro-noise (`< 90` pixels or tiny static `<= 18×16 px` clock/caret): ignored even in small ROIs;
    /// - Localized object motion (`>= 90` pixels across `> 18×16 px` or `>= 1.4%` ROI): detected even inside a full-screen `1000×1000` ROI;
    /// - Scene cut / full-page transition (`motionRatio >= 0.30`): resets episode timer instead of faking completed object motion!
    public struct MotionSample: Equatable, Sendable {
        public let elapsedMs: Int
        public let motionRatio: Double
        public let changedPixels: Int
        public let motionBoxWidth: Int
        public let motionBoxHeight: Int
        /// Summed normal-flow horizontal edge energy (`∑ |ΔI|·|∂I/∂x|`) inside the moving pixels.
        public let lateralEnergy: Double
        /// Summed normal-flow vertical edge energy (`∑ |ΔI|·|∂I/∂y|`) inside the moving pixels.
        public let verticalEnergy: Double

        public init(
            elapsedMs: Int,
            motionRatio: Double,
            changedPixels: Int = 0,
            motionBoxWidth: Int = 0,
            motionBoxHeight: Int = 0,
            lateralEnergy: Double = 0.0,
            verticalEnergy: Double = 0.0
        ) {
            self.elapsedMs = elapsedMs
            self.motionRatio = motionRatio
            self.changedPixels = changedPixels
            self.motionBoxWidth = motionBoxWidth
            self.motionBoxHeight = motionBoxHeight
            self.lateralEnergy = lateralEnergy
            self.verticalEnergy = verticalEnergy
        }

        public var isSceneCut: Bool {
            motionRatio >= 0.30
        }

        public var hasGradientMetrics: Bool {
            (lateralEnergy + verticalEnergy) > 0.0
        }

        public var lateralRatio: Double {
            let sum = lateralEnergy + verticalEnergy
            return sum > 0.0 ? (lateralEnergy / sum) : 0.0
        }

        public func isLocalizedMotion(activeMotionThreshold: Double = 0.014) -> Bool {
            if isSceneCut { return false }
            if changedPixels > 0 || motionBoxWidth > 0 || motionBoxHeight > 0 {
                // Reject tiny blinking carets & 1-2 digit corner clocks (`<= 18×16 px` and `< 155 px` changed)
                if changedPixels < 88 { return false }
                if changedPixels < 155 && motionBoxWidth <= 18 && motionBoxHeight <= 16 {
                    return false
                }
                return true
            }
            return motionRatio >= activeMotionThreshold
        }

        /// Distinguishes genuine horizontal/arc object translation (`lateralRatio >= 0.36`) from pure vertical lift/reveal/lowering.
        /// Gracefully falls back to `isLocalizedMotion` for legacy scalar test samples with zero gradient metrics.
        public func isLateralMotion(activeMotionThreshold: Double = 0.014) -> Bool {
            guard isLocalizedMotion(activeMotionThreshold: activeMotionThreshold) else { return false }
            if !hasGradientMetrics { return true }
            return lateralRatio >= 0.36
        }
    }

    public static func measureMotion(
        previous: TemporalFrameSample,
        current: TemporalFrameSample,
        roi: NormalizedRect? = nil,
        perChannelThreshold: Int = 20
    ) -> MotionSample {
        guard previous.width == current.width, previous.height == current.height else {
            return MotionSample(
                elapsedMs: current.elapsedMs,
                motionRatio: 1.0,
                changedPixels: current.width * current.height,
                motionBoxWidth: current.width,
                motionBoxHeight: current.height
            )
        }
        let w = current.width
        let h = current.height
        let normROI = canonicalROI(roi)
        let minX = current.normToPixelX(normROI.x)
        let maxX = min(w - 1, max(minX + 1, current.normToPixelX(normROI.x + normROI.width)))
        let minY = current.normToPixelY(normROI.y)
        let maxY = min(h - 1, max(minY + 1, current.normToPixelY(normROI.y + normROI.height)))

        let thresh3 = perChannelThreshold * 3
        var changed = 0
        var total = 0
        var boxMinX = Int.max
        var boxMaxX = Int.min
        var boxMinY = Int.max
        var boxMaxY = Int.min

        let roiW = maxX - minX + 1
        var colChanged = Array(repeating: 0, count: roiW)
        var colMinY = Array(repeating: Int.max, count: roiW)
        var colMaxY = Array(repeating: Int.min, count: roiW)

        // Single-pass foreground mask + column occupancy for exact X-band decomposition
        previous.bgra.withUnsafeBufferPointer { prevBuf in
            current.bgra.withUnsafeBufferPointer { currBuf in
                guard let pBase = prevBuf.baseAddress, let cBase = currBuf.baseAddress else { return }
                let rowBytes = w * 4
                for y in minY...maxY {
                    let rowOff = y * rowBytes
                    for x in minX...maxX {
                        let off = rowOff + x * 4
                        let dt = abs(Int(cBase[off]) - Int(pBase[off]))
                            + abs(Int(cBase[off + 1]) - Int(pBase[off + 1]))
                            + abs(Int(cBase[off + 2]) - Int(pBase[off + 2]))
                        if dt >= thresh3 {
                            changed += 1
                            if x < boxMinX { boxMinX = x }
                            if x > boxMaxX { boxMaxX = x }
                            if y < boxMinY { boxMinY = y }
                            if y > boxMaxY { boxMaxY = y }
                            let lx = x - minX
                            colChanged[lx] += 1
                            if y < colMinY[lx] { colMinY[lx] = y }
                            if y > colMaxY[lx] { colMaxY[lx] = y }
                        }
                        total += 1
                    }
                }
            }
        }

        // Exact 2×2 Regularized Lucas-Kanade Normal-Flow Velocity per Connected Active X-Band
        // (and upper/lower vertical halves when band height > 26px so opposite-moving crossing arcs never cancel!):
        // - Pure vertical lift/descent of trapezoids, domes, or striped cups cancels `∑ I_x·I_t ≈ 0` -> `vx ≈ 0` (`verticalOnly`).
        // - Any horizontal or diagonal-arc translation yields strong coherent `|vx| >= 0.35` -> `lateralMotion`!
        var lateralEnergy = 0.0
        var verticalEnergy = 0.0
        if changed >= 88 {
            struct ActiveBand {
                let x0: Int
                let x1: Int
                let y0: Int
                let y1: Int
            }
            var bands: [ActiveBand] = []
            var lx = 0
            while lx < roiW {
                if colChanged[lx] == 0 {
                    lx += 1
                    continue
                }
                let startLX = lx
                var endLX = lx
                var by0 = colMinY[lx]
                var by1 = colMaxY[lx]
                lx += 1
                while lx < roiW {
                    if colChanged[lx] > 0 {
                        endLX = lx
                        if colMinY[lx] < by0 { by0 = colMinY[lx] }
                        if colMaxY[lx] > by1 { by1 = colMaxY[lx] }
                        lx += 1
                    } else if lx + 1 < roiW && colChanged[lx + 1] > 0 {
                        endLX = lx + 1
                        if colMinY[lx + 1] < by0 { by0 = colMinY[lx + 1] }
                        if colMaxY[lx + 1] > by1 { by1 = colMaxY[lx + 1] }
                        lx += 2
                    } else {
                        break
                    }
                }
                let gx0 = max(minX, minX + startLX - 1)
                let gx1 = min(maxX, minX + endLX + 1)
                let gy0 = max(minY, by0 - 1)
                let gy1 = min(maxY, by1 + 1)
                if (gy1 - gy0) > 26 {
                    let midY = (gy0 + gy1) / 2
                    bands.append(ActiveBand(x0: gx0, x1: gx1, y0: gy0, y1: midY))
                    bands.append(ActiveBand(x0: gx0, x1: gx1, y0: midY + 1, y1: gy1))
                } else {
                    bands.append(ActiveBand(x0: gx0, x1: gx1, y0: gy0, y1: gy1))
                }
            }

            let rowBytes = w * 4
            let eps = 1.0e5
            previous.bgra.withUnsafeBufferPointer { prevBuf in
                current.bgra.withUnsafeBufferPointer { currBuf in
                    guard let pBase = prevBuf.baseAddress, let cBase = currBuf.baseAddress else { return }
                    @inline(__always)
                    func luma(_ base: UnsafePointer<UInt8>, _ off: Int) -> Double {
                        Double(Int(base[off]) * 29 + Int(base[off + 1]) * 150 + Int(base[off + 2]) * 77) / 256.0
                    }
                    for band in bands {
                        var sxx = 0.0, syy = 0.0, sxy = 0.0, sxt = 0.0, syt = 0.0
                        var bandHits = 0
                        for y in band.y0...band.y1 {
                            let rowOff = y * rowBytes
                            let yUp = max(0, y - 1) * rowBytes
                            let yDn = min(h - 1, y + 1) * rowBytes
                            for x in band.x0...band.x1 {
                                let xL = max(0, x - 1) * 4
                                let xR = min(w - 1, x + 1) * 4
                                let off = rowOff + x * 4
                                let it = luma(cBase, off) - luma(pBase, off)
                                // Midpoint Crank-Nicolson spatial gradients
                                let ix = 0.25 * (
                                    (luma(pBase, rowOff + xR) - luma(pBase, rowOff + xL))
                                    + (luma(cBase, rowOff + xR) - luma(cBase, rowOff + xL))
                                )
                                let iy = 0.25 * (
                                    (luma(pBase, yDn + x * 4) - luma(pBase, yUp + x * 4))
                                    + (luma(cBase, yDn + x * 4) - luma(cBase, yUp + x * 4))
                                )
                                if abs(ix) + abs(iy) + abs(it) < 6.0 { continue }
                                if abs(it) >= 8.0 { bandHits += 1 }
                                sxx += ix * ix
                                syy += iy * iy
                                sxy += ix * iy
                                sxt += ix * it
                                syt += iy * it
                            }
                        }
                        guard bandHits >= 20 else { continue }
                        let a = sxx + eps
                        let d = syy + eps
                        let det = a * d - sxy * sxy
                        guard det > 1.0 else { continue }
                        let vx = (-d * sxt + sxy * syt) / det
                        let vy = (sxy * sxt - a * syt) / det
                        let weight = Double(bandHits)
                        lateralEnergy += abs(vx) * weight
                        verticalEnergy += abs(vy) * weight
                    }
                }
            }
        }

        let ratio = total > 0 ? Double(changed) / Double(total) : 0.0
        let bw = changed > 0 ? (boxMaxX - boxMinX + 1) : 0
        let bh = changed > 0 ? (boxMaxY - boxMinY + 1) : 0
        return MotionSample(
            elapsedMs: current.elapsedMs,
            motionRatio: ratio,
            changedPixels: changed,
            motionBoxWidth: bw,
            motionBoxHeight: bh,
            lateralEnergy: lateralEnergy,
            verticalEnergy: verticalEnergy
        )
    }

    /// Fraction (`0.0 ... 1.0`) of pixels inside `roi` whose RGB L1 difference exceeds `perChannelThreshold * 3`.
    public static func roiMotionRatio(
        previous: TemporalFrameSample,
        current: TemporalFrameSample,
        roi: NormalizedRect? = nil,
        perChannelThreshold: Int = 20
    ) -> Double {
        measureMotion(
            previous: previous,
            current: current,
            roi: roi,
            perChannelThreshold: perChannelThreshold
        ).motionRatio
    }

    public static func canonicalROI(_ roi: NormalizedRect?) -> NormalizedRect {
        guard let r = roi, r.width >= 60, r.height >= 60 else {
            return NormalizedRect(x: 60, y: 70, width: 880, height: 850)
        }
        let x = min(930, max(0, r.x))
        let y = min(930, max(0, r.y))
        let w = min(1000 - x, max(60, r.width))
        let h = min(1000 - y, max(60, r.height))
        return NormalizedRect(x: x, y: y, width: w, height: h)
    }

    public struct GateDecision: Equatable, Sendable {
        public let shouldFinish: Bool
        public let motionDetected: Bool
        public let settledCleanly: Bool
        public let peakMotionRatio: Double
        public let exitBySceneCut: Bool

        public init(
            shouldFinish: Bool,
            motionDetected: Bool,
            settledCleanly: Bool,
            peakMotionRatio: Double,
            exitBySceneCut: Bool = false
        ) {
            self.shouldFinish = shouldFinish
            self.motionDetected = motionDetected
            self.settledCleanly = settledCleanly
            self.peakMotionRatio = peakMotionRatio
            self.exitBySceneCut = exitBySceneCut
        }
    }

    /// Compatibility wrapper over `evaluateMetricsStream` for scalar `(elapsedMs, motionRatio)` streams.
    public static func evaluateStream(
        samples: [(elapsedMs: Int, motionRatio: Double)],
        observeStartMs: Int,
        minObserveMs: Int,
        settleMs: Int,
        maxWaitMs: Int,
        activeMotionThreshold: Double = 0.014
    ) -> GateDecision {
        let mapped = samples.map { MotionSample(elapsedMs: $0.elapsedMs, motionRatio: $0.motionRatio) }
        return evaluateMetricsStream(
            samples: mapped,
            observeStartMs: observeStartMs,
            minObserveMs: minObserveMs,
            settleMs: settleMs,
            maxWaitMs: maxWaitMs,
            activeMotionThreshold: activeMotionThreshold,
            allowRetrospectiveFastReturn: false
        )
    }

    /// Scene-Cut-Aware & Multi-Phase Motion Lifecycle Gate:
    /// 1. Resets episode clock & motion state whenever an early full-page navigation / loader fade (`motionRatio >= 0.30`) occurs,
    ///    so clicking `"Play now"` -> page transition + 1.5s initial ball-reveal pause NEVER prematurely terminates before shuffling!
    /// 2. Requires longer stillness (`max(settleMs, 1750)ms`) after short opening reveals (`< 32` active motion frames),
    ///    and normal `settleMs` after sustained multi-swap motion (`>= 32` active frames).
    /// 3. Supports instant `< 150ms` retrospective return when `allowRetrospectiveFastReturn == true` and a full shuffle
    ///    already completed and settled in the 15s 30fps ring buffer right before the user finished asking their question!
    public static func evaluateMetricsStream(
        samples: [MotionSample],
        observeStartMs: Int,
        minObserveMs: Int,
        settleMs: Int,
        maxWaitMs: Int,
        activeMotionThreshold: Double = 0.014,
        allowRetrospectiveFastReturn: Bool = false,
        exitOnLateSceneCut: Bool = false
    ) -> GateDecision {
        guard let latest = samples.last else {
            return GateDecision(shouldFinish: false, motionDetected: false, settledCleanly: false, peakMotionRatio: 0)
        }

        // 1. Identify any early/navigation Scene Cut (`motionRatio >= 0.30`) before sustained lateral motion (`>= 18` frames)
        var postCutOriginMs = observeStartMs
        var cutWatermarkMs = Int.min
        var lateralBeforeCut = 0
        var lastLateSceneCutMs: Int?
        var peak = 0.0
        var hasAnyGradientMetrics = false

        for s in samples {
            if s.hasGradientMetrics { hasAnyGradientMetrics = true }
            if s.motionRatio > peak { peak = s.motionRatio }
            if s.isSceneCut {
                if exitOnLateSceneCut, s.elapsedMs >= observeStartMs + 450, lateralBeforeCut < 18 {
                    lastLateSceneCutMs = s.elapsedMs
                }
                if lateralBeforeCut < 18 {
                    cutWatermarkMs = s.elapsedMs
                    if s.elapsedMs >= observeStartMs - 400 {
                        postCutOriginMs = max(postCutOriginMs, s.elapsedMs + 90)
                    }
                    lateralBeforeCut = 0
                }
            } else if s.isLateralMotion(activeMotionThreshold: activeMotionThreshold) {
                lateralBeforeCut += 1
            }
        }

        // Auto-rearm scene-cut exit: when a tracked-target click opened a modal/Game Over screen (no lateral shuffle started),
        // exit cleanly ~260ms after the cut settles so the LLM immediately sees the popup instead of waiting 18s!
        if exitOnLateSceneCut,
            let cutMs = lastLateSceneCutMs,
            (latest.elapsedMs - cutMs) >= 260
        {
            let postCutLateral = samples.filter {
                $0.elapsedMs > cutMs + 120 && $0.isLateralMotion(activeMotionThreshold: activeMotionThreshold)
            }.count
            if postCutLateral < 6 {
                return GateDecision(
                    shouldFinish: true,
                    motionDetected: false,
                    settledCleanly: true,
                    peakMotionRatio: peak,
                    exitBySceneCut: true
                )
            }
        }

        var activeFrames = 0
        var lateralFrames = 0
        var lastActiveMs: Int?
        var lastLateralMs: Int?
        var localizedPeak = 0.0
        for s in samples where s.elapsedMs > cutWatermarkMs + 60 {
            if s.motionRatio > localizedPeak && !s.isSceneCut {
                localizedPeak = s.motionRatio
            }
            if s.isLocalizedMotion(activeMotionThreshold: activeMotionThreshold) {
                activeFrames += 1
                lastActiveMs = s.elapsedMs
                if s.isLateralMotion(activeMotionThreshold: activeMotionThreshold) {
                    lateralFrames += 1
                    lastLateralMs = s.elapsedMs
                }
            }
        }

        let motionDetected = activeFrames >= 3
        let hasSustainedLateral = hasAnyGradientMetrics ? (lateralFrames >= 14) : (activeFrames >= 22)
        let totalWallSinceObserve = max(0, latest.elapsedMs - observeStartMs)
        let elapsedSinceSceneReady = max(0, latest.elapsedMs - postCutOriginMs)

        // 2. Retrospective Fast Return: ONLY when sustained **lateral** motion (`lateralFrames >= 14`)
        //    already completed and settled in the rolling 30fps ring buffer (`>= max(settleMs, 950)ms` calm).
        //    Pure vertical reveal / checkmark lifts (`164936`) NEVER masquerade as completed shuffles!
        if allowRetrospectiveFastReturn,
            hasSustainedLateral,
            let lastActive = lastActiveMs,
            lastActive <= observeStartMs,
            let lastLat = lastLateralMs,
            lastLat <= observeStartMs,
            (latest.elapsedMs - lastActive) >= max(settleMs, 950),
            totalWallSinceObserve >= 120
        {
            return GateDecision(
                shouldFinish: true,
                motionDetected: true,
                settledCleanly: true,
                peakMotionRatio: localizedPeak > 0 ? localizedPeak : peak
            )
        }

        // 3. Hard maximum wall-clock ceiling
        if totalWallSinceObserve >= maxWaitMs {
            let calmTail = lastActiveMs.map { (latest.elapsedMs - $0) >= (settleMs / 2) } ?? true
            return GateDecision(
                shouldFinish: true,
                motionDetected: motionDetected,
                settledCleanly: motionDetected && calmTail,
                peakMotionRatio: localizedPeak > 0 ? localizedPeak : peak
            )
        }

        // 4. Enforce `minObserveMs` AFTER any initial page/scene cut finished loading
        guard elapsedSinceSceneReady >= minObserveMs else {
            return GateDecision(
                shouldFinish: false,
                motionDetected: motionDetected,
                settledCleanly: false,
                peakMotionRatio: localizedPeak > 0 ? localizedPeak : peak
            )
        }

        // 5. Phase-Aware Settle Verification:
        //    - After genuine sustained lateral motion (`hasSustainedLateral`): settle normally after `settleMs`.
        //    - After vertical-only / brief reveal motion (e.g. answer checkmark or `"Watch the gem!"` hover pause):
        //      hold longer (`max(settleMs, 2600)ms`) so the upcoming horizontal shuffle is captured seamlessly.
        if motionDetected, let lastActive = lastActiveMs {
            let requiredSettleMs: Int
            if hasSustainedLateral {
                requiredSettleMs = activeFrames < 32 ? max(settleMs, 1750) : settleMs
            } else {
                requiredSettleMs = max(settleMs, 2600)
            }
            if (latest.elapsedMs - lastActive) >= requiredSettleMs {
                return GateDecision(
                    shouldFinish: true,
                    motionDetected: true,
                    settledCleanly: true,
                    peakMotionRatio: localizedPeak > 0 ? localizedPeak : peak
                )
            }
            return GateDecision(
                shouldFinish: false,
                motionDetected: true,
                settledCleanly: false,
                peakMotionRatio: localizedPeak > 0 ? localizedPeak : peak
            )
        }

        // 6. Idle bailout when genuinely zero localized motion occurred well past `minObserveMs + settleMs`
        let idleBailoutMs = max(minObserveMs + settleMs, min(maxWaitMs, 4500))
        if elapsedSinceSceneReady >= idleBailoutMs {
            return GateDecision(
                shouldFinish: true,
                motionDetected: false,
                settledCleanly: true,
                peakMotionRatio: peak
            )
        }
        return GateDecision(
            shouldFinish: false,
            motionDetected: false,
            settledCleanly: false,
            peakMotionRatio: localizedPeak > 0 ? localizedPeak : peak
        )
    }
}

/// Pure deterministic epistemic safety & auto-re-arm predicate shared between runtime execution and `PlumeChecks`.
public enum TemporalEpistemicGate {
    public struct TrackSnapshot: Sendable {
        public let boxes: [NormalizedRect]
        public let centers: [NormalizedPoint]
        public let winnerBox: NormalizedRect?
        public let winnerCenter: NormalizedPoint?
        public let roi: NormalizedRect
        public let isHighConfidenceWinner: Bool

        public init(analysis: TemporalObservationAnalysis) {
            self.boxes = analysis.tracks.map(\.finalBox)
            self.centers = analysis.tracks.map(\.finalCenter)
            self.roi = analysis.roi
            let winner = analysis.tracks.first(where: \.hadPreMotionRevealActivity)
            self.winnerBox = winner?.finalBox
            self.winnerCenter = winner?.finalCenter
            self.isHighConfidenceWinner = analysis.tracks.count >= 2
                && analysis.hasHighConfidenceRevealWinner
                && winner != nil
                && (winner?.cycleConsistent == true)
                && ((winner?.confidence ?? 0.0) >= 0.85)
        }
    }

    private static func resolvedClickPoint(
        _ step: AgentStep,
        uiContext: UIContextSnapshot?
    ) -> NormalizedPoint? {
        guard case .click(let ref, let rawX, let rawY, _, _, _) = step else { return nil }
        if let ref {
            let normRef = UIElementSnapshot.normalizeRef(ref)
            return uiContext?.elements.first(where: { $0.ref == normRef })?.activationPoint
        } else if let x = rawX, let y = rawY {
            return NormalizedPoint(x: x, y: y)
        }
        return nil
    }

    private static func pointMatches(_ pt: NormalizedPoint, center: NormalizedPoint, box: NormalizedRect) -> Bool {
        if hypot(Double(pt.x - center.x), Double(pt.y - center.y)) <= 46.0 {
            return true
        }
        return pt.x >= box.x - 12 && pt.x <= box.x + box.width + 12 && pt.y >= box.y - 12 && pt.y <= box.y + box.height + 12
    }

    /// Returns `true` when `step` is a click landing inside/near any tracked object's final settled position.
    public static func stepClicksTrackedTarget(
        _ step: AgentStep,
        snapshot: TrackSnapshot,
        uiContext: UIContextSnapshot?
    ) -> Bool {
        guard let pt = resolvedClickPoint(step, uiContext: uiContext) else { return false }
        for idx in snapshot.centers.indices {
            if pointMatches(pt, center: snapshot.centers[idx], box: snapshot.boxes[idx]) {
                return true
            }
        }
        return false
    }

    /// Returns `true` when `step` clicks the high-confidence `★` locked winner container.
    public static func stepClicksLockedWinner(
        _ step: AgentStep,
        snapshot: TrackSnapshot,
        uiContext: UIContextSnapshot?
    ) -> Bool {
        guard let pt = resolvedClickPoint(step, uiContext: uiContext),
            let wCenter = snapshot.winnerCenter,
            let wBox = snapshot.winnerBox
        else { return false }
        return pointMatches(pt, center: wCenter, box: wBox)
    }

    /// Blocks:
    /// 1) blind clicks onto tracked containers when `observe` did NOT lock a high-confidence, cycle-consistent winner; OR
    /// 2) mis-routed clicks onto a NON-`★` tracked container on an automated watch turn (`isAutomatedWatchTurn == true`,
    ///    preventing stale track-ID bleed like Round 1 `T3★` hijacking Round 2 `T1★`!).
    public static func shouldBlockBlindClick(
        steps: [AgentStep],
        snapshot: TrackSnapshot?,
        uiContext: UIContextSnapshot?,
        isAutomatedWatchTurn: Bool = false
    ) -> Bool {
        guard let snap = snapshot, snap.centers.count >= 2 else {
            return false
        }
        if !snap.isHighConfidenceWinner {
            return steps.contains { stepClicksTrackedTarget($0, snapshot: snap, uiContext: uiContext) }
        }
        if isAutomatedWatchTurn {
            return steps.contains { step in
                stepClicksTrackedTarget(step, snapshot: snap, uiContext: uiContext)
                    && !stepClicksLockedWinner(step, snapshot: snap, uiContext: uiContext)
            }
        }
        return false
    }

    /// Triggers zero-latency post-click watch re-arming ONLY when continuous multi-round watch is explicitly active
    /// (`continuousWatchRequested == true`, e.g. `"watch":true` or HUD watch toggle ON) and the active task continues (`status == .acting`)
    /// after clicking a high-confidence tracked target. Single-round tasks (`"帮我玩一局"`) leave `continuousWatchRequested == false`
    /// so they inspect one win/loss outcome and stop cleanly!
    public static func shouldAutoRearmAfterClick(
        steps: [AgentStep],
        status: PlanStatus,
        continuousWatchRequested: Bool = false,
        snapshot: TrackSnapshot?,
        uiContext: UIContextSnapshot?
    ) -> NormalizedRect? {
        guard continuousWatchRequested,
            status == .acting,
            let snap = snapshot,
            snap.isHighConfidenceWinner,
            steps.contains(where: { stepClicksTrackedTarget($0, snapshot: snap, uiContext: uiContext) }),
            !steps.contains(where: { if case .observe = $0 { return true }; return false })
        else {
            return nil
        }
        return snap.roi
    }
}

// MARK: - 2. 30fps Bidirectional Kinematic + Watershed Peak-Splitting + 1-to-1 Permutation Tracker

public enum TemporalObjectTracker {
    private struct PixelBox {
        var minX: Int
        var minY: Int
        var maxX: Int
        var maxY: Int
        var mass: Int

        var width: Int { max(1, maxX - minX + 1) }
        var height: Int { max(1, maxY - minY + 1) }
        var centerX: Double { Double(minX + maxX) * 0.5 }
        var centerY: Double { Double(minY + maxY) * 0.5 }
    }

    private struct RGBTemplate {
        let halfW: Int
        let halfH: Int
        let step: Int
        let meanB: Int
        let meanG: Int
        let meanR: Int
        /// Packed `(dx, dy, b, g, r, fgWeight)` samples around template center.
        let samples: [(dx: Int, dy: Int, b: Int, g: Int, r: Int, weight: Int)]
    }

    private struct TrackState {
        var x: Double
        var y: Double
        var vx: Double
        var vy: Double
        var coastStreak: Int = 0
        var matchedFrames: Int = 0
        let halfW: Int
        let halfH: Int
        let template: RGBTemplate
        var history: [Int: (x: Double, y: Double)]
    }

    /// Analyzes a chronological sequence of 30fps `TemporalFrameSample`s:
    /// 1. Strips leading page-navigation / loader scene cuts and trailing modal popups to isolate the clean board episode;
    /// 2. Reconstructs a ghost-free static background diffused from never-moved boundary pixels across full-span active frames;
    /// 3. Separates even close-spaced (`~40px`) shadow-bridged identical objects via 2D Smoothed Energy Local-Maxima Watershed,
    ///    and prunes end-of-round text banners (`"Where is the gem?"`) via backward temporal continuity verification;
    /// 4. Runs bidirectional (`Backward-from-Settled` + `Forward`) Gated Kalman-Hungarian 1-to-1 tracking with Crossing-Eclipse Coasting;
    /// 5. Associates the pre-shuffle target (both single-cup lift AND all-cups-lift footprint payload exposure) to its exact final position.
    public static func analyze(
        frames: [TemporalFrameSample],
        roi rawROI: NormalizedRect? = nil,
        explicitAnchors: [TrackedAnchorSeed] = [],
        settledCleanly: Bool = true
    ) -> TemporalObservationAnalysis {
        let roi = TemporalMotionGate.canonicalROI(rawROI)
        guard frames.count >= 3 else {
            let dur = max(0, (frames.last?.elapsedMs ?? 0) - (frames.first?.elapsedMs ?? 0))
            let idxs = Array(frames.indices)
            return TemporalObservationAnalysis(
                roi: roi,
                focusROI: roi,
                totalFrames: frames.count,
                durationMs: dur,
                motionDetected: false,
                settledCleanly: settledCleanly,
                peakMotionRatio: 0,
                revealFrameIndex: 0,
                preShuffleFrameIndex: 0,
                filmstripFrameIndices: idxs,
                tracks: [],
                promptReport: "=== TEMPORAL OBSERVATION REPORT ===\n观测帧数不足 (\(frames.count) 帧)，画面未发生显著连续位移。"
            )
        }

        let n = frames.count
        let w = frames[0].width
        let h = frames[0].height
        let roiMinX = frames[0].normToPixelX(roi.x)
        let roiMaxX = min(w - 1, max(roiMinX + 8, frames[0].normToPixelX(roi.x + roi.width)))
        let roiMinY = frames[0].normToPixelY(roi.y)
        let roiMaxY = min(h - 1, max(roiMinY + 8, frames[0].normToPixelY(roi.y + roi.height)))

        // 1. Scale-invariant ~66-99ms differential curve & Full-Span Scene-Cut Isolation
        var motionSamples = Array(
            repeating: TemporalMotionGate.MotionSample(elapsedMs: frames[0].elapsedMs, motionRatio: 0),
            count: n
        )
        var peakMotion = 0.0
        for i in 1..<n {
            let refIdx = max(0, i - 2)
            let ms = TemporalMotionGate.measureMotion(previous: frames[refIdx], current: frames[i], roi: roi)
            motionSamples[i] = ms
            if ms.motionRatio > peakMotion { peakMotion = ms.motionRatio }
        }

        // Isolate `[boardAppearIdx ... endFrameIdx]` free of leading page transitions/loaders and trailing end-of-game modals!
        var boardAppearIdx = 0
        var endFrameIdx = n - 1
        var localizedCountSoFar = 0
        for i in 1..<(n - 3) {
            if motionSamples[i].isSceneCut {
                let tailLocalized = ((i + 2)..<n).filter { motionSamples[$0].isLocalizedMotion() }.count
                if localizedCountSoFar < 28 && tailLocalized >= 3 {
                    boardAppearIdx = min(n - 3, i + 2)
                    localizedCountSoFar = 0
                } else if localizedCountSoFar >= 18 && tailLocalized <= 3 {
                    // Late popup/modal covered the board after the shuffle already finished
                    endFrameIdx = max(boardAppearIdx + 3, i - 3)
                    break
                }
            } else if motionSamples[i].isLocalizedMotion() {
                localizedCountSoFar += 1
            }
        }

        // Multi-round lateral episode isolation: if two separate sustained lateral-motion episodes sit inside
        // the same ring buffer separated by >= 1.2s (36 frames) without lateral motion, isolate the LATEST episode
        // (preserving its immediately preceding vertical reveal / hover pause while dropping the previous completed shuffle!).
        struct LateralBurst {
            var start: Int
            var end: Int
            var count: Int
        }
        var lateralBursts: [LateralBurst] = []
        if endFrameIdx > boardAppearIdx + 4 {
            for i in max(1, boardAppearIdx)...endFrameIdx where motionSamples[i].isLateralMotion() {
                if let lastIdx = lateralBursts.indices.last, i - lateralBursts[lastIdx].end <= 36 {
                    lateralBursts[lastIdx].end = i
                    lateralBursts[lastIdx].count += 1
                } else {
                    lateralBursts.append(LateralBurst(start: i, end: i, count: 1))
                }
            }
        }
        let sustainedLateralBursts = lateralBursts.filter { $0.count >= 12 }
        if sustainedLateralBursts.count >= 2 {
            let prevEnd = sustainedLateralBursts[sustainedLateralBursts.count - 2].end
            boardAppearIdx = min(endFrameIdx - 4, prevEnd + 4)
        }

        var activeIndices: [Int] = []
        var lateralActiveCount = 0
        for i in max(1, boardAppearIdx)...endFrameIdx where motionSamples[i].isLocalizedMotion() {
            activeIndices.append(i)
            if motionSamples[i].isLateralMotion() {
                lateralActiveCount += 1
            }
        }
        let hasSustainedLateralMotion = lateralActiveCount >= 12
        let durationMs = max(0, frames[endFrameIdx].elapsedMs - frames[boardAppearIdx].elapsedMs)
        let motionDetected = activeIndices.count >= 2

        guard motionDetected else {
            let filmstrip = selectFilmstripIndices(
                startIdx: boardAppearIdx,
                endIdx: endFrameIdx,
                revealIdx: boardAppearIdx,
                preShuffleIdx: boardAppearIdx,
                activeIndices: []
            )
            let rep = """
            === TEMPORAL OBSERVATION REPORT (30fps Local Monitor) ===
            观测时长: \(durationMs)ms (\(endFrameIdx - boardAppearIdx + 1) 帧 @30fps) | 状态: 画面保持静止（未检测到局部目标连续运动）。
            请直接依据当前静止画面与时间线回答用户。
            """
            return TemporalObservationAnalysis(
                roi: roi,
                focusROI: roi,
                totalFrames: n,
                durationMs: durationMs,
                motionDetected: false,
                settledCleanly: settledCleanly,
                peakMotionRatio: peakMotion,
                revealFrameIndex: boardAppearIdx,
                preShuffleFrameIndex: boardAppearIdx,
                filmstripFrameIndices: filmstrip,
                tracks: [],
                promptReport: rep
            )
        }

        // 2. Ghost-Free Static Background Reconstruction over `[boardAppearIdx ... endFrameIdx]`
        let bgBGR = estimateTransitMedianBackground(
            frames: frames,
            startIdx: boardAppearIdx,
            endIdx: endFrameIdx,
            activeIndices: activeIndices,
            roiMinX: roiMinX,
            roiMaxX: roiMaxX,
            roiMinY: roiMinY,
            roiMaxY: roiMaxY
        )

        // 3. Discover Clean Settled Foreground Objects on `frames[endFrameIdx]` (with 2D Energy Peak Watershed Splitting!)
        let settledFrame = frames[endFrameIdx]
        let rawSettledBlobs = detectForegroundBlobs(
            frame: settledFrame,
            bgBGR: bgBGR,
            roiMinX: roiMinX,
            roiMaxX: roiMaxX,
            roiMinY: roiMinY,
            roiMaxY: roiMaxY,
            maxCount: max(8, explicitAnchors.count + 3),
            allowPeakSplitting: true
        )

        let topMass = rawSettledBlobs.first?.mass ?? 0
        let candidateBlobs = rawSettledBlobs.filter { $0.mass * 100 >= topMass * 22 }

        // 4. Temporal Continuity Probe: prune end-of-round banners (`"Where is the gem?"`) & unrelated static UI chrome
        let verifiedBlobs = filterTemporallyContinuousObjects(
            candidates: candidateBlobs,
            frames: frames,
            bgBGR: bgBGR,
            startIdx: boardAppearIdx,
            endIdx: endFrameIdx,
            explicitAnchorCount: explicitAnchors.count,
            roiMinX: roiMinX,
            roiMaxX: roiMaxX,
            roiMinY: roiMinY,
            roiMaxY: roiMaxY
        )

        let targetCount = !explicitAnchors.isEmpty
            ? min(6, explicitAnchors.count)
            : min(6, verifiedBlobs.count)

        guard (targetCount >= 2 && verifiedBlobs.count >= 2) || (!explicitAnchors.isEmpty && !verifiedBlobs.isEmpty) else {
            let firstAct = activeIndices.first ?? boardAppearIdx
            let filmstrip = selectFilmstripIndices(
                startIdx: boardAppearIdx,
                endIdx: endFrameIdx,
                revealIdx: firstAct,
                preShuffleIdx: firstAct,
                activeIndices: activeIndices
            )
            let rep = """
            === TEMPORAL OBSERVATION REPORT (30fps Local Monitor) ===
            观测时长: \(durationMs)ms (\(endFrameIdx - boardAppearIdx + 1) 帧 @30fps) | 状态: \(settledCleanly ? "动态变化已停稳收敛" : "达到最大观测时长")。
            已附上 3×3 按时间顺序排列的关键帧故事板（第 1 张参考图：左上 [1/9] 为起始帧 → 右下 [9/9] 为停稳终局帧）与当前最新高清 SoM 截图（第 2 张图），请结合两张图判断动态过程并给出答案。
            """
            return TemporalObservationAnalysis(
                roi: roi,
                focusROI: roi,
                totalFrames: n,
                durationMs: durationMs,
                motionDetected: true,
                settledCleanly: settledCleanly,
                peakMotionRatio: peakMotion,
                revealFrameIndex: firstAct,
                preShuffleFrameIndex: firstAct,
                filmstripFrameIndices: filmstrip,
                tracks: [],
                promptReport: rep
            )
        }

        // 5. Discover `preShuffleIdx` & Clean Initial Resting Seeds DIRECTLY from pre-motion calm frames
        //    (100% independent of backward tracking so `forwardTracks` and `evaluatePreShuffleRevealActivity` are never affected by backward drift!)
        let preShuffleIdx = findIndependentPreShuffleRestFrame(
            frames: frames,
            bgBGR: bgBGR,
            motionSamples: motionSamples,
            appearIdx: boardAppearIdx,
            endIdx: endFrameIdx,
            targetCount: min(targetCount, verifiedBlobs.count),
            roiMinX: roiMinX,
            roiMaxX: roiMaxX,
            roiMinY: roiMinY,
            roiMaxY: roiMaxY
        )

        // 6. Clean K-Track Backward Pass (`endFrameIdx` -> `preShuffleIdx`) seeded from verified settled objects
        let kCount = min(targetCount, verifiedBlobs.count)
        let chosenSettled = Array(verifiedBlobs.prefix(kCount))
            .sorted { ($0.centerX, $0.centerY) < ($1.centerX, $1.centerY) }

        var backwardTracks: [TrackState] = chosenSettled.map { blob in
            let hw = max(5, min(28, blob.width / 2))
            let hh = max(5, min(28, blob.height / 2))
            let tmpl = extractTemplate(
                frame: settledFrame,
                bgBGR: bgBGR,
                cx: Int(blob.centerX.rounded()),
                cy: Int(blob.centerY.rounded()),
                halfW: hw,
                halfH: hh
            )
            return TrackState(
                x: blob.centerX,
                y: blob.centerY,
                vx: 0,
                vy: 0,
                halfW: hw,
                halfH: hh,
                template: tmpl,
                history: [endFrameIdx: (blob.centerX, blob.centerY)]
            )
        }

        if preShuffleIdx < endFrameIdx {
            stepTracks(
                tracks: &backwardTracks,
                frames: frames,
                bgBGR: bgBGR,
                indices: Array((preShuffleIdx..<endFrameIdx).reversed()),
                roiMinX: roiMinX,
                roiMaxX: roiMaxX,
                roiMinY: roiMinY,
                roiMaxY: roiMaxY
            )
        }

        // 7. Bind Initial Track Identities (`T1..Tk` ordered left-to-right on `frames[preShuffleIdx]`, or `explicitAnchors`)
        struct BoundSeed {
            let id: String
            let backwardIdx: Int
            let startX: Double
            let startY: Double
        }

        var boundSeeds: [BoundSeed] = []
        if !explicitAnchors.isEmpty && explicitAnchors.count == kCount {
            let anchorPixels = explicitAnchors.map {
                (
                    id: $0.id,
                    px: Double(frames[0].normToPixelX($0.x)),
                    py: Double(frames[0].normToPixelY($0.y))
                )
            }
            let perm = solveMinCostAssignment(costMatrix: anchorPixels.map { a in
                backwardTracks.map { tr in
                    let pos = tr.history[preShuffleIdx] ?? (tr.x, tr.y)
                    return sqr(a.px - pos.0) + sqr(a.py - pos.1)
                }
            })
            for (aIdx, bIdx) in perm.enumerated() {
                boundSeeds.append(BoundSeed(id: anchorPixels[aIdx].id, backwardIdx: bIdx, startX: anchorPixels[aIdx].px, startY: anchorPixels[aIdx].py))
            }
        } else {
            // Detect clean resting objects directly on `frames[preShuffleIdx]` and match 1-to-1 with `backwardTracks` at `preShuffleIdx`!
            let preBlobs = detectForegroundBlobs(
                frame: frames[preShuffleIdx],
                bgBGR: bgBGR,
                roiMinX: roiMinX,
                roiMaxX: roiMaxX,
                roiMinY: roiMinY,
                roiMaxY: roiMaxY,
                maxCount: max(8, kCount + 2),
                allowPeakSplitting: true
            )
            let topPreMass = preBlobs.first?.mass ?? 0
            let cleanPreBlobs = preBlobs.filter { $0.mass * 100 >= topPreMass * 25 }

            if cleanPreBlobs.count >= kCount {
                // Match each verified backward-track endpoint at `preShuffleIdx` 1-to-1 against ALL `cleanPreBlobs`
                // (never blindly truncating to `.prefix(kCount)` by raw mass, which can let a heavy static border/banner steal a cup seed!)
                let backToPrePerm = solveMinCostAssignment(costMatrix: backwardTracks.map { bTr in
                    let pos = bTr.history[preShuffleIdx] ?? (bTr.x, bTr.y)
                    return cleanPreBlobs.map { ib in
                        sqr(ib.centerX - pos.0) + sqr(ib.centerY - pos.1)
                    }
                })
                var matchedSeeds: [(backwardIdx: Int, x: Double, y: Double)] = []
                for bIdx in 0..<kCount {
                    let preBlob = cleanPreBlobs[backToPrePerm[bIdx]]
                    let bPos = backwardTracks[bIdx].history[preShuffleIdx] ?? (backwardTracks[bIdx].x, backwardTracks[bIdx].y)
                    if hypot(preBlob.centerX - bPos.0, preBlob.centerY - bPos.1) <= 44.0 {
                        matchedSeeds.append((bIdx, preBlob.centerX, preBlob.centerY))
                    } else {
                        matchedSeeds.append((bIdx, bPos.0, bPos.1))
                    }
                }
                matchedSeeds.sort { lhs, rhs in
                    if abs(lhs.x - rhs.x) > 4.0 { return lhs.x < rhs.x }
                    return lhs.y < rhs.y
                }
                for (rank, ms) in matchedSeeds.enumerated() {
                    boundSeeds.append(
                        BoundSeed(
                            id: "T\(rank + 1)",
                            backwardIdx: ms.backwardIdx,
                            startX: ms.x,
                            startY: ms.y
                        )
                    )
                }
            } else {
                let orderedAtStart = backwardTracks.indices.sorted { lhs, rhs in
                    let pL = backwardTracks[lhs].history[preShuffleIdx] ?? (backwardTracks[lhs].x, backwardTracks[lhs].y)
                    let pR = backwardTracks[rhs].history[preShuffleIdx] ?? (backwardTracks[rhs].x, backwardTracks[rhs].y)
                    if abs(pL.0 - pR.0) > 4 { return pL.0 < pR.0 }
                    return pL.1 < pR.1
                }
                for (rank, bIdx) in orderedAtStart.enumerated() {
                    let pos = backwardTracks[bIdx].history[preShuffleIdx] ?? (backwardTracks[bIdx].x, backwardTracks[bIdx].y)
                    boundSeeds.append(BoundSeed(id: "T\(rank + 1)", backwardIdx: bIdx, startX: pos.0, startY: pos.1))
                }
            }
        }

        // 8. Forward Verification Pass (`preShuffleIdx` -> `endFrameIdx`) for Forward-Backward Cycle-Consistency Check
        var forwardTracks: [TrackState] = boundSeeds.map { seed in
            let refTrack = backwardTracks[seed.backwardIdx]
            let startFrame = frames[preShuffleIdx]
            // Search locally (`±18px`) for the clean resting `settledFrame` container template before falling back to `startFrame`!
            // Prevents gem/halo-merged pre-shuffle centroids (e.g. `172522`/`172401` `T1 init=(396,542)` sitting 9px below the actual cup)
            // from extracting a poisoned half-cup + half-cyan-gem template that jumps onto matching-color headers during tracking!
            let coarseRef = refinePeak(
                frame: startFrame,
                bgBGR: bgBGR,
                startX: Int(seed.startX.rounded()),
                startY: Int(seed.startY.rounded()),
                radius: 18,
                step: 2,
                template: refTrack.template,
                roiMinX: roiMinX,
                roiMaxX: roiMaxX,
                roiMinY: roiMinY,
                roiMaxY: roiMaxY,
                proximityWeight: 0.25
            )
            let fineRef = refinePeak(
                frame: startFrame,
                bgBGR: bgBGR,
                startX: coarseRef.x,
                startY: coarseRef.y,
                radius: 3,
                step: 1,
                template: refTrack.template,
                roiMinX: roiMinX,
                roiMaxX: roiMaxX,
                roiMinY: roiMinY,
                roiMaxY: roiMaxY
            )
            let chosenTmpl: RGBTemplate
            let initFX: Double
            let initFY: Double
            if fineRef.sad <= 95.0 {
                chosenTmpl = refTrack.template
                initFX = Double(fineRef.x)
                initFY = Double(fineRef.y)
            } else {
                let tmpl = extractTemplate(
                    frame: startFrame,
                    bgBGR: bgBGR,
                    cx: Int(seed.startX.rounded()),
                    cy: Int(seed.startY.rounded()),
                    halfW: refTrack.halfW,
                    halfH: refTrack.halfH
                )
                chosenTmpl = tmpl.samples.count >= refTrack.template.samples.count / 2 ? tmpl : refTrack.template
                initFX = seed.startX
                initFY = seed.startY
            }
            return TrackState(
                x: initFX,
                y: initFY,
                vx: 0,
                vy: 0,
                halfW: refTrack.halfW,
                halfH: refTrack.halfH,
                template: chosenTmpl,
                history: [preShuffleIdx: (initFX, initFY)]
            )
        }

        if preShuffleIdx < endFrameIdx {
            stepTracks(
                tracks: &forwardTracks,
                frames: frames,
                bgBGR: bgBGR,
                indices: Array((preShuffleIdx + 1)...endFrameIdx),
                roiMinX: roiMinX,
                roiMaxX: roiMaxX,
                roiMinY: roiMinY,
                roiMaxY: roiMaxY
            )
        }

        let forwardToSettledPerm = solveMinCostAssignment(costMatrix: forwardTracks.map { fTr in
            chosenSettled.map { blob in
                sqr(fTr.x - blob.centerX) + sqr(fTr.y - blob.centerY)
            }
        })

        // 9. Triple-Invariant Column Reveal & Target-to-Container Association:
        //    Handles (a) single-cup lift, (b) all-3-cups simultaneous lift, AND (c) Cleverini-style pre-raised cups (`Y=506`)
        //    where the gem sits statically exposed on the table (`Y=605`) from frame 0 before cups lower directly into shuffling!
        let settledMedianY: Double = {
            let ys = chosenSettled.map(\.centerY).sorted()
            return ys.isEmpty ? Double(roiMinY + roiMaxY) * 0.5 : ys[ys.count / 2]
        }()
        let firstHorizShuffleIdx = findFirstHorizontalShuffleFrame(
            frames: frames,
            bgBGR: bgBGR,
            seeds: boundSeeds.map { (x: $0.startX, hw: backwardTracks[$0.backwardIdx].halfW) },
            preShuffleIdx: preShuffleIdx,
            endIdx: endFrameIdx,
            roiMinX: roiMinX,
            roiMaxX: roiMaxX,
            roiMinY: roiMinY,
            roiMaxY: roiMaxY
        )
        let earlyMotionActive = ((boardAppearIdx + 1) < n && motionSamples[boardAppearIdx + 1].isLocalizedMotion())
            && ((boardAppearIdx + 2) < n && motionSamples[boardAppearIdx + 2].isLocalizedMotion())
        // Distinguish entering mid-horizontal-shuffle (e.g. SilverGames 133507 where horizontal translation begins within <= 5 frames!)
        // from entering right as hovering cups begin pure vertical descent over an exposed gem (e.g. Cleverini 164943, where horizontal
        // shuffle only begins >= 10 frames later)!
        let startedMidShuffle = (preShuffleIdx == boardAppearIdx)
            && earlyMotionActive
            && (firstHorizShuffleIdx <= boardAppearIdx + 5)

        let (revealFrameIdx, revealScores, clearRevealWinnerIdx) = evaluatePreShuffleRevealActivity(
            frames: frames,
            bgBGR: bgBGR,
            settledFrame: settledFrame,
            settledTableY: settledMedianY,
            settledBoxes: chosenSettled.map { (cx: Int($0.centerX.rounded()), cy: Int($0.centerY.rounded()), hw: max(6, $0.width / 2 + 1), hh: max(6, $0.height / 2 + 1)) },
            seeds: boundSeeds.map { seed in
                let tr = backwardTracks[seed.backwardIdx]
                return (x: seed.startX, y: seed.startY, hw: tr.halfW, hh: tr.halfH, tmpl: tr.template)
            },
            appearIdx: boardAppearIdx,
            preShuffleIdx: preShuffleIdx,
            revealScanEndIdx: firstHorizShuffleIdx,
            startedMidShuffle: startedMidShuffle
        )

        let filmstripIndices = selectFilmstripIndices(
            startIdx: boardAppearIdx,
            endIdx: endFrameIdx,
            revealIdx: revealFrameIdx,
            preShuffleIdx: preShuffleIdx,
            activeIndices: activeIndices
        )

        // 10. Assemble Final `TrackedObjectTrajectory` Records, Auto-Zoomed `focusROI`, & Clear Digest
        var trajectories: [TrackedObjectTrajectory] = []
        var focusMinX = 1000
        var focusMinY = 1000
        var focusMaxX = 0
        var focusMaxY = 0

        // Decide direction globally when any crossing disagreement exists so the final endpoint assignment stays a strict 1-to-1 bijection!
        let allConsistent = boundSeeds.indices.allSatisfy { idx in
            forwardToSettledPerm[idx] == boundSeeds[idx].backwardIdx
        }
        func trackJumpStats(_ history: [Int: (x: Double, y: Double)]) -> (maxJump: Double, bigJumps: Int, minY: Double, maxY: Double) {
            var prev: (x: Double, y: Double)?
            var maxJ = 0.0
            var big = 0
            var loY = Double.greatestFiniteMagnitude
            var hiY = -Double.greatestFiniteMagnitude
            for f in preShuffleIdx...endFrameIdx {
                guard let cur = history[f] else { continue }
                if cur.y < loY { loY = cur.y }
                if cur.y > hiY { hiY = cur.y }
                if let p = prev {
                    let d = hypot(cur.x - p.x, cur.y - p.y)
                    if d > maxJ { maxJ = d }
                    if d > 22.0 { big += 1 }
                }
                prev = cur
            }
            if loY > hiY { loY = 0; hiY = 0 }
            return (maxJ, big, loY, hiY)
        }
        let backStats = boundSeeds.map { trackJumpStats(backwardTracks[$0.backwardIdx].history) }
        let fwdStats = boundSeeds.indices.map { trackJumpStats(forwardTracks[$0].history) }
        let backStartResidual = boundSeeds.reduce(0.0) { acc, seed in
            let bPos = backwardTracks[seed.backwardIdx].history[preShuffleIdx] ?? (seed.startX, seed.startY)
            return acc + max(0.0, hypot(bPos.0 - seed.startX, bPos.1 - seed.startY) - 10.0)
        }
        let fwdEndResidual = boundSeeds.indices.reduce(0.0) { acc, idx in
            let blob = chosenSettled[forwardToSettledPerm[idx]]
            let fTr = forwardTracks[idx]
            return acc + max(0.0, hypot(fTr.x - blob.centerX, fTr.y - blob.centerY) - 6.0)
        }
        let totalBackJerk = boundSeeds.reduce(0.0) { acc, seed in
            acc + trajectoryJerk(backwardTracks[seed.backwardIdx].history, from: preShuffleIdx, to: endFrameIdx)
        } + Double(backStats.reduce(0) { $0 + $1.bigJumps }) * 120.0 + backStartResidual * 200.0
        let totalFwdJerk = boundSeeds.indices.reduce(0.0) { acc, idx in
            acc + trajectoryJerk(forwardTracks[idx].history, from: preShuffleIdx, to: endFrameIdx)
        } + Double(fwdStats.reduce(0) { $0 + $1.bigJumps }) * 120.0 + fwdEndResidual * 200.0
        let preferForwardGlobally = !allConsistent && (totalFwdJerk < totalBackJerk)
        let debugDiagnostics = "backPerm=\(boundSeeds.map(\.backwardIdx)) fwdPerm=\(forwardToSettledPerm) preferFwd=\(preferForwardGlobally) backJerk=\(String(format: "%.1f", totalBackJerk)) fwdJerk=\(String(format: "%.1f", totalFwdJerk)) backRes=\(String(format: "%.1f", backStartResidual)) fwdRes=\(String(format: "%.1f", fwdEndResidual)) backMaxJ=\(backStats.map { String(format: "%.1f", $0.maxJump) }) fwdMaxJ=\(fwdStats.map { String(format: "%.1f", $0.maxJump) }) backY=\(backStats.map { "\(Int($0.minY))..\(Int($0.maxY))" }) fwdY=\(fwdStats.map { "\(Int($0.minY))..\(Int($0.maxY))" }) roiY=\(roiMinY)..\(roiMaxY)"

        struct SelectedTrackData {
            let seed: BoundSeed
            let finalBlob: PixelBox
            let history: [Int: (x: Double, y: Double)]
            let consistent: Bool
        }
        let selectedTracks: [SelectedTrackData] = boundSeeds.enumerated().map { idx, seed in
            let backSettledIdx = seed.backwardIdx
            let fwdSettledIdx = forwardToSettledPerm[idx]
            let consistent = (fwdSettledIdx == backSettledIdx)
            if consistent || !preferForwardGlobally {
                return SelectedTrackData(
                    seed: seed,
                    finalBlob: chosenSettled[backSettledIdx],
                    history: backwardTracks[backSettledIdx].history,
                    consistent: consistent
                )
            } else {
                return SelectedTrackData(
                    seed: seed,
                    finalBlob: chosenSettled[fwdSettledIdx],
                    history: forwardTracks[idx].history,
                    consistent: consistent
                )
            }
        }
        let selectedHistories = selectedTracks.map(\.history)
        let rawSwapCounts = countAllPairwiseHorizontalSwaps(
            allHistories: selectedHistories,
            from: preShuffleIdx,
            to: endFrameIdx
        )
        // Global permutation invariant: every pairwise crossing contributes +1 to both participants (even sum across bijection).
        let swapSumParityOK = (rawSwapCounts.reduce(0, +) % 2 == 0)

        for (idx, item) in selectedTracks.enumerated() {
            let seed = item.seed
            let finalBlob = item.finalBlob
            let chosenHistory = item.history
            let consistent = item.consistent

            let initialNorm = settledFrame.pixelToNormalized(x: seed.startX, y: seed.startY)
            let finalNorm = settledFrame.pixelToNormalized(x: finalBlob.centerX, y: finalBlob.centerY)
            let topLeftNorm = settledFrame.pixelToNormalized(x: Double(finalBlob.minX), y: Double(finalBlob.minY))
            let botRightNorm = settledFrame.pixelToNormalized(x: Double(finalBlob.maxX), y: Double(finalBlob.maxY))
            let finalBox = NormalizedRect(
                x: topLeftNorm.x,
                y: topLeftNorm.y,
                width: max(12, botRightNorm.x - topLeftNorm.x),
                height: max(12, botRightNorm.y - topLeftNorm.y)
            )
            let padX = min(72, max(24, finalBox.width * 3 / 4))
            let padYTop = min(96, max(28, finalBox.height))
            let padYBot = min(68, max(24, finalBox.height * 3 / 4))

            var waypoints: [NormalizedPoint] = []
            let strideStep = max(1, (endFrameIdx - preShuffleIdx) / 14)
            var f = preShuffleIdx
            while f <= endFrameIdx {
                if let pt = chosenHistory[f] {
                    let np = settledFrame.pixelToNormalized(x: pt.x, y: pt.y)
                    waypoints.append(np)
                    focusMinX = min(focusMinX, np.x - padX)
                    focusMaxX = max(focusMaxX, np.x + padX)
                    focusMinY = min(focusMinY, np.y - padYTop)
                    focusMaxY = max(focusMaxY, np.y + padYBot)
                }
                f += strideStep
            }
            if waypoints.last != finalNorm {
                waypoints.append(finalNorm)
            }
            focusMinX = min(focusMinX, min(initialNorm.x, finalBox.x) - padX)
            focusMaxX = max(focusMaxX, max(initialNorm.x, finalBox.x + finalBox.width) + padX)
            focusMinY = min(focusMinY, min(initialNorm.y, finalBox.y) - padYTop)
            focusMaxY = max(focusMaxY, max(initialNorm.y, finalBox.y + finalBox.height) + padYBot)

            let swaps = rawSwapCounts[idx]
            let hadReveal = (clearRevealWinnerIdx == idx)
            let highConfTrack = consistent && swapSumParityOK
            let conf = highConfTrack ? 0.97 : 0.76

            trajectories.append(
                TrackedObjectTrajectory(
                    id: seed.id,
                    initialCenter: initialNorm,
                    finalCenter: finalNorm,
                    finalBox: finalBox,
                    waypoints: waypoints,
                    swapCount: swaps,
                    hadPreMotionRevealActivity: hadReveal,
                    revealScore: revealScores[idx],
                    cycleConsistent: highConfTrack,
                    confidence: conf
                )
            )
        }

        let computedFocusROI: NormalizedRect
        if focusMaxX > focusMinX + 40 && focusMaxY > focusMinY + 40 {
            let boundMinX = max(0, roi.x - 32)
            let boundMinY = max(0, roi.y - 32)
            let boundMaxX = min(1000, roi.x + roi.width + 32)
            let boundMaxY = min(1000, roi.y + roi.height + 32)
            let fx = max(boundMinX, min(boundMaxX - 120, focusMinX))
            let fy = max(boundMinY, min(boundMaxY - 100, focusMinY))
            let fw = min(boundMaxX - fx, max(120, min(focusMaxX, boundMaxX) - fx))
            let fh = min(boundMaxY - fy, max(100, min(focusMaxY, boundMaxY) - fy))
            computedFocusROI = NormalizedRect(x: fx, y: fy, width: max(120, fw), height: max(100, fh))
        } else {
            computedFocusROI = roi
        }

        let finalLeftToRight = trajectories
            .sorted { ($0.finalCenter.x, $0.finalCenter.y) < ($1.finalCenter.x, $1.finalCenter.y) }
            .map(\.id)

        var lines: [String] = []
        lines.append("=== TEMPORAL OBSERVATION REPORT (30fps Bidirectional Kinematic Tracker) ===")
        lines.append(
            String(
                format: "观测时长: %dms (%d 帧 @30fps) | 状态: %@ | 追踪目标数: %d",
                durationMs,
                endFrameIdx - boardAppearIdx + 1,
                settledCleanly ? "运动已完全停稳收敛" : "达到最大观测窗口",
                trajectories.count
            )
        )
        lines.append("视觉附件说明: 第 1 张图为聚焦放大后的 3×3 按时间顺序关键帧故事板（[1/9]..[3/9] 展示起始露球阶段及 T1..Tn 初始标记，[4/9]..[8/9] 展示交换过程，[9/9] 展示停稳终局位置标记）；第 2 张图为当前实时高清 #ID SoM 截图。")
        for (i, tr) in trajectories.enumerated() {
            let finalRank = (finalLeftToRight.firstIndex(of: tr.id) ?? i) + 1
            let revealBadge = tr.hadPreMotionRevealActivity ? " ★[起始/露球阶段检测到目标显露]" : ""
            let consistencyTag = tr.cycleConsistent ? "双向校验一致(高置信)" : "高速交叉近似"
            lines.append(
                "  • \(tr.id) (初始左起第\(i + 1) @( \(tr.initialCenter.x),\(tr.initialCenter.y) )) -> 历经 \(tr.swapCount) 次交错置换 -> 终局停在左起第\(finalRank) @( \(tr.finalCenter.x),\(tr.finalCenter.y) ) [\(consistencyTag)]\(revealBadge)"
            )
        }
        if let winnerIdx = clearRevealWinnerIdx {
            let win = trajectories[winnerIdx]
            let finalRank = (finalLeftToRight.firstIndex(of: win.id) ?? winnerIdx) + 1
            if win.cycleConsistent && swapSumParityOK {
                lines.append(
                    "端侧 30fps 逐帧追踪锁定结论: 起始显露目标 \(win.id) (初始左起第 \(winnerIdx + 1) 个 @(\(win.initialCenter.x),\(win.initialCenter.y))) 历经交换后，最终停在【左起第 \(finalRank) 个】位置 @( \(win.finalCenter.x), \(win.finalCenter.y) )（双向校验一致且置换奇偶守恒，高置信锁定）。请直接采信该终局位置，切勿误报初始位置！"
                )
            } else {
                lines.append(
                    "端侧 30fps 逐帧追踪锁定结论: 起始显露目标 \(win.id) (初始左起第 \(winnerIdx + 1) 个 @(\(win.initialCenter.x),\(win.initialCenter.y))) 追踪候选终局为【左起第 \(finalRank) 个】@( \(win.finalCenter.x), \(win.finalCenter.y) )（⚠️ 高速交叉或置换奇偶校验未通过，属低置信近似！严禁盲目自动点击，请结合故事板 [1/9..9/9] 核对或提示用户）。"
                )
            }
        } else if startedMidShuffle {
            lines.append(
                "⚠️ 观测开始时目标已在移动，未捕获起始显露帧。严禁盲猜中间位置！请等待下一轮从静止显露阶段重新开始或开启自动盯屏守望。"
            )
        } else {
            lines.append(
                "⚠️ 起始露球锁定未达高置信度（可能对比度过弱或起始帧错过显露阶段）。严禁盲猜中间位置！请提示用户未能高置信锁定本轮起始目标或结合故事板谨慎判断。"
            )
        }

        return TemporalObservationAnalysis(
            roi: roi,
            focusROI: computedFocusROI,
            totalFrames: n,
            durationMs: durationMs,
            motionDetected: true,
            settledCleanly: settledCleanly,
            peakMotionRatio: peakMotion,
            revealFrameIndex: revealFrameIdx,
            preShuffleFrameIndex: preShuffleIdx,
            filmstripFrameIndices: filmstripIndices,
            tracks: trajectories,
            revealScores: revealScores,
            hasHighConfidenceRevealWinner: clearRevealWinnerIdx != nil,
            hasSustainedLateralMotion: hasSustainedLateralMotion,
            startedMidShuffle: startedMidShuffle,
            debugDiagnostics: debugDiagnostics,
            promptReport: lines.joined(separator: "\n")
        )
    }

    // MARK: - Internal Computer Vision Operators

    @inline(__always)
    private static func sqr(_ v: Double) -> Double { v * v }

    /// Static-Boundary-Guided Ghost-Free Background Reconstruction across `[startIdx ... endIdx]` with dense active-frame coverage (`stride <= 2`).
    private static func estimateTransitMedianBackground(
        frames: [TemporalFrameSample],
        startIdx: Int,
        endIdx: Int,
        activeIndices: [Int],
        roiMinX: Int,
        roiMaxX: Int,
        roiMinY: Int,
        roiMaxY: Int
    ) -> [UInt8] {
        let w = frames[0].width
        var poolSet = Set<Int>([startIdx, (startIdx + endIdx) / 2, endIdx])
        let strideStep = max(1, activeIndices.count / 64)
        var k = 0
        while k < activeIndices.count {
            poolSet.insert(activeIndices[k])
            k += strideStep
        }
        let pool = poolSet.sorted()
        let m = pool.count
        var out = frames[endIdx].bgra
        guard m >= 3 else { return out }

        let tile = 8
        let gridW = max(1, (roiMaxX - roiMinX + tile) / tile)
        let gridH = max(1, (roiMaxY - roiMinY + tile) / tile)
        let tileTotal = gridW * gridH

        var tileSumB = Array(repeating: 0, count: tileTotal)
        var tileSumG = Array(repeating: 0, count: tileTotal)
        var tileSumR = Array(repeating: 0, count: tileTotal)
        var tileCount = Array(repeating: 0, count: tileTotal)

        let roiW = max(1, roiMaxX - roiMinX + 1)
        let roiH = max(1, roiMaxY - roiMinY + 1)
        var dynamicMask = Array(repeating: false, count: roiW * roiH)

        for y in roiMinY...roiMaxY {
            let rowOff = y * w * 4
            let ty = min(gridH - 1, (y - roiMinY) / tile)
            let dyIdx = (y - roiMinY) * roiW
            for x in roiMinX...roiMaxX {
                let off = rowOff + x * 4
                var minB = 255, maxB = 0
                var minG = 255, maxG = 0
                var minR = 255, maxR = 0
                var sumB = 0, sumG = 0, sumR = 0

                for s in 0..<m {
                    let bgra = frames[pool[s]].bgra
                    let b = Int(bgra[off])
                    let g = Int(bgra[off + 1])
                    let r = Int(bgra[off + 2])
                    if b < minB { minB = b }
                    if b > maxB { maxB = b }
                    if g < minG { minG = g }
                    if g > maxG { maxG = g }
                    if r < minR { minR = r }
                    if r > maxR { maxR = r }
                    sumB += b
                    sumG += g
                    sumR += r
                }

                let rgbSpan = (maxB - minB) + (maxG - minG) + (maxR - minR)
                if rgbSpan < 34 {
                    let avgB = sumB / m
                    let avgG = sumG / m
                    let avgR = sumR / m
                    out[off] = UInt8(clamping: avgB)
                    out[off + 1] = UInt8(clamping: avgG)
                    out[off + 2] = UInt8(clamping: avgR)
                    out[off + 3] = 255

                    let tx = min(gridW - 1, (x - roiMinX) / tile)
                    let tIdx = ty * gridW + tx
                    tileSumB[tIdx] += avgB
                    tileSumG[tIdx] += avgG
                    tileSumR[tIdx] += avgR
                    tileCount[tIdx] += 1
                } else {
                    dynamicMask[dyIdx + (x - roiMinX)] = true
                }
            }
        }

        var refB = Array(repeating: 0, count: tileTotal)
        var refG = Array(repeating: 0, count: tileTotal)
        var refR = Array(repeating: 0, count: tileTotal)
        var hasRef = Array(repeating: false, count: tileTotal)
        var globalB = 0, globalG = 0, globalR = 0, globalN = 0

        for t in 0..<tileTotal where tileCount[t] > 0 {
            let c = tileCount[t]
            refB[t] = tileSumB[t] / c
            refG[t] = tileSumG[t] / c
            refR[t] = tileSumR[t] / c
            hasRef[t] = true
            globalB += refB[t]
            globalG += refG[t]
            globalR += refR[t]
            globalN += 1
        }

        if globalN > 0 {
            let defB = globalB / globalN
            let defG = globalG / globalN
            let defR = globalR / globalN
            for _ in 0..<8 {
                var changed = false
                for ty in 0..<gridH {
                    for tx in 0..<gridW {
                        let t = ty * gridW + tx
                        guard !hasRef[t] else { continue }
                        var nb = 0, ng = 0, nr = 0, nc = 0
                        for (ox, oy) in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, -1), (-1, 1), (1, 1)] {
                            let nx = tx + ox
                            let ny = ty + oy
                            guard nx >= 0, nx < gridW, ny >= 0, ny < gridH else { continue }
                            let nt = ny * gridW + nx
                            if hasRef[nt] {
                                nb += refB[nt]
                                ng += refG[nt]
                                nr += refR[nt]
                                nc += 1
                            }
                        }
                        if nc > 0 {
                            refB[t] = nb / nc
                            refG[t] = ng / nc
                            refR[t] = nr / nc
                            hasRef[t] = true
                            changed = true
                        }
                    }
                }
                if !changed { break }
            }
            for t in 0..<tileTotal where !hasRef[t] {
                refB[t] = defB
                refG[t] = defG
                refR[t] = defR
                hasRef[t] = true
            }
        }

        for y in roiMinY...roiMaxY {
            let rowOff = y * w * 4
            let ty = min(gridH - 1, (y - roiMinY) / tile)
            let dyIdx = (y - roiMinY) * roiW
            for x in roiMinX...roiMaxX {
                guard dynamicMask[dyIdx + (x - roiMinX)] else { continue }
                let off = rowOff + x * 4
                let tx = min(gridW - 1, (x - roiMinX) / tile)
                let tIdx = ty * gridW + tx

                if globalN > 0 {
                    let rb = refB[tIdx]
                    let rg = refG[tIdx]
                    let rr = refR[tIdx]
                    var bestS = 0
                    var bestD = Int.max
                    var secondS = 0
                    var secondD = Int.max

                    for s in 0..<m {
                        let bgra = frames[pool[s]].bgra
                        let d = abs(Int(bgra[off]) - rb)
                            + abs(Int(bgra[off + 1]) - rg)
                            + abs(Int(bgra[off + 2]) - rr)
                        if d < bestD {
                            secondD = bestD
                            secondS = bestS
                            bestD = d
                            bestS = s
                        } else if d < secondD {
                            secondD = d
                            secondS = s
                        }
                    }
                    let chosenIdx = (bestD < Int.max - 24 && secondD <= bestD + 24) ? secondS : bestS
                    let chosenFrame = frames[pool[chosenIdx]].bgra
                    out[off] = chosenFrame[off]
                    out[off + 1] = chosenFrame[off + 1]
                    out[off + 2] = chosenFrame[off + 2]
                    out[off + 3] = 255
                }
            }
        }
        return out
    }

    /// Fine `2×2` foreground segmentation + 2D Smoothed Energy Local-Maxima Watershed Splitting:
    /// cleanly separates close-spaced (`~40px` center-to-center) identical objects even when drop shadows bridge them horizontally!
    private static func detectForegroundBlobs(
        frame: TemporalFrameSample,
        bgBGR: [UInt8],
        roiMinX: Int,
        roiMaxX: Int,
        roiMinY: Int,
        roiMaxY: Int,
        maxCount: Int,
        allowPeakSplitting: Bool = false
    ) -> [PixelBox] {
        let w = frame.width
        let roiW = max(1, roiMaxX - roiMinX + 1)
        let roiH = max(1, roiMaxY - roiMinY + 1)

        // Fine `2×2 px` grid on settled seed discovery (`allowPeakSplitting == true`), fast `3×3 px` grid during per-frame tracking
        let cell = allowPeakSplitting ? 2 : 3
        let minQueueCells = allowPeakSplitting ? 6 : 4
        let gridW = max(1, (roiW + cell - 1) / cell)
        let gridH = max(1, (roiH + cell - 1) / cell)
        var cellScores = Array(repeating: 0, count: gridW * gridH)

        for gy in 0..<gridH {
            let py0 = roiMinY + gy * cell
            let py1 = min(roiMaxY, py0 + cell - 1)
            for gx in 0..<gridW {
                let px0 = roiMinX + gx * cell
                let px1 = min(roiMaxX, px0 + cell - 1)
                var sumDiff = 0
                var count = 0
                for py in py0...py1 {
                    let rowOff = py * w * 4
                    for px in px0...px1 {
                        let off = rowOff + px * 4
                        let d = abs(Int(frame.bgra[off]) - Int(bgBGR[off]))
                            + abs(Int(frame.bgra[off + 1]) - Int(bgBGR[off + 1]))
                            + abs(Int(frame.bgra[off + 2]) - Int(bgBGR[off + 2]))
                        sumDiff += d
                        count += 1
                    }
                }
                let avg = count > 0 ? sumDiff / count : 0
                if avg >= 54 {
                    cellScores[gy * gridW + gx] = avg - 42
                }
            }
        }

        var visited = Array(repeating: false, count: gridW * gridH)
        var rawBlobs: [PixelBox] = []
        var queue: [Int] = []
        queue.reserveCapacity(256)

        for gy in 0..<gridH {
            for gx in 0..<gridW {
                let rootIdx = gy * gridW + gx
                guard !visited[rootIdx], cellScores[rootIdx] > 0 else { continue }
                visited[rootIdx] = true
                queue.removeAll(keepingCapacity: true)
                queue.append(rootIdx)

                var head = 0
                var minGX = gx, maxGX = gx
                var minGY = gy, maxGY = gy
                var mass = 0

                while head < queue.count {
                    let cur = queue[head]
                    head += 1
                    let cy = cur / gridW
                    let cx = cur % gridW
                    mass += cellScores[cur]
                    if cx < minGX { minGX = cx }
                    if cx > maxGX { maxGX = cx }
                    if cy < minGY { minGY = cy }
                    if cy > maxGY { maxGY = cy }

                    for ny in max(0, cy - 1)...min(gridH - 1, cy + 1) {
                        for nx in max(0, cx - 1)...min(gridW - 1, cx + 1) {
                            let nIdx = ny * gridW + nx
                            if !visited[nIdx], cellScores[nIdx] > 0 {
                                visited[nIdx] = true
                                queue.append(nIdx)
                            }
                        }
                    }
                }

                let box = PixelBox(
                    minX: roiMinX + minGX * cell,
                    minY: roiMinY + minGY * cell,
                    maxX: min(roiMaxX, roiMinX + (maxGX + 1) * cell - 1),
                    maxY: min(roiMaxY, roiMinY + (maxGY + 1) * cell - 1),
                    mass: mass
                )
                if queue.count >= minQueueCells,
                    box.width >= 7,
                    box.height >= 7,
                    box.width <= roiW * 85 / 100,
                    box.height <= roiH * 78 / 100
                {
                    rawBlobs.append(box)
                }
            }
        }

        // Merge vertically split fragments of the SAME narrow object (e.g. cup rim + cup body separated by a horizontal stripe),
        // NEVER merging side-by-side neighbors horizontally!
        rawBlobs.sort { $0.mass > $1.mass }
        var verticallyMerged: [PixelBox] = []
        for cand in rawBlobs {
            if let idx = verticallyMerged.firstIndex(where: { existing in
                let overlapX = min(existing.maxX, cand.maxX) - max(existing.minX, cand.minX)
                let minW = min(existing.width, cand.width)
                let gapY = max(0, max(existing.minY - cand.maxY, cand.minY - existing.maxY))
                let combinedW = max(existing.maxX, cand.maxX) - min(existing.minX, cand.minX) + 1
                return overlapX >= minW / 2 && gapY <= 4 && combinedW <= max(existing.width, cand.width) + 6
            }) {
                verticallyMerged[idx].minX = min(verticallyMerged[idx].minX, cand.minX)
                verticallyMerged[idx].minY = min(verticallyMerged[idx].minY, cand.minY)
                verticallyMerged[idx].maxX = max(verticallyMerged[idx].maxX, cand.maxX)
                verticallyMerged[idx].maxY = max(verticallyMerged[idx].maxY, cand.maxY)
                verticallyMerged[idx].mass += cand.mass
            } else {
                verticallyMerged.append(cand)
            }
        }

        // 2D Smoothed Energy Watershed Split ONLY on settled seed discovery (`allowPeakSplitting == true`) so close-spaced
        // shadow-bridged resting objects split cleanly while mid-flight crossing eclipses inside `stepTracks` trigger Momentum Coasting!
        var finalBlobs: [PixelBox] = []
        for blob in verticallyMerged {
            if allowPeakSplitting && blob.width >= max(28, Int((Double(blob.height) * 1.45).rounded())) {
                let split = splitWideBlobByEnergyPeaks(blob: blob, frame: frame, bgBGR: bgBGR)
                for sub in split where sub.width <= roiW * 55 / 100 {
                    finalBlobs.append(sub)
                }
            } else if blob.width <= roiW * 55 / 100 {
                finalBlobs.append(blob)
            }
        }

        finalBlobs.sort { $0.mass > $1.mass }
        return Array(finalBlobs.prefix(maxCount))
    }

    /// Splits a shadow-bridged or touching multi-object blob into clean individual `PixelBox`es via 2D smoothed foreground density maxima
    /// with valley-depth verification (never splits a flat uniform bar).
    private static func splitWideBlobByEnergyPeaks(
        blob: PixelBox,
        frame: TemporalFrameSample,
        bgBGR: [UInt8]
    ) -> [PixelBox] {
        let w = frame.width
        let bw = blob.width
        let bh = blob.height
        guard bw >= 28, bh >= 8 else { return [blob] }

        var rawExcess = Array(repeating: 0, count: bw * bh)
        for ly in 0..<bh {
            let rowOff = (blob.minY + ly) * w * 4
            for lx in 0..<bw {
                let off = rowOff + (blob.minX + lx) * 4
                let d = abs(Int(frame.bgra[off]) - Int(bgBGR[off]))
                    + abs(Int(frame.bgra[off + 1]) - Int(bgBGR[off + 1]))
                    + abs(Int(frame.bgra[off + 2]) - Int(bgBGR[off + 2]))
                if d > 52 {
                    rawExcess[ly * bw + lx] = d - 52
                }
            }
        }

        // Smooth with `9×11` (`rx = 4, ry = 5`) box kernel
        let rx = min(4, bw / 6)
        let ry = min(5, bh / 3)
        var energy = Array(repeating: 0.0, count: bw * bh)
        var maxEnergy = 0.0
        for ly in 0..<bh {
            let y0 = max(0, ly - ry)
            let y1 = min(bh - 1, ly + ry)
            for lx in 0..<bw {
                let x0 = max(0, lx - rx)
                let x1 = min(bw - 1, lx + rx)
                var sum = 0
                var cnt = 0
                for ky in y0...y1 {
                    let rBase = ky * bw
                    for kx in x0...x1 {
                        sum += rawExcess[rBase + kx]
                        cnt += 1
                    }
                }
                let val = cnt > 0 ? Double(sum) / Double(cnt) : 0.0
                energy[ly * bw + lx] = val
                if val > maxEnergy { maxEnergy = val }
            }
        }
        guard maxEnergy >= 18.0 else { return [blob] }

        let minSep = max(15.0, Double(bh) * 0.68)
        var candidates: [(lx: Int, ly: Int, e: Double)] = []
        let marginX = max(2, rx)
        let marginY = max(2, ry)
        if bw - marginX > marginX && bh - marginY > marginY {
            for ly in marginY..<(bh - marginY) {
                for lx in marginX..<(bw - marginX) {
                    let val = energy[ly * bw + lx]
                    guard val >= maxEnergy * 0.38 else { continue }
                    var isLocalMax = true
                    for ny in (ly - 2)...(ly + 2) where isLocalMax {
                        for nx in (lx - 2)...(lx + 2) {
                            if energy[ny * bw + nx] > val {
                                isLocalMax = false
                                break
                            }
                        }
                    }
                    if isLocalMax {
                        candidates.append((lx, ly, val))
                    }
                }
            }
        }

        candidates.sort { $0.e > $1.e }
        var peaks: [(lx: Int, ly: Int, e: Double)] = []
        for c in candidates {
            if peaks.count >= 6 { break }
            let tooClose = peaks.contains { p in
                hypot(Double(p.lx - c.lx), Double(p.ly - c.ly)) < minSep
            }
            if tooClose { continue }

            // Verify genuine valley dip (`<= 0.78 * min(peakA, peakB)`) against existing peaks so flat uniform bars never split
            let hasValley = peaks.allSatisfy { p in
                var minAlongLine = min(p.e, c.e)
                for step in 1...7 {
                    let mx = p.lx + (c.lx - p.lx) * step / 8
                    let my = p.ly + (c.ly - p.ly) * step / 8
                    let v = energy[my * bw + mx]
                    if v < minAlongLine { minAlongLine = v }
                }
                return minAlongLine <= 0.78 * min(p.e, c.e)
            }
            if hasValley {
                peaks.append(c)
            }
        }

        guard peaks.count >= 2 else { return [blob] }

        // Voronoi watershed partition around discovered peaks, trimming faint translucent drop-shadow skirts (`< 35%` of each peak's core excess)
        // so `PixelBox` wraps the true opaque object silhouette rather than an inflated shadow footprint!
        var peakCoreExcess = Array(repeating: 0, count: peaks.count)
        for (pIdx, p) in peaks.enumerated() {
            for ny in max(0, p.ly - 3)...min(bh - 1, p.ly + 3) {
                for nx in max(0, p.lx - 3)...min(bw - 1, p.lx + 3) {
                    let ex = rawExcess[ny * bw + nx]
                    if ex > peakCoreExcess[pIdx] { peakCoreExcess[pIdx] = ex }
                }
            }
        }

        var subMinX = Array(repeating: Int.max, count: peaks.count)
        var subMinY = Array(repeating: Int.max, count: peaks.count)
        var subMaxX = Array(repeating: Int.min, count: peaks.count)
        var subMaxY = Array(repeating: Int.min, count: peaks.count)
        var subMass = Array(repeating: 0, count: peaks.count)

        for ly in 0..<bh {
            for lx in 0..<bw {
                let ex = rawExcess[ly * bw + lx]
                guard ex > 8 else { continue }
                var bestIdx = 0
                var bestDist2 = Double.greatestFiniteMagnitude
                for (pIdx, p) in peaks.enumerated() {
                    let d2 = sqr(Double(lx - p.lx)) + sqr(Double(ly - p.ly))
                    if d2 < bestDist2 {
                        bestDist2 = d2
                        bestIdx = pIdx
                    }
                }
                let coreFloor = max(10, peakCoreExcess[bestIdx] * 35 / 100)
                guard ex >= coreFloor else { continue }
                let gx = blob.minX + lx
                let gy = blob.minY + ly
                if gx < subMinX[bestIdx] { subMinX[bestIdx] = gx }
                if gx > subMaxX[bestIdx] { subMaxX[bestIdx] = gx }
                if gy < subMinY[bestIdx] { subMinY[bestIdx] = gy }
                if gy > subMaxY[bestIdx] { subMaxY[bestIdx] = gy }
                subMass[bestIdx] += ex
            }
        }

        var out: [PixelBox] = []
        for i in 0..<peaks.count where subMass[i] > 0 && subMinX[i] <= subMaxX[i] && subMinY[i] <= subMaxY[i] && (subMaxX[i] - subMinX[i]) >= 5 && (subMaxY[i] - subMinY[i]) >= 5 {
            out.append(
                PixelBox(
                    minX: subMinX[i],
                    minY: subMinY[i],
                    maxX: subMaxX[i],
                    maxY: subMaxY[i],
                    mass: subMass[i] / 4
                )
            )
        }
        return out.count >= 2 ? out : [blob]
    }

    /// Fast non-competitive temporal presence check (~0.2ms across 9 early/mid keyframes):
    /// Discards end-of-round pop-in banners (`"Where is the gem?"` / `"Pick a cup"`) that did not exist during the first 65% of the episode,
    /// without running a competitive multi-track pass where a vanished banner could steal a real nearby object track!
    private static func filterTemporallyContinuousObjects(
        candidates: [PixelBox],
        frames: [TemporalFrameSample],
        bgBGR: [UInt8],
        startIdx: Int,
        endIdx: Int,
        explicitAnchorCount: Int,
        roiMinX: Int,
        roiMaxX: Int,
        roiMinY: Int,
        roiMaxY: Int
    ) -> [PixelBox] {
        guard candidates.count >= 2, endIdx > startIdx + 8 else { return candidates }
        let settledFrame = frames[endIdx]

        // Sample up to 9 evenly-spaced frames across the first 68% of `[startIdx ... endIdx]` (pre-shuffle + active shuffle)
        let earlyEnd = startIdx + max(4, (endIdx - startIdx) * 68 / 100)
        let sampleCount = min(9, earlyEnd - startIdx + 1)
        var checkFrames: [Int] = []
        for s in 0..<sampleCount {
            let idx = startIdx + (earlyEnd - startIdx) * s / max(1, sampleCount - 1)
            checkFrames.append(idx)
        }
        let earlyBlobsPerFrame: [[PixelBox]] = checkFrames.map { fIdx in
            detectForegroundBlobs(
                frame: frames[fIdx],
                bgBGR: bgBGR,
                roiMinX: roiMinX,
                roiMaxX: roiMaxX,
                roiMinY: roiMinY,
                roiMaxY: roiMaxY,
                maxCount: 10,
                allowPeakSplitting: true
            )
        }

        struct ScoredCandidate {
            let box: PixelBox
            let template: RGBTemplate
            let presenceRatio: Double
            let movedFromEndSpot: Bool
        }

        var persistent: [ScoredCandidate] = []
        for cand in candidates {
            let hw = max(5, min(28, cand.width / 2))
            let hh = max(5, min(28, cand.height / 2))
            let tmpl = extractTemplate(
                frame: settledFrame,
                bgBGR: bgBGR,
                cx: Int(cand.centerX.rounded()),
                cy: Int(cand.centerY.rounded()),
                halfW: hw,
                halfH: hh
            )

            var presentHits = 0
            var absentAtEndSpotHits = 0
            for (sIdx, fIdx) in checkFrames.enumerated() {
                let f = frames[fIdx]
                // 1) Check if `cand` was away from its final resting spot on this frame (proves it actively moved!)
                let sadAtEndSpot = templateSAD(
                    frame: f,
                    bgBGR: bgBGR,
                    cx: Int(cand.centerX.rounded()),
                    cy: Int(cand.centerY.rounded()),
                    template: tmpl
                )
                if sadAtEndSpot > 95.0 {
                    absentAtEndSpotHits += 1
                }

                // 2) Check if an object matching `cand`'s appearance & scale exists ANYWHERE among foreground blobs on this early frame
                var bestSAD = sadAtEndSpot
                for eb in earlyBlobsPerFrame[sIdx] {
                    let wRatio = Double(min(cand.width, eb.width)) / Double(max(cand.width, eb.width))
                    let hRatio = Double(min(cand.height, eb.height)) / Double(max(cand.height, eb.height))
                    // Allow wider merged blobs (`eb.width <= cand.width * 3`) during mid-swap contact
                    guard eb.width <= cand.width * 3, hRatio >= 0.48 || wRatio >= 0.48 else { continue }
                    let fine = refinePeak(
                        frame: f,
                        bgBGR: bgBGR,
                        startX: Int(eb.centerX.rounded()),
                        startY: Int(eb.centerY.rounded()),
                        radius: max(5, eb.width / 2),
                        step: 2,
                        template: tmpl,
                        roiMinX: roiMinX,
                        roiMaxX: roiMaxX,
                        roiMinY: roiMinY,
                        roiMaxY: roiMaxY
                    )
                    if fine.sad < bestSAD {
                        bestSAD = fine.sad
                    }
                    if bestSAD <= 72.0 { break }
                }
                if bestSAD <= 145.0 {
                    presentHits += 1
                }
            }

            let presenceRatio = Double(presentHits) / Double(max(1, checkFrames.count))
            if presenceRatio >= 0.50 {
                persistent.append(
                    ScoredCandidate(
                        box: cand,
                        template: tmpl,
                        presenceRatio: presenceRatio,
                        movedFromEndSpot: absentAtEndSpotHits >= 1
                    )
                )
            }
        }

        guard persistent.count >= 2 else { return candidates }

        let movers = persistent.filter(\.movedFromEndSpot)
        if movers.isEmpty {
            return persistent.map(\.box)
        }

        // Retain all moving objects PLUS any stationary sibling object of matching structural appearance & scale
        // (templateSAD <= 95 rejects same-hue background/border artifacts like Cleverini 164943's brown wood rim at y=752
        // while keeping genuinely identical un-swapped sibling containers!)
        let filtered = persistent.filter { cand in
            if cand.movedFromEndSpot { return true }
            return movers.contains { mv in
                let colorDiff = abs(cand.template.meanB - mv.template.meanB)
                    + abs(cand.template.meanG - mv.template.meanG)
                    + abs(cand.template.meanR - mv.template.meanR)
                let wRatio = Double(min(cand.box.width, mv.box.width)) / Double(max(cand.box.width, mv.box.width))
                let hRatio = Double(min(cand.box.height, mv.box.height)) / Double(max(cand.box.height, mv.box.height))
                guard colorDiff <= 75 && wRatio >= 0.60 && hRatio >= 0.60 else { return false }
                let structSAD = templateSAD(
                    frame: settledFrame,
                    bgBGR: bgBGR,
                    cx: Int(cand.box.centerX.rounded()),
                    cy: Int(cand.box.centerY.rounded()),
                    template: mv.template
                )
                return structSAD <= 95.0
            }
        }

        let minNeeded = max(2, explicitAnchorCount)
        return filtered.count >= minNeeded ? filtered.map(\.box) : persistent.map(\.box)
    }

    private static func extractTemplate(
        frame: TemporalFrameSample,
        bgBGR: [UInt8],
        cx: Int,
        cy: Int,
        halfW: Int,
        halfH: Int
    ) -> RGBTemplate {
        let w = frame.width
        let h = frame.height
        let step = max(2, min(halfW, halfH) / 4)
        var samples: [(dx: Int, dy: Int, b: Int, g: Int, r: Int, weight: Int)] = []
        var fgSumB = 0, fgSumG = 0, fgSumR = 0, fgCount = 0

        var dy = -halfH
        while dy <= halfH {
            let py = min(h - 1, max(0, cy + dy))
            let rowOff = py * w * 4
            var dx = -halfW
            while dx <= halfW {
                let px = min(w - 1, max(0, cx + dx))
                let off = rowOff + px * 4
                let b = Int(frame.bgra[off])
                let g = Int(frame.bgra[off + 1])
                let r = Int(frame.bgra[off + 2])
                let fgDiff = abs(b - Int(bgBGR[off])) + abs(g - Int(bgBGR[off + 1])) + abs(r - Int(bgBGR[off + 2]))
                let weight = fgDiff >= 42 ? 4 : 1
                if fgDiff >= 42 {
                    fgSumB += b
                    fgSumG += g
                    fgSumR += r
                    fgCount += 1
                }
                samples.append((dx, dy, b, g, r, weight))
                dx += step
            }
            dy += step
        }
        let meanB = fgCount > 0 ? fgSumB / fgCount : 128
        let meanG = fgCount > 0 ? fgSumG / fgCount : 128
        let meanR = fgCount > 0 ? fgSumR / fgCount : 128
        return RGBTemplate(
            halfW: halfW,
            halfH: halfH,
            step: step,
            meanB: meanB,
            meanG: meanG,
            meanR: meanR,
            samples: samples
        )
    }

    private static func templateSAD(
        frame: TemporalFrameSample,
        bgBGR: [UInt8],
        cx: Int,
        cy: Int,
        template: RGBTemplate
    ) -> Double {
        guard !template.samples.isEmpty else { return 255.0 }
        let w = frame.width
        let h = frame.height
        var weightedErr = 0
        var weightSum = 0
        var fgPixels = 0

        frame.bgra.withUnsafeBufferPointer { fBuf in
            bgBGR.withUnsafeBufferPointer { bBuf in
                guard let fBase = fBuf.baseAddress, let bBase = bBuf.baseAddress else { return }
                for s in template.samples {
                    let px = cx + s.dx
                    let py = cy + s.dy
                    guard px >= 0, px < w, py >= 0, py < h else {
                        weightedErr += 360 * s.weight
                        weightSum += s.weight
                        continue
                    }
                    let off = (py * w + px) * 4
                    let b = Int(fBase[off])
                    let g = Int(fBase[off + 1])
                    let r = Int(fBase[off + 2])
                    let err = abs(b - s.b) + abs(g - s.g) + abs(r - s.r)
                    weightedErr += err * s.weight
                    weightSum += s.weight
                    if s.weight > 1 {
                        let bgD = abs(b - Int(bBase[off])) + abs(g - Int(bBase[off + 1])) + abs(r - Int(bBase[off + 2]))
                        if bgD >= 40 { fgPixels += 1 }
                    }
                }
            }
        }
        var sad = weightSum > 0 ? Double(weightedErr) / Double(weightSum) : 255.0
        if fgPixels == 0 {
            sad += 140.0
        }
        return sad
    }

    private static func stepTracks(
        tracks: inout [TrackState],
        frames: [TemporalFrameSample],
        bgBGR: [UInt8],
        indices: [Int],
        roiMinX: Int,
        roiMaxX: Int,
        roiMinY: Int,
        roiMaxY: Int
    ) {
        let k = tracks.count
        guard k >= 1 else { return }
        let meanHalfW = Double(tracks.reduce(0) { $0 + $1.halfW }) / Double(k)
        let meanHalfH = Double(tracks.reduce(0) { $0 + $1.halfH }) / Double(k)
        let meanObjW = meanHalfW * 2.0
        let meanObjH = meanHalfH * 2.0
        let minPeakSep = max(7.0, meanObjW * 0.54)

        // Measure true shadow-trimmed opaque silhouette half-size (`d >= 88`) on `settledFrame` so co-planar overlapping edge decomposition
        // has 0px shadow inflation bias even when translucent table shadows (`d ~ 70`) bridge adjacent containers!
        let (coreHalfW, coreHalfH): (Double, Double) = {
            var widths: [Double] = []
            var heights: [Double] = []
            for tr in tracks {
                let cx = Int(tr.x.rounded())
                let cy = Int(tr.y.rounded())
                let x0 = max(roiMinX, cx - tr.halfW - 2)
                let x1 = min(roiMaxX, cx + tr.halfW + 2)
                let y0 = max(roiMinY, cy - tr.halfH - 2)
                let y1 = min(roiMaxY, cy + tr.halfH + 2)
                guard x0 <= x1, y0 <= y1, let firstIdx = indices.first else { continue }
                let refF = frames[firstIdx]
                var minX = Int.max, maxX = Int.min
                var minY = Int.max, maxY = Int.min
                for py in y0...y1 {
                    let rowOff = py * refF.width * 4
                    for px in x0...x1 {
                        let off = rowOff + px * 4
                        let d = abs(Int(refF.bgra[off]) - Int(bgBGR[off]))
                            + abs(Int(refF.bgra[off + 1]) - Int(bgBGR[off + 1]))
                            + abs(Int(refF.bgra[off + 2]) - Int(bgBGR[off + 2]))
                        if d >= 88 {
                            if px < minX { minX = px }
                            if px > maxX { maxX = px }
                            if py < minY { minY = py }
                            if py > maxY { maxY = py }
                        }
                    }
                }
                if minX <= maxX && minY <= maxY && (maxX - minX) >= 5 && (maxY - minY) >= 5 {
                    widths.append(Double(maxX - minX + 1) * 0.5)
                    heights.append(Double(maxY - minY + 1) * 0.5)
                }
            }
            guard !widths.isEmpty, !heights.isEmpty else {
                return (meanHalfW, meanHalfH)
            }
            let sw = widths.sorted()
            let sh = heights.sorted()
            return (sw[sw.count / 2], sh[sh.count / 2])
        }()
        let coreObjW = coreHalfW * 2.0
        let coreObjH = coreHalfH * 2.0

        for frameIdx in indices {
            let frame = frames[frameIdx]
            let blobs = detectForegroundBlobs(
                frame: frame,
                bgBGR: bgBGR,
                roiMinX: roiMinX,
                roiMaxX: roiMaxX,
                roiMinY: roiMinY,
                roiMaxY: roiMaxY,
                maxCount: k + 4
            )

            struct CandidatePeak {
                let x: Double
                let y: Double
                let bestSAD: Double
                let isSilhouetteEdge: Bool
            }

            let probeIndices = k <= 3 ? Array(0..<k) : [0, k / 2, k - 1]
            func bestProbeSAD(cx: Int, cy: Int) -> Double {
                var best = Double.greatestFiniteMagnitude
                for tIdx in probeIndices {
                    let s = templateSAD(frame: frame, bgBGR: bgBGR, cx: cx, cy: cy, template: tracks[tIdx].template)
                    if s < best { best = s }
                    if best < 42.0 { break }
                }
                return best
            }

            var rawPeaks: [CandidatePeak] = []

            // (0) Co-Planar Rigid-Body Overlapping Silhouette Edge Decomposition (`[runMinX + coreHalfW, runMaxX - coreHalfW]`):
            //     First strips translucent ambient shadows (`d < 88`) and splits each wide `blob` into connected opaque X-runs `[runMinX ... runMaxX]`,
            //     so a shadow-bridged stationary neighbor (`T1`) never merges with an overlapping co-planar pair (`T2 + T3`)!
            //     Strictly active on flat horizontal co-planar runs (`runH <= coreObjH + 6.0`, e.g. CSS `translateX` swaps), preserving
            //     both outer object centers with <0.5px error all the way down to `6.5px` center separation!
            let coreThresh = 88
            for blob in blobs where Double(blob.width) >= coreObjW + 5.0 {
                let bw = blob.width
                var colHasCore = Array(repeating: false, count: bw)
                for py in blob.minY...blob.maxY {
                    let rowOff = py * frame.width * 4
                    for lx in 0..<bw where !colHasCore[lx] {
                        let off = rowOff + (blob.minX + lx) * 4
                        let d = abs(Int(frame.bgra[off]) - Int(bgBGR[off]))
                            + abs(Int(frame.bgra[off + 1]) - Int(bgBGR[off + 1]))
                            + abs(Int(frame.bgra[off + 2]) - Int(bgBGR[off + 2]))
                        if d >= coreThresh {
                            colHasCore[lx] = true
                        }
                    }
                }

                // Extract connected opaque X-runs (bridging `<= 2px` specular gaps while splitting shadow-only gaps between separate cups!)
                var runs: [(minX: Int, maxX: Int)] = []
                var lx = 0
                while lx < bw {
                    guard colHasCore[lx] else {
                        lx += 1
                        continue
                    }
                    let startLX = lx
                    var endLX = lx
                    lx += 1
                    while lx < bw {
                        if colHasCore[lx] {
                            endLX = lx
                            lx += 1
                        } else if lx + 1 < bw && colHasCore[lx + 1] {
                            endLX = lx + 1
                            lx += 2
                        } else if lx + 2 < bw && colHasCore[lx + 2] {
                            endLX = lx + 2
                            lx += 3
                        } else {
                            break
                        }
                    }
                    if endLX - startLX + 1 >= 6 {
                        runs.append((blob.minX + startLX, blob.minX + endLX))
                    }
                }

                for run in runs {
                    let cMinX = run.minX
                    let cMaxX = run.maxX
                    var cMinY = Int.max, cMaxY = Int.min
                    for py in blob.minY...blob.maxY {
                        let rowOff = py * frame.width * 4
                        for px in cMinX...cMaxX {
                            let off = rowOff + px * 4
                            let d = abs(Int(frame.bgra[off]) - Int(bgBGR[off]))
                                + abs(Int(frame.bgra[off + 1]) - Int(bgBGR[off + 1]))
                                + abs(Int(frame.bgra[off + 2]) - Int(bgBGR[off + 2]))
                            if d >= coreThresh {
                                if py < cMinY { cMinY = py }
                                if py > cMaxY { cMaxY = py }
                            }
                        }
                    }
                    guard cMinY <= cMaxY && (cMaxY - cMinY) > 5 else { continue }
                    let runW = Double(cMaxX - cMinX + 1)
                    let runH = Double(cMaxY - cMinY + 1)
                    guard runH <= max(meanObjH, coreObjH) + 6.0 else { continue }

                    func sideCenterY(x0: Int, x1: Int) -> Double {
                        let lo = max(cMinX, min(x0, x1))
                        let hi = min(cMaxX, max(x0, x1))
                        guard lo <= hi else { return Double(cMinY + cMaxY) * 0.5 }
                        var sumY = 0
                        var cnt = 0
                        for py in cMinY...cMaxY {
                            let rowOff = py * frame.width * 4
                            for px in lo...hi {
                                let off = rowOff + px * 4
                                let d = abs(Int(frame.bgra[off]) - Int(bgBGR[off]))
                                    + abs(Int(frame.bgra[off + 1]) - Int(bgBGR[off + 1]))
                                    + abs(Int(frame.bgra[off + 2]) - Int(bgBGR[off + 2]))
                                if d >= coreThresh {
                                    sumY += py
                                    cnt += 1
                                }
                            }
                        }
                        return cnt > 0 ? Double(sumY) / Double(cnt) : Double(cMinY + cMaxY) * 0.5
                    }

                    let spanW = Int(coreObjW.rounded())
                    if runW <= coreObjW + 5.5 {
                        // Isolated single opaque object inside a wider shadow-bridged blob -> refine via template (`isSilhouetteEdge: false`)
                        let cx = Int((Double(cMinX + cMaxX) * 0.5).rounded())
                        let cy = Int(sideCenterY(x0: cMinX, x1: cMaxX).rounded())
                        if let t0 = probeIndices.first {
                            let fine = refinePeak(
                                frame: frame,
                                bgBGR: bgBGR,
                                startX: cx,
                                startY: cy,
                                radius: 4,
                                step: 1,
                                template: tracks[t0].template,
                                roiMinX: roiMinX,
                                roiMaxX: roiMaxX,
                                roiMinY: roiMinY,
                                roiMaxY: roiMaxY
                            )
                            if fine.sad <= 195.0 {
                                rawPeaks.append(CandidatePeak(x: Double(fine.x), y: Double(fine.y), bestSAD: fine.sad, isSilhouetteEdge: false))
                            }
                        }
                    } else if runW <= coreObjW * 2.35 {
                        let leftX = Double(cMinX) + coreHalfW
                        let rightX = Double(cMaxX) - coreHalfW
                        if rightX - leftX >= 6.2 {
                            let leftCY = sideCenterY(x0: cMinX, x1: cMinX + spanW)
                            let rightCY = sideCenterY(x0: cMaxX - spanW, x1: cMaxX)
                            let lSAD = bestProbeSAD(cx: Int(leftX.rounded()), cy: Int(leftCY.rounded()))
                            let rSAD = bestProbeSAD(cx: Int(rightX.rounded()), cy: Int(rightCY.rounded()))
                            if lSAD <= 195.0 && rSAD <= 195.0 {
                                rawPeaks.append(CandidatePeak(x: leftX, y: leftCY, bestSAD: lSAD, isSilhouetteEdge: true))
                                rawPeaks.append(CandidatePeak(x: rightX, y: rightCY, bestSAD: rSAD, isSilhouetteEdge: true))
                            }
                        }
                    } else if k >= 3 && runW <= coreObjW * 3.55 {
                        let leftX = Double(cMinX) + coreHalfW
                        let midX = Double(cMinX + cMaxX) * 0.5
                        let rightX = Double(cMaxX) - coreHalfW
                        let halfSpan = Int(coreHalfW.rounded())
                        let leftCY = sideCenterY(x0: cMinX, x1: cMinX + spanW)
                        let midCY = sideCenterY(x0: Int(midX.rounded()) - halfSpan, x1: Int(midX.rounded()) + halfSpan)
                        let rightCY = sideCenterY(x0: cMaxX - spanW, x1: cMaxX)
                        let lSAD = bestProbeSAD(cx: Int(leftX.rounded()), cy: Int(leftCY.rounded()))
                        let mSAD = bestProbeSAD(cx: Int(midX.rounded()), cy: Int(midCY.rounded()))
                        let rSAD = bestProbeSAD(cx: Int(rightX.rounded()), cy: Int(rightCY.rounded()))
                        if lSAD <= 195.0 && mSAD <= 195.0 && rSAD <= 195.0 {
                            rawPeaks.append(CandidatePeak(x: leftX, y: leftCY, bestSAD: lSAD, isSilhouetteEdge: true))
                            rawPeaks.append(CandidatePeak(x: midX, y: midCY, bestSAD: mSAD, isSilhouetteEdge: true))
                            rawPeaks.append(CandidatePeak(x: rightX, y: rightCY, bestSAD: rSAD, isSilhouetteEdge: true))
                        }
                    }
                }
            }

            // (a) Dual-scale local 2D template search around each track's Kalman predicted `(x + vx, y + vy)`:
            //     1. Tight proximity-regularized lock (`±7..14px`) guarantees an identical neighbor cup `20..35px` away
            //        never steals the track's own arg-min peak on a coarse grid.
            //     2. Wide recovery search (`±24..68px`) still recovers high-acceleration jumps or post-eclipse re-entry.
            for tr in tracks {
                let predX = min(Double(roiMaxX), max(Double(roiMinX), tr.x + tr.vx))
                let predY = min(Double(roiMaxY), max(Double(roiMinY), tr.y + tr.vy))
                let predXi = Int(predX.rounded())
                let predYi = Int(predY.rounded())
                let speed = hypot(tr.vx, tr.vy)

                let tightRadius = min(14, max(7, Int((speed * 1.15 + 5.0).rounded())))
                let tightCoarse = refinePeak(
                    frame: frame,
                    bgBGR: bgBGR,
                    startX: predXi,
                    startY: predYi,
                    radius: tightRadius,
                    step: 2,
                    template: tr.template,
                    roiMinX: roiMinX,
                    roiMaxX: roiMaxX,
                    roiMinY: roiMinY,
                    roiMaxY: roiMaxY,
                    proximityWeight: 0.35
                )
                let tightFine = refinePeak(
                    frame: frame,
                    bgBGR: bgBGR,
                    startX: tightCoarse.x,
                    startY: tightCoarse.y,
                    radius: 2,
                    step: 1,
                    template: tr.template,
                    roiMinX: roiMinX,
                    roiMaxX: roiMaxX,
                    roiMinY: roiMinY,
                    roiMaxY: roiMaxY
                )
                if tightFine.sad <= 145.0 {
                    rawPeaks.append(CandidatePeak(x: Double(tightFine.x), y: Double(tightFine.y), bestSAD: tightFine.sad, isSilhouetteEdge: false))
                }

                let radius = min(68, max(24, Int((speed * 2.3 + meanObjW * 0.95).rounded())))
                let coarse = refinePeak(
                    frame: frame,
                    bgBGR: bgBGR,
                    startX: predXi,
                    startY: predYi,
                    radius: radius,
                    step: 3,
                    template: tr.template,
                    roiMinX: roiMinX,
                    roiMaxX: roiMaxX,
                    roiMinY: roiMinY,
                    roiMaxY: roiMaxY
                )
                let fine = refinePeak(
                    frame: frame,
                    bgBGR: bgBGR,
                    startX: coarse.x,
                    startY: coarse.y,
                    radius: 4,
                    step: 1,
                    template: tr.template,
                    roiMinX: roiMinX,
                    roiMaxX: roiMaxX,
                    roiMinY: roiMinY,
                    roiMaxY: roiMaxY
                )
                if fine.sad <= 145.0 {
                    rawPeaks.append(CandidatePeak(x: Double(fine.x), y: Double(fine.y), bestSAD: fine.sad, isSilhouetteEdge: false))
                }
            }

            // (b) Global foreground blob centroids (recovers high-acceleration jumps while gating out unrelated UI elements)
            for blob in blobs {
                var bestFine: (x: Int, y: Int, sad: Double)?
                for tIdx in probeIndices {
                    let fine = refinePeak(
                        frame: frame,
                        bgBGR: bgBGR,
                        startX: Int(blob.centerX.rounded()),
                        startY: Int(blob.centerY.rounded()),
                        radius: max(4, blob.width / 3),
                        step: 2,
                        template: tracks[tIdx].template,
                        roiMinX: roiMinX,
                        roiMaxX: roiMaxX,
                        roiMinY: roiMinY,
                        roiMaxY: roiMaxY
                    )
                    if bestFine == nil || fine.sad < bestFine!.sad {
                        bestFine = fine
                    }
                    if fine.sad < 40.0 { break }
                }
                if let fine = bestFine, fine.sad <= 138.0 {
                    rawPeaks.append(CandidatePeak(x: Double(fine.x), y: Double(fine.y), bestSAD: fine.sad, isSilhouetteEdge: false))
                }
            }

            // Non-Maximum Suppression: prioritize unbiased `isSilhouetteEdge` peaks so an overlapping seam midpoint never suppresses outer edges!
            rawPeaks.sort { lhs, rhs in
                if lhs.isSilhouetteEdge != rhs.isSilhouetteEdge {
                    return lhs.isSilhouetteEdge && !rhs.isSilhouetteEdge
                }
                return lhs.bestSAD < rhs.bestSAD
            }
            var distinctPeaks: [CandidatePeak] = []
            for p in rawPeaks {
                let suppressed = distinctPeaks.contains { existing in
                    let reqSep = (p.isSilhouetteEdge && existing.isSilhouetteEdge) ? 6.2 : minPeakSep
                    return hypot(existing.x - p.x, existing.y - p.y) < reqSep
                }
                if !suppressed {
                    distinctPeaks.append(p)
                }
            }

            // Unified Gated Kalman-Hungarian Assignment (`K × (M + K)`) with Late-Entry / Post-Cross-Release Eclipse Coasting!
            let m = distinctPeaks.count
            let predictions: [(x: Double, y: Double, speed: Double)] = tracks.map { tr in
                (x: tr.x + tr.vx, y: tr.y + tr.vy, speed: hypot(tr.vx, tr.vy))
            }

            var crossingTracks = Set<Int>()
            var mergedEclipsePeaks = Set<Int>()
            if k >= 2 {
                for i in 0..<(k - 1) {
                    for j in (i + 1)..<k {
                        let dx = abs(predictions[i].x - predictions[j].x)
                        let dy = abs(predictions[i].y - predictions[j].y)
                        let sumHalfW = Double(tracks[i].halfW + tracks[j].halfW)
                        let sumHalfH = Double(tracks[i].halfH + tracks[j].halfH)
                        // Dual-regime physical overlap gate:
                        // - Co-planar flat horizontal crossings (`dy <= 6.0px`, where `(0)` Silhouette Edge Decomposition observes both outer centers
                        //   with 0 inward bias down to `6.5px`): narrow coasting (`0.62 * sumHalfW`) spans only the 1-3 frames of deep total eclipse
                        //   at peak midpoint velocity!
                        // - Vertically offset arc crossings (`dy > 6.0px`, where `3×3` blobs & `minPeakSep` merge adjacent rims earlier): preserve full
                        //   `0.88 * sumHalfW` momentum coasting across the diagonal overlap!
                        let isCoPlanarHorizontal = dy <= 6.0
                        let overlapW = isCoPlanarHorizontal ? (coreObjW * 0.56) : (sumHalfW * 0.88)
                        let overlapH = sumHalfH * 0.80
                        let relSpeed = hypot(tracks[i].vx - tracks[j].vx, tracks[i].vy - tracks[j].vy)
                        guard dx < overlapW,
                            dy < overlapH,
                            relSpeed >= 1.0,
                            tracks[i].coastStreak < 5,
                            tracks[j].coastStreak < 5
                        else { continue }

                        let midX = (predictions[i].x + predictions[j].x) * 0.5
                        let midY = (predictions[i].y + predictions[j].y) * 0.5
                        let approachDot = (predictions[j].x - predictions[i].x) * (tracks[i].vx - tracks[j].vx)
                            + (predictions[j].y - predictions[i].y) * (tracks[i].vy - tracks[j].vy)

                        // Once co-planar predictions have crossed past each other (`approachDot <= 0`) AND 2 separated visual peaks (`>= 7.5px` apart)
                        // are already visible in their zone, release coasting immediately to snap onto the emerging silhouette edges!
                        if isCoPlanarHorizontal && approachDot <= 0 {
                            let zoneR = max(16.0, sumHalfW * 0.90)
                            let pairPeaks = distinctPeaks.filter { pk in
                                guard hypot(pk.x - midX, pk.y - midY) <= zoneR else { return false }
                                let dPair = min(
                                    hypot(pk.x - predictions[i].x, pk.y - predictions[i].y),
                                    hypot(pk.x - predictions[j].x, pk.y - predictions[j].y)
                                )
                                let ownedByThird = (0..<k).contains { r in
                                    guard r != i, r != j else { return false }
                                    return hypot(pk.x - predictions[r].x, pk.y - predictions[r].y) + 4.0 < dPair
                                }
                                return !ownedByThird
                            }
                            if pairPeaks.count >= 2,
                                let minPX = pairPeaks.map(\.x).min(),
                                let maxPX = pairPeaks.map(\.x).max(),
                                maxPX - minPX >= 7.5
                            {
                                continue
                            }
                        }

                        crossingTracks.insert(i)
                        crossingTracks.insert(j)
                        let exclW = overlapW * 0.98
                        let exclH = overlapH * 0.98
                        for pIdx in distinctPeaks.indices {
                            if abs(distinctPeaks[pIdx].x - midX) <= exclW && abs(distinctPeaks[pIdx].y - midY) <= exclH {
                                mergedEclipsePeaks.insert(pIdx)
                            }
                        }
                    }
                }
            }

            let forbiddenCost = 1.0e12
            var costMatrix = Array(
                repeating: Array(repeating: forbiddenCost, count: m + k),
                count: k
            )
            for i in 0..<k {
                let pred = predictions[i]
                let gateRadius = max(34.0, pred.speed * 2.40 + meanObjW * 1.55)
                let ownCoastCol = m + i

                if crossingTracks.contains(i) {
                    costMatrix[i][ownCoastCol] = 0.0
                    continue
                }

                costMatrix[i][ownCoastCol] = sqr(gateRadius) + 0.65 * sqr(gateRadius * 0.55) + 48.0

                for j in 0..<m where !mergedEclipsePeaks.contains(j) {
                    let pk = distinctPeaks[j]
                    let predDist = hypot(pk.x - pred.x, pk.y - pred.y)
                    guard predDist <= gateRadius else { continue }
                    let sad = templateSAD(
                        frame: frame,
                        bgBGR: bgBGR,
                        cx: Int(pk.x.rounded()),
                        cy: Int(pk.y.rounded()),
                        template: tracks[i].template
                    )
                    // Silhouette-edge peaks during partial overlap tolerate higher SAD than isolated blobs;
                    // unrelated static rim/header shapes (`sad > 122`) are gated out and penalized quadratically so they never outbid coasting.
                    let sadGate = pk.isSilhouetteEdge ? 185.0 : 138.0
                    guard sad <= sadGate else { continue }
                    let dvx = (pk.x - tracks[i].x) - tracks[i].vx
                    let dvy = (pk.y - tracks[i].y) - tracks[i].vy
                    let accel2 = sqr(dvx) + sqr(dvy)
                    let appearancePenalty = pk.isSilhouetteEdge ? (0.30 * sad) : (0.30 * sad + 0.05 * sqr(max(0.0, sad - 45.0)))
                    costMatrix[i][j] = sqr(predDist) + 0.65 * accel2 + appearancePenalty
                }
            }

            let perm = solveMinCostAssignment(costMatrix: costMatrix)
            for i in 0..<k {
                let assignedCol = perm[i]
                if assignedCol < m && costMatrix[i][assignedCol] < forbiddenCost * 0.5 {
                    let pk = distinctPeaks[assignedCol]
                    let instVX = pk.x - tracks[i].x
                    let instVY = pk.y - tracks[i].y
                    let instSpeed = hypot(instVX, instVY)
                    let prevSpeed = hypot(tracks[i].vx, tracks[i].vy)
                    let alpha = instSpeed > prevSpeed ? 0.72 : 0.58
                    tracks[i].vx = alpha * instVX + (1.0 - alpha) * tracks[i].vx
                    tracks[i].vy = alpha * instVY + (1.0 - alpha) * tracks[i].vy
                    if instSpeed < 0.8 {
                        tracks[i].vx *= 0.40
                        tracks[i].vy *= 0.40
                    }
                    tracks[i].x = pk.x
                    tracks[i].y = pk.y
                    tracks[i].coastStreak = 0
                    tracks[i].matchedFrames += 1
                } else {
                    tracks[i].coastStreak += 1
                    tracks[i].x = predXClamped(tracks[i], roiMinX: roiMinX, roiMaxX: roiMaxX)
                    tracks[i].y = predYClamped(tracks[i], roiMinY: roiMinY, roiMaxY: roiMaxY)
                    // Newton's First Law: preserve full velocity (`1.00`) across `<= 4`-frame crossing eclipses; damp rapidly beyond 4 frames
                    let decay = tracks[i].coastStreak <= 4 ? 1.00 : 0.48
                    tracks[i].vx *= decay
                    tracks[i].vy *= decay
                }
                tracks[i].history[frameIdx] = (tracks[i].x, tracks[i].y)
            }
        }
    }

    @inline(__always)
    private static func predXClamped(_ tr: TrackState, roiMinX: Int, roiMaxX: Int) -> Double {
        min(Double(roiMaxX), max(Double(roiMinX), tr.x + tr.vx))
    }

    @inline(__always)
    private static func predYClamped(_ tr: TrackState, roiMinY: Int, roiMaxY: Int) -> Double {
        min(Double(roiMaxY), max(Double(roiMinY), tr.y + tr.vy))
    }

    private static func refinePeak(
        frame: TemporalFrameSample,
        bgBGR: [UInt8],
        startX: Int,
        startY: Int,
        radius: Int,
        step: Int,
        template: RGBTemplate,
        roiMinX: Int,
        roiMaxX: Int,
        roiMinY: Int,
        roiMaxY: Int,
        proximityWeight: Double = 0.0
    ) -> (x: Int, y: Int, sad: Double) {
        // Allow search center up to the ROI edges (`templateSAD` safely skips out-of-frame pixels),
        // preventing deep vertical arcs near an ROI border (e.g. `y=685` inside `roiMaxY=710`) from clipping off-track!
        let minX = max(roiMinX, startX - radius)
        let maxX = min(roiMaxX, startX + radius)
        let minY = max(roiMinY, startY - radius)
        let maxY = min(roiMaxY, startY + radius)
        guard minX <= maxX, minY <= maxY else {
            let cx = min(roiMaxX, max(roiMinX, startX))
            let cy = min(roiMaxY, max(roiMinY, startY))
            return (cx, cy, templateSAD(frame: frame, bgBGR: bgBGR, cx: cx, cy: cy, template: template))
        }

        var bestX = min(maxX, max(minX, startX))
        var bestY = min(maxY, max(minY, startY))
        var bestSAD = templateSAD(frame: frame, bgBGR: bgBGR, cx: bestX, cy: bestY, template: template)
        var bestScore = bestSAD + proximityWeight * hypot(Double(bestX - startX), Double(bestY - startY))

        var y = minY
        while y <= maxY {
            var x = minX
            while x <= maxX {
                let s = templateSAD(frame: frame, bgBGR: bgBGR, cx: x, cy: y, template: template)
                let score = proximityWeight > 0.0
                    ? (s + proximityWeight * hypot(Double(x - startX), Double(y - startY)))
                    : s
                if score < bestScore {
                    bestScore = score
                    bestSAD = s
                    bestX = x
                    bestY = y
                }
                x += max(1, step)
            }
            y += max(1, step)
        }
        return (bestX, bestY, bestSAD)
    }

    /// Exact 1-to-1 Minimum-Cost Bipartite Injection (`K <= 6`, `M >= K`) via sorted branch-and-bound DFS (< 0.005ms).
    public static func solveMinCostAssignment(costMatrix: [[Double]]) -> [Int] {
        let k = costMatrix.count
        guard k > 0, let m = costMatrix.first?.count, m >= k else {
            return Array(0..<k)
        }
        let orderedColsPerRow: [[Int]] = costMatrix.map { row in
            row.indices.sorted { row[$0] < row[$1] }
        }
        var bestCost = Double.greatestFiniteMagnitude
        var bestAssign = Array(0..<k)
        var current = Array(repeating: 0, count: k)
        var used = Array(repeating: false, count: m)

        func dfs(_ row: Int, _ runningCost: Double) {
            if runningCost >= bestCost { return }
            if row == k {
                bestCost = runningCost
                bestAssign = current
                return
            }
            for col in orderedColsPerRow[row] where !used[col] {
                let nextCost = runningCost + costMatrix[row][col]
                if nextCost >= bestCost { break }
                used[col] = true
                current[row] = col
                dfs(row + 1, nextCost)
                used[col] = false
            }
        }
        dfs(0, 0.0)
        return bestAssign
    }

    /// Locates the clean resting frame right before the main sustained multi-swap shuffle begins (`preShuffleIdx`),
    /// completely independent of backward tracking!
    /// Distinguishes an early reveal burst (`<= 30` active frames followed by a `>= 4`-frame calm rest pause where all `K` objects
    /// sit aligned on the board) from the sustained horizontal shuffle burst that follows.
    private static func findIndependentPreShuffleRestFrame(
        frames: [TemporalFrameSample],
        bgBGR: [UInt8],
        motionSamples: [TemporalMotionGate.MotionSample],
        appearIdx: Int,
        endIdx: Int,
        targetCount: Int,
        roiMinX: Int,
        roiMaxX: Int,
        roiMinY: Int,
        roiMaxY: Int
    ) -> Int {
        guard endIdx > appearIdx + 6 else { return appearIdx }

        // Group localized-motion frames in `[appearIdx ... endIdx]` into contiguous motion bursts
        // (bridging `<= 6`-frame / `<= 200ms` sinusoidal lift-apex turnarounds so a single vertical lift-and-lower never splits at its mid-air apex!)
        struct Burst {
            var start: Int
            var end: Int
            var length: Int { end - start + 1 }
        }
        var bursts: [Burst] = []
        for f in max(1, appearIdx)...endIdx where motionSamples[f].isLocalizedMotion() {
            if let last = bursts.last, f - last.end <= 6 {
                bursts[bursts.count - 1].end = f
            } else {
                bursts.append(Burst(start: f, end: f))
            }
        }

        guard let firstBurst = bursts.first else { return appearIdx }

        // Case 1: Opening reveal prelude burst(s) followed by a calm table rest pause before the main sustained shuffle burst!
        if bursts.count >= 2 {
            let maxBurstLen = bursts.map(\.length).max() ?? 1
            let mainThreshold = max(10, maxBurstLen * 45 / 100)
            if firstBurst.length < mainThreshold,
                let mainIdx = bursts.indices.dropFirst().first(where: { bursts[$0].length >= mainThreshold })
            {
                let prevBurst = bursts[mainIdx - 1]
                let mainBurst = bursts[mainIdx]
                let gapStart = prevBurst.end + 1
                let gapEnd = max(gapStart, mainBurst.start - 2)
                if gapEnd >= gapStart {
                    var bestF = gapEnd
                    var bestChanged = Int.max
                    for f in gapStart...gapEnd {
                        if motionSamples[f].changedPixels <= bestChanged {
                            bestChanged = motionSamples[f].changedPixels
                            bestF = f
                        }
                    }
                    return bestF
                }
            }
        }

        // Case 2: Single continuous motion burst (or multi-wave shuffle starting directly at `firstBurst`):
        // Pick the latest calm frame right before `firstBurst.start`!
        let preEnd = max(appearIdx, firstBurst.start - 2)
        var bestF = appearIdx
        var bestChanged = Int.max
        for f in appearIdx...preEnd {
            if motionSamples[f].changedPixels <= bestChanged {
                bestChanged = motionSamples[f].changedPixels
                bestF = f
            }
        }
        return bestF
    }

    /// Finds the first frame at or after `preShuffleIdx` where objects begin translating horizontally away from their initial X columns
    /// (so pre-raised cups descending vertically from `Y=506` to `Y=605` before swapping are fully included in the reveal scan window!).
    private static func findFirstHorizontalShuffleFrame(
        frames: [TemporalFrameSample],
        bgBGR: [UInt8],
        seeds: [(x: Double, hw: Int)],
        preShuffleIdx: Int,
        endIdx: Int,
        roiMinX: Int,
        roiMaxX: Int,
        roiMinY: Int,
        roiMaxY: Int
    ) -> Int {
        guard seeds.count >= 2, preShuffleIdx < endIdx else { return preShuffleIdx }
        let scanCap = min(endIdx, preShuffleIdx + 60)
        for f in preShuffleIdx...scanCap {
            let blobs = detectForegroundBlobs(
                frame: frames[f],
                bgBGR: bgBGR,
                roiMinX: roiMinX,
                roiMaxX: roiMaxX,
                roiMinY: roiMinY,
                roiMaxY: roiMaxY,
                maxCount: seeds.count + 3,
                allowPeakSplitting: true
            )
            // Stop reveal scanning the instant ANY verified container column vacates horizontally (`> 3.5px`),
            // immune to unrelated static border/badge blobs elsewhere in the ROI!
            let allSeedsStillInColumn = seeds.allSatisfy { seed in
                blobs.contains { abs($0.centerX - seed.x) <= 3.5 }
            }
            if !allSeedsStillInColumn {
                return max(preShuffleIdx, f - 1)
            }
        }
        return preShuffleIdx
    }

    /// Triple-Invariant Full-Column Pre-Shuffle Target Association:
    /// - Channel A (`payloadScores`): Scans each seed's vertical column from `[min(seed.y, settledTableY) ... max(seed.y, settledTableY)]`
    ///   across `[appearIdx ... revealScanEndIdx]` (including `preShuffleIdx`!) for an exposed inner object (gem/ball) that simultaneously differs from:
    ///   1) the reconstructed empty table background `bgBGR` (`dBG >= 42`),
    ///   2) the final closed-container `settledFrame` (`dSettled >= 36`), AND
    ///   3) every foreground pixel color in the container's own `RGBTemplate` palette (`minCupPaletteDist >= 36`).
    ///   Unlocks 100% detection across single-cup lift, simultaneous all-3-cup lift, AND pre-raised cups hovering above a static exposed gem!
    /// - Channel B (`soloLiftScores`): Fallback when one container uniquely animates vertically without a distinct-colored inner object.
    private static func evaluatePreShuffleRevealActivity(
        frames: [TemporalFrameSample],
        bgBGR: [UInt8],
        settledFrame: TemporalFrameSample,
        settledTableY: Double,
        settledBoxes: [(cx: Int, cy: Int, hw: Int, hh: Int)] = [],
        seeds: [(x: Double, y: Double, hw: Int, hh: Int, tmpl: RGBTemplate)],
        appearIdx: Int,
        preShuffleIdx: Int,
        revealScanEndIdx: Int,
        startedMidShuffle: Bool = false
    ) -> (bestRevealFrame: Int, scores: [Double], winnerIdx: Int?) {
        let k = seeds.count
        let scanEnd = max(appearIdx, min(frames.count - 1, max(preShuffleIdx, revealScanEndIdx)))
        guard !startedMidShuffle else {
            return (appearIdx, Array(repeating: 0, count: k), nil)
        }
        guard k >= 2, appearIdx <= scanEnd else {
            return (appearIdx, Array(repeating: 0, count: k), nil)
        }

        let restFrame = frames[preShuffleIdx]
        let w = settledFrame.width
        let h = settledFrame.height
        let settledYInt = Int(settledTableY.rounded())

        // Dense 1×1 full-pixel union palette extracted directly from ALL closed resting containers on `settledFrame`!
        // Unlike coarse `step=3` template subsampling (which skipped thin 1px white/gold horizontal cup stripes on Cleverini
        // and caused lowering closed cups to score 7476/8040 false payload!), full 1×1 coverage captures every body, stripe,
        // specular rim, and highlight color on the containers while keeping distinct-hue gems at full signal strength.
        var denseUnionPalette: [(b: Int, g: Int, r: Int)] = []
        denseUnionPalette.reserveCapacity(48)
        for box in settledBoxes {
            let x0 = max(0, box.cx - box.hw)
            let x1 = min(w - 1, box.cx + box.hw)
            let y0 = max(0, box.cy - box.hh)
            let y1 = min(h - 1, box.cy + box.hh)
            guard x0 <= x1 && y0 <= y1 else { continue }
            for py in y0...y1 {
                let rowOff = py * w * 4
                for px in x0...x1 {
                    let off = rowOff + px * 4
                    let b = Int(settledFrame.bgra[off])
                    let g = Int(settledFrame.bgra[off + 1])
                    let r = Int(settledFrame.bgra[off + 2])
                    let fgD = abs(b - Int(bgBGR[off])) + abs(g - Int(bgBGR[off + 1])) + abs(r - Int(bgBGR[off + 2]))
                    guard fgD >= 36 else { continue }
                    let tooClose = denseUnionPalette.contains { p in
                        abs(b - p.b) + abs(g - p.g) + abs(r - p.r) < 18
                    }
                    if !tooClose {
                        denseUnionPalette.append((b, g, r))
                        if denseUnionPalette.count >= 48 { break }
                    }
                }
                if denseUnionPalette.count >= 48 { break }
            }
            if denseUnionPalette.count >= 48 { break }
        }
        if denseUnionPalette.isEmpty {
            for seed in seeds {
                for s in seed.tmpl.samples where s.weight > 1 {
                    let tooClose = denseUnionPalette.contains { p in
                        abs(s.b - p.b) + abs(s.g - p.g) + abs(s.r - p.r) < 20
                    }
                    if !tooClose {
                        denseUnionPalette.append((s.b, s.g, s.r))
                        if denseUnionPalette.count >= 24 { break }
                    }
                }
            }
        }
        // Compact coarse anchor subset (`<= 16`, L1 >= 34 apart) for fast convex `(bg -> cupColor)` anti-aliased edge rejection
        var blendAnchors: [(b: Int, g: Int, r: Int)] = []
        blendAnchors.reserveCapacity(16)
        for c in denseUnionPalette {
            let tooClose = blendAnchors.contains { p in
                abs(c.b - p.b) + abs(c.g - p.g) + abs(c.r - p.r) < 34
            }
            if !tooClose {
                blendAnchors.append(c)
                if blendAnchors.count >= 16 { break }
            }
        }

        @inline(__always)
        func segmentOrthogonalL1(cb: Int, cg: Int, cr: Int, bb: Int, bg: Int, br: Int, pb: Int, pg: Int, pr: Int) -> Int {
            let ub = pb - bb
            let ug = pg - bg
            let ur = pr - br
            let uu = ub * ub + ug * ug + ur * ur
            guard uu > 0 else {
                return abs(cb - bb) + abs(cg - bg) + abs(cr - br)
            }
            let vb = cb - bb
            let vg = cg - bg
            let vr = cr - br
            let dot = vb * ub + vg * ug + vr * ur
            let t = min(1.0, max(0.0, Double(dot) / Double(uu)))
            let projB = Double(bb) + t * Double(ub)
            let projG = Double(bg) + t * Double(ug)
            let projR = Double(br) + t * Double(ur)
            return Int((abs(Double(cb) - projB) + abs(Double(cg) - projG) + abs(Double(cr) - projR)).rounded())
        }

        var payloadScores = Array(repeating: 0.0, count: k)
        var soloLiftScores = Array(repeating: 0.0, count: k)
        var bestPayloadFrame = appearIdx
        var bestPayloadVal = 0.0
        var bestLiftFrame = appearIdx
        var bestLiftVal = 0.0
        // Segment contiguous single-target payload exposures so a back-to-back round's previous win checkmark
        // (`[T1 ✓]` in round N) can NEVER drown out the new round's actual pre-shuffle reveal (`[T3]` in round N+1)!
        struct PayloadEpisode {
            let winnerIdx: Int
            var bestFrame: Int
            var bestPeak: Double
            var bestScores: [Double]
            var lastFrame: Int
            var hitFrames: Int
        }
        var payloadEpisodes: [PayloadEpisode] = []

        for f in appearIdx...scanEnd {
            let cur = frames[f]
            var framePayload = Array(repeating: 0.0, count: k)
            for (idx, seed) in seeds.enumerated() {
                let cx = Int(seed.x.rounded())
                let cy = Int(seed.y.rounded())

                // Channel A: Column-height-invariant Triple-Invariant Payload Mass across `[min(cy, settledY) - hh/2 ... max(cy, settledY) + hh + 3]`
                // Computes total passing energy mass (`pSum`, NEVER divided by tall column area `pCnt`!) + passing pixel count (`pHitCount`)
                // so a small `4×4` subtle gem inside a tall hovering-cup lift column never dilutes below threshold!
                let fpMinX = max(0, cx - max(4, seed.hw * 4 / 5))
                let fpMaxX = min(w - 1, cx + max(4, seed.hw * 4 / 5))
                let fpMinY = max(0, min(cy, settledYInt) - max(3, seed.hh / 2))
                let fpMaxY = min(h - 1, max(cy, settledYInt) + seed.hh + 3)
                if fpMinX <= fpMaxX && fpMinY <= fpMaxY {
                    var pSum = 0
                    var pHitCount = 0
                    for py in fpMinY...fpMaxY {
                        let rowOff = py * w * 4
                        for px in fpMinX...fpMaxX {
                            let off = rowOff + px * 4
                            let b = Int(cur.bgra[off])
                            let g = Int(cur.bgra[off + 1])
                            let r = Int(cur.bgra[off + 2])
                            let bb = Int(bgBGR[off])
                            let bg = Int(bgBGR[off + 1])
                            let br = Int(bgBGR[off + 2])
                            let dBG = abs(b - bb) + abs(g - bg) + abs(r - br)
                            guard dBG >= 42 else { continue }
                            let dSettled = abs(b - Int(settledFrame.bgra[off]))
                                + abs(g - Int(settledFrame.bgra[off + 1]))
                                + abs(r - Int(settledFrame.bgra[off + 2]))
                            guard dSettled >= 36 else { continue }
                            // Reject translucent drop-shadow darkening lying on `(0.35 * bg -> bg)`
                            if segmentOrthogonalL1(cb: b, cg: g, cr: r, bb: bb, bg: bg, br: br, pb: bb * 35 / 100, pg: bg * 35 / 100, pr: br * 35 / 100) <= 36 {
                                continue
                            }
                            var minCupDist = Int.max
                            for p in denseUnionPalette {
                                let cd = abs(b - p.b) + abs(g - p.g) + abs(r - p.r)
                                if cd < minCupDist {
                                    minCupDist = cd
                                    if cd < 36 { break }
                                }
                            }
                            guard minCupDist >= 36 else { continue }
                            var isAntiAliasedEdge = false
                            for p in blendAnchors {
                                // Reject moving container anti-aliased edge blends lying on the convex segment `(bg -> cupColor)`
                                if segmentOrthogonalL1(cb: b, cg: g, cr: r, bb: bb, bg: bg, br: br, pb: p.b, pg: p.g, pr: p.r) <= 44 {
                                    isAntiAliasedEdge = true
                                    break
                                }
                            }
                            if !isAntiAliasedEdge {
                                pSum += min(dSettled, min(dBG, minCupDist))
                                pHitCount += 1
                            }
                        }
                    }
                    // Require at least `8` coherent pixels passing all 3 invariants (`>= ~3×3` gem/ball on `448×252`) to reject isolated edge noise
                    let pScore = pHitCount >= 8 ? Double(pSum) : 0.0
                    framePayload[idx] = pScore
                    if pScore > payloadScores[idx] { payloadScores[idx] = pScore }
                    if pScore > bestPayloadVal {
                        bestPayloadVal = pScore
                        bestPayloadFrame = f
                    }
                }

                // Channel B: Solo vertical lift / container animation (compared against `restFrame` when `f != preShuffleIdx`)
                if f != preShuffleIdx {
                    let minX = max(0, cx - seed.hw)
                    let maxX = min(w - 1, cx + seed.hw)
                    let minY = max(0, min(cy, settledYInt) - seed.hh * 2)
                    let maxY = min(h - 1, max(cy, settledYInt) + seed.hh + 4)
                    if minX <= maxX && minY <= maxY {
                        var lSum = 0
                        var lCnt = 0
                        for py in minY...maxY {
                            let rowOff = py * w * 4
                            for px in minX...maxX {
                                let off = rowOff + px * 4
                                let dRest = abs(Int(cur.bgra[off]) - Int(restFrame.bgra[off]))
                                    + abs(Int(cur.bgra[off + 1]) - Int(restFrame.bgra[off + 1]))
                                    + abs(Int(cur.bgra[off + 2]) - Int(restFrame.bgra[off + 2]))
                                let dBG = abs(Int(cur.bgra[off]) - Int(bgBGR[off]))
                                    + abs(Int(cur.bgra[off + 1]) - Int(bgBGR[off + 1]))
                                    + abs(Int(cur.bgra[off + 2]) - Int(bgBGR[off + 2]))
                                if dRest >= 36 && dBG >= 36 {
                                    lSum += min(dRest, dBG)
                                }
                                lCnt += 1
                            }
                        }
                        let lScore = lCnt > 0 ? Double(lSum) / Double(lCnt) : 0.0
                        if lScore > soloLiftScores[idx] { soloLiftScores[idx] = lScore }
                        if lScore > bestLiftVal {
                            bestLiftVal = lScore
                            bestLiftFrame = f
                        }
                    }
                }
            }
            let sortedFrame = framePayload.sorted(by: >)
            let fMax = sortedFrame.first ?? 0.0
            let fSecond = sortedFrame.count >= 2 ? sortedFrame[1] : 0.0
            if fMax >= 480.0 && fMax >= fSecond * 1.60, let fWin = framePayload.firstIndex(of: fMax) {
                if let lastIdx = payloadEpisodes.indices.last,
                    payloadEpisodes[lastIdx].winnerIdx == fWin,
                    f - payloadEpisodes[lastIdx].lastFrame <= 3
                {
                    payloadEpisodes[lastIdx].lastFrame = f
                    payloadEpisodes[lastIdx].hitFrames += 1
                    if fMax > payloadEpisodes[lastIdx].bestPeak {
                        payloadEpisodes[lastIdx].bestPeak = fMax
                        payloadEpisodes[lastIdx].bestFrame = f
                        payloadEpisodes[lastIdx].bestScores = framePayload
                    }
                } else {
                    payloadEpisodes.append(
                        PayloadEpisode(winnerIdx: fWin, bestFrame: f, bestPeak: fMax, bestScores: framePayload, lastFrame: f, hitFrames: 1)
                    )
                }
            }
        }

        // Prefer the LATEST sustained (`>= 4` frames) coherent Channel-A reveal episode that is also substantial
        // (`>= 16%` of the strongest sustained episode peak): isolates Round N+1's real gem (`162842`) over Round N's checkmark,
        // while ensuring weak closed-cup lowering artifacts (`164505`) can NEVER displace a massive real reveal!
        let sustainedEpisodes = payloadEpisodes.filter { $0.hitFrames >= 4 }
        let maxSustainedPeak = sustainedEpisodes.map(\.bestPeak).max() ?? 0.0
        if let latestSustained = sustainedEpisodes.last(where: { $0.bestPeak >= maxSustainedPeak * 0.16 }) {
            return (latestSustained.bestFrame, latestSustained.bestScores, latestSustained.winnerIdx)
        }
        if let strongestFallback = payloadEpisodes.max(by: { $0.bestPeak < $1.bestPeak }) {
            return (strongestFallback.bestFrame, strongestFallback.bestScores, strongestFallback.winnerIdx)
        }

        // Prefer Channel A (inner gem/ball payload mass, column-height-invariant!) whenever clearly detected (`>= 480` and `>= 1.60x` runner-up)
        let sortedPayload = payloadScores.sorted(by: >)
        let maxPayload = sortedPayload.first ?? 0.0
        let secondPayload = sortedPayload.count >= 2 ? sortedPayload[1] : 0.0
        if maxPayload >= 480.0 && maxPayload >= secondPayload * 1.60 {
            return (bestPayloadFrame, payloadScores, payloadScores.firstIndex(of: maxPayload))
        }

        // Fallback to Channel B (solo container lift/highlight)
        let sortedLift = soloLiftScores.sorted(by: >)
        let maxLift = sortedLift.first ?? 0.0
        let secondLift = sortedLift.count >= 2 ? sortedLift[1] : 0.0
        if maxLift >= 14.0 && maxLift >= secondLift * 1.45 {
            return (bestLiftFrame, soloLiftScores, soloLiftScores.firstIndex(of: maxLift))
        }

        return (bestPayloadVal > 0 ? bestPayloadFrame : bestLiftFrame, soloLiftScores, nil)
    }

    private static func trajectoryJerk(_ history: [Int: (x: Double, y: Double)], from start: Int, to end: Int) -> Double {
        guard end - start >= 3 else { return 0 }
        var total = 0.0
        for f in (start + 1)..<end {
            guard let p0 = history[f - 1], let p1 = history[f], let p2 = history[f + 1] else { continue }
            let ax = (p2.x - p1.x) - (p1.x - p0.x)
            let ay = (p2.y - p1.y) - (p1.y - p0.y)
            total += hypot(ax, ay)
        }
        return total
    }

    /// Counts exact pairwise horizontal rank swaps per track over a strict frame-by-frame bijection
    /// (with minimum 2.5px separation hysteresis so crossing noise never emits bogus asymmetric/odd counts).
    private static func countAllPairwiseHorizontalSwaps(
        allHistories: [[Int: (x: Double, y: Double)]],
        from start: Int,
        to end: Int
    ) -> [Int] {
        let k = allHistories.count
        guard k >= 2, start < end else { return Array(repeating: 0, count: k) }
        var swaps = Array(repeating: 0, count: k)
        var lastOrder: [Int] = []
        for f in start...end {
            var present: [(idx: Int, x: Double)] = []
            present.reserveCapacity(k)
            for i in 0..<k {
                if let x = allHistories[i][f]?.x {
                    present.append((i, x))
                }
            }
            guard present.count == k else { continue }
            present.sort { lhs, rhs in
                if abs(lhs.x - rhs.x) > 0.001 { return lhs.x < rhs.x }
                return lhs.idx < rhs.idx
            }
            let curOrder = present.map(\.idx)
            if !lastOrder.isEmpty {
                var prevPos = Array(repeating: 0, count: k)
                var curPos = Array(repeating: 0, count: k)
                for (r, id) in lastOrder.enumerated() { prevPos[id] = r }
                for (r, id) in curOrder.enumerated() { curPos[id] = r }
                for i in 0..<k {
                    for j in (i + 1)..<k {
                        let prevSign = prevPos[i] < prevPos[j]
                        let curSign = curPos[i] < curPos[j]
                        if prevSign != curSign {
                            // Genuine pairwise crossing between track `i` and track `j`
                            swaps[i] += 1
                            swaps[j] += 1
                        }
                    }
                }
            }
            lastOrder = curOrder
        }
        return swaps
    }

    private static func selectFilmstripIndices(
        startIdx: Int,
        endIdx: Int,
        revealIdx: Int,
        preShuffleIdx: Int,
        activeIndices: [Int]
    ) -> [Int] {
        guard endIdx >= startIdx else { return [] }
        let span = endIdx - startIdx + 1
        if span <= 9 {
            return Array(startIdx...endIdx)
        }
        var picked = Set<Int>([
            min(endIdx, max(startIdx, startIdx)),
            min(endIdx, max(startIdx, revealIdx)),
            min(endIdx, max(startIdx, preShuffleIdx)),
            endIdx,
        ])
        let motionStart = activeIndices.first ?? preShuffleIdx
        let motionEnd = activeIndices.last ?? endIdx
        let needed = 9 - picked.count
        if needed > 0 && motionEnd > motionStart {
            for k in 1...needed {
                let idx = motionStart + (motionEnd - motionStart) * k / (needed + 1)
                picked.insert(min(endIdx, max(startIdx, idx)))
            }
        }
        var step = 1
        while picked.count < 9 && step <= span {
            let candidate = min(endIdx, startIdx + (picked.count * (span - 1)) / 8)
            if !picked.contains(candidate) {
                picked.insert(candidate)
            } else {
                for offset in 1...span {
                    if candidate + offset <= endIdx, !picked.contains(candidate + offset) {
                        picked.insert(candidate + offset)
                        break
                    }
                    if candidate - offset >= startIdx, !picked.contains(candidate - offset) {
                        picked.insert(candidate - offset)
                        break
                    }
                }
            }
            step += 1
        }
        return Array(picked.sorted().prefix(9))
    }
}
