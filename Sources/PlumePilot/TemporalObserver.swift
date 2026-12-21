import CoreGraphics
import CoreText
import Foundation
import PlumeCore

/// Outcome of a passive 30fps spatio-temporal observation window (`AgentStep.observe`),
/// attaching a `1344×756` `3×3` Annotated Temporal Filmstrip (`referenceFrameJPEG`) and a structured 30fps kinematic report
/// to the immediate follow-up VLM turn.
struct TemporalObservationOutcome: Sendable {
    let analysis: TemporalObservationAnalysis
    let filmstripJPEG: Data?
    let receipt: String
    let latestSampleElapsedMs: Int
    let exitBySceneCut: Bool

    init(
        analysis: TemporalObservationAnalysis,
        filmstripJPEG: Data?,
        receipt: String,
        latestSampleElapsedMs: Int = 0,
        exitBySceneCut: Bool = false
    ) {
        self.analysis = analysis
        self.filmstripJPEG = filmstripJPEG
        self.receipt = receipt
        self.latestSampleElapsedMs = latestSampleElapsedMs
        self.exitBySceneCut = exitBySceneCut
    }
}

enum TemporalObserver {
    /// Expands tight model-supplied sub-ROIs slightly (clamped within the live app window) so deep arc trajectories
    /// (like `170616 [8/9]` dipping below `y=650`) never clip out of the tracking frame.
    static func paddedObservationROI(_ roi: NormalizedRect?, container: NormalizedRect?) -> NormalizedRect {
        let base = TemporalMotionGate.canonicalROI(roi)
        guard roi != nil else { return base }
        let padX = 50
        let padY = 55
        let boundMinX = container.map { max(0, $0.x) } ?? 0
        let boundMinY = container.map { max(0, $0.y) } ?? 0
        let boundMaxX = container.map { min(1000, $0.x + $0.width) } ?? 1000
        let boundMaxY = container.map { min(1000, $0.y + $0.height) } ?? 1000
        let nx = max(boundMinX, base.x - padX)
        let ny = max(boundMinY, base.y - padY)
        let nw = min(boundMaxX - nx, max(base.width, (base.x + base.width + padX) - nx))
        let nh = min(boundMaxY - ny, max(base.height, (base.y + base.height + padY) - ny))
        return TemporalMotionGate.canonicalROI(NormalizedRect(x: nx, y: ny, width: nw, height: nh))
    }

