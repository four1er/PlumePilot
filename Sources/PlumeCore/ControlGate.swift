import Foundation

/// Magic value written to `CGEventField.eventSourceUserData` on every synthetic event
/// posted by our Actuator so `InputArbiter` never mistakes our own actions for user takeover.
public let SkydiveSyntheticEventTag: Int64 = 0x534B_5944

/// Lock-based non-blocking execution gate with monotonic epoch revocation watermark:
/// 1. Supports concurrent scoped tickets (e.g. foreground turn vs co-speech prefix) without single-slot ticket clobbering.
/// 2. `interrupt()` advances `revokedThroughEpoch` to `currentEpoch`, atomically invalidating 100% of outstanding tickets in 0ms.
/// 3. `setFrozen(true)` / `setFrozen(false)` holds and resumes OS event dispatch cleanly across transient noise.
public final class ActionGate: @unchecked Sendable {
    public struct Ticket: Equatable, Sendable {
        public let epoch: UInt64
        fileprivate let token: UUID
    }

    private let lock = NSLock()
    private var currentEpoch: UInt64 = 0
    private var revokedThroughEpoch: UInt64 = 0
    private var validTokens: Set<UUID> = []
    private var frozen = false
    private var lastSubmittedAt: ContinuousClock.Instant?

    public init() {}

    public var epoch: UInt64 {
        lock.withLock { currentEpoch }
    }

    public var isFrozen: Bool {
        lock.withLock { frozen }
    }

    /// Issues a fresh scoped ticket. Pass `invalidatePrior: true` (the default for foreground turns) to supersede older foreground tickets,
    /// or `invalidatePrior: false` for auxiliary scoped work that must still obey `interrupt()`.
    public func issue(invalidatePrior: Bool = true) -> Ticket {
        lock.withLock {
            if invalidatePrior {
                revokedThroughEpoch = currentEpoch
                validTokens.removeAll(keepingCapacity: true)
            }
            currentEpoch &+= 1
            let token = UUID()
            validTokens.insert(token)
            let ticket = Ticket(epoch: currentEpoch, token: token)
            frozen = false
            lastSubmittedAt = nil
            return ticket
        }
    }

    /// Synchronously revokes a single specific ticket without disturbing newer turns.
    public func revoke(_ ticket: Ticket) {
        lock.withLock {
            _ = validTokens.remove(ticket.token)
        }
    }

    /// Stage 1 of Two-Stage Barge-In: synchronously freezes or unfreezes local OS event dispatch.
    public func setFrozen(_ value: Bool) {
        lock.withLock {
            frozen = value
        }
    }

    /// Stage 2 of Two-Stage Barge-In / Physical Takeover / Double-Esc: atomically revokes ALL outstanding tickets.
    @discardableResult
    public func interrupt() -> UInt64 {
        lock.withLock {
            currentEpoch &+= 1
            revokedThroughEpoch = currentEpoch
            validTokens.removeAll(keepingCapacity: true)
            frozen = false
            lastSubmittedAt = nil
            return currentEpoch
        }
    }

    private func isTicketLiveLocked(_ ticket: Ticket) -> Bool {
        ticket.epoch > revokedThroughEpoch && validTokens.contains(ticket.token)
    }

    public func isValid(_ ticket: Ticket) -> Bool {
        lock.withLock { isTicketLiveLocked(ticket) }
    }

    /// Waits while frozen before dispatching an OS event; returns `false` immediately if `ticket` is revoked or cancelled.
    public func awaitReady(_ ticket: Ticket, maxFreezeWaitMs: Int = 450) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(maxFreezeWaitMs))
        while !Task.isCancelled {
            let state: (valid: Bool, frozen: Bool) = lock.withLock {
                (isTicketLiveLocked(ticket), frozen)
            }
            if !state.valid { return false }
            if !state.frozen { return true }
            if ContinuousClock.now >= deadline {
                return lock.withLock {
                    guard isTicketLiveLocked(ticket) else { return false }
                    frozen = false
                    return true
                }
            }
            try? await Task.sleep(for: .milliseconds(18))
        }
        return false
    }

    /// Synchronously verifies and records an OS write step under an active, unfrozen ticket.
    public func admitStep(_ ticket: Ticket, condition: Bool = true) -> Bool {
        lock.withLock {
            guard condition, !frozen, isTicketLiveLocked(ticket) else { return false }
            lastSubmittedAt = .now
            return true
        }
    }

    public func lastWriteTime(for ticket: Ticket) -> ContinuousClock.Instant? {
        lock.withLock { isTicketLiveLocked(ticket) ? lastSubmittedAt : nil }
    }
}

