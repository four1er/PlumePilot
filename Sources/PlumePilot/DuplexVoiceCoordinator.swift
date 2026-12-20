import AppKit
import Foundation
import PlumeCore

struct SpeculativePreflightOutcome: Sendable {
    let plan: AgentTurnPlan
    let rawReply: String
    let snapshot: PreparedWorldSnapshot?
    let systemInstruction: String
    let turnPrompt: String
    let jsonSchema: String
    let promptBuildMs: Double
    let ttftMs: Double
    let streamGenMs: Double
    let modelTotalMs: Double
    let parseMs: Double
    let chunkCount: Int
}

struct ActiveSpeculativePreflight {
    let utteranceID: UUID
    let canonicalKey: String
    let rawPartial: String
    let startedClock: ContinuousClock.Instant
    let task: Task<SpeculativePreflightOutcome, any Error>
}

/// Dedicated Full-Duplex Co-Speech & Speculative Preflight Coordinator:
/// Isolates mid-utterance speculative LLM streams (behind a Commit Barrier with zero-side-effect `Pointer Pre-Glide`)
/// and safe reversible intra-utterance prefix execution (`open_app`, `open_url`, `scroll`, `move`) from the core turn state machine.
@MainActor
final class DuplexVoiceCoordinator {
    struct ExecutionEnv {
        let useScreen: Bool
        let geometry: CaptureGeometry
        let hudNormRect: NormalizedRect?
        let screenStream: PrimaryScreenStream?
        let fallbackFrame: LiveScreenFrame?
        let lastActuatedPoint: NormalizedPoint?
        let provider: ProviderKind
        let modelName: String
        let effort: ReasoningEffort
        let customBaseURL: String
        let executionMode: ExecutionMode
        let timeline: ConversationTimeline
        let activeTaskThread: TaskThread
    }

    private let planner: any PlannerService
    private let actuator: DesktopActuator
    private let worldStateCache: WorldStateCache
    private let gate: ActionGate
    private let debugTrace: DebugTraceStore

    private(set) var activeSpeculative: ActiveSpeculativePreflight?
    private var coSpeechTask: Task<Void, Never>?
    private var activeCoSpeechTicket: ActionGate.Ticket?
    private(set) var coSpeechExecutingSteps = false
    private var committedPrefixRecord: (utteranceID: UUID, prefix: CommittedCoSpeechPrefix)?

    init(
        planner: any PlannerService,
        actuator: DesktopActuator,
        worldStateCache: WorldStateCache,
        gate: ActionGate,
        debugTrace: DebugTraceStore
    ) {
        self.planner = planner
        self.actuator = actuator
        self.worldStateCache = worldStateCache
        self.gate = gate
        self.debugTrace = debugTrace
    }

    var hasActiveCoSpeechOrCommitted: Bool {
        coSpeechTask != nil
    }

    func hasCommittedPrefix(for utteranceID: UUID) -> Bool {
        committedPrefixRecord?.utteranceID == utteranceID
    }

    /// Hard reset invoked on Emergency Stop, Double-Esc, Physical Takeover, Session Stop, or Barge-In Correction:
    /// Unconditionally cancels both Speculative Preflight AND any actively executing Co-Speech task in 0ms!
    func resetAll() {
        cancelSpeculativePreflight()
        if let ticket = activeCoSpeechTicket {
            gate.revoke(ticket)
            activeCoSpeechTicket = nil
        }
        coSpeechTask?.cancel()
        coSpeechTask = nil
        coSpeechExecutingSteps = false
        committedPrefixRecord = nil
    }

    func resetOnSpeechOnset() {
        if !coSpeechExecutingSteps {
            coSpeechTask?.cancel()
            coSpeechTask = nil
        }
        committedPrefixRecord = nil
    }

    func cancelSpeculativePreflight(reason: String? = nil) {
        if let spec = activeSpeculative {
            spec.task.cancel()
            activeSpeculative = nil
            if let reason {
                debugTrace.logEvent("SPEC_CANCEL", "取消投机预推理 (\(reason)): \"\(spec.rawPartial.prefix(32))\"")
            }
        }
    }

    func invalidateSpeculativeIfDiverged(utteranceID: UUID, partial: String) {
        if let spec = activeSpeculative,
            spec.utteranceID == utteranceID,
            VoiceBoundary.canonicalIntentKey(partial) != spec.canonicalKey
        {
            cancelSpeculativePreflight(reason: "用户继续说话扩展了句意")
        }
    }

    func claimMatchingSpeculative(utteranceID: UUID, finalText: String) -> ActiveSpeculativePreflight? {
        guard let spec = activeSpeculative else { return nil }
        if spec.utteranceID == utteranceID && spec.canonicalKey == VoiceBoundary.canonicalIntentKey(finalText) {
            activeSpeculative = nil
            return spec
        } else {
            cancelSpeculativePreflight(reason: "最终转写与投机文本不一致")
            return nil
        }
    }