    /// Observes the Primary Display at full 30fps (with zero mouse/keyboard side effects and `<40ms` voice barge-in responsiveness):
    /// - Preserves ALL rolling 30fps history back to `causalFloorMs` (never throwing away reveal frames due to cloud LLM delays!);
    /// - Uses optical-flow phase separation (`verticalOnly` vs `lateralMotion`) so answer-check lifts never fast-return prematurely,
    ///   and multi-round episodes cleanly isolate the latest lateral shuffle together with its immediately preceding reveal window;
    /// - Supports instant `exitOnLateSceneCut` when auto-re-armed after clicking a tracked target (so modals/Game Over return immediately).
    static func observe(
        stream: PrimaryScreenStream?,
        roi: NormalizedRect?,
        windowContainerROI: NormalizedRect? = nil,
        anchors: [TrackedAnchorSeed],
        minObserveMs: Int,
        settleMs: Int,
        maxWaitMs: Int,
        previousStepTriggeredUI: Bool,
        causalFloorMs: Int? = nil,
        exitOnLateSceneCut: Bool = false,
        allowRetrospectiveLookback: Bool = true,
        ticket: ActionGate.Ticket,
        gate: ActionGate
    ) async throws -> TemporalObservationOutcome {
        guard let stream else {
            throw PlumeError("主屏实时视频流尚未开启，无法执行持续盯屏观测。")
        }
        guard await gate.awaitReady(ticket) else {
            throw CancellationError()
        }

        let effectiveROI = paddedObservationROI(roi, container: windowContainerROI)
        let callStartMs = stream.currentElapsedMs()
        // Retrospective fast return is safe on ALL calls when a sustained **lateral** shuffle already completed,
        // because `evaluateMetricsStream` now rejects pure vertical reveal/checkmark lifts (`lateralFrames < 14`).
        let allowRetroFastReturn = allowRetrospectiveLookback && !exitOnLateSceneCut

        // Causal Observation Horizon:
        // - Whenever `causalFloorMs` is provided, retain EVERY 30fps frame from `max(causalFloorMs, callStartMs - 24_000)` forward;
        //   even if a cloud turn took 3-5s + `wait(900ms)`, zero opening reveal frames are ever thrown away!
        //   `TemporalObjectTracker.analyze` isolates the latest lateral shuffle + its own reveal window automatically.
        // - Otherwise (fresh user query with no prior action watermark), rewind up to 14s to the most recent episode.
        let episodeStartMs: Int
        if let floorMs = causalFloorMs {
            episodeStartMs = max(0, max(floorMs, callStartMs - 24_000))
        } else if !allowRetrospectiveLookback {
            episodeStartMs = max(0, callStartMs - (previousStepTriggeredUI ? 90 : 550))
        } else {
            let needsLookback: Bool
            if !previousStepTriggeredUI {
                needsLookback = true
            } else {
                let preCheck = stream.temporalSamples(sinceElapsedMs: max(0, callStartMs - 260))
                var sawCut = false
                var localizedHits = 0
                if preCheck.count >= 4 {
                    for i in 2..<preCheck.count {
                        let ms = TemporalMotionGate.measureMotion(previous: preCheck[i - 2], current: preCheck[i], roi: effectiveROI)
                        if ms.isSceneCut { sawCut = true; break }
                        if ms.isLocalizedMotion() { localizedHits += 1 }
                    }
                }
                needsLookback = !sawCut && localizedHits >= 2
            }
            if !needsLookback {
                episodeStartMs = max(0, callStartMs - 90)
            } else {
                let lookbackCandidates = stream.temporalSamples(sinceElapsedMs: max(0, callStartMs - 14_000))
                episodeStartMs = detectRetrospectiveEpisodeStart(
                    in: lookbackCandidates,
                    roi: effectiveROI,
                    fallbackStartMs: max(0, callStartMs - 480)
                )
            }
        }

        stream.beginActiveTemporalObservation()
        defer { stream.endActiveTemporalObservation() }

        var seenSamples: [TemporalFrameSample] = []
        var lastProcessedSeq: UInt64 = 0
        var motionStream: [TemporalMotionGate.MotionSample] = []
        var latestDecision = TemporalMotionGate.GateDecision(
            shouldFinish: false,
            motionDetected: false,
            settledCleanly: false,
            peakMotionRatio: 0
        )

        func ingest(_ incoming: [TemporalFrameSample]) {
            for sample in incoming where sample.seq > lastProcessedSeq {
                if !seenSamples.isEmpty {
                    let refIdx = max(0, seenSamples.count - 2)
                    let ms = TemporalMotionGate.measureMotion(
                        previous: seenSamples[refIdx],
                        current: sample,
                        roi: effectiveROI
                    )
                    motionStream.append(ms)
                } else {
                    motionStream.append(TemporalMotionGate.MotionSample(elapsedMs: sample.elapsedMs, motionRatio: 0.0))
                }
                seenSamples.append(sample)
                lastProcessedSeq = sample.seq
            }
        }

        ingest(stream.temporalSamples(sinceElapsedMs: episodeStartMs))

        let wallStart = ContinuousClock.now
        while !Task.isCancelled {
            guard await gate.awaitReady(ticket) else {
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(40))
            guard await gate.awaitReady(ticket) else {
                throw CancellationError()
            }

            ingest(stream.temporalSamples(sinceElapsedMs: episodeStartMs))

            latestDecision = TemporalMotionGate.evaluateMetricsStream(
                samples: motionStream,
                observeStartMs: callStartMs,
                minObserveMs: minObserveMs,
                settleMs: settleMs,
                maxWaitMs: maxWaitMs,
                allowRetrospectiveFastReturn: allowRetroFastReturn,
                exitOnLateSceneCut: exitOnLateSceneCut
            )
            if latestDecision.shouldFinish {
                break
            }
            if DebugTraceStore.ms(wallStart.duration(to: .now)) >= Double(maxWaitMs + 300) {
                break
            }
        }

        let collectedFrames = stream.temporalSamples(sinceElapsedMs: episodeStartMs)
        let latestMs = collectedFrames.last?.elapsedMs ?? stream.currentElapsedMs()
        if latestDecision.exitBySceneCut {
            let cutAnalysis = TemporalObservationAnalysis(
                roi: effectiveROI,
                focusROI: effectiveROI,
                totalFrames: collectedFrames.count,
                durationMs: max(0, latestMs - episodeStartMs),
                motionDetected: false,
                settledCleanly: true,
                peakMotionRatio: latestDecision.peakMotionRatio,
                revealFrameIndex: 0,
                preShuffleFrameIndex: 0,
                filmstripFrameIndices: [],
                tracks: [],
                hasSustainedLateralMotion: false,
                promptReport: ""
            )
            return TemporalObservationOutcome(
                analysis: cutAnalysis,
                filmstripJPEG: nil,
                receipt: "检测到画面切换或弹窗覆盖（已立即交回实时画面判断）",
                latestSampleElapsedMs: latestMs,
                exitBySceneCut: true
            )
        }

        let settledCleanly = latestDecision.settledCleanly
        let anchorsCopy = anchors

        let outcome = await Task.detached(priority: .userInitiated) { () -> TemporalObservationOutcome in
            let analysis = TemporalObjectTracker.analyze(
                frames: collectedFrames,
                roi: effectiveROI,
                explicitAnchors: anchorsCopy,
                settledCleanly: settledCleanly
            )
            let filmstrip = renderFilmstripJPEG(frames: collectedFrames, analysis: analysis)
            let trackSummary: String
            if !analysis.tracks.isEmpty {
                let mapping = analysis.tracks.map { tr in
                    let star = tr.hadPreMotionRevealActivity ? "★" : ""
                    return "\(tr.id)\(star):@(\(tr.initialCenter.x),\(tr.initialCenter.y))→@(\(tr.finalCenter.x),\(tr.finalCenter.y))"
                }.joined(separator: ", ")
                trackSummary = "已追踪 \(analysis.tracks.count) 个动态目标 [\(mapping)]"
            } else if analysis.motionDetected {
                trackSummary = "动态变化已停稳，已生成 3×3 时序关键帧故事板"
            } else {
                trackSummary = "观测窗口内画面保持静止"
            }
            let receipt = "持续观测完成 (\(analysis.durationMs)ms, \(analysis.totalFrames)帧 @30fps)：\(trackSummary)"
            DebugTraceStore.persistTemporalHistoryIfDebug(
                analysis: analysis,
                filmstripJPEG: filmstrip,
                source: "observe"
            )
            return TemporalObservationOutcome(
                analysis: analysis,
                filmstripJPEG: filmstrip,
                receipt: receipt,
                latestSampleElapsedMs: latestMs,
                exitBySceneCut: false
            )
        }.value

        return outcome
    }