/// Thread-safe single-slot holder that always keeps the newest item under backpressure.
public final class Latest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var item: Value?
    private var closed = false

    public init(_ initial: Value? = nil) {
        self.item = initial
    }

    public func replace(_ value: Value) {
        lock.withLock {
            if !closed { item = value }
        }
    }

    public func load() -> Value? {
        lock.withLock { item }
    }

    public func take() -> Value? {
        lock.withLock {
            let v = item
            item = nil
            return v
        }
    }

    public func close() {
        lock.withLock {
            closed = true
            item = nil
        }
    }
}

/// Adaptive speech onset and endpoint detector with Two-Stage Barge-In, Continuation Stitching, and Filler Filtering.
public struct VoiceBoundary: Sendable {
    public enum Edge: Equatable, Sendable { case onset, end }
    public enum Reason: String, Equatable, Sendable { case quiet, stable, background }

    private var floor = 0.0025
    private var attack = 0.0
    private var quiet = 0.0
    private var duration = 0.0
    private var recent: [(level: Double, elapsed: Double)] = []
    private var total = 0.0

    public private(set) var speaking = false
    public private(set) var currentDuration = 0.0
    public private(set) var activeSpeechSeconds = 0.0
    public private(set) var quietSeconds = 0.0
    public private(set) var reason: Reason?

    public init() {}

    public mutating func input(
        rms: Double,
        seconds: Double,
        stableFor: Double? = nil,
        quietThreshold: Double = 0.68
    ) -> Edge? {
        guard seconds > 0, seconds.isFinite, rms.isFinite else { return nil }
        if !speaking {
            let loud = rms > max(0.012, floor * 2.6)
            if !loud {
                floor += (rms - floor) * min(1, seconds * 2)
            }
            attack = loud ? attack + seconds : 0
            guard attack >= 0.045 else { return nil }
            reason = nil
            quiet = 0
            quietSeconds = 0
            speaking = true
            duration = attack
            currentDuration = attack
            activeSpeechSeconds = attack
            recent.removeAll(keepingCapacity: true)
            total = 0
            return .onset
        }

        duration += seconds
        currentDuration = duration
        total += seconds
        recent.append((rms, seconds))
        while (total > 1.2 && recent.count > 1) || recent.count > 128 {
            total -= recent.removeFirst().elapsed
        }
        let sorted = recent.map(\.level).sorted()
        let lower = sorted[sorted.count / 4]
        let upper = sorted[sorted.count * 3 / 4]
        let stationary = total >= 0.85 && upper < max(0.008, lower * 1.45)
        let threshold = max(0.009, floor * 1.65)
        if rms >= threshold {
            quiet = 0
            quietSeconds = 0
            activeSpeechSeconds += seconds
        } else {
            quiet += seconds
            quietSeconds = quiet
        }

        let effectiveQuietLimit = max(0.28, min(1.2, quietThreshold))
        if quiet >= effectiveQuietLimit {
            reason = .quiet
        } else if let stableFor, stableFor >= (stationary ? 0.95 : 1.55) {
            reason = .stable
        } else if stableFor == nil && duration >= 2.8 && stationary {
            reason = .background
        } else {
            return nil
        }

        floor = max(0.0005, sorted[sorted.count / 2])
        speaking = false
        quietSeconds = 0
        attack = 0
        return .end
    }

    // MARK: - Pure Signal & Decoder-Convergence Speech Policies (Zero Hardcoded Word Tables)

