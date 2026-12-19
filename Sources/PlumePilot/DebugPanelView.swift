import AppKit
import PlumeCore
import SwiftUI

/// Resizable, multi-monitor-friendly live X-ray inspector window.
/// Can be dragged onto a secondary monitor while PlumePilot observes & operates the Primary Display.
struct DebugPanelView: View {
    @ObservedObject var traceStore: DebugTraceStore

    var body: some View {
        VStack(spacing: 0) {
            liveMetricsHeader
            Divider()

            HSplitView {
                turnSidebar
                    .frame(minWidth: 230, idealWidth: 260, maxWidth: 320)

                detailPane
                    .frame(minWidth: 580, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 880, minHeight: 580)
    }

    // MARK: - Top Live Gauges Bar

    private var liveMetricsHeader: some View {
        HStack(spacing: 16) {
            metricBadge(
                title: "模型长连接",
                value: traceStore.warmupState + (traceStore.warmupDurationMs.map { String(format: " (%.0fms)", $0) } ?? ""),
                icon: "bolt.horizontal.circle.fill",
                tint: .teal
            )

            metricBadge(
                title: "主屏流",
                value: traceStore.liveFrameID == 0
                    ? "未采集"
                    : String(
                        format: "#%llu · %@ · %.0fKB · 编%.1fms · Δ%.1f",
                        traceStore.liveFrameID,
                        traceStore.liveFrameResolution,
                        traceStore.liveFrameKB,
                        traceStore.liveFrameEncodeMs,
                        traceStore.liveLumaMeanDelta
                    ),
                icon: "display",
                tint: .blue
            )

            metricBadge(
                title: "AX 控件树",
                value: String(
                    format: "%@ · %d项 · %.1fms",
                    traceStore.liveAXApp,
                    traceStore.liveAXElementCount,
                    traceStore.liveAXScanMs
                ),
                icon: "list.bullet.rectangle",
                tint: .purple
            )

            metricBadge(
                title: "流式语音",
                value: traceStore.liveVoiceState
                    + (traceStore.lastEndpointToFinalMs.map { String(format: " (端点%.0fms)", $0) } ?? ""),
                icon: "waveform",
                tint: .orange
            )

            Spacer()

            if let copiedBanner = traceStore.copiedBanner {
                Text(copiedBanner)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
            }

            Button {
                let dump = traceStore.exportDiagnosticMarkdown(for: traceStore.selectedTurn)
                copyToPasteboard(dump, toast: "已复制本轮完整诊断 Markdown")
            } label: {
                Label("复制完整诊断", systemImage: "doc.on.doc")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button("清空") {
                traceStore.clearAll()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func metricBadge(title: String, value: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Left Turn List Sidebar

    private var turnSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("决策轮次 (\(traceStore.turns.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }
            .padding(10)

            Divider()

            if traceStore.turns.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "gauge.with.dots.needle.33percent")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("尚未发起模型请求\n在面板中说话或输入指令即可实时追踪")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding()
            } else {
                List(traceStore.turns, selection: $traceStore.selectedTurnID) { turn in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("#\(turn.turnNumber)")
                                .font(.caption.monospacedDigit().weight(.bold))
                            Text(turn.trigger)
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.secondary.opacity(0.16), in: Capsule())
                            Spacer()
                            Text(String(format: "%.0f ms", turn.totalWallMs))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(turn.totalWallMs > 4000 ? .orange : .primary)
                        }

                        if !turn.userText.isEmpty {
                            Text(turn.userText)
                                .font(.caption)
                                .lineLimit(1)
                        }

                        HStack {
                            Circle()
                                .fill(colorForOutcome(turn.outcome))
                                .frame(width: 7, height: 7)
                            Text(turn.outcome.label)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            if let ttft = turn.ttftMs {
                                Text(String(format: "TTFT %.0fms", ttft))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(turn.id)
                }
            }
        }
    }

    // MARK: - Right Detail Inspector

    private var detailPane: some View {
        VStack(spacing: 0) {
            Picker("", selection: $traceStore.activeTab) {
                ForEach(DebugTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(10)

            Divider()

            if traceStore.activeTab == .eventLog {
                eventLogView
            } else if let turn = traceStore.selectedTurn {
                switch traceStore.activeTab {
                case .waterfall:
                    waterfallView(for: turn)
                case .modelInput:
                    modelInputView(for: turn)
                case .modelOutput:
                    modelOutputView(for: turn)
                case .eventLog:
                    eventLogView
                }
            } else {
                VStack {
                    Spacer()
                    Text("从左侧选择一个轮次查看全链路耗时、输入画面、Prompt 与模型返回原文。")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }

    // MARK: - Tab 1: Latency Waterfall

    private func waterfallView(for turn: TurnTrace) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Header Summary Card
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Turn #\(turn.turnNumber) · \(turn.provider) · \(turn.model) (effort: \(turn.effort))")
                            .font(.headline)
                        Spacer()
                        Text(String(format: "端到端总耗时：%.1f ms (%.2f s)", turn.totalWallMs, turn.totalWallMs / 1000.0))
                            .font(.subheadline.monospacedDigit().weight(.bold))
                    }
                    Text("用户目标：\(turn.userText.isEmpty ? "(空)" : turn.userText)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("状态：\(turn.outcome.label)  ·  当前画面：\(turn.currentFrameInfo)")
                        .font(.caption)
                        .foregroundStyle(colorForOutcome(turn.outcome))
                }
                .padding(12)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))

                // Visual Proportional Bar
                proportionalBar(for: turn)

                // Stage-by-Stage Millisecond Table
                VStack(alignment: .leading, spacing: 8) {
                    Text("分阶段耗时明细")
                        .font(.subheadline.weight(.semibold))

                    if let sd = turn.speechDurationMs {
                        stageRow("0. 用户开口说话时长 (Onset → Silence Endpoint)", ms: sd, total: nil, color: .gray, note: "说话过程本身（与预热并行）")
                    }
                    if let ep = turn.endpointToFinalMs {
                        stageRow("1. 语音静音端点 → 最终转写收敛 (Endpoint → Final ASR)", ms: ep, total: turn.totalWallMs + ep, color: .orange, note: "本机流式听写收尾")
                    }
                    stageRow(
                        "2. 主屏最新帧抓取与 JPEG 编码",
                        ms: turn.frameCaptureEncodeMs,
                        total: turn.totalWallMs,
                        color: .blue,
                        note: turn.currentFrameInfo
                    )
                    stageRow(
                        "3. 辅助功能树 (@ref) 快照提取",
                        ms: turn.axSnapshotMs,
                        total: turn.totalWallMs,
                        color: .purple,
                        note: "\(turn.axElementCount) 个交互控件" + (turn.axPrewarmed ? " (命中说话期预采样)" : "")
                    )
                    stageRow(
                        "4. Prompt 与上下文组装",
                        ms: turn.promptBuildMs,
                        total: turn.totalWallMs,
                        color: .cyan,
                        note: "\(turn.turnPrompt.count) 字符 (增量会话=\(turn.isIncremental ? "是" : "否"))"
                    )
                    stageRow(
                        "5. 模型首字等待 TTFT (上传 + 排队 + Reasoning 思考)",
                        ms: turn.ttftMs ?? 0,
                        total: turn.totalWallMs,
                        color: .red,
                        note: turn.ttftMs == nil ? "等待中…" : "最大的耗时来源（思考链/大图编码）"
                    )
                    stageRow(
                        "6. 模型流式 Token 生成 (首字 → JSON 闭合)",
                        ms: turn.streamGenerationMs ?? 0,
                        total: turn.totalWallMs,
                        color: .pink,
                        note: "\(turn.deltaChunkCount) 个流式分片，\(turn.rawStreamingOutput.count) 字符"
                    )
                    stageRow(
                        "7. 动作协议解析与校验",
                        ms: turn.parseMs ?? 0,
                        total: turn.totalWallMs,
                        color: .teal,
                        note: "AgentTurnPlan JSON 解码"
                    )
                    stageRow(
                        "8. 本地桌面动作执行 (Actuator 总计)",
                        ms: turn.actuationTotalMs,
                        total: turn.totalWallMs,
                        color: .green,
                        note: "\(turn.stepTraces.count) 步已执行"
                    )
                    if turn.postActionWaitMs > 0 {
                        stageRow(
                            "9. 动作后主屏新帧确认等待",
                            ms: turn.postActionWaitMs,
                            total: turn.totalWallMs,
                            color: .mint,
                            note: "等待目标应用渲染新画面"
                        )
                    }
                }
                .padding(12)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))

                // Per-Step Execution Breakdown
                if !turn.stepTraces.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("本轮执行动作明细")
                            .font(.subheadline.weight(.semibold))
                        ForEach(turn.stepTraces) { step in
                            HStack {
                                Text("Step \(step.index)")
                                    .font(.caption.monospacedDigit().weight(.bold))
                                    .frame(width: 52, alignment: .leading)
                                Text(step.summary)
                                    .font(.callout)
                                Text(step.safetyDecision)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.teal.opacity(0.18), in: Capsule())
                                Spacer()
                                if let d = step.durationMs {
                                    Text(String(format: "%.1f ms", d))
                                        .font(.caption.monospacedDigit())
                                }
                                Text(step.result)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Divider()
                        }
                    }
                    .padding(12)
                    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(14)
        }
    }

    private func proportionalBar(for turn: TurnTrace) -> some View {
        let perception = max(0.1, turn.frameCaptureEncodeMs + turn.axSnapshotMs + turn.promptBuildMs)
        let ttft = max(0, turn.ttftMs ?? 0)
        let stream = max(0, turn.streamGenerationMs ?? 0)
        let act = max(0, turn.actuationTotalMs + turn.postActionWaitMs)
        let sum = max(1.0, perception + ttft + stream + act)

        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    Rectangle().fill(.blue)
                        .frame(width: max(4, geo.size.width * perception / sum))
                    if ttft > 0 {
                        Rectangle().fill(.red.opacity(0.85))
                            .frame(width: max(4, geo.size.width * ttft / sum))
                    }
                    if stream > 0 {
                        Rectangle().fill(.pink.opacity(0.85))
                            .frame(width: max(4, geo.size.width * stream / sum))
                    }
                    if act > 0 {
                        Rectangle().fill(.green.opacity(0.85))
                            .frame(width: max(4, geo.size.width * act / sum))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .frame(height: 16)

            HStack(spacing: 16) {
                legendDot("本地感知/组装", .blue, ms: perception, sum: sum)
                legendDot("模型首字 TTFT", .red, ms: ttft, sum: sum)
                legendDot("流式 Token 生成", .pink, ms: stream, sum: sum)
                legendDot("本地执行与核验", .green, ms: act, sum: sum)
            }
        }
    }

    private func legendDot(_ label: String, _ color: Color, ms: Double, sum: Double) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(String(format: "%@ %.0fms (%.0f%%)", label, ms, ms / sum * 100))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func stageRow(_ title: String, ms: Double, total: Double?, color: Color, note: String) -> some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title)
                .font(.callout)
            Spacer()
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(String(format: "%7.1f ms", ms))
                .font(.callout.monospacedDigit().weight(.semibold))
                .frame(width: 92, alignment: .trailing)
            if let total, total > 0 {
                Text(String(format: "%4.0f%%", min(100, ms / total * 100)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }
        }
    }