    /// Enriches `analysis.promptReport` with pure 2D geometric proximity bindings to the live post-settle `#ID` UI elements
    /// (zero label/string heuristics), so the VLM knows both the exact tracked coordinates AND the corresponding `#ID` handle!
    static func enrichedPromptReport(
        analysis: TemporalObservationAnalysis,
        uiContext: UIContextSnapshot?
    ) -> String {
        guard let elements = uiContext?.elements, !elements.isEmpty, !analysis.tracks.isEmpty else {
            return analysis.promptReport
        }

        // Bind each tracked finalCenter to the nearest interactive element within 46 normalized units (1-to-1 greedy nearest)
        var trackToRef: [String: String] = [:]
        var usedRefs = Set<String>()
        struct Pair {
            let trackID: String
            let ref: String
            let dist: Double
        }
        var pairs: [Pair] = []
        for tr in analysis.tracks {
            for el in elements where el.role != "window" {
                let d = hypot(
                    Double(el.activationPoint.x - tr.finalCenter.x),
                    Double(el.activationPoint.y - tr.finalCenter.y)
                )
                if d <= 46.0 {
                    pairs.append(Pair(trackID: tr.id, ref: el.ref, dist: d))
                }
            }
        }
        pairs.sort { $0.dist < $1.dist }
        for p in pairs where trackToRef[p.trackID] == nil && !usedRefs.contains(p.ref) {
            trackToRef[p.trackID] = p.ref
            usedRefs.insert(p.ref)
        }

        guard !trackToRef.isEmpty else { return analysis.promptReport }

        var enrichedLines: [String] = []
        for line in analysis.promptReport.components(separatedBy: "\n") {
            var updated = line
            for tr in analysis.tracks {
                if let ref = trackToRef[tr.id] {
                    if updated.hasPrefix("  • \(tr.id) ") {
                        updated += " -> [对应当前画面控件 #\(ref)]"
                    } else if updated.hasPrefix("端侧 30fps 逐帧追踪锁定结论:") && updated.contains(" \(tr.id) ") {
                        updated += "（对应当前画面控件 #\(ref)）"
                    }
                }
            }
            enrichedLines.append(updated)
        }
        return enrichedLines.joined(separator: "\n")
    }