    /// Produces a punctuation-free, whitespace-free, format-stripped canonical key so minor punctuation variance
    /// (`"往下滑"` vs `"往下滑。"`) deduplicates N-best candidates and matches speculative preflight keys cleanly.
    public static func canonicalIntentKey(_ transcript: String) -> String {
        let stripSet = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(CharacterSet(charactersIn: "。，、！？；：“”‘’（）()【】[]·…—-"))
        var scalars = String.UnicodeScalarView()
        for s in transcript.lowercased().unicodeScalars {
            let cat = s.properties.generalCategory
            if stripSet.contains(s) || cat == .format || cat == .control {
                continue
            }
            scalars.append(s)
        }
        return String(scalars)
    }

    /// Returns `true` when the on-device neural speech decoder emitted terminal sentence-ending punctuation
    /// (`。`, `？`, `！`, `.`, `?`, `!`), signaling prosodic + language-model clause closure.
    public static func hasTerminalSentencePunctuation(_ transcript: String) -> Bool {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        let terminalSet: Set<Character> = ["。", "？", "！", ".", "?", "!"]
        return terminalSet.contains(last)
    }

    /// Pure Neuro-Prosodic & Decoder-Convergence End-of-Turn Policy (zero lexical or grammar word lists):
    /// Jointly combines:
    /// 1. `neuralSpeechEnded` (Apple Neural Engine `SpeechDetector` vocalization offset),
    /// 2. `volatileConverged` / `decoderFinalized` (`SpeechAnalyzer` volatile token range convergence),
    /// 3. `hasTerminalSentencePunctuation` (on-device Transformer LM end-of-sentence punctuation prediction),
    /// 4. `stableFor` (decoded token stream invariance duration).
    public static func recommendedQuietEndpointSeconds(
        forPartial partial: String,
        stableFor: Double?,
        activeSpeechSeconds: Double = 0,
        decoderFinalized: Bool = false,
        neuralSpeechEnded: Bool = false,
        volatileConverged: Bool = false,
        fullDuplex: Bool = false
    ) -> Double {
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasTerminalPunct = hasTerminalSentencePunctuation(trimmed)
        let tokenStabilized = (stableFor ?? 0) >= 0.14
        let quietTokenSettled = (stableFor ?? 0) >= 0.22

        if !fullDuplex {
            if trimmed.isEmpty {
                return 0.72
            }
            // Neural VAD confirmed vocalization offset AND neural decoder converged its volatile tail (or stabilized token stream),
            // OR full-accuracy Transformer LM predicted sentence-ending punctuation (`.` / `。` / `?` / `!`)
            if (neuralSpeechEnded && (volatileConverged || decoderFinalized || tokenStabilized))
                || (hasTerminalPunct && (volatileConverged || decoderFinalized || tokenStabilized))
            {
                return 0.42
            }
            // Neither neural VAD offset nor decoder finality / sentence punctuation has settled (mid-utterance thinking/breath pause,
            // e.g. `"然后帮我写一个 ... 圣诞树"`): preserve >=780ms–840ms breathing room so clauses are never chopped in half!
            if !neuralSpeechEnded && !volatileConverged && !decoderFinalized && !hasTerminalPunct {
                return quietTokenSettled ? 0.78 : 0.84
            }
            return 0.62
        }

        if trimmed.isEmpty {
            if activeSpeechSeconds >= 0.14 && activeSpeechSeconds <= 0.85 {
                return 0.40
            }
            return 0.68
        }
        if (neuralSpeechEnded && (volatileConverged || tokenStabilized)) || (decoderFinalized && hasTerminalPunct) {
            return 0.36
        }
        if !volatileConverged && !decoderFinalized && !hasTerminalPunct && !tokenStabilized {
            return 0.64
        }
        if (stableFor ?? 0) >= 0.11 || decoderFinalized || volatileConverged {
            return 0.40
        }
        return 0.46
    }