    func awaitOrCancelCoSpeechBeforeFinalize() async {
        guard let task = coSpeechTask else { return }
        if coSpeechExecutingSteps {
            await task.value
        } else {
            task.cancel()
            coSpeechTask = nil
        }
    }

    func claimCommittedPrefix(for utteranceID: UUID) -> CommittedCoSpeechPrefix? {
        guard let rec = committedPrefixRecord, rec.utteranceID == utteranceID else { return nil }
        committedPrefixRecord = nil
        return rec.prefix
    }

    /// Launches a background Speculative Preflight SSE stream at a ~180ms speech micro-pause behind a Commit Barrier.
    func startSpeculativePreflight(
        utteranceID: UUID,
        partial: String,
        quietMs: Double,
        env: ExecutionEnv
    ) {
        let canon = VoiceBoundary.canonicalIntentKey(partial)
        guard !canon.isEmpty else { return }
        if activeSpeculative?.canonicalKey == canon { return }
        cancelSpeculativePreflight()

        let startedClock = ContinuousClock.now
        let localPlanner = planner
        let cache = worldStateCache
        var simulatedTimeline = env.timeline
        let simulatedGoal: String
        if env.activeTaskThread.isOpen && env.activeTaskThread.awaitingUserClarification {
            var simThread = env.activeTaskThread
            simThread.appendUserClarificationOrRefinement(partial)
            simulatedGoal = simThread.activeSummary
        } else {
            simulatedTimeline.purgeEphemeralHintsForNewTask()
            simulatedGoal = partial
        }
        simulatedTimeline.record("user", partial, frameID: env.fallbackFrame?.id)

        debugTrace.logEvent(
            "SPEC_START",
            String(format: "句尾静默 %.0fms 触发只读投机预推理: \"%@\"", quietMs, String(partial.prefix(36)))
        )

        let task = Task<SpeculativePreflightOutcome, any Error> {
            let snap: PreparedWorldSnapshot? = env.useScreen
                ? await cache.acquireSnapshot(
                    stream: env.screenStream,
                    fallbackFrame: env.fallbackFrame,
                    geometry: env.geometry,
                    hudNormRect: env.hudNormRect,
                    lastPointerPoint: env.lastActuatedPoint
                )
                : nil
            try Task.checkCancellation()

            let tPrompt0 = ContinuousClock.now
            let sysInstruction = PromptBuilder.systemInstruction(mode: env.executionMode)
            let promptText = try PromptBuilder.buildTurnPrompt(
                timeline: simulatedTimeline,
                activeGoal: simulatedGoal,
                uiContext: snap?.uiContext,
                frameID: snap?.frame.id,
                imageWidth: snap?.frame.pixelWidth ?? 1280,
                imageHeight: snap?.frame.pixelHeight ?? 720,
                hasReferenceFrame: false,
                incrementalOnly: false
            )
            let promptBuildMs = DebugTraceStore.ms(tPrompt0.duration(to: .now))

            let query = PlannerRequest(
                provider: env.provider,
                model: env.modelName,
                effort: env.effort,
                baseURL: env.customBaseURL,
                systemInstruction: sysInstruction,
                turnPrompt: promptText,
                referenceFrameJPEG: nil,
                currentFrameJPEG: snap?.somJPEG,
                currentFrameDataURL: snap?.base64DataURL,
                isIncrementalTurn: false
            )

            let tModel0 = ContinuousClock.now
            let firstTokenInstant = Latest<ContinuousClock.Instant>()
            let chunkCounter = Latest<Int>(0)

            // Strict Commit Barrier: Speculative Preflight runs purely in compute/network space (ZERO physical cursor motion
            // or OS window mutation while the user's utterance is still uncommitted!).
            let rawReply = try await localPlanner.complete(query) { _ in
                let now = ContinuousClock.now
                if firstTokenInstant.load() == nil {
                    firstTokenInstant.replace(now)
                }
                chunkCounter.replace((chunkCounter.load() ?? 0) + 1)
            }

            try Task.checkCancellation()
            let tModelDone = ContinuousClock.now
            let modelTotalMs = DebugTraceStore.ms(tModel0.duration(to: tModelDone))
            let ttftVal = firstTokenInstant.load().map { DebugTraceStore.ms(tModel0.duration(to: $0)) } ?? modelTotalMs
            let streamGenMs = max(0, modelTotalMs - ttftVal)

            let tParse0 = ContinuousClock.now
            let plan = try AgentTurnPlan.parse(rawReply)
            let parseMs = DebugTraceStore.ms(tParse0.duration(to: .now))

            return SpeculativePreflightOutcome(
                plan: plan,
                rawReply: rawReply,
                snapshot: snap,
                systemInstruction: sysInstruction,
                turnPrompt: promptText,
                jsonSchema: query.jsonSchema,
                promptBuildMs: promptBuildMs,
                ttftMs: ttftVal,
                streamGenMs: streamGenMs,
                modelTotalMs: modelTotalMs,
                parseMs: parseMs,
                chunkCount: chunkCounter.load() ?? 1
            )
        }

        activeSpeculative = ActiveSpeculativePreflight(
            utteranceID: utteranceID,
            canonicalKey: canon,
            rawPartial: partial,
            startedClock: startedClock,
            task: task
        )
    }