    /// Rewinds into the 14s 30fps ring buffer to isolate the most recent coherent localized-motion episode,
    /// resetting past any earlier scene cut or >1.8s quiet gap between separate rounds.
    private static func detectRetrospectiveEpisodeStart(
        in samples: [TemporalFrameSample],
        roi: NormalizedRect,
        fallbackStartMs: Int
    ) -> Int {
        guard samples.count >= 4 else { return fallbackStartMs }
        var episodeFirstActiveMs: Int?
        var lastActiveMs: Int?
        var postCutFloorMs = samples[0].elapsedMs

        for i in 2..<samples.count {
            let cur = samples[i]
            let ms = TemporalMotionGate.measureMotion(previous: samples[i - 2], current: cur, roi: roi)
            if ms.isSceneCut {
                postCutFloorMs = cur.elapsedMs + 60
                episodeFirstActiveMs = nil
                lastActiveMs = nil
                continue
            }
            if ms.isLocalizedMotion() {
                if let prevAct = lastActiveMs, (cur.elapsedMs - prevAct) > 2200 {
                    // A fresh round started >2.2s after an old round settled — anchor to the newest round!
                    episodeFirstActiveMs = cur.elapsedMs
                } else if episodeFirstActiveMs == nil {
                    episodeFirstActiveMs = cur.elapsedMs
                }
                lastActiveMs = cur.elapsedMs
            }
        }

        if let activeStart = episodeFirstActiveMs {
            return max(postCutFloorMs, activeStart - 560)
        }
        return fallbackStartMs
    }

    // MARK: - `1344×756` `3×3` Auto-Zoomed Annotated Temporal Filmstrip Renderer

    static func renderFilmstripJPEG(
        frames: [TemporalFrameSample],
        analysis: TemporalObservationAnalysis,
        quality: Double = 0.64
    ) -> Data? {
        guard !frames.isEmpty, !analysis.filmstripFrameIndices.isEmpty else { return nil }
        let canvasW = 1344
        let canvasH = 756
        let cols = 3
        let rows = 3
        let tileW = canvasW / cols // 448
        let tileH = canvasH / rows // 252

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: canvasW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        // Auto-zoom onto `analysis.focusROI` when tracks were discovered so close-spaced cups & exposed ball are crisp and large!
        let cropNorm = aspectAlignedCropRect(for: analysis.tracks.isEmpty ? analysis.roi : analysis.focusROI)
        let baseElapsed = frames[analysis.filmstripFrameIndices.first ?? 0].elapsedMs
        let indices = Array(analysis.filmstripFrameIndices.prefix(9))

        let palette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
            (0.18, 0.88, 0.76), // Teal (T1)
            (1.00, 0.42, 0.52), // Coral Red (T2)
            (0.98, 0.78, 0.22), // Amber Gold (T3)
            (0.42, 0.68, 1.00), // Sky Blue (T4)
            (0.76, 0.52, 1.00), // Violet (T5)
            (0.48, 0.94, 0.46), // Mint Green (T6)
        ]

