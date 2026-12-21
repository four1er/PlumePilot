import Foundation

public struct QueuedUtterance: Equatable, Sendable {
    public let text: String
    public let alternatives: [String]
    public let lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan]
    public let speechDurationMs: Double
    public let endpointToFinalMs: Double

    public init(
        text: String,
        alternatives: [String] = [],
        lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan] = [],
        speechDurationMs: Double,
        endpointToFinalMs: Double
    ) {
        self.text = text
        self.alternatives = alternatives
        self.lowConfidenceSpans = lowConfidenceSpans
        self.speechDurationMs = speechDurationMs
        self.endpointToFinalMs = endpointToFinalMs
    }
}

public struct CommittedCoSpeechPrefix: Equatable, Sendable {
    public let prefixClause: String
    public let executedSteps: [AgentStep]
    public let receipts: [String]

    public init(prefixClause: String, executedSteps: [AgentStep], receipts: [String]) {
        self.prefixClause = prefixClause
        self.executedSteps = executedSteps
        self.receipts = receipts
    }
}

/// First-class conversational task thread (`TaskThread`):
/// Preserves multi-turn dialogue continuity across `acting`, `waiting`, and `needs_user` clarification exchanges
/// (e.g. User: `"把这个文件删了"` -> Assistant `needs_user`: `"确认要删哪个文件？"` -> User: `"0.py"`)
/// without ever overwriting or string-hacking a flat `primaryGoal` string!
/// Closes automatically ONLY when the task reaches `.completed` or is explicitly aborted by the user.
public struct TaskThread: Equatable, Sendable {
    public enum Entry: Equatable, Sendable {
        case user(String, alternatives: [String] = [], lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan] = [])
        case assistantQuestion(String)
    }

    public private(set) var entries: [Entry] = []
    public private(set) var isOpen: Bool = false
    public private(set) var awaitingUserClarification: Bool = false

    public init() {}

    /// Latest raw user utterance, or empty if no thread exists.
    public var latestUserUtterance: String {
        for entry in entries.reversed() {
            if case .user(let text, _, _) = entry { return text }
        }
        return ""
    }

    /// Latest structured user utterance payload (`text`, `alternatives`, `lowConfidenceSpans`) for cross-modal `EntityGrounder`.
    public var latestUserMetadata: (text: String, alternatives: [String], lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan])? {
        for entry in entries.reversed() {
            if case .user(let text, let alts, let lowConf) = entry {
                return (text, alts, lowConf)
            }
        }
        return nil
    }

    private static func formatUserUtterance(
        _ text: String,
        alternatives: [String],
        lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan]
    ) -> String {
        var metaParts: [String] = []
        if !alternatives.isEmpty {
            let quoted = alternatives.map { "\"\($0)\"" }.joined(separator: ", ")
            metaParts.append("ASR phonetic N-best alternatives: [\(quoted)]")
        }
        if !lowConfidenceSpans.isEmpty {
            let spans = lowConfidenceSpans.map(\.compactBadge).joined(separator: ", ")
            metaParts.append("ASR low-confidence acoustic spans: [\(spans)]")
        }
        guard !metaParts.isEmpty else { return text }
        return "\(text) (\(metaParts.joined(separator: "; ")))"
    }

    /// Unified human-readable summary of the active task thread (single line for 1-turn tasks; multi-line for multi-turn clarifications).
    public var activeSummary: String {
        guard !entries.isEmpty else { return "" }
        if entries.count == 1, case .user(let single, let alts, let lowConf) = entries[0] {
            return Self.formatUserUtterance(single, alternatives: alts, lowConfidenceSpans: lowConf)
        }
        return entries.map { entry in
            switch entry {
            case .user(let text, let alts, let lowConf):
                return "User: \(Self.formatUserUtterance(text, alternatives: alts, lowConfidenceSpans: lowConf))"
            case .assistantQuestion(let question):
                return "Assistant (awaiting clarification): \(question)"
            }
        }.joined(separator: "\n")
    }

    public mutating func openNew(
        with userText: String,
        alternatives: [String] = [],
        lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan] = []
    ) {
        entries = [.user(userText, alternatives: alternatives, lowConfidenceSpans: lowConfidenceSpans)]
        isOpen = true
        awaitingUserClarification = false
    }

    public mutating func replaceLatestUserUtterance(
        with stitchedText: String,
        alternatives: [String] = [],
        lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan] = []
    ) {
        if let idx = entries.lastIndex(where: {
            if case .user = $0 { return true }
            return false
        }) {
            entries[idx] = .user(stitchedText, alternatives: alternatives, lowConfidenceSpans: lowConfidenceSpans)
        } else {
            entries.append(.user(stitchedText, alternatives: alternatives, lowConfidenceSpans: lowConfidenceSpans))
        }
        isOpen = true
    }

    public mutating func appendUserClarificationOrRefinement(
        _ userText: String,
        alternatives: [String] = [],
        lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan] = []
    ) {
        entries.append(.user(userText, alternatives: alternatives, lowConfidenceSpans: lowConfidenceSpans))
        if entries.count > 8 {
            // Always retain original root intent at index 0 plus newest dialogue turns
            let root = entries[0]
            entries = [root] + Array(entries.suffix(7))
        }
        isOpen = true
        awaitingUserClarification = false
    }

    public mutating func recordAssistantClarificationQuestion(_ question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            entries.append(.assistantQuestion(trimmed))
        }
        isOpen = true
        awaitingUserClarification = true
    }

    public mutating func markCompletedAndClose() {
        isOpen = false
        awaitingUserClarification = false
    }

    public mutating func clear() {
        self = TaskThread()
    }
}

