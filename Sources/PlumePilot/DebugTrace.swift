import AppKit
import Foundation
import PlumeCore

enum TurnOutcome: Equatable, Sendable {
    case running(stage: String)
    case completed(status: String)
    case awaitingConfirmation(reason: String)
    case interrupted(reason: String)
    case failed(error: String)

    var label: String {
        switch self {
        case .running(let stage): "进行中 · \(stage)"
        case .completed(let status): "完成 (\(status))"
        case .awaitingConfirmation: "等待安全确认"
        case .interrupted: "已打断"
        case .failed: "失败"
        }
    }
}

struct StepTrace: Identifiable, Equatable, Sendable {
    let id = UUID()
    let index: Int
    let summary: String
    let safetyDecision: String
    var durationMs: Double?
    var result: String
}

struct DebugEventEntry: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    let relativeMs: Double
    let category: String
    let detail: String
}

struct TurnTrace: Identifiable, Sendable {
    let id: UUID
    let turnNumber: Int
    let startedAt: Date
    let trigger: String
    let userText: String
    let provider: String
    let model: String
    var effort: String
    var isIncremental: Bool

    // Full-pipeline stage latencies (milliseconds)
    var speechDurationMs: Double?
    var endpointToFinalMs: Double?
    var frameCaptureEncodeMs: Double = 0
    var axSnapshotMs: Double = 0
    var axElementCount: Int = 0
    var axPrewarmed: Bool = false
    var promptBuildMs: Double = 0
    var ttftMs: Double?
    var streamGenerationMs: Double?
    var modelTotalMs: Double?
    var parseMs: Double?
    var actuationTotalMs: Double = 0
    var postActionWaitMs: Double = 0
    var totalWallMs: Double = 0

    // Exact Model Input
    var systemInstruction: String = ""
    var turnPrompt: String = ""
    var jsonSchema: String = ""
    var currentFrameJPEG: Data?
    var currentFrameInfo: String = "无画面"
    var referenceFrameJPEG: Data?
    var referenceFrameInfo: String?

    // Exact Model Output
    var rawStreamingOutput: String = ""
    var deltaChunkCount: Int = 0
    var parsedPlanText: String = ""
    var stepTraces: [StepTrace] = []
    var outcome: TurnOutcome = .running(stage: "采样感知")
}

enum DebugTab: String, CaseIterable, Identifiable {
    case waterfall = "全链路耗时瀑布"
    case modelInput = "模型输入 (画面 + Prompt)"
    case modelOutput = "模型返回 (流式 Raw + 解析)"
    case eventLog = "实时事件流"

    var id: String { rawValue }
}

@MainActor
final class DebugTraceStore: ObservableObject {
    @Published var activeTab: DebugTab = .waterfall
    @Published var copiedBanner: String?
    // Live gauges
    @Published var warmupState: String = "未预热"
    @Published var warmupDurationMs: Double?

    @Published var liveFrameID: UInt64 = 0
    @Published var liveFrameResolution: String = "-"
    @Published var liveFrameKB: Double = 0
    @Published var liveFrameEncodeMs: Double = 0
    @Published var liveLumaMeanDelta: Double = 0
    @Published var liveLumaActiveRatio: Double = 0

    @Published var liveAXApp: String = "-"
    @Published var liveAXElementCount: Int = 0
    @Published var liveAXScanMs: Double = 0

    @Published var liveVoiceState: String = "关闭"
    @Published var lastSpeechDurationMs: Double?
    @Published var lastEndpointToFinalMs: Double?

    // Turn history & event log
    @Published var turns: [TurnTrace] = []
    @Published var selectedTurnID: UUID?
    @Published var events: [DebugEventEntry] = []

    private let clockOrigin = ContinuousClock.now
    private var nextTurnNumber = 1

    nonisolated static func ms(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
    }

    func logEvent(_ category: String, _ detail: String) {
        let rel = Self.ms(clockOrigin.duration(to: .now))
        events.append(DebugEventEntry(timestamp: Date(), relativeMs: rel, category: category, detail: detail))
        if events.count > 400 {
            events.removeFirst(events.count - 400)
        }
    }

    func clearAll() {
        turns.removeAll()
        events.removeAll()
        selectedTurnID = nil
        nextTurnNumber = 1
    }