        for (slotIdx, frameIdx) in indices.enumerated() where frameIdx >= 0 && frameIdx < frames.count {
            let sample = frames[frameIdx]
            let col = slotIdx % cols
            let rowFromTop = slotIdx / cols
            let tileOriginX = CGFloat(col * tileW)
            let tileOriginY = CGFloat((rows - 1 - rowFromTop) * tileH)
            let tileRect = CGRect(x: tileOriginX, y: tileOriginY, width: CGFloat(tileW), height: CGFloat(tileH)).insetBy(dx: 2, dy: 2)

            if let cgImg = makeCroppedCGImage(from: sample, cropNorm: cropNorm, colorSpace: colorSpace) {
                ctx.draw(cgImg, in: tileRect)
            }

            func mapNormToTile(_ pt: NormalizedPoint) -> CGPoint? {
                let relX = Double(pt.x - cropNorm.x) / Double(max(1, cropNorm.width))
                let relYTop = Double(pt.y - cropNorm.y) / Double(max(1, cropNorm.height))
                guard relX >= -0.05, relX <= 1.05, relYTop >= -0.05, relYTop <= 1.05 else { return nil }
                let clampedX = min(1.0, max(0.0, relX))
                let clampedYTop = min(1.0, max(0.0, relYTop))
                return CGPoint(
                    x: tileRect.minX + CGFloat(clampedX) * tileRect.width,
                    y: tileRect.maxY - CGFloat(clampedYTop) * tileRect.height
                )
            }

            let isEarlyAnchorTile = (frameIdx <= analysis.preShuffleFrameIndex) || (slotIdx == 0)
            let isFinalSettledTile = (slotIdx == indices.count - 1)

            if !analysis.tracks.isEmpty && (isEarlyAnchorTile || isFinalSettledTile) {
                for (tIdx, track) in analysis.tracks.enumerated() {
                    let c = palette[tIdx % palette.count]
                    let strokeColor = CGColor(red: c.r, green: c.g, blue: c.b, alpha: 0.95)

                    if isFinalSettledTile, track.waypoints.count >= 2 {
                        ctx.saveGState()
                        ctx.setStrokeColor(CGColor(red: c.r, green: c.g, blue: c.b, alpha: 0.72))
                        ctx.setLineWidth(2.2)
                        var started = false
                        for wp in track.waypoints {
                            if let p = mapNormToTile(wp) {
                                if !started {
                                    ctx.move(to: p)
                                    started = true
                                } else {
                                    ctx.addLine(to: p)
                                }
                            }
                        }
                        if started { ctx.strokePath() }
                        ctx.restoreGState()
                    }

                    let targetPt = isFinalSettledTile ? track.finalCenter : track.initialCenter
                    if let p = mapNormToTile(targetPt) {
                        ctx.saveGState()
                        ctx.setStrokeColor(strokeColor)
                        ctx.setLineWidth(track.hadPreMotionRevealActivity ? 3.2 : 2.4)
                        let r: CGFloat = track.hadPreMotionRevealActivity ? 15.0 : 12.5
                        ctx.strokeEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                        let tag: String
                        if isFinalSettledTile {
                            tag = track.hadPreMotionRevealActivity ? "\(track.id)★终" : "\(track.id)终"
                        } else {
                            tag = track.hadPreMotionRevealActivity ? "\(track.id)★始" : "\(track.id)始"
                        }
                        // Place pill badge BELOW the object (`p.y - r - 19` in bottom-up CG coords) so lifted cups/gems above stay unobstructed
                        drawPillBadge(
                            text: tag,
                            at: CGPoint(x: p.x - 18, y: max(tileRect.minY + 4, p.y - r - 19)),
                            bgColor: strokeColor,
                            darkText: true,
                            fontSize: 11.5,
                            in: ctx
                        )
                        ctx.restoreGState()
                    }
                }
            }

            ctx.setStrokeColor(CGColor(red: 0.28, green: 0.32, blue: 0.38, alpha: 0.9))
            ctx.setLineWidth(1.5)
            ctx.stroke(tileRect)

            let relSec = Double(max(0, sample.elapsedMs - baseElapsed)) / 1000.0
            var roleNote = ""
            if frameIdx == analysis.revealFrameIndex && analysis.tracks.contains(where: \.hadPreMotionRevealActivity) {
                roleNote = " 露球峰值"
            } else if slotIdx == 0 {
                roleNote = " 起始"
            } else if isFinalSettledTile {
                roleNote = " 停稳终局"
            }
            let header = String(format: "[%d/%d +%.1fs%@]", slotIdx + 1, indices.count, relSec, roleNote)
            drawPillBadge(
                text: header,
                at: CGPoint(x: tileRect.minX + 6, y: tileRect.maxY - 23),
                bgColor: CGColor(red: 0.06, green: 0.08, blue: 0.12, alpha: 0.86),
                darkText: false,
                fontSize: 12.0,
                in: ctx
            )
        }