/// Monotonic screen-frame watermark recorded prior to batch actuation so `waiting` and post-action verification
/// never miss frames that arrived while steps (such as `wait(800ms)`) were mid-flight.
public struct FrameWatermark: Equatable, Sendable {
    public let frameID: UInt64
    public let signature: LumaSignature?

    public init(frameID: UInt64, signature: LumaSignature?) {
        self.frameID = frameID
        self.signature = signature
    }

    /// Returns `true` if `latestFrameID` advanced past `frameID` with a material visual transition.
    public func hasMaterialChangeOccurred(latestFrameID: UInt64?, latestSignature: LumaSignature?) -> Bool {
        guard let latestID = latestFrameID, latestID > frameID else { return false }
        guard let baseSig = signature, let curSig = latestSignature else {
            return true
        }
        return curSig.diff(from: baseSig).isMaterialChange
    }
}

/// Structured representation of the active `TaskThread`, pre-executed co-speech substeps,
/// FIFO queued follow-ups, and per-goal anti-oscillation execution history.
public struct GoalLedger: Equatable, Sendable {
    public var thread = TaskThread()
    public var committedPrefix: CommittedCoSpeechPrefix?
    public var queuedFollowUps: [QueuedUtterance] = []
    public var turnsUsed: Int = 0
    public var lastTurnCompletedGoal: Bool = false

    public var lastBatchSteps: [AgentStep] = []
    public var recentExecutedBatches: [[AgentStep]] = []
    public var lastSemanticBatch: [String] = []
    public var recentSemanticBatches: [[String]] = []
    public var forbiddenDeadActions: [String] = []
    public var forbiddenDeadSignatures: Set<String> = []
    public var consecutiveNoEffectRepeats: Int = 0
    public var consecutiveWaitTurns: Int = 0
    public var consecutiveStepFailures: Int = 0
    public var completedNoOpVerifyCount: Int = 0

    public init() {}

    public var primaryGoal: String {
        thread.activeSummary
    }

    public mutating func resetCountersForGoalUpdate(committedPrefix: CommittedCoSpeechPrefix? = nil) {
        self.committedPrefix = committedPrefix
        self.turnsUsed = 0
        self.lastTurnCompletedGoal = false
        self.lastBatchSteps = committedPrefix?.executedSteps ?? []
        self.recentExecutedBatches = committedPrefix.map { [$0.executedSteps] } ?? []
        self.lastSemanticBatch = []
        self.recentSemanticBatches = []
        self.forbiddenDeadActions = []
        self.forbiddenDeadSignatures = []
        self.consecutiveNoEffectRepeats = 0
        self.consecutiveWaitTurns = 0
        self.consecutiveStepFailures = 0
        self.completedNoOpVerifyCount = 0
    }

    public mutating func clearAll() {
        self = GoalLedger()
    }
}

/// Mutually-exclusive execution phase of the desktop co-pilot turn engine.
public enum TurnExecutionPhase: Equatable, Sendable {
    case idle
    case perceiving(generation: UInt64)
    case planning(generation: UInt64, observationID: UInt64?)
    case actuating(generation: UInt64, observationID: UInt64?, isFinalizingCompletedBatch: Bool, watermark: FrameWatermark?)
    case verifyingOutcome(generation: UInt64, observationID: UInt64?)
    case awaitingVisualChange(generation: UInt64, watermark: FrameWatermark?)
    case awaitingUserConfirmation(generation: UInt64, stepSummary: String)