    /// Executes strictly reversible prefix actions (`open_app`, `open_url`, `scroll`, `move`) for Clause 1
    /// WHILE the user's mouth is already speaking Clause 2!
    func startCoSpeechPrefixExecution(
        utteranceID: UUID,
        prefixClause: String,
        env: ExecutionEnv,
        isStillEligible: @escaping @MainActor () -> Bool,
        setPassthrough: @escaping @MainActor (Bool) -> Void,
        onActuatedPointUpdated: @escaping @MainActor (NormalizedPoint?) -> Void,
        onCommittedReceipt: @escaping @MainActor (String) -> Void
    ) {
        let localPlanner = planner
        let localActuator = actuator
        let cache = worldStateCache
        let localGate = gate
        var simTimeline = env.timeline
        simTimeline.record("user", prefixClause, frameID: env.fallbackFrame?.id)

        debugTrace.logEvent("CO_SPEECH", "检测到句内分句边界，尝试边说边执行安全前置子句: \"\(prefixClause)\"")

        coSpeechTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.coSpeechExecutingSteps = false
                self.coSpeechTask = nil
            }
            do {
                let snap: PreparedWorldSnapshot? = env.useScreen
                    ? await cache.acquireSnapshot(
                        stream: env.screenStream,
                        fallbackFrame: env.fallbackFrame,
                        geometry: env.geometry,
                        hudNormRect: env.hudNormRect,
                        lastPointerPoint: env.lastActuatedPoint
                    )
                    : nil
                try Task.checkCancellation()
                guard isStillEligible() else { return }

                let sysInstruction = PromptBuilder.systemInstruction(mode: .copilot)
                let promptText = try PromptBuilder.buildTurnPrompt(
                    timeline: simTimeline,
                    activeGoal: prefixClause,
                    uiContext: snap?.uiContext,
                    frameID: snap?.frame.id,
                    imageWidth: snap?.frame.pixelWidth ?? 1280,
                    imageHeight: snap?.frame.pixelHeight ?? 720,
                    hasReferenceFrame: false,
                    incrementalOnly: false
                )
                let query = PlannerRequest(
                    provider: env.provider,
                    model: env.modelName,
                    effort: env.effort,
                    baseURL: env.customBaseURL,
                    systemInstruction: sysInstruction,
                    turnPrompt: promptText,
                    referenceFrameJPEG: nil,
                    currentFrameJPEG: snap?.somJPEG,
                    currentFrameDataURL: snap?.base64DataURL,
                    isIncrementalTurn: false
                )
                let raw = try await localPlanner.complete(query, onPartialText: nil)
                try Task.checkCancellation()
                guard isStillEligible() else { return }

                let plan = try AgentTurnPlan.parse(raw)
                guard !plan.steps.isEmpty,
                    plan.steps.allSatisfy({
                        $0.isSafeCoSpeechPrefixStep
                            && SafetyPolicy.evaluate(step: $0, context: snap?.uiContext, mode: .copilot) == .allow
                    })
                else {
                    self.debugTrace.logEvent("CO_SPEECH", "前置子句包含点击/输入等修改型动作，留待整句端点确认后统一执行")
                    return
                }

                self.coSpeechExecutingSteps = true
                localGate.setFrozen(false)
                let coTicket = localGate.issue(invalidatePrior: false)
                self.activeCoSpeechTicket = coTicket
                var executedSteps: [AgentStep] = []
                var receipts: [String] = []
                setPassthrough(true)
                defer {
                    setPassthrough(false)
                    localGate.revoke(coTicket)
                    if self.activeCoSpeechTicket == coTicket {
                        self.activeCoSpeechTicket = nil
                    }
                }

                for step in plan.steps {
                    let res = try await localActuator.execute(
                        step,
                        ticket: coTicket,
                        gate: localGate,
                        geometry: env.geometry,
                        uiContext: snap?.uiContext
                    )
                    executedSteps.append(step)
                    receipts.append(res.receipt)
                    // Commit incrementally after each reversible step so partial progress is never orphaned if cancelled mid-batch
                    self.committedPrefixRecord = (
                        utteranceID,
                        CommittedCoSpeechPrefix(
                            prefixClause: prefixClause,
                            executedSteps: executedSteps,
                            receipts: receipts
                        )
                    )
                    if let pt = res.actuatedPoint {
                        onActuatedPointUpdated(pt)
                    } else if case .openApp = step {
                        onActuatedPointUpdated(nil)
                    } else if case .openURL = step {
                        onActuatedPointUpdated(nil)
                    }
                }

                await cache.bumpMutationEpoch()
                if let last = receipts.last {
                    onCommittedReceipt(last)
                }
                self.debugTrace.logEvent(
                    "CO_SPEECH",
                    "边说边做已完成前置动作: \(executedSteps.map(\.summary).joined(separator: " -> "))"
                )
            } catch {
                // Fall back cleanly to full-utterance execution on finalTranscript
            }
        }
    }
}