    // MARK: - Tab 2: Exact Model Input (Images + Turn Prompt + System Prompt)

    private func modelInputView(for turn: TurnTrace) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Visual Thumbnails actually uploaded to the model
                HStack(alignment: .top, spacing: 16) {
                    if let curData = turn.currentFrameJPEG, let nsImg = NSImage(data: curData) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("发送的当前主屏画面 (\(turn.currentFrameInfo))")
                                .font(.caption.weight(.semibold))
                            Image(nsImage: nsImg)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxHeight: 210)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.3)))
                        }
                    } else {
                        Text("本轮未附带画面")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let refData = turn.referenceFrameJPEG, let refImg = NSImage(data: refData) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("发送的参考对比帧 (\(turn.referenceFrameInfo ?? ""))")
                                .font(.caption.weight(.semibold))
                            Image(nsImage: refImg)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxHeight: 210)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.3)))
                        }
                    }
                }

                codeBlockSection(
                    title: "Turn Prompt（时间线 + AX @ref 控件快照，共 \(turn.turnPrompt.count) 字符）",
                    content: turn.turnPrompt
                )

                codeBlockSection(
                    title: "System Instruction（共 \(turn.systemInstruction.count) 字符）",
                    content: turn.systemInstruction
                )

                codeBlockSection(
                    title: "Output JSON Schema（共 \(turn.jsonSchema.count) 字符）",
                    content: turn.jsonSchema
                )
            }
            .padding(14)
        }
    }

    // MARK: - Tab 3: Exact Model Output (Live Streaming Raw + Parsed Plan)

    private func modelOutputView(for turn: TurnTrace) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !turn.parsedPlanText.isEmpty {
                    codeBlockSection(
                        title: "解析后的动作计划 (Parsed AgentTurnPlan)",
                        content: turn.parsedPlanText
                    )
                }

                codeBlockSection(
                    title: "模型原始流式返回 (Raw Output · \(turn.deltaChunkCount) chunks · \(turn.rawStreamingOutput.count) 字符)",
                    content: turn.rawStreamingOutput.isEmpty ? "(等待模型输出中…)" : turn.rawStreamingOutput
                )
            }
            .padding(14)
        }
    }

    // MARK: - Tab 4: Chronological Event Log

    private var eventLogView: some View {
        List(traceStore.events.reversed()) { ev in
            HStack(alignment: .top, spacing: 10) {
                Text(String(format: "+%8.1f ms", ev.relativeMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 95, alignment: .trailing)
                Text(ev.category)
                    .font(.caption.weight(.bold))
                    .frame(width: 100, alignment: .leading)
                Text(ev.detail)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
    }

    private func codeBlockSection(title: String, content: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("复制") {
                    copyToPasteboard(content, toast: "已复制")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            Text(content)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.25)))
        }
    }

    private func copyToPasteboard(_ text: String, toast: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        traceStore.copiedBanner = toast
        let store = traceStore
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if store.copiedBanner == toast {
                store.copiedBanner = nil
            }
        }
    }

    private func colorForOutcome(_ outcome: TurnOutcome) -> Color {
        switch outcome {
        case .running: return .blue
        case .completed: return .green
        case .awaitingConfirmation: return .orange
        case .interrupted: return .yellow
        case .failed: return .red
        }
    }
}
