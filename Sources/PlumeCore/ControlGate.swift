import Foundation

/// Magic value written to `CGEventField.eventSourceUserData` on every synthetic event
/// posted by our Actuator so `InputArbiter` never mistakes our own actions for user takeover.
public let SkydiveSyntheticEventTag: Int64 = 0x534B_5944

/// Lock-based non-blocking execution gate supporting Two-Stage Barge-In:
/// 1. `setFrozen(true)` on speech onset (~45ms) immediately holds pending OS writes without destroying in-flight model turns.
/// 2. `interrupt()` on confirmed human speech (decoded ASR text), double-Esc, or mouse takeover revokes the active ticket.
/// 3. `setFrozen(false)` on transient tap/cough noise resumes execution seamlessly.
public final class ActionGate: @unchecked Sendable {
    public struct Ticket: Equatable, Sendable {
        public let epoch: UInt64
        fileprivate let token: UUID
    }

    private let lock = NSLock()
    private var currentEpoch: UInt64 = 0
    private var activeTicket: Ticket?
    private var frozen = false
    private var lastSubmittedAt: ContinuousClock.Instant?

    public init() {}

    public var epoch: UInt64 {
        lock.withLock { currentEpoch }
    }

    public var isFrozen: Bool {
        lock.withLock { frozen }
    }

    /// Issues a fresh ticket for a new turn, clearing any prior freeze and invalidating earlier tickets.
    public func issue() -> Ticket {
        lock.withLock {
            currentEpoch &+= 1
            let ticket = Ticket(epoch: currentEpoch, token: UUID())
            activeTicket = ticket
            frozen = false
            lastSubmittedAt = nil
            return ticket
        }
    }

    /// Stage 1 of Two-Stage Barge-In: synchronously freezes or unfreezes local OS event dispatch.
    public func setFrozen(_ value: Bool) {
        lock.withLock {
            frozen = value
        }
    }

    /// Stage 2 of Two-Stage Barge-In / Emergency Stop: revokes all outstanding tickets immediately.
    @discardableResult
    public func interrupt() -> UInt64 {
        lock.withLock {
            currentEpoch &+= 1
            activeTicket = nil
            frozen = false
            lastSubmittedAt = nil
            return currentEpoch
        }
    }

    public func isValid(_ ticket: Ticket) -> Bool {
        lock.withLock { activeTicket == ticket }
    }