    public var isActivelyWorking: Bool {
        switch self {
        case .perceiving, .planning, .actuating, .verifyingOutcome:
            return true
        case .idle, .awaitingVisualChange, .awaitingUserConfirmation:
            return false
        }
    }

    public var isAwaitingVisualChange: Bool {
        if case .awaitingVisualChange = self { return true }
        return false
    }

    public var isAwaitingConfirmation: Bool {
        if case .awaitingUserConfirmation = self { return true }
        return false
    }

    public var isFinalizingCompletedBatch: Bool {
        if case .actuating(_, _, let finalizing, _) = self { return finalizing }
        return false
    }
}

public enum FinalUtteranceDisposition: Equatable, Sendable {
    case executeImmediately
    case preemptAndExecuteImmediately
    case enqueuedInFIFO(queueDepth: Int)
}

/// Pure, deterministic state machine governing `TaskThread` multi-turn continuity, `FrameWatermark` synchronization,
/// full-duplex FIFO intent queueing, continuation stitching, and semantic loop-breaking.
public struct TurnStateMachine: Equatable, Sendable {
    public private(set) var phase: TurnExecutionPhase = .idle
    public private(set) var generation: UInt64 = 0
    public var ledger = GoalLedger()

    public init() {}

    public mutating func resetAll() {
        generation &+= 1
        phase = .idle
        ledger.clearAll()
    }

    @discardableResult
    public mutating func abortActiveTurn(clearQueue: Bool, closeThread: Bool = false) -> Bool {
        let wasActive = phase != .idle
        generation &+= 1
        phase = .idle
        if clearQueue {
            ledger.queuedFollowUps.removeAll()
        }
        if closeThread {
            ledger.thread.markCompletedAndClose()
        }
        return wasActive
    }

    public mutating func arbitrateFinalUtterance(
        _ utterance: QueuedUtterance,
        alreadyMarkedAppending: Bool,
        speculativeFullDuplex: Bool
    ) -> FinalUtteranceDisposition {
        guard phase.isActivelyWorking else {
            return phase == .idle ? .executeImmediately : .preemptAndExecuteImmediately
        }

        // Pure phase-structural arbitration (zero hardcoded phrase tables):
        // In experimental full-duplex, queue follow-ups ONLY when the current turn is already finalizing its completed batch
        // (or explicitly marked appending); otherwise preempt cleanly so the LLM evaluates the latest utterance immediately.
        let shouldQueueInFIFO = speculativeFullDuplex && (
            alreadyMarkedAppending || phase.isFinalizingCompletedBatch
        )

        if shouldQueueInFIFO {
            ledger.queuedFollowUps.append(utterance)
            return .enqueuedInFIFO(queueDepth: ledger.queuedFollowUps.count)
        } else {
            ledger.queuedFollowUps.removeAll()
            return .preemptAndExecuteImmediately
        }
    }