    func beginTurn(
        trigger: String,
        userText: String,
        provider: ProviderKind,
        model: String,
        effort: ReasoningEffort,
        speechDurationMs: Double?,
        endpointToFinalMs: Double?
    ) -> UUID {
        let id = UUID()
        let num = nextTurnNumber
        nextTurnNumber += 1
        let trace = TurnTrace(
            id: id,
            turnNumber: num,
            startedAt: Date(),
            trigger: trigger,
            userText: userText,
            provider: provider.rawValue,
            model: model,
            effort: effort.rawValue,
            isIncremental: false,
            speechDurationMs: speechDurationMs,
            endpointToFinalMs: endpointToFinalMs
        )
        turns.insert(trace, at: 0)
        if turns.count > 40 {
            turns.removeLast(turns.count - 40)
        }
        selectedTurnID = id
        logEvent("TURN #\(num)", "启动轮次 [\(trigger)] user=\"\(userText.prefix(60))\"")
        return id
    }

    func updateTurn(_ id: UUID, _ mutate: (inout TurnTrace) -> Void) {
        guard let idx = turns.firstIndex(where: { $0.id == id }) else { return }
        mutate(&turns[idx])
    }

    var selectedTurn: TurnTrace? {
        if let id = selectedTurnID, let found = turns.first(where: { $0.id == id }) {
            return found
        }
        return turns.first
    }

    func exportDiagnosticMarkdown(for turn: TurnTrace?, maxRecentTurns: Int = 1) -> String {
        var out: [String] = []
        out.append("# PlumePilot Full-Pipeline Diagnostic Dump")
        out.append("- Warmup: \(warmupState)" + (warmupDurationMs.map { String(format: " (%.1f ms)", $0) } ?? ""))
        out.append(
            String(
                format: "- Live Screen: #%llu %@ (%.1f KB, encode %.1f ms, lumaMean %.2f, active %.1f%%)",
                liveFrameID, liveFrameResolution, liveFrameKB, liveFrameEncodeMs, liveLumaMeanDelta, liveLumaActiveRatio * 100
            )
        )
        out.append(String(format: "- Live AX: %@ (%d controls, %.1f ms)", liveAXApp, liveAXElementCount, liveAXScanMs))
        out.append("- Live Voice: \(liveVoiceState)")

        let turnsToDump: [TurnTrace]
        if let specific = turn {
            turnsToDump = [specific]
        } else if maxRecentTurns > 1 {
            turnsToDump = Array(turns.prefix(maxRecentTurns))
        } else if let sel = selectedTurn {
            turnsToDump = [sel]
        } else {
            turnsToDump = []
        }

        for t in turnsToDump {
            out.append("\n## Turn #\(t.turnNumber) — \(t.outcome.label)")
            out.append("- Trigger: \(t.trigger)")
            out.append("- Provider / Model: \(t.provider) / \(t.model) (effort=\(t.effort), incremental=\(t.isIncremental))")
            out.append("- User Input: \(t.userText)")
            out.append("\n### Latency Breakdown (ms)")
            if let sd = t.speechDurationMs { out.append(String(format: "- Speech Utterance Duration: %.1f ms", sd)) }
            if let ep = t.endpointToFinalMs { out.append(String(format: "- Silence/Endpoint -> Final ASR: %.1f ms", ep)) }
            out.append(String(format: "- Screen Snapshot & JPEG Encode: %.1f ms (%@)", t.frameCaptureEncodeMs, t.currentFrameInfo))
            out.append(String(format: "- AX Snapshot: %.1f ms (%d elements, prewarmed=%@)", t.axSnapshotMs, t.axElementCount, t.axPrewarmed ? "yes" : "no"))
            out.append(String(format: "- Prompt Build: %.1f ms", t.promptBuildMs))
            out.append(String(format: "- Model TTFT (First Token): %@", t.ttftMs.map { String(format: "%.1f ms", $0) } ?? "N/A"))
            out.append(String(format: "- Model Stream Generation: %@", t.streamGenerationMs.map { String(format: "%.1f ms (%d chunks)", $0, t.deltaChunkCount) } ?? "N/A"))
            out.append(String(format: "- Model Total: %@", t.modelTotalMs.map { String(format: "%.1f ms", $0) } ?? "N/A"))
            out.append(String(format: "- Parse & Safety: %@", t.parseMs.map { String(format: "%.1f ms", $0) } ?? "N/A"))
            out.append(String(format: "- Local Actuation Total: %.1f ms", t.actuationTotalMs))
            out.append(String(format: "- Post-Action Frame Wait: %.1f ms", t.postActionWaitMs))
            out.append(String(format: "- **Turn Total Wall Time**: **%.1f ms**", t.totalWallMs))

            if !t.stepTraces.isEmpty {
                out.append("\n### Executed Steps")
                for s in t.stepTraces {
                    let d = s.durationMs.map { String(format: "%.1f ms", $0) } ?? "-"
                    out.append("- Step \(s.index): \(s.summary) [\(s.safetyDecision)] (\(d)) -> \(s.result)")
                }
            }

            if !t.turnPrompt.isEmpty {
                out.append("\n### Model Turn Prompt")
                out.append("```text\n\(t.turnPrompt)\n```")
            }

            if !t.rawStreamingOutput.isEmpty {
                out.append("\n### Model Raw Output")
                out.append("```json\n\(t.rawStreamingOutput)\n```")
            }
        }

        out.append("\n## Recent Event Timeline")
        for ev in events.suffix(80) {
            out.append(String(format: "- [+%.1f ms] [%@] %@", ev.relativeMs, ev.category, ev.detail))
        }
        return out.joined(separator: "\n")
    }

