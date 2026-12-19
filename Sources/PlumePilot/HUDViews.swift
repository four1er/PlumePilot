import PlumeCore
import SwiftUI

private let accentTeal = Color(red: 0.16, green: 0.85, blue: 0.74)
private let warnAmber = Color(red: 1.0, green: 0.68, blue: 0.20)

private struct HeaderDragModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.gesture(WindowDragGesture())
        } else {
            content
        }
    }
}

struct HUDPanelView: View {
    @ObservedObject var session: SessionController
    let openDebug: () -> Void
    let openSettings: () -> Void
    let hidePanel: () -> Void
    let onSizeChange: (CGSize) -> Void
    @FocusState private var inputFocused: Bool

    private var isCompactCapsule: Bool {
        session.isSessionActive && !session.isHUDTextExpanded && session.pendingGuardrail == nil
    }

    var body: some View {
        Group {
            if isCompactCapsule {
                compactCapsuleBody
            } else {
                expandedCardBody
            }
        }
        .buttonStyle(.plain)
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .background(
            GeometryReader { geo in
                Color.clear.onChange(of: geo.size, initial: true) { _, newSize in
                    onSizeChange(newSize)
                }
            }
        )
        .onAppear {
            if !session.isSessionActive || session.isHUDTextExpanded {
                inputFocused = true
            }
        }
        .onChange(of: session.focusTrigger) { _, _ in
            if !session.isSessionActive || session.isHUDTextExpanded {
                inputFocused = true
            }
        }
        .onChange(of: session.isHUDTextExpanded) { _, expanded in
            if expanded {
                inputFocused = true
            }
        }
    }

    // MARK: - Compact Dynamic-Island-Style Top-Center Capsule (~420 x 42pt)

