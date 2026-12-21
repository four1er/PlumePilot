import CoreGraphics
import Foundation
import PlumeCore

struct PreparedWorldSnapshot: Sendable {
    let frame: LiveScreenFrame
    let uiContext: UIContextSnapshot?
    let somJPEG: Data
    let base64DataURL: String
    let lastPointerPoint: NormalizedPoint?
    let mutationEpoch: UInt64
    let perceptionMs: Double
    let somEncodeMs: Double
    let wasCacheHit: Bool
    let preparedAt: ContinuousClock.Instant

    func markingCacheHit() -> PreparedWorldSnapshot {
        PreparedWorldSnapshot(
            frame: frame,
            uiContext: uiContext,
            somJPEG: somJPEG,
            base64DataURL: base64DataURL,
            lastPointerPoint: lastPointerPoint,
            mutationEpoch: mutationEpoch,
            perceptionMs: perceptionMs,
            somEncodeMs: somEncodeMs,
            wasCacheHit: true,
            preparedAt: preparedAt
        )
    }
}

/// Reactive Background Perception & SoM Pre-Encoding Daemon (`WorldStateCache`):
/// - Continuously refreshes `(UIContextSnapshot + SoM JPEG + Base64 Data URL)` off the main thread whenever the screen settles
///   after a frame change, app focus switch, or speech onset.
/// - Fenced by `mutationEpoch` + `LumaSignature.hasAnyLocalizedFeedback` so stale `#ID`s from before an OS action are NEVER served.
/// - Uses single-flight task coalescing so overlapping speculative preflight and committed turns join the same in-flight scan (0 duplicate work).
actor WorldStateCache {
    /// Live cross-modal vocabulary bus updated whenever perception captures a fresh scene graph,
    /// consumed lock-free by `VoiceStream` to condition on-device `SpeechAnalyzer` / `SFSpeechRecognizer`.
    nonisolated let sceneVocabulary = Latest<[String]>([])

    private let axInspector: AXInspector
    private var currentMutationEpoch: UInt64 = 1
    private var latestCached: PreparedWorldSnapshot?
    private var lastRetainedScene: PreparedWorldSnapshot?
    private var lastAXCoverage: AXCoverage = .rich
    private var lastKnownWindowBox: PlumeCore.NormalizedRect?
    private var debounceTask: Task<Void, Never>?
    private var inFlight: (
        epoch: UInt64,
        pointer: NormalizedPoint?,
        task: Task<PreparedWorldSnapshot?, Never>
    )?

    init(axInspector: AXInspector) {
        self.axInspector = axInspector
    }

    /// Invalidates cached snapshots taken prior to an OS action or app focus change.
    @discardableResult
    func bumpMutationEpoch() -> UInt64 {
        ObservationHandleStore.invalidateWindowListCache()
        currentMutationEpoch &+= 1
        if let latestCached {
            lastRetainedScene = latestCached
        }
        latestCached = nil
        debounceTask?.cancel()
        debounceTask = nil
        if let active = inFlight, active.epoch != currentMutationEpoch {
            active.task.cancel()
            inFlight = nil
        }
        return currentMutationEpoch
    }

    func currentEpoch() -> UInt64 {
        currentMutationEpoch
    }

    func reset() {
        ObservationHandleStore.invalidateWindowListCache()
        currentMutationEpoch &+= 1
        latestCached = nil
        lastRetainedScene = nil
        lastAXCoverage = .rich
        lastKnownWindowBox = nil
        sceneVocabulary.replace([])
        debounceTask?.cancel()
        debounceTask = nil
        inFlight?.task.cancel()
        inFlight = nil
    }

    func peekLatestUIContext() -> (snapshot: UIContextSnapshot?, perceptionMs: Double)? {
        guard let cached = latestCached, cached.mutationEpoch == currentMutationEpoch else {
            return nil
        }
        return (cached.uiContext, cached.perceptionMs)
    }

    /// Schedules a debounced off-main-thread perception + SoM + Base64 refresh when the desktop settles.
    func scheduleBackgroundRefresh(
        stream: PrimaryScreenStream?,
        fallbackFrame: LiveScreenFrame?,
        geometry: CaptureGeometry,
        hudNormRect: PlumeCore.NormalizedRect?,
        lastPointerPoint: NormalizedPoint?,
        debounceMs: Int = 55
    ) {
        debounceTask?.cancel()
        let targetEpoch = currentMutationEpoch
        debounceTask = Task {
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled, self.currentMutationEpoch == targetEpoch else { return }
            _ = await self.acquireSnapshot(
                stream: stream,
                fallbackFrame: fallbackFrame,
                geometry: geometry,
                hudNormRect: hudNormRect,
                lastPointerPoint: lastPointerPoint
            )
        }
    }

    /// Event-Driven Causal World State Acquisition (Zero Arbitrary Wall-Clock TTL):
    /// Snapshot validity is governed strictly by causal OS state transitions:
    /// 1. `mutationEpoch` (bumped on local `Actuator` OS mutations & `NSWorkspace` focus transitions),
    /// 2. `lastPointerPoint` (proprioceptive pointer reticle coherence),
    /// 3. `!isMaterialChange` on `LumaSignature` (filters out 1-cell cursor/clock blinks while invalidating immediately on real visual transitions).
    /// Returns in `0.0ms` on causal coherence hit, joins in-flight scan on single-flight hit, or computes a fresh snapshot off-main-thread.
    func acquireSnapshot(
        stream: PrimaryScreenStream?,
        fallbackFrame: LiveScreenFrame?,
        geometry: CaptureGeometry,
        hudNormRect: PlumeCore.NormalizedRect?,
        lastPointerPoint: NormalizedPoint?,
        forceFreshPerception: Bool = false
    ) async -> PreparedWorldSnapshot? {
        let epoch = currentMutationEpoch
        let baseFrame = forceFreshPerception ? nil : (latestCached?.frame ?? fallbackFrame)
        let freshFrame = stream?.snapshotIfChangedOrStale(cachedFrame: baseFrame) ?? fallbackFrame

        if !forceFreshPerception,
            let cached = latestCached,
            cached.mutationEpoch == epoch,
            cached.lastPointerPoint == lastPointerPoint,
            let freshFrame,
            !freshFrame.signature.diff(from: cached.frame.signature).isMaterialChange
        {
            return cached.markingCacheHit()
        }

        if !forceFreshPerception,
            let active = inFlight,
            active.epoch == epoch,
            active.pointer == lastPointerPoint
        {
            if let joined = await active.task.value {
                return joined.markingCacheHit()
            }
        }

        guard let targetFrame = freshFrame else { return nil }

        // Zero-Pixel-Change Fast Reticle Re-Stamp (~3.5ms instead of ~165ms cold AX + Vision OCR scan):
        // When a previous action produced ZERO pixel change (`!hasAnyLocalizedFeedback`) and the frontmost Primary-Display app PID
        // is unchanged, the scene graph (`UIContextSnapshot` & `#ref` handles) is causally invariant—only the `⊕` reticle moved!
        // Skipped whenever `forceFreshPerception == true` (e.g. post-`wait` SPA hydration or timeout re-check).
        if !forceFreshPerception,
            let retained = lastRetainedScene,
            !targetFrame.signature.diff(from: retained.frame.signature).hasAnyLocalizedFeedback,
            let retainedCtx = retained.uiContext,
            axInspector.resolveTargetApp(geometry: geometry)?.processIdentifier == retainedCtx.pid
        {
            if retained.lastPointerPoint == lastPointerPoint {
                let promoted = PreparedWorldSnapshot(
                    frame: targetFrame,
                    uiContext: retainedCtx,
                    somJPEG: retained.somJPEG,
                    base64DataURL: retained.base64DataURL,
                    lastPointerPoint: lastPointerPoint,
                    mutationEpoch: epoch,
                    perceptionMs: 0.0,
                    somEncodeMs: 0.0,
                    wasCacheHit: true,
                    preparedAt: .now
                )
                latestCached = promoted
                return promoted
            }
            let elems = retainedCtx.elements
            let restamped = await Task.detached(priority: .userInitiated) { () -> PreparedWorldSnapshot in
                let t0 = ContinuousClock.now
                let somJPEG = SoMAnnotator.annotate(
                    cgImage: targetFrame.cgImage,
                    elements: elems,
                    lastPointerPoint: lastPointerPoint
                ) ?? targetFrame.encodeFallbackJPEG()
                let dataURL = "data:image/jpeg;base64," + somJPEG.base64EncodedString()
                let encodeMs = DebugTraceStore.ms(t0.duration(to: .now))
                return PreparedWorldSnapshot(
                    frame: targetFrame,
                    uiContext: retainedCtx,
                    somJPEG: somJPEG,
                    base64DataURL: dataURL,
                    lastPointerPoint: lastPointerPoint,
                    mutationEpoch: epoch,
                    perceptionMs: 0.0,
                    somEncodeMs: encodeMs,
                    wasCacheHit: true,
                    preparedAt: .now
                )
            }.value
            if currentMutationEpoch == epoch {
                latestCached = restamped
            }
            return restamped
        }

        let inspector = axInspector
        let hintCoverage = lastAXCoverage
        let hintWindowBox = lastKnownWindowBox
        let vocabBus = sceneVocabulary

        let computeTask = Task.detached(priority: .userInitiated) { () -> (snap: PreparedWorldSnapshot, coverage: AXCoverage)? in
            if Task.isCancelled { return nil }
            let obsID = targetFrame.id
            let tPercept0 = ContinuousClock.now

            // Stage 1 (3-Way Parallel Pipeline):
            // (a) Pre-rasterize `1344×756` base screenshot + `0..1000` calibrated edge rulers on a background core,
            // (b) Speculative ANE Vision OCR when active window had non-rich 2D spatial AX coverage,
            // (c) `AXInspector` primary window scene graph + concurrent menu/workspace metadata scan.
            let baseCanvasTask = Task.detached(priority: .userInitiated) {
                SoMAnnotator.prepareBaseCanvas(cgImage: targetFrame.cgImage)
            }

            let speculativeVision: Task<(items: [VisionPerception.DetectedItem], durationMs: Double), Never>? =
                (forceFreshPerception || hintCoverage != .rich)
                ? Task.detached(priority: .userInitiated) {
                    VisionPerception.detect(
                        cgImage: targetFrame.cgImage,
                        hintWindowBox: forceFreshPerception ? nil : hintWindowBox,
                        excludedHUDRect: hudNormRect
                    )
                }
                : nil

            let timedAX = await inspector.snapshotTimed(observationID: obsID, geometry: geometry)
            if Task.isCancelled {
                baseCanvasTask.cancel()
                speculativeVision?.cancel()
                return nil
            }
            var resolvedContext = timedAX.snapshot
            let measuredCoverage = resolvedContext?.axCoverage ?? .none

            if forceFreshPerception || VisionPerception.shouldAugment(context: resolvedContext) {
                if let speculativeVision,
                    SceneGraphGeometry.doesSpeculativeROICoverWindow(
                        hintROI: forceFreshPerception ? nil : hintWindowBox,
                        actualWindowBox: resolvedContext?.windowBox
                    )
                {
                    let det = await speculativeVision.value
                    resolvedContext = VisionPerception.merge(
                        detected: det.items,
                        into: resolvedContext,
                        observationID: obsID
                    ).snapshot
                } else {
                    speculativeVision?.cancel()
                    resolvedContext = VisionPerception.augment(
                        context: resolvedContext,
                        cgImage: targetFrame.cgImage,
                        observationID: obsID,
                        excludedHUDRect: hudNormRect
                    ).snapshot
                }
            } else {
                speculativeVision?.cancel()
            }

            if let resolvedContext {
                let terms = resolvedContext.extractSceneVocabulary(maxTerms: 48)
                if !terms.isEmpty {
                    vocabBus.replace(terms)
                }
            }

            let perceptionMs = DebugTraceStore.ms(tPercept0.duration(to: .now))
            if Task.isCancelled {
                baseCanvasTask.cancel()
                return nil
            }

            // Stage 2: Overlay `#ID` badges + last-pointer `⊕` reticle onto the already-rasterized base canvas and encode JPEG (`quality = 0.48`)
            let tSom0 = ContinuousClock.now
            let elems = resolvedContext?.elements ?? []
            let preRenderedCanvas = await baseCanvasTask.value
            let somJPEG: Data
            if let canvas = preRenderedCanvas,
                let encoded = SoMAnnotator.finalizeOverlayAndEncode(
                    canvas: canvas,
                    elements: elems,
                    lastPointerPoint: lastPointerPoint
                )
            {
                somJPEG = encoded
            } else {
                somJPEG = SoMAnnotator.annotate(
                    cgImage: targetFrame.cgImage,
                    elements: elems,
                    lastPointerPoint: lastPointerPoint
                ) ?? targetFrame.encodeFallbackJPEG()
            }
            let dataURL = "data:image/jpeg;base64," + somJPEG.base64EncodedString()
            let somEncodeMs = DebugTraceStore.ms(tSom0.duration(to: .now))

            let prepared = PreparedWorldSnapshot(
                frame: targetFrame,
                uiContext: resolvedContext,
                somJPEG: somJPEG,
                base64DataURL: dataURL,
                lastPointerPoint: lastPointerPoint,
                mutationEpoch: epoch,
                perceptionMs: perceptionMs,
                somEncodeMs: somEncodeMs,
                wasCacheHit: false,
                preparedAt: .now
            )
            return (prepared, measuredCoverage)
        }

        let wrapperTask = Task<PreparedWorldSnapshot?, Never> {
            await computeTask.value?.snap
        }
        inFlight = (epoch: epoch, pointer: lastPointerPoint, task: wrapperTask)

        guard let result = await computeTask.value else {
            if inFlight?.epoch == epoch { inFlight = nil }
            return nil
        }

        if currentMutationEpoch == epoch {
            lastAXCoverage = result.coverage
            lastKnownWindowBox = result.snap.uiContext?.windowBox
            latestCached = result.snap
            lastRetainedScene = result.snap
        }
        if inFlight?.epoch == epoch {
            inFlight = nil
        }
        return result.snap
    }
}