        guard let composite = ctx.makeImage() else { return nil }
        return PrimaryScreenStream.encodeJPEGData(from: composite, quality: quality)
    }

    private static func aspectAlignedCropRect(for roi: NormalizedRect) -> NormalizedRect {
        let padX = max(24, roi.width * 10 / 100)
        let padY = max(24, roi.height * 10 / 100)
        var x = max(0, roi.x - padX)
        var y = max(0, roi.y - padY)
        var w = min(1000 - x, roi.width + padX * 2)
        var h = min(1000 - y, roi.height + padY * 2)

        if w < h {
            let extra = min(1000 - w, h - w)
            x = max(0, x - extra / 2)
            w = min(1000 - x, w + extra)
        } else if h < w {
            let extra = min(1000 - h, w - h)
            y = max(0, y - extra / 2)
            h = min(1000 - y, h + extra)
        }
        return NormalizedRect(x: x, y: y, width: max(140, w), height: max(140, h))
    }

    private static func makeCroppedCGImage(
        from sample: TemporalFrameSample,
        cropNorm: NormalizedRect,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let data = Data(sample.bgra) as CFData
        guard let provider = CGDataProvider(data: data),
            let full = CGImage(
                width: sample.width,
                height: sample.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: sample.width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else { return nil }

        let px = sample.normToPixelX(cropNorm.x)
        let py = sample.normToPixelY(cropNorm.y)
        let pw = max(16, min(sample.width - px, sample.normToPixelX(cropNorm.x + cropNorm.width) - px))
        let ph = max(16, min(sample.height - py, sample.normToPixelY(cropNorm.y + cropNorm.height) - py))
        return full.cropping(to: CGRect(x: px, y: py, width: pw, height: ph)) ?? full
    }

    private static func drawPillBadge(
        text: String,
        at origin: CGPoint,
        bgColor: CGColor,
        darkText: Bool,
        fontSize: CGFloat,
        in ctx: CGContext
    ) {
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, fontSize, nil)
        let fg = darkText
            ? CGColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 1.0)
            : CGColor(red: 0.96, green: 0.98, blue: 1.00, alpha: 1.0)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): fg,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let pillRect = CGRect(
            x: origin.x,
            y: origin.y,
            width: textW + 10,
            height: ascent + descent + 5
        )
        let path = CGPath(roundedRect: pillRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(bgColor)
        ctx.fillPath()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: pillRect.minX + 5, y: pillRect.minY + descent + 2.5)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