    func persistSnapshotIfDebug() {
        guard CommandLine.arguments.contains("--debug") else { return }
        let markdown = exportDiagnosticMarkdown(for: nil, maxRecentTurns: 40)
        Task.detached(priority: .utility) {
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".plumepilot", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fileURL = dir.appendingPathComponent("latest-debug-trace.md")
            try? Data(markdown.utf8).write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    /// Persists the latest 5 temporal tracking runs (3×3 filmstrip JPEG + Markdown report + raw scores JSON)
    /// under `~/.plumepilot/temporal-history/` when `--debug` is enabled so later desktop turns never evict them.
    nonisolated static func persistTemporalHistoryIfDebug(
        analysis: TemporalObservationAnalysis,
        filmstripJPEG: Data?,
        source: String
    ) {
        guard CommandLine.arguments.contains("--debug") else { return }
        let report = analysis.promptReport
        let scores = analysis.revealScores
        let tracks = analysis.tracks
        let metaSummary: String = """
        source=\(source)
        durationMs=\(analysis.durationMs)
        totalFrames=\(analysis.totalFrames)
        motionDetected=\(analysis.motionDetected)
        settledCleanly=\(analysis.settledCleanly)
        peakMotionRatio=\(String(format: "%.4f", analysis.peakMotionRatio))
        revealFrameIndex=\(analysis.revealFrameIndex)
        preShuffleFrameIndex=\(analysis.preShuffleFrameIndex)
        hasHighConfidenceRevealWinner=\(analysis.hasHighConfidenceRevealWinner)
        hasSustainedLateralMotion=\(analysis.hasSustainedLateralMotion)
        revealScores=\(scores.map { String(format: "%.1f", $0) }.joined(separator: ", "))
        \(analysis.debugDiagnostics.isEmpty ? "" : "tracker=\(analysis.debugDiagnostics)")
        tracks:
        \(tracks.map { "  \($0.id) init=(\($0.initialCenter.x),\($0.initialCenter.y)) final=(\($0.finalCenter.x),\($0.finalCenter.y)) swaps=\($0.swapCount) reveal=\($0.hadPreMotionRevealActivity) score=\(String(format: "%.1f", $0.revealScore)) cycle=\($0.cycleConsistent) conf=\(String(format: "%.2f", $0.confidence))" }.joined(separator: "\n"))

        \(report)
        """
        let stampFormatter = DateFormatter()
        stampFormatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = stampFormatter.string(from: Date())
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let histDir = fm.homeDirectoryForCurrentUser
                .appendingPathComponent(".plumepilot", isDirectory: true)
                .appendingPathComponent("temporal-history", isDirectory: true)
            try? fm.createDirectory(at: histDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let mdURL = histDir.appendingPathComponent("\(stamp)-\(source).md")
            try? Data(metaSummary.utf8).write(to: mdURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mdURL.path)
            if let jpg = filmstripJPEG {
                let jpgURL = histDir.appendingPathComponent("\(stamp)-\(source).jpg")
                try? jpg.write(to: jpgURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: jpgURL.path)
            }
            // Retain strictly the newest 5 runs (10 files max)
            if let files = try? fm.contentsOfDirectory(at: histDir, includingPropertiesForKeys: nil) {
                let mdFiles = files.filter { $0.pathExtension == "md" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
                if mdFiles.count > 5 {
                    for oldMD in mdFiles.prefix(mdFiles.count - 5) {
                        let base = oldMD.deletingPathExtension().lastPathComponent
                        try? fm.removeItem(at: oldMD)
                        try? fm.removeItem(at: histDir.appendingPathComponent("\(base).jpg"))
                    }
                }
            }
        }
    }
}