    /// Waits while frozen (e.g., during the onset speech-verification window) before dispatching an OS event.
    /// - If confirmed speech (`interrupt()`) revokes the ticket, immediately returns `false`.
    /// - If unconfirmed ambient noise stays frozen past `maxFreezeWaitMs` without any recognized words revoking the ticket,
    ///   automatically unfreezes and returns `true` so background noise never kills an active turn!
    public func awaitReady(_ ticket: Ticket, maxFreezeWaitMs: Int = 450) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(maxFreezeWaitMs))
        while !Task.isCancelled {
            let state: (valid: Bool, frozen: Bool) = lock.withLock {
                (activeTicket == ticket, frozen)
            }
            if !state.valid { return false }
            if !state.frozen { return true }
            if ContinuousClock.now >= deadline {
                return lock.withLock {
                    guard activeTicket == ticket else { return false }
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
            guard condition, !frozen, activeTicket == ticket else { return false }
            lastSubmittedAt = .now
            return true
        }
    }

    public func lastWriteTime(for ticket: Ticket) -> ContinuousClock.Instant? {
        lock.withLock { activeTicket == ticket ? lastSubmittedAt : nil }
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
    public private(set) var reason: Reason?

    public init() {}

    public mutating func input(rms: Double, seconds: Double, stableFor: Double? = nil) -> Edge? {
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
            activeSpeechSeconds += seconds
        } else {
            quiet += seconds
        }

        if quiet >= 0.68 {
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
        attack = 0
        return .end
    }

    /// Stitches a trailing short suffix spoken right after a mid-sentence pause (e.g., mixed Chinese + English `"打开 main"` + `"py"`),
    /// preventing a 500-700ms code-switching pause from wiping out the first half of the user's instruction.
    public static func shouldStitchContinuation(
        previous: String,
        continuation: String,
        gapSeconds: Double
    ) -> String? {
        guard gapSeconds >= 0, gapSeconds <= 1.8 else { return nil }
        let prevTrimmed = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let contTrimmed = continuation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prevTrimmed.isEmpty, !contTrimmed.isEmpty else { return nil }
        if isImmediateStopCommand(contTrimmed) || isImmediateConfirmCommand(contTrimmed) || isNonInstructionalFiller(contTrimmed) {
            return nil
        }

        let cleanCont = cleanCommand(contTrimmed)
        guard !cleanCont.isEmpty else { return nil }

        let prevCore = prevTrimmed.trimmingCharacters(in: CharacterSet(charactersIn: "。，、！？.,!? "))
        guard !prevCore.isEmpty else { return nil }

        let incompleteEndings = [
            "打开", "点击", "输入", "搜索", "运行", "执行", "查看", "切到", "切换到", "新建", "创建", "修改", "删除",
            "点", "的", "在", "把", "给", "和", "跟", "到", "里", "中",
            "open", "click", "type", "run", "in", "on", "to", "for", "with", "dot",
        ]
        let prevLower = prevCore.lowercased()
        let prevLooksIncomplete = incompleteEndings.contains { prevLower.hasSuffix($0) }
        let contIsShortSuffix = cleanCont.count <= 7

        guard prevLooksIncomplete || contIsShortSuffix else { return nil }

        if cleanCont.hasPrefix(".") || contTrimmed.hasPrefix(".") {
            return prevCore + contTrimmed
        }
        let prevEndsASCII = prevCore.unicodeScalars.last.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) } ?? false
        let contStartsASCII = contTrimmed.unicodeScalars.first.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) } ?? false
        let joiner = (prevEndsASCII && contStartsASCII) ? " " : ""
        return prevCore + joiner + contTrimmed
    }

    private static func cleanCommand(_ transcript: String) -> String {
        let punctuation = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(CharacterSet(charactersIn: "。，！？、·…"))
        return transcript.trimmingCharacters(in: punctuation).lowercased()
    }

    /// Detects pure emergency stop commands so we never wait on a cloud round-trip to halt.
    public static func isImmediateStopCommand(_ transcript: String) -> Bool {
        let normalized = cleanCommand(transcript)
        let stopPhrases: Set<String> = [
            "停", "停止", "停下", "停一下", "别动", "先别动", "取消", "算了", "不要点", "别点",
            "stop", "halt", "cancel", "abort", "wait stop",
        ]
        return stopPhrases.contains(normalized)
    }

    /// Detects pure approval commands when a high-stakes guardrail prompt is awaiting user confirmation.
    public static func isImmediateConfirmCommand(_ transcript: String) -> Bool {
        let normalized = cleanCommand(transcript)
        let confirmPhrases: Set<String> = [
            "确认", "确认操作", "确认执行", "确定", "执行", "继续", "可以", "好的", "没问题", "点吧", "发吧",
            "confirm", "yes", "proceed", "approve", "do it", "go ahead",
        ]
        return confirmPhrases.contains(normalized)
    }

    /// Detects pure non-instructional vocal fillers / sighs (e.g., "啊", "呃", "嗯", "uh", "um")
    /// so unintentional sighs never overwrite the active goal or reset loop-breaker state.
    public static func isNonInstructionalFiller(_ transcript: String) -> Bool {
        let normalized = cleanCommand(transcript)
        let fillers: Set<String> = [
            "啊", "呃", "嗯", "哦", "噢", "唉", "额", "唔", "呀", "哈", "唔嗯", "呃呃", "啊啊",
            "uh", "um", "ah", "oh", "er", "hmm", "hm", "mm",
        ]
        return fillers.contains(normalized)
    }
}