    /// Commits a user utterance into `TaskThread` purely by structured `TaskThread` state (zero lexical heuristics):
    /// - If `thread.isOpen && thread.awaitingUserClarification` (previous turn returned structured `status == .needsUser`),
    ///   appends the user's response onto the open `TaskThread` so original intent + clarification stay unified.
    /// - Otherwise opens a clean fresh `TaskThread`.
    public mutating func commitGoal(
        _ rawText: String,
        alternatives: [String] = [],
        lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan] = [],
        isSpoken: Bool,
        committedPrefix: CommittedCoSpeechPrefix? = nil
    ) -> (resolvedGoal: String, continuedClarification: Bool, generation: UInt64) {
        var continuedClarification = false
        let cleanAlts = VoiceBoundary.deduplicateDistinctAlternatives(primary: rawText, candidates: alternatives)

        if ledger.thread.isOpen && ledger.thread.awaitingUserClarification {
            ledger.thread.appendUserClarificationOrRefinement(
                rawText,
                alternatives: cleanAlts,
                lowConfidenceSpans: lowConfidenceSpans
            )
            continuedClarification = true
        } else {
            ledger.thread.openNew(
                with: rawText,
                alternatives: cleanAlts,
                lowConfidenceSpans: lowConfidenceSpans
            )
        }

        if !isSpoken {
            ledger.queuedFollowUps.removeAll()
        }

        generation &+= 1
        ledger.resetCountersForGoalUpdate(committedPrefix: committedPrefix)
        phase = .perceiving(generation: generation)
        return (ledger.primaryGoal, continuedClarification, generation)
    }

    public mutating func beginContinuationTurn() -> UInt64 {
        phase = .perceiving(generation: generation)
        return generation
    }

    public mutating func enterPlanning(observationID: UInt64?) {
        guard phase.isActivelyWorking else { return }
        ledger.turnsUsed += 1
        if ledger.turnsUsed > 1 {
            ledger.committedPrefix = nil
        }
        phase = .planning(generation: generation, observationID: observationID)
    }

    public mutating func enterActuating(
        observationID: UInt64?,
        isCompletedStatus: Bool,
        watermark: FrameWatermark? = nil
    ) {
        phase = .actuating(
            generation: generation,
            observationID: observationID,
            isFinalizingCompletedBatch: isCompletedStatus,
            watermark: watermark
        )
    }

    public mutating func enterAwaitingConfirmation(stepSummary: String) {
        phase = .awaitingUserConfirmation(generation: generation, stepSummary: stepSummary)
    }

    public mutating func enterVerifyingOutcome(observationID: UInt64?) {
        phase = .verifyingOutcome(generation: generation, observationID: observationID)
    }

    public mutating func enterAwaitingVisualChange(watermark: FrameWatermark?) {
        phase = .awaitingVisualChange(generation: generation, watermark: watermark)
    }

    public func evaluateLoopGuard(
        steps: [AgentStep],
        semanticSignatures: [String],
        isRepeatableNavigationOnly: Bool
    ) -> (shouldTrip: Bool, isClosedLoopDuplicate: Bool) {
        guard !steps.isEmpty, !isRepeatableNavigationOnly else {
            return (false, false)
        }
        let batchDeadSummary = steps.map(\.summary).joined(separator: " -> ")
        let hitsForbiddenDeadSummary = ledger.forbiddenDeadActions.contains(batchDeadSummary)
            || (steps.first.map { ledger.forbiddenDeadActions.contains($0.summary) } ?? false)
        let hitsForbiddenDeadSignature = !semanticSignatures.isEmpty && (
            semanticSignatures.allSatisfy { ledger.forbiddenDeadSignatures.contains($0) }
                || (semanticSignatures.first.map { ledger.forbiddenDeadSignatures.contains($0) } ?? false)
        )
        let repeatsKnownDeadAction = hitsForbiddenDeadSummary || hitsForbiddenDeadSignature

        let recentIdenticalCount = ledger.recentExecutedBatches.suffix(5).filter { $0 == steps }.count
        let recentSemanticCount = ledger.recentSemanticBatches.suffix(6).filter { $0 == semanticSignatures }.count
        let closedLoopRepeatingDeadBatch = repeatsKnownDeadAction || (
            ledger.completedNoOpVerifyCount > 0
                && (!semanticSignatures.isEmpty && (steps == ledger.lastBatchSteps || semanticSignatures == ledger.lastSemanticBatch))
        )

        let trip = repeatsKnownDeadAction
            || (steps == ledger.lastBatchSteps && ledger.consecutiveNoEffectRepeats >= 2)
            || closedLoopRepeatingDeadBatch
            || recentIdenticalCount >= 2
            || recentSemanticCount >= 2
        return (trip, closedLoopRepeatingDeadBatch)
    }

    /// Resets intra-task loop/dead-action memory when an `observe` / `AUTO_REARM` window witnessed a genuine
    /// multi-frame dynamic transition (e.g. a full shuffle round settling back onto identical slot coordinates `#20`),
    /// preventing legitimate consecutive selections of the same slot from tripping `forbiddenDeadActions` or `LOOP_GUARD`.
    public mutating func resetLoopHistoryForNewObservedCycle() {
        ledger.consecutiveNoEffectRepeats = 0
        ledger.forbiddenDeadActions.removeAll()
        ledger.forbiddenDeadSignatures.removeAll()
        ledger.recentExecutedBatches.removeAll()
        ledger.recentSemanticBatches.removeAll()
        ledger.lastBatchSteps = []
        ledger.lastSemanticBatch = []
    }

    public mutating func recordExecutedBatch(
        steps: [AgentStep],
        semanticSignatures: [String],
        hadMaterialVisualChange: Bool?,
        deadSummaries: [String]? = nil
    ) -> Bool {
        let isReadOnlyOnly = !steps.isEmpty && steps.allSatisfy(\.isReadOnlyObservationTool)
        if !isReadOnlyOnly, let changed = hadMaterialVisualChange, !steps.isEmpty {
            if !changed {
                let deadSummary = (deadSummaries ?? steps.map(\.summary)).joined(separator: " -> ")
                if !deadSummary.isEmpty && !ledger.forbiddenDeadActions.contains(deadSummary) {
                    ledger.forbiddenDeadActions.append(deadSummary)
                    if ledger.forbiddenDeadActions.count > 4 {
                        ledger.forbiddenDeadActions.removeFirst(ledger.forbiddenDeadActions.count - 4)
                    }
                }
                for sig in semanticSignatures where !sig.isEmpty {
                    ledger.forbiddenDeadSignatures.insert(sig)
                }
                if steps == ledger.lastBatchSteps || (!semanticSignatures.isEmpty && semanticSignatures == ledger.lastSemanticBatch) {
                    ledger.consecutiveNoEffectRepeats += 1
                } else {
                    ledger.consecutiveNoEffectRepeats = 1
                }
            } else {
                ledger.consecutiveNoEffectRepeats = 0
                ledger.forbiddenDeadActions.removeAll()
                ledger.forbiddenDeadSignatures.removeAll()
            }
        }

        var priorMatch = false
        if !steps.isEmpty {
            priorMatch = ledger.recentExecutedBatches.suffix(4).contains(steps)
                || (!semanticSignatures.isEmpty && ledger.recentSemanticBatches.suffix(5).contains(semanticSignatures))
            ledger.recentExecutedBatches.append(steps)
            if ledger.recentExecutedBatches.count > 8 {
                ledger.recentExecutedBatches.removeFirst(ledger.recentExecutedBatches.count - 8)
            }
            if !semanticSignatures.isEmpty {
                ledger.recentSemanticBatches.append(semanticSignatures)
                if ledger.recentSemanticBatches.count > 10 {
                    ledger.recentSemanticBatches.removeFirst(ledger.recentSemanticBatches.count - 10)
                }
            }
        }
        ledger.lastBatchSteps = steps
        ledger.lastSemanticBatch = semanticSignatures
        return priorMatch
    }

    public mutating func recordClosedLoopVerification(
        steps: [AgentStep],
        semanticSignatures: [String],
        regime: LumaSignature.FeedbackRegime,
        deadSummaries: [String]? = nil
    ) {
        let isReadOnlyOnly = !steps.isEmpty && steps.allSatisfy(\.isReadOnlyObservationTool)
        guard !isReadOnlyOnly else { return }
        ledger.completedNoOpVerifyCount += 1
        if regime == .none {
            ledger.consecutiveNoEffectRepeats += 1
            let deadSummary = (deadSummaries ?? steps.map(\.summary)).joined(separator: " -> ")
            if !deadSummary.isEmpty && !ledger.forbiddenDeadActions.contains(deadSummary) {
                ledger.forbiddenDeadActions.append(deadSummary)
                if ledger.forbiddenDeadActions.count > 4 {
                    ledger.forbiddenDeadActions.removeFirst(ledger.forbiddenDeadActions.count - 4)
                }
            }
            for sig in semanticSignatures where !sig.isEmpty {
                ledger.forbiddenDeadSignatures.insert(sig)
            }
        }
        _ = recordExecutedBatch(steps: steps, semanticSignatures: semanticSignatures, hadMaterialVisualChange: nil)
    }

    /// Unified terminal exit funnel:
    /// - On `.completed`: closes `TaskThread` (`markCompletedAndClose()`).
    /// - On `.needsUser`: keeps `TaskThread` open and records the assistant's clarification question (`recordAssistantClarificationQuestion`).
    /// - Always drains FIFO `queuedFollowUps` atomically before returning to `.idle`.
    public mutating func popQueuedFollowUpOrBecomeIdle(
        terminalStatus: PlanStatus?,
        assistantNarration: String = "",
        executedSteps: [AgentStep] = [],
        semanticSignatures: [String] = []
    ) -> QueuedUtterance? {
        if !executedSteps.isEmpty {
            ledger.lastBatchSteps = executedSteps
            ledger.lastSemanticBatch = semanticSignatures
        }
        switch terminalStatus {
        case .completed:
            ledger.lastTurnCompletedGoal = true
            ledger.consecutiveNoEffectRepeats = 0
            ledger.thread.markCompletedAndClose()
        case .needsUser:
            ledger.lastTurnCompletedGoal = false
            ledger.consecutiveNoEffectRepeats = 0
            ledger.thread.recordAssistantClarificationQuestion(assistantNarration)
        default:
            break
        }
        if !ledger.queuedFollowUps.isEmpty {
            let next = ledger.queuedFollowUps.removeFirst()
            phase = .idle
            return next
        }
        phase = .idle
        return nil
    }
}