    private var compactCapsuleBody: some View {
        HStack(spacing: 9) {
            // Mic toggle + live audio pulse
            Button(action: session.toggleVoice) {
                HStack(spacing: 5) {
                    Image(systemName: session.isVoiceEnabled ? "mic.fill" : "mic.slash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(
                            session.isVoiceEnabled
                                ? (session.speechFrozen ? warnAmber : accentTeal)
                                : warnAmber
                        )
                    if let level = session.audioLevel, session.isVoiceEnabled {
                        ProgressView(value: level)
                            .progressViewStyle(.linear)
                            .tint(session.speechFrozen ? warnAmber : accentTeal)
                            .frame(width: 26)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.white.opacity(0.09), in: Capsule())
            }
            .help(session.isVoiceEnabled ? "点击暂停麦克风" : "点击开启语音监听")

            // Draggable single-line status / live transcript area
            HStack(spacing: 6) {
                if session.isWorking {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(compactHeadlineText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .modifier(HeaderDragModifier())

            if session.isWorking {
                Button("打断") {
                    session.emergencyInterrupt()
                }
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(warnAmber.opacity(0.20), in: Capsule())
                .foregroundStyle(warnAmber)
            }

            Button {
                session.isHUDTextExpanded = true
                session.focusTrigger += 1
            } label: {
                Image(systemName: "keyboard")
                    .font(.system(size: 12))
                    .padding(5)
                    .background(.white.opacity(0.08), in: Circle())
            }
            .help("展开文字输入框 (⌃⌥ Space)")

            Button(action: openDebug) {
                Image(systemName: "ladybug.fill")
                    .font(.system(size: 11))
                    .padding(5)
                    .background(.white.opacity(0.08), in: Circle())
            }
            .help("打开全链路调试面板 (⌘D)")

            Button {
                session.stopSession()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.red.opacity(0.92))
                    .padding(6)
                    .background(.red.opacity(0.16), in: Circle())
            }
            .help("结束实时协作会话")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(width: 436)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.085, green: 0.125, blue: 0.148).opacity(0.95),
                    Color(red: 0.048, green: 0.058, blue: 0.078).opacity(0.95),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: Capsule()
        )
        .overlay(Capsule().strokeBorder(.white.opacity(0.20)))
    }

    private var compactHeadlineText: String {
        if session.speechFrozen, !session.heardTranscript.isEmpty {
            return "你 · " + session.heardTranscript
        }
        return session.statusMessage
    }

    // MARK: - Expanded Launcher / Text Input / Guardrail Card

    private var expandedCardBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top Header Bar (WindowDragHandle lets user drag header without stealing TextField clicks!)
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "paperplane.fill")
                        .foregroundStyle(accentTeal)
                    Text("PlumePilot")
                        .font(.headline)
                    Text("主屏 · \(session.modelName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
                .modifier(HeaderDragModifier())

                Menu {
                    ForEach(ExecutionMode.allCases) { mode in
                        Button {
                            session.executionMode = mode
                        } label: {
                            HStack {
                                Text(mode.rawValue)
                                if session.executionMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(session.executionMode.rawValue)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.10), in: Capsule())
                        .foregroundStyle(session.executionMode == .guideOnly ? warnAmber : accentTeal)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Button(action: openDebug) {
                    HStack(spacing: 3) {
                        Image(systemName: "ladybug.fill")
                        Text("调试")
                            .font(.caption)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.10), in: Capsule())
                }
                .help("打开全链路耗时与模型输入/返回调试面板 (⌘D，不中断当前会话)")

                if session.isSessionActive && session.pendingGuardrail == nil {
                    Button {
                        session.isHUDTextExpanded = false
                    } label: {
                        Image(systemName: "chevron.up.circle")
                    }
                    .help("收起为顶部迷你胶囊")
                }

                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                }
                .help("打开设置")

                Button(action: hidePanel) {
                    Image(systemName: "xmark")
                }
                .help("关闭会话并隐藏面板")
            }

            if !session.isSessionActive {
                HStack(spacing: 12) {
                    Toggle("观察主屏幕", isOn: $session.useScreen)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    Spacer()
                    Label("麦克风：" + Microphone.label, systemImage: "mic")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(session.executionMode.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // Live Session Status Strip
                HStack(spacing: 10) {
                    Button(action: session.toggleVoice) {
                        HStack(spacing: 5) {
                            Image(systemName: session.isVoiceEnabled ? "mic.fill" : "mic.slash")
                            Text(session.isVoiceEnabled ? (session.isVoiceListening ? "持续聆听" : "启动中…") : "开启语音")
                        }
                    }
                    .foregroundStyle(session.isVoiceEnabled ? accentTeal : warnAmber)

                    if let level = session.audioLevel, session.isVoiceEnabled {
                        ProgressView(value: level)
                            .progressViewStyle(.linear)
                            .tint(session.speechFrozen ? warnAmber : accentTeal)
                            .frame(width: 54)
                    }

                    if session.useScreen {
                        Label("\(session.frontmostAppName) · #\(session.observedFrameCount)", systemImage: "display")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    if session.isWorking || session.pendingGuardrail != nil {
                        Button("打断") {
                            session.emergencyInterrupt()
                        }
                        .foregroundStyle(warnAmber)
                    }

                    Button("结束") {
                        session.stopSession()
                    }
                    .foregroundStyle(.red.opacity(0.9))
                }
                .font(.callout)

                if !session.heardTranscript.isEmpty {
                    Text("你 · " + session.heardTranscript)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(2)
                        .textSelection(.enabled)
                }

                if !session.lastActionReceipt.isEmpty {
                    Text("✓ " + session.lastActionReceipt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            // Assistant Narration & Status Box
            HStack(alignment: .top, spacing: 8) {
                if session.isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.top, 2)
                }
                ScrollView {
                    Text(session.statusMessage)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: session.statusMessage.count > 64 ? 66 : 36)
            }

            // High-Stakes Safety Guardrail Card ("平时不烦人、关键处必拦")
            if let guardrail = session.pendingGuardrail {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(warnAmber)
                        Text("关键操作确认：\(guardrail.reason)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(warnAmber)
                    }
                    HStack {
                        Text(guardrail.step.summary)
                            .font(.callout.weight(.medium))
                            .lineLimit(2)
                        Spacer()
                        Button("取消", action: session.cancelGuardrail)
                            .buttonStyle(.bordered)
                        Button("确认执行", action: session.approveGuardrail)
                            .buttonStyle(.borderedProminent)
                            .tint(warnAmber)
                    }
                    if session.isVoiceListening {
                        Text("可直接开口说「确认」执行，或说「取消」/ 新指令改口。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(warnAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(warnAmber.opacity(0.45)))
            }

            // Bottom Input & Launch Bar
            HStack(spacing: 10) {
                TextField(
                    session.isSessionActive
                        ? (session.isVoiceListening ? "正在听… 也可直接打字补充或纠正" : "输入任务或补充指令…")
                        : "输入任务，或直接点击右侧开启实时语音协作…",
                    text: $session.draftText
                )
                .focused($inputFocused)
                .textFieldStyle(.plain)
                .onSubmit {
                    session.submitTextDraft()
                }

                if session.isSessionActive {
                    Button("发送", action: session.submitTextDraft)
                        .buttonStyle(.borderedProminent)
                        .tint(accentTeal)
                } else {
                    Button("仅文字") {
                        session.startSession(withVoice: false)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        session.startSession(withVoice: true)
                    } label: {
                        Label("开启实时协作", systemImage: "mic.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accentTeal)
                }
            }
            .padding(10)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
        .padding(16)
        .frame(width: 546)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.085, green: 0.125, blue: 0.148),
                    Color(red: 0.048, green: 0.058, blue: 0.078),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 20)
        )
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.18)))
    }
}

// MARK: - Settings Window

@MainActor
final class SettingsFormState: ObservableObject {
    @Published var selectedProvider: ProviderKind = .codex
    @Published var model = ""
    @Published var baseURL = ""
    @Published var apiKey = ""
    @Published var removeKey = false
    @Published var effort: ReasoningEffort = .low
    @Published var mode: ExecutionMode = .copilot
    @Published var maxTurns = "20"
    @Published var english = false
    @Published var errorMessage = ""
}

struct PreferencesView: View {
    @ObservedObject var session: SessionController
    @ObservedObject var permissions: PermissionModel
    @StateObject private var form = SettingsFormState()
    let onDone: () -> Void
    let onRestart: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                PermissionsPane(permissions: permissions, restart: onRestart)

                Section("模型与持久连接引擎") {
                    Picker("供应商", selection: $form.selectedProvider) {
                        ForEach(ProviderKind.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    .onChange(of: form.selectedProvider) { _, p in
                        form.model = session.savedModel(for: p)
                        form.baseURL = session.savedBaseURL(for: p)
                        form.effort = p.defaultEffort
                        form.apiKey = ""
                        form.removeKey = false
                    }

                    HStack {
                        TextField("模型名称", text: $form.model, prompt: Text(form.selectedProvider.suggestedModel))
                        if form.selectedProvider == .deepSeek {
                            Menu("常用预设") {
                                Button("deepseek-flash (V4.1 Flash 推荐)") { form.model = "deepseek-flash" }
                                Button("deepseek-v4.1-flash") { form.model = "deepseek-v4.1-flash" }
                                Button("deepseek-chat") { form.model = "deepseek-chat" }
                            }
                            .fixedSize()
                        } else if form.selectedProvider == .codex || form.selectedProvider == .openAI {
                            Menu("常用预设") {
                                Button("gpt-6.1-terra") { form.model = "gpt-6.1-terra" }
                                Button("gpt-6.3-astra") { form.model = "gpt-6.3-astra" }
                                Button("gpt-6-luna") { form.model = "gpt-6-luna" }
                            }
                            .fixedSize()
                        }
                    }

                    if form.selectedProvider.supportsCustomBaseURL {
                        TextField("接口 Base URL", text: $form.baseURL, prompt: Text(form.selectedProvider.defaultBaseURL))
                    }

                    if form.selectedProvider.supportsReasoning {
                        Picker("推理强度", selection: $form.effort) {
                            ForEach(ReasoningEffort.allCases, id: \.self) { item in
                                Text(item.displayName).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    if form.selectedProvider.requiresAPIKey {
                        SecureField(
                            "API Key",
                            text: $form.apiKey,
                            prompt: Text(KeychainSecrets.hasKey(form.selectedProvider) ? "已检测到 API Key（钥匙串或 ~/.env，留空保持不变）" : "粘贴 API Key（安全存入系统钥匙串）")
                        )
                        .disabled(form.removeKey)
                        Toggle("清除该供应商已保存的 API Key", isOn: $form.removeKey)
                    }

                    if form.selectedProvider == .codex && CodexAppServerClient.executableURL == nil {
                        Text("未检测到 `codex` CLI，请先安装并执行 `codex login`，或切换其他 API 供应商。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Section("协作与安全护栏") {
                    Picker("默认执行模式", selection: $form.mode) {
                        ForEach(ExecutionMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    HStack {
                        TextField("每条指令最大连续步数", text: $form.maxTurns)
                        Text("0 为不限").font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("语音听写语言", selection: $form.english) {
                        Text("简体中文 (支持中英混说)").tag(false)
                        Text("English").tag(true)
                    }
                    LabeledContent("唤出 / 隐藏悬浮窗", value: "⌃⌥ Space")
                    LabeledContent("全局紧急停止", value: "连按两次 Esc  或  ⌃⌥ .")
                }
            }
            .formStyle(.grouped)

            HStack {
                if !form.errorMessage.isEmpty {
                    Text(form.errorMessage)
                        .foregroundStyle(.red)
                        .font(.caption)
                } else {
                    Text("仅观测与操作主屏幕 (CGMainDisplayID)；目标应用若在副屏打开将自动归位主屏。")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
                Spacer()
                Button("取消", action: onDone)
                Button("保存") {
                    do {
                        try session.savePreferences(
                            provider: form.selectedProvider,
                            model: form.model,
                            baseURL: form.baseURL,
                            effort: form.effort,
                            mode: form.mode,
                            apiKey: form.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                            removeKey: form.removeKey,
                            english: form.english,
                            maxTurns: Int(form.maxTurns) ?? -1
                        )
                        onDone()
                    } catch {
                        form.errorMessage = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
        .frame(width: 560, height: 720)
        .onAppear {
            form.selectedProvider = session.provider
            form.model = session.modelName
            form.baseURL = session.customBaseURL
            form.effort = session.reasoningEffort
            form.mode = session.executionMode
            form.maxTurns = String(session.maxTurnsPerInstruction)
            form.english = session.englishSpeech
        }
    }
}