    /// Pure signal gate for Read-Only Speculative Preflight behind a Strict Commit Barrier:
    /// - Strictly isolated to Experimental `fullDuplex` mode (`fullDuplex == true`) so the default Non-Full-Duplex Steady Baseline
    ///    NEVER fires mid-utterance speculative HTTP streams or suffers `SPEC_CANCEL` connection-pool head-of-line blocking!
    /// - In `fullDuplex` mode: triggers at a `>=180ms` micro-pause once tokens stabilize (`>=100ms`) and `volatileConverged` or terminal punctuation settles.
    public static func shouldTriggerSpeculativePreflight(
        partial: String,
        quietSeconds: Double,
        stableSeconds: Double?,
        volatileConverged: Bool = true,
        neuralSpeechEnded: Bool = false,
        fullDuplex: Bool = true
    ) -> Bool {
        guard fullDuplex else { return false }
        guard quietSeconds >= 0.18 else { return false }
        if let stableSeconds {
            guard stableSeconds >= 0.10 else { return false }
        }
        guard canonicalIntentKey(partial).count >= 2 else { return false }
        return volatileConverged || neuralSpeechEnded || hasTerminalSentencePunctuation(partial) || (stableSeconds ?? 0) >= 0.16
    }

    /// Prosodic clause-boundary splitter driven purely by neural speech-decoder clause punctuation (`，`, `,`, `。`, `；`, `;`)
    /// without hardcoded discourse marker word tables.
    public static func extractCompletedCoSpeechClause(_ transcript: String) -> (prefixClause: String, remainder: String)? {
        let clausePunctuation: Set<Character> = ["，", ",", "。", "；", ";"]
        for idx in transcript.indices where clausePunctuation.contains(transcript[idx]) {
            let prefix = String(transcript[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard canonicalIntentKey(prefix).count >= 4 else { continue }
            let remainder = String(transcript[transcript.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard canonicalIntentKey(remainder).count >= 3 else { continue }
            return (prefix, remainder)
        }
        return nil
    }

    /// Deduplicates raw acoustic N-best beam hypotheses against `primary` using `canonicalIntentKey`
    /// so trivial punctuation variance is collapsed and only genuinely distinct lexical alternatives (`<= maxCount`) remain.
    public static func deduplicateDistinctAlternatives(
        primary: String,
        candidates: [String],
        maxCount: Int = 3
    ) -> [String] {
        let primaryKey = canonicalIntentKey(primary)
        guard !primaryKey.isEmpty, !candidates.isEmpty, maxCount > 0 else { return [] }
        var seen: Set<String> = [primaryKey]
        var distinct: [String] = []
        distinct.reserveCapacity(maxCount)

        for raw in candidates where distinct.count < maxCount {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = canonicalIntentKey(trimmed)
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            distinct.append(trimmed)
        }
        return distinct
    }

    /// Deduplicates dynamic live OS scene vocabulary extracted from `UIContextSnapshot` (`<= maxTerms`, zero hardcoded phrase lists).
    public static func buildContextualVocabulary(sceneTerms: [String], maxTerms: Int = 56) -> [String] {
        var seen = Set<String>()
        var merged: [String] = []
        merged.reserveCapacity(min(maxTerms, sceneTerms.count))
        for term in sceneTerms where merged.count < maxTerms {
            let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            merged.append(clean)
        }
        return merged
    }

    /// Word/phrase span flagged with low on-device acoustic confidence (`0.0 <= confidence < threshold`)
    /// via Apple `SpeechAttributes.transcriptionConfidence`, enabling 0ms cross-modal disambiguation without mutating high-confidence words.
    public struct LowConfidenceSpan: Equatable, Sendable {
        public let token: String
        public let confidence: Double
        public let alternatives: [String]

        public init(token: String, confidence: Double, alternatives: [String] = []) {
            self.token = token
            self.confidence = confidence
            self.alternatives = alternatives
        }

        public var compactBadge: String {
            if alternatives.isEmpty {
                return String(format: "\"%@\"(%.2f)", token, confidence)
            }
            let quoted = alternatives.prefix(3).map { "\"\($0)\"" }.joined(separator: ",")
            return String(format: "\"%@\"(%.2f, alts:[%@])", token, confidence, quoted)
        }
    }

    /// Filters raw `(token, confidence)` runs from an `AttributedString` into concise low-confidence lexical spans (`< threshold`).
    public static func extractLowConfidenceSpans(
        from runs: [(token: String, confidence: Double?)],
        threshold: Double = 0.68,
        maxCount: Int = 4
    ) -> [LowConfidenceSpan] {
        let stripSet = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(CharacterSet(charactersIn: "。，、！？；：“”‘’（）()【】[]·…—-"))
        var candidates: [LowConfidenceSpan] = []
        for (rawToken, maybeConf) in runs {
            guard let conf = maybeConf, conf.isFinite, conf >= 0.0, conf < threshold else { continue }
            let cleaned = rawToken.trimmingCharacters(in: stripSet)
            guard !cleaned.isEmpty else { continue }
            candidates.append(LowConfidenceSpan(token: cleaned, confidence: conf))
        }
        guard !candidates.isEmpty else { return [] }
        candidates.sort { $0.confidence < $1.confidence }
        var seen = Set<String>()
        var result: [LowConfidenceSpan] = []
        for item in candidates where result.count < maxCount {
            let key = item.token.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(item)
        }
        return result
    }

    /// Time-axis (`CMTimeRange` seconds) segment assembler for `SpeechAnalyzer` (`SpeechTranscriber` / `DictationTranscriber`):
    /// - Replaces any existing segment whose audio time interval substantially overlaps `[startSeconds .. endSeconds]`
    ///   (preventing `S + S` duplication when acoustic finalization and punctuation post-processing emit multiple `isFinal` results for the same audio span).
    /// - Preserves and concatenates strictly non-overlapping sequential time intervals `[0 .. T1]` + `[T1 .. T2]` in chronological order.
    public struct TimeIndexedTranscriptAssembler: Sendable {
        public struct Segment: Equatable, Sendable {
            public let startSeconds: Double
            public let endSeconds: Double
            public let text: String
            public let alternatives: [String]
            public let lowConfidenceSpans: [LowConfidenceSpan]
            public let isFinal: Bool

            public init(
                startSeconds: Double,
                endSeconds: Double,
                text: String,
                alternatives: [String] = [],
                lowConfidenceSpans: [LowConfidenceSpan] = [],
                isFinal: Bool
            ) {
                let safeStart = startSeconds.isFinite ? max(0.0, startSeconds) : 0.0
                let safeEnd = endSeconds.isFinite ? max(safeStart + 0.01, endSeconds) : (safeStart + 0.01)
                self.startSeconds = safeStart
                self.endSeconds = safeEnd
                self.text = text
                self.alternatives = alternatives
                self.lowConfidenceSpans = lowConfidenceSpans
                self.isFinal = isFinal
            }
        }

        public private(set) var segments: [Segment] = []

        public init() {}

        private static func intervalsOverlapSubstantially(_ a: Segment, _ b: Segment) -> Bool {
            if abs(a.startSeconds - b.startSeconds) < 0.08 {
                return true
            }
            let overlap = max(0.0, min(a.endSeconds, b.endSeconds) - max(a.startSeconds, b.startSeconds))
            if overlap > 0.12 {
                return true
            }
            let minDur = max(0.001, min(a.endSeconds - a.startSeconds, b.endSeconds - b.startSeconds))
            return (overlap / minDur) >= 0.25
        }

        @discardableResult
        public mutating func upsert(
            startSeconds: Double,
            endSeconds: Double,
            text: String,
            alternatives: [String] = [],
            lowConfidenceSpans: [LowConfidenceSpan] = [],
            isFinal: Bool
        ) -> (fullText: String, alternatives: [String], lowConfidenceSpans: [LowConfidenceSpan], latestIsFinal: Bool) {
            let incoming = Segment(
                startSeconds: startSeconds,
                endSeconds: endSeconds,
                text: text,
                alternatives: alternatives,
                lowConfidenceSpans: lowConfidenceSpans,
                isFinal: isFinal
            )
            segments.removeAll { existing in
                Self.intervalsOverlapSubstantially(existing, incoming)
            }
            if !incoming.text.isEmpty || segments.isEmpty {
                segments.append(incoming)
                segments.sort { $0.startSeconds < $1.startSeconds }
            }

            let fullText = segments.map(\.text).joined()

            // Rank-Stratified & Content-Prioritized N-Best Projection:
            // 1. Pre-deduplicate each segment's distinct local lexical alternatives against `segment.text`
            //    so punctuation-only duplicates never consume rank slots.
            // 2. Order multi-alternative segments with multi-char content spans (`>= 2` canonical chars) ahead of
            //    1-char trailing particles, breaking ties by lowest acoustic confidence.
            // 3. Interleave ROUND-ROBIN across segments (`rank = 0`, then `rank = 1`, ...) up to `maxCount = 5`
            //    so homophones of a single 1-char particle (`"页" -> "也"/"业"`, `"给" -> "的"/"蝶"/"碟"`) can NEVER
            //    monopolize all slots and evict content-word candidates (`"表现" -> "标签"`, `"tes" -> "test"`).
            var perSegmentDistinctAlts: [[String]] = []
            perSegmentDistinctAlts.reserveCapacity(segments.count)
            for seg in segments {
                let segKey = VoiceBoundary.canonicalIntentKey(seg.text)
                var seenLocal: Set<String> = segKey.isEmpty ? [] : [segKey]
                var localDistinct: [String] = []
                for rawAlt in seg.alternatives.prefix(6) where localDistinct.count < 4 {
                    let altKey = VoiceBoundary.canonicalIntentKey(rawAlt)
                    guard !altKey.isEmpty, !seenLocal.contains(altKey) else { continue }
                    seenLocal.insert(altKey)
                    localDistinct.append(rawAlt)
                }
                perSegmentDistinctAlts.append(localDistinct)
            }

            let orderedAltSegmentIndices = segments.indices
                .filter { !perSegmentDistinctAlts[$0].isEmpty }
                .sorted { lhs, rhs in
                    let lhsMultiChar = VoiceBoundary.canonicalIntentKey(segments[lhs].text).count >= 2
                    let rhsMultiChar = VoiceBoundary.canonicalIntentKey(segments[rhs].text).count >= 2
                    if lhsMultiChar != rhsMultiChar {
                        return lhsMultiChar && !rhsMultiChar
                    }
                    let lhsMinConf = segments[lhs].lowConfidenceSpans.map(\.confidence).min() ?? 1.0
                    let rhsMinConf = segments[rhs].lowConfidenceSpans.map(\.confidence).min() ?? 1.0
                    if abs(lhsMinConf - rhsMinConf) > 0.001 {
                        return lhsMinConf < rhsMinConf
                    }
                    return lhs > rhs
                }

            var candidateFulls: [String] = []
            let maxRank = orderedAltSegmentIndices.map { perSegmentDistinctAlts[$0].count }.max() ?? 0
            if maxRank > 0 {
                for rank in 0..<maxRank {
                    for segIdx in orderedAltSegmentIndices {
                        guard rank < perSegmentDistinctAlts[segIdx].count else { continue }
                        let prefix = segments[..<segIdx].map(\.text).joined()
                        let suffix = segments[(segIdx + 1)...].map(\.text).joined()
                        candidateFulls.append(prefix + perSegmentDistinctAlts[segIdx][rank] + suffix)
                    }
                }
            }
            let dedupedAlts = VoiceBoundary.deduplicateDistinctAlternatives(
                primary: fullText,
                candidates: candidateFulls,
                maxCount: 5
            )

            var allLowConf: [LowConfidenceSpan] = []
            for (segIdx, seg) in segments.enumerated() {
                let localAlts: [String] = VoiceBoundary.canonicalIntentKey(seg.text).count <= 8
                    ? perSegmentDistinctAlts[segIdx].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    : []
                for span in seg.lowConfidenceSpans {
                    let enrichedAlts = span.alternatives.isEmpty ? localAlts : span.alternatives
                    allLowConf.append(
                        LowConfidenceSpan(
                            token: span.token,
                            confidence: span.confidence,
                            alternatives: enrichedAlts
                        )
                    )
                }
            }
            allLowConf.sort { $0.confidence < $1.confidence }
            var seenTokens = Set<String>()
            var mergedLowConf: [LowConfidenceSpan] = []
            for item in allLowConf where mergedLowConf.count < 4 {
                let key = item.token.lowercased()
                if !seenTokens.contains(key) {
                    seenTokens.insert(key)
                    mergedLowConf.append(item)
                }
            }

            let latestFinal = segments.last?.isFinal ?? isFinal
            return (fullText, dedupedAlts, mergedLowConf, latestFinal)
        }
    }
}
