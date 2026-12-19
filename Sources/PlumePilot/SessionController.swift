import AppKit
import Foundation
import PlumeCore

struct PendingGuardrail: Sendable {
    let traceID: UUID?
    let turnStartedClock: ContinuousClock.Instant
    let step: AgentStep
    let remainingSteps: [AgentStep]
    let planStatusAfterBatch: PlanStatus
    let reason: String
    let ticket: ActionGate.Ticket
    let geometry: CaptureGeometry
    let uiContext: UIContextSnapshot?
    let highlightBox: OverlayAnnotation?
}

/// Coordinates continuous Primary Display observation, Two-Stage streaming voice input,
/// persistent model planning, high-stakes safety guardrails, Canopy visual overlays,
/// Main-Screen actuation, and full-pipeline millisecond debug tracing.
@MainActor
final class SessionController: ObservableObject {
    // MARK: - Published HUD State

    @Published var draftText = ""
    @Published var statusMessage = "点击「开启实时协作」启动主屏观察与持续语音监听，也可直接在下方输入框打字。"
    @Published var provider: ProviderKind = .deepSeek
    @Published var modelName = ""
    @Published var customBaseURL = ""
    @Published var reasoningEffort: ReasoningEffort = .none
    @Published var executionMode: ExecutionMode = .copilot
    @Published var englishSpeech = false
    @Published private(set) var maxTurnsPerInstruction: Int

    @Published var useScreen = true
    @Published private(set) var isSessionActive = false
    @Published private(set) var isVoiceEnabled = false
    @Published private(set) var isVoiceListening = false
    @Published private(set) var audioLevel: Double?
    @Published private(set) var speechFrozen = false
    @Published private(set) var heardTranscript = ""
    @Published private(set) var lastActionReceipt = ""
    @Published private(set) var isWorking = false
    @Published private(set) var observedFrameCount: UInt64 = 0
    @Published private(set) var frontmostAppName: String = "主屏工作区"
    @Published private(set) var pendingGuardrail: PendingGuardrail?
    @Published var isHUDTextExpanded = false
    @Published var focusTrigger = 0

    let debugTrace = DebugTraceStore()

    // MARK: - Subsystems

    private let defaults: UserDefaults
    private let planner: any PlannerService
    private let axInspector = AXInspector()
    private let arbiterBox = Latest<InputArbiter>()
    let canopy = CanopyOverlay()
    let gate = ActionGate()

    private lazy var actuator: DesktopActuator = {
        let box = arbiterBox
        return DesktopActuator(
            axInspector: axInspector,
            showPointer: { [weak self] pt, geo, ripple in
                self?.canopy.showPointer(at: pt, geometry: geo, ripple: ripple)
            },
            defocusHUD: { [weak self] in
                self?.onDefocusHUD?()
            },
            notifySyntheticPointer: { pt in
                box.load()?.recordSyntheticPointerMotion(to: pt)
            }
        )
    }()

    private var inputArbiter: InputArbiter?
    private var screenStream: PrimaryScreenStream?
    private var screenTask: Task<Void, Never>?
    private var voiceTask: Task<Void, Never>?
    private var audioWatchdogTask: Task<Void, Never>?
    private var turnTask: Task<Void, Never>?
    private var waitFallbackTask: Task<Void, Never>?
    private var appActivationObserver: Any?

    private var sessionToken = UUID()
    private var voiceToken = UUID()
    private var activeUtteranceID: UUID?
    private var lastAudioTimestamp = ContinuousClock.now
    private var statusBeforeFreeze: String?

    private var timeline = ConversationTimeline()
    private var latestFrame: LiveScreenFrame?
    private var referenceFrame: LiveScreenFrame?
    private var prewarmedContext: (snapshot: UIContextSnapshot?, durationMs: Double)?
    private var currentInstructionText = ""
    private var pendingSpeechTimings: (speechMs: Double, endpointMs: Double)?
    private var activeTraceID: UUID?
    private var turnsUsedForInstruction = 0
    private var turnGeneration: UInt64 = 0
    private var awaitingScreenChange = false
    private var postActionWakeContinuation: CheckedContinuation<Void, Never>?
    private var lastBatchSteps: [AgentStep] = []
    private var recentExecutedBatches: [[AgentStep]] = []
    private var preBatchSignature: LumaSignature?
    private var consecutiveNoEffectRepeats = 0
    private var consecutiveStepFailures = 0
    private var completedNoOpVerifyCount = 0
    private var lastActuatedPoint: NormalizedPoint?
    private var lastNativeAXElementCount = 99
    private var lastKnownWindowBox: NormalizedRect?
    private var lastSpokenInstructionAt: ContinuousClock.Instant?
    private var interruptedWorkOnCurrentBargeIn = false

    var onHUDFrameProvider: (() -> CGRect)?
    var onDefocusHUD: (() -> Void)?
    var onSetHUDClickThrough: ((Bool) -> Void)?

    private func setActuationPassthrough(_ active: Bool) {
        inputArbiter?.setActivelyInjecting(active)
        onSetHUDClickThrough?(active)
    }

    init(
        planner: any PlannerService = ModelRouter(),
        defaults: UserDefaults = .standard
    ) {
        self.planner = planner
        self.defaults = defaults
        self.maxTurnsPerInstruction = defaults.object(forKey: "maxTurnsPerInstruction") as? Int ?? 20
        let initialProvider = ProviderKind(rawValue: defaults.string(forKey: "provider") ?? "") ?? .deepSeek
        self.provider = initialProvider
        self.reasoningEffort = ReasoningEffort(rawValue: defaults.string(forKey: "reasoningEffort") ?? "") ?? initialProvider.defaultEffort
        self.executionMode = ExecutionMode(rawValue: defaults.string(forKey: "executionMode") ?? "") ?? .copilot
        self.englishSpeech = defaults.bool(forKey: "englishSpeech")
        self.modelName = defaults.string(forKey: "model." + self.provider.id) ?? self.provider.suggestedModel
        self.customBaseURL = defaults.string(forKey: "baseURL." + self.provider.id) ?? self.provider.defaultBaseURL

        let inspector = self.axInspector
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            let pid = front.processIdentifier
            Task { await inspector.recordExternalFrontApp(pid: pid) }
        }
        self.appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.processIdentifier != getpid()
            else { return }
            let pid = app.processIdentifier
            let name = app.localizedName ?? "主屏应用"
            Task { await inspector.recordExternalFrontApp(pid: pid) }
            Task { @MainActor [weak self] in
                self?.frontmostAppName = name
            }
        }
    }

    func savedModel(for p: ProviderKind) -> String {
        defaults.string(forKey: "model." + p.id) ?? p.suggestedModel
    }

    func savedBaseURL(for p: ProviderKind) -> String {
        defaults.string(forKey: "baseURL." + p.id) ?? p.defaultBaseURL
    }

    func savePreferences(
        provider p: ProviderKind,
        model: String,
        baseURL: String,
        effort: ReasoningEffort,
        mode: ExecutionMode,
        apiKey: String,
        removeKey: Bool,
        english: Bool,
        maxTurns: Int
    ) throws {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = trimmedModel.isEmpty ? p.suggestedModel : trimmedModel
        guard PlannerRequest.isValidModelName(resolvedModel) else {
            throw PlumeError("模型名称格式不正确。")
        }
        guard maxTurns >= 0 else {
            throw PlumeError("每条指令最大步数必须为非负整数。")
        }

        stopSession(reason: "设置已更新。")
        if p.requiresAPIKey && (!apiKey.isEmpty || removeKey) {
            try KeychainSecrets.save(removeKey ? "" : apiKey, for: p)
        }

        self.provider = p
        self.modelName = resolvedModel
        self.customBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reasoningEffort = effort
        self.executionMode = mode
        self.englishSpeech = english
        self.maxTurnsPerInstruction = maxTurns

        defaults.set(p.id, forKey: "provider")
        defaults.set(resolvedModel, forKey: "model." + p.id)
        defaults.set(self.customBaseURL, forKey: "baseURL." + p.id)
        defaults.set(effort.rawValue, forKey: "reasoningEffort")
        defaults.set(mode.rawValue, forKey: "executionMode")
        defaults.set(english, forKey: "englishSpeech")
        defaults.set(maxTurns, forKey: "maxTurnsPerInstruction")
        statusMessage = "已保存设置 · 当前使用 \(p.rawValue) (\(resolvedModel))"
    }

    // MARK: - Session Lifecycle

    func startSession(withVoice: Bool) {
        guard !isSessionActive else { return }
        if useScreen && !CGPreflightScreenCaptureAccess() {
            statusMessage = "尚未开启「屏幕录制」权限。请在设置中授权，或先关闭画面共享仅用对话。"
            return
        }

        let token = UUID()
        sessionToken = token
        isSessionActive = true
        isVoiceEnabled = withVoice
        // Auto-compact into top-center capsule when starting voice co-pilot; keep text drawer open only if starting text-only with empty draft
        isHUDTextExpanded = !withVoice && draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        observedFrameCount = 0
        latestFrame = nil
        referenceFrame = nil
        prewarmedContext = nil
        timeline.clear()
        lastBatchSteps = []
        recentExecutedBatches = []
        preBatchSignature = nil
        consecutiveNoEffectRepeats = 0
        consecutiveStepFailures = 0
        completedNoOpVerifyCount = 0
        lastActuatedPoint = nil
        lastSpokenInstructionAt = nil
        lastActionReceipt = ""
        heardTranscript = ""
        Stage.record(.sessionStarted)
        debugTrace.logEvent("SESSION", "会话启动 (voice=\(withVoice), screen=\(useScreen), model=\(modelName))")

        // 1. Setup InputArbiter
        let arbiter = InputArbiter(
            gate: gate,
            onDoubleEscStop: { [weak self] in
                self?.emergencyInterrupt(reason: "检测到双击 Esc，已紧急中止所有操作。")
            },
            onSingleEscClear: { [weak self] in
                guard let self, self.isSessionActive else { return }
                self.canopy.clearAnnotations()
                if self.pendingGuardrail != nil {
                    self.cancelGuardrail()
                }
            },
            onPhysicalTakeover: { [weak self] reason in
                self?.handlePhysicalTakeover(reason: reason)
            }
        )
        if let hudRect = onHUDFrameProvider?() {
            arbiter.updateHUDQuartzFrame(hudRect)
        }
        arbiter.start()
        self.inputArbiter = arbiter
        self.arbiterBox.replace(arbiter)

        // 2. Warmup persistent model backend + Apple Neural Engine Vision graph in parallel
        Task.detached(priority: .utility) {
            VisionPerception.warmUp()
        }
        let currentProvider = provider
        let currentModel = modelName
        let sysPrompt = PromptBuilder.systemInstruction(mode: executionMode)
        debugTrace.warmupState = "正在预热 \(currentProvider.rawValue)…"
        debugTrace.warmupDurationMs = nil
        Task { [weak self, planner] in
            let t0 = ContinuousClock.now
            await planner.resetConversation()
            await planner.warmup(provider: currentProvider, model: currentModel, systemInstruction: sysPrompt)
            let dt = DebugTraceStore.ms(t0.duration(to: .now))
            await MainActor.run {
                self?.debugTrace.warmupState = "已就绪"
                self?.debugTrace.warmupDurationMs = dt
                self?.debugTrace.logEvent("WARMUP", String(format: "%@ 预热完成 (%.1f ms)", currentProvider.rawValue, dt))
            }
        }

        // 3. Start continuous Primary Display observation
        if useScreen {
            canopy.setBannerState(.activeListening)
            startScreenObservation(token: token)
        }

        // 4. Start continuous streaming voice or enter text-ready state
        if withVoice {
            onDefocusHUD?()
            startVoicePipeline(token: token)
        } else {
            debugTrace.liveVoiceState = "仅文字"
            statusMessage = useScreen
                ? "主屏实时观察已开启。在下方输入框打字并回车，或随时点击「开启语音」。"
                : "文字会话已开启。"
            if !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                submitTextDraft()
            }
        }
    }

    func stopSession(reason: String = "会话已结束，麦克风与主屏观察均已关闭。") {
        if isSessionActive {
            Stage.record(.sessionEnded)
            debugTrace.logEvent("SESSION", "会话关闭：\(reason)")
        }
        sessionToken = UUID()
        isSessionActive = false
        isHUDTextExpanded = false
        cancelActiveTurnAndActions(recordInTimeline: false, reason: reason)
        stopVoicePipeline()
        stopScreenObservation()
        inputArbiter?.stop()
        inputArbiter = nil
        _ = arbiterBox.take()
        onSetHUDClickThrough?(false)
        canopy.hideAll()
        timeline.clear()
        heardTranscript = ""
        lastActionReceipt = ""
        lastActuatedPoint = nil
        completedNoOpVerifyCount = 0
        debugTrace.warmupState = "已断开"
        debugTrace.liveVoiceState = "关闭"
        statusMessage = reason
        Task { [planner] in
            await planner.disconnect()
        }
    }

    func updateHUDQuartzFrame(_ quartzRect: CGRect) {
        inputArbiter?.updateHUDQuartzFrame(quartzRect)
    }

    func toggleVoice() {
        guard isSessionActive else { return }
        if isVoiceEnabled {
            stopVoicePipeline()
            statusMessage = "麦克风已关闭，主屏会话继续。可直接打字下达指令。"
        } else {
            isVoiceEnabled = true
            startVoicePipeline(token: sessionToken)
        }
    }

    // MARK: - Continuous Primary Display Stream

    private func startScreenObservation(token: UUID) {
        let initialGeo = PrimaryScreen.currentGeometry() ?? PrimaryScreen.fallbackGeometry()
        let stream = PrimaryScreenStream(initialGeometry: initialGeo)
        self.screenStream = stream

        screenTask = Task { [weak self] in
            do {
                let frames = try await stream.start()
                for await frame in frames {
                    guard let self, self.isSessionActive, self.sessionToken == token else { break }
                    self.handleIncomingFrame(frame)
                }
                if let self, self.isSessionActive, self.sessionToken == token,
                    let err = stream.failureMessage()
                {
                    self.stopSession(reason: "主屏画面流中断：\(err)")
                }
            } catch {
                if let self, self.isSessionActive, self.sessionToken == token {
                    self.stopSession(reason: error.localizedDescription)
                }
            }
        }
    }

    private func stopScreenObservation() {
        screenTask?.cancel()
        screenTask = nil
        screenStream?.stop()
        screenStream = nil
        latestFrame = nil
        referenceFrame = nil
    }

    private func handleIncomingFrame(_ frame: LiveScreenFrame) {
        if let liveGeo = PrimaryScreen.currentGeometry() {
            screenStream?.updateGeometry(liveGeo)
        }
        latestFrame = frame
        observedFrameCount = frame.id
        recordFrameTelemetry(frame, source: "帧差推送")

        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            frontmostAppName = front.localizedName ?? "主屏应用"
        }

        if let waiter = postActionWakeContinuation {
            postActionWakeContinuation = nil
            waiter.resume()
        }

        if awaitingScreenChange && !isWorking && pendingGuardrail == nil {
            awaitingScreenChange = false
            waitFallbackTask?.cancel()
            waitFallbackTask = nil
            scheduleDecisionTurn(trigger: "画面变化唤醒 (waiting)")
        }
    }

    private func recordFrameTelemetry(_ frame: LiveScreenFrame, source: String) {
        debugTrace.liveFrameID = frame.id
        debugTrace.liveFrameResolution = "\(frame.pixelWidth)×\(frame.pixelHeight)"
        debugTrace.liveFrameKB = Double(frame.jpeg.count) / 1024.0
        debugTrace.liveFrameEncodeMs = frame.encodeMs
        if let diff = frame.diffMetrics {
            debugTrace.liveLumaMeanDelta = diff.meanDelta
            debugTrace.liveLumaActiveRatio = diff.activeCellRatio
        }
        if frame.id == 1 {
            debugTrace.logEvent(
                "SCREEN",
                String(format: "首帧就绪 (%@, %.1f KB, 编码 %.1f ms)", debugTrace.liveFrameResolution, debugTrace.liveFrameKB, frame.encodeMs)
            )
        }
    }

    // MARK: - Continuous Voice Pipeline & Two-Stage Barge-In

    private func startVoicePipeline(token: UUID) {
        Stage.record(.voiceRequested)
        let vToken = UUID()
        voiceToken = vToken
        debugTrace.liveVoiceState = "初始化麦克风…"
        statusMessage = "正在启动持续语音监听…"
        let localGate = gate
        let useEnglish = englishSpeech

        voiceTask = Task { [weak self] in
            do {
                try await VoiceStream.runMicrophone(english: useEnglish, gate: localGate) { [weak self] event in
                    guard let self, self.isSessionActive, self.sessionToken == token, self.voiceToken == vToken else {
                        return
                    }
                    self.handleVoiceEvent(event)
                }
            } catch is CancellationError {
                // Normal teardown
            } catch {
                if let self, self.isSessionActive, self.sessionToken == token, self.voiceToken == vToken {
                    self.stopVoicePipeline()
                    self.statusMessage = error.localizedDescription + "（当前可继续使用文字输入）"
                }
            }
        }
    }

    private func stopVoicePipeline() {
        voiceToken = UUID()
        voiceTask?.cancel()
        voiceTask = nil
        audioWatchdogTask?.cancel()
        audioWatchdogTask = nil
        if isVoiceEnabled {
            Stage.record(.audioStopped)
        }
        isVoiceEnabled = false
        isVoiceListening = false
        speechFrozen = false
        audioLevel = nil
        activeUtteranceID = nil
        debugTrace.liveVoiceState = "关闭"
        gate.setFrozen(false)
    }

    private func startAudioWatchdog(vToken: UUID) {
        lastAudioTimestamp = .now
        audioWatchdogTask?.cancel()
        audioWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isVoiceEnabled, self.voiceToken == vToken else { return }
                if self.lastAudioTimestamp.duration(to: .now) > .seconds(6) {
                    Stage.record(.audioStalled)
                    self.debugTrace.logEvent("VOICE", "连续 6 秒无音频输入，自动关闭语音通道")
                    self.stopVoicePipeline()
                    self.statusMessage = "连续 6 秒未收到麦克风音频流，请检查输入设备（文字会话仍可用）。"
                    return
                }
            }
        }
    }

    func handleVoiceEvent(_ event: VoiceEvent) {
        guard isSessionActive else { return }
        switch event {
        case .engineStarted:
            startAudioWatchdog(vToken: voiceToken)

        case .ready:
            isVoiceListening = true
            debugTrace.liveVoiceState = "持续聆听"
            debugTrace.logEvent("VOICE", "本机流式语音识别就绪")
            statusMessage = "持续聆听中 · 直接说出任务，执行途中也可随时开口打断或纠正。"
            if !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                submitTextDraft()
            }

        case .audioLevel(let meter):
            if audioLevel == nil {
                Stage.record(.audioFlow)
            }
            lastAudioTimestamp = .now
            audioLevel = meter

        case .speechFreezeStarted(let id):
            activeUtteranceID = id
            speechFrozen = true
            debugTrace.liveVoiceState = "阶段1: 起音冻结 (Freeze)"
            debugTrace.logEvent("VOICE", "检测到起音 (~45ms)，本地执行门控已冻结")
            if isWorking {
                statusBeforeFreeze = statusMessage
                statusMessage = "检测到声音，暂停动作等待听清…"
            }

        case .transientNoiseIgnored(let id):
            guard activeUtteranceID == id else { return }
            activeUtteranceID = nil
            speechFrozen = false
            debugTrace.liveVoiceState = "持续聆听"
            debugTrace.logEvent("VOICE", "短促杂音无识别字词，自动解冻恢复")
            if let prev = statusBeforeFreeze, isWorking {
                statusMessage = prev
            }
            statusBeforeFreeze = nil

        case .bargeInConfirmed(let id):
            activeUtteranceID = id
            speechFrozen = false
            statusBeforeFreeze = nil
            debugTrace.liveVoiceState = "阶段2: 正在说话 (Barge-In)"
            debugTrace.logEvent("VOICE", "确认人声输入，触发抢占与画面/AX 预采样")
            if isWorking || awaitingScreenChange {
                interruptedWorkOnCurrentBargeIn = true
                cancelActiveTurnAndActions(
                    recordInTimeline: true,
                    reason: "用户开口说话打断了正在执行的轮次"
                )
            } else {
                interruptedWorkOnCurrentBargeIn = false
            }
            referenceFrame = screenStream?.snapshotLatest() ?? latestFrame
            prewarmSnapshotWhileSpeaking()
            heardTranscript = ""
            statusMessage = "正在听你说…"

        case .partialTranscript(let id, let partial):
            guard activeUtteranceID == id else { return }
            if heardTranscript.isEmpty {
                Stage.record(.speechPartial)
                debugTrace.logEvent("VOICE", "收到首段实时字幕：\(partial.prefix(40))")
            }
            heardTranscript = partial

        case .finalTranscript(let id, let text, let speechMs, let epToFinalMs):
            guard activeUtteranceID == id else { return }
            activeUtteranceID = nil
            speechFrozen = false
            statusBeforeFreeze = nil
            heardTranscript = text
            debugTrace.liveVoiceState = "持续聆听"
            debugTrace.lastSpeechDurationMs = speechMs
            debugTrace.lastEndpointToFinalMs = epToFinalMs
            debugTrace.logEvent(
                "VOICE",
                String(format: "语句完成 (发声 %.0f ms, 端点收敛 %.0f ms): \"%@\"", speechMs, epToFinalMs, String(text.prefix(60)))
            )

            if VoiceBoundary.isImmediateStopCommand(text) {
                Stage.record(.stopShortcutTriggered)
                debugTrace.logEvent("VOICE", "命中本地 0ms 停止口令")
                if pendingGuardrail != nil {
                    cancelGuardrail()
                } else {
                    emergencyInterrupt(reason: "已按你的语音指令停止。")
                }
                return
            }

            if pendingGuardrail != nil && VoiceBoundary.isImmediateConfirmCommand(text) {
                Stage.record(.confirmVoiceTriggered)
                debugTrace.logEvent("VOICE", "命中语音确认口令，放行待确认操作")
                interruptedWorkOnCurrentBargeIn = false
                approveGuardrail()
                return
            }

            if VoiceBoundary.isNonInstructionalFiller(text) {
                let shouldResume = interruptedWorkOnCurrentBargeIn && !currentInstructionText.isEmpty
                interruptedWorkOnCurrentBargeIn = false
                debugTrace.logEvent("VOICE", "过滤纯语气词 \"\(text)\"（保持原目标不变，resume=\(shouldResume)）")
                if shouldResume {
                    heardTranscript = currentInstructionText
                    scheduleDecisionTurn(trigger: "过滤语气词恢复原目标")
                } else {
                    statusMessage = "持续聆听中 · 直接说出你的下一步指令。"
                }
                return
            }

            interruptedWorkOnCurrentBargeIn = false
            pendingSpeechTimings = (speechMs, epToFinalMs)
            submitUserInstruction(text, isSpoken: true)

        case .failed(let msg):
            speechFrozen = false
            debugTrace.liveVoiceState = "异常"
            debugTrace.logEvent("VOICE_ERR", msg)
            statusMessage = msg
        }
    }

    private func prewarmSnapshotWhileSpeaking() {
        guard useScreen else { return }
        let geo = PrimaryScreen.currentGeometry() ?? PrimaryScreen.fallbackGeometry()
        let obsID = observedFrameCount &+ 1
        let inspector = axInspector
        let frameImage = (screenStream?.snapshotLatest() ?? latestFrame)?.cgImage
        let hudNorm = (onHUDFrameProvider?()).flatMap { geo.toNormalized($0) }
        let hintBox = lastKnownWindowBox
        let runParallelVision = (lastNativeAXElementCount < 12 && frameImage != nil)
        Task { [weak self] in
            let tStart = ContinuousClock.now
            let speculativeVisionTask: Task<(items: [VisionPerception.DetectedItem], durationMs: Double), Never>? = runParallelVision
                ? Task.detached(priority: .userInitiated) {
                    VisionPerception.detect(cgImage: frameImage!, hintWindowBox: hintBox, excludedHUDRect: hudNorm)
                }
                : nil

            let timed = await inspector.snapshotTimed(observationID: obsID, geometry: geo)
            var resolvedSnapshot = timed.snapshot
            let nativeCount = resolvedSnapshot?.elements.count ?? 0
            if let frameImage, VisionPerception.shouldAugment(context: resolvedSnapshot) {
                if let speculativeVisionTask {
                    let det = await speculativeVisionTask.value
                    resolvedSnapshot = VisionPerception.merge(detected: det.items, into: resolvedSnapshot, observationID: obsID).snapshot
                } else {
                    resolvedSnapshot = VisionPerception.augment(
                        context: resolvedSnapshot,
                        cgImage: frameImage,
                        observationID: obsID,
                        excludedHUDRect: hudNorm
                    ).snapshot
                }
            } else {
                speculativeVisionTask?.cancel()
            }
            let finalSnapshot = resolvedSnapshot
            let finalMs = DebugTraceStore.ms(tStart.duration(to: .now))
            await MainActor.run {
                self?.lastNativeAXElementCount = nativeCount
                self?.lastKnownWindowBox = finalSnapshot?.windowBox
                self?.prewarmedContext = (finalSnapshot, finalMs)
                if let snap = finalSnapshot {
                    self?.debugTrace.liveAXApp = snap.frontmostApp
                    self?.debugTrace.liveAXElementCount = snap.elements.count
                    self?.debugTrace.liveAXScanMs = finalMs
                }
            }
        }
    }

    // MARK: - User Text, Interruptions & Guardrail Controls

    func submitTextDraft() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isSessionActive {
            startSession(withVoice: false)
            return
        }
        guard !text.isEmpty else { return }
        draftText = ""
        isHUDTextExpanded = false
        onDefocusHUD?()

        if VoiceBoundary.isImmediateStopCommand(text) {
            emergencyInterrupt(reason: "已停止当前任务。")
            return
        }
        if pendingGuardrail != nil && VoiceBoundary.isImmediateConfirmCommand(text) {
            approveGuardrail()
            return
        }
        pendingSpeechTimings = nil
        submitUserInstruction(text, isSpoken: false)
    }

    func emergencyInterrupt(reason: String = "已打断当前操作，随时可以继续说或输入新指令。") {
        guard isSessionActive else { return }
        debugTrace.logEvent("INTERRUPT", reason)
        cancelActiveTurnAndActions(recordInTimeline: true, reason: reason)
        canopy.setBannerState(useScreen ? .activeListening : .hidden)
        canopy.clearAnnotations()
        canopy.hidePointer()
        statusMessage = reason
    }

    private func handlePhysicalTakeover(reason: String) {
        guard isSessionActive else { return }
        debugTrace.logEvent("TAKEOVER", reason)
        cancelActiveTurnAndActions(recordInTimeline: true, reason: reason)
        canopy.setBannerState(useScreen ? .activeListening : .hidden)
        canopy.hidePointer()
        statusMessage = reason + "（你操作完后可直接开口或打字继续）"
    }

    private func cancelActiveTurnAndActions(recordInTimeline: Bool, reason: String) {
        turnGeneration &+= 1
        gate.interrupt()
        setActuationPassthrough(false)
        turnTask?.cancel()
        turnTask = nil
        waitFallbackTask?.cancel()
        waitFallbackTask = nil
        if let waiter = postActionWakeContinuation {
            postActionWakeContinuation = nil
            waiter.resume()
        }
        if let tid = activeTraceID {
            debugTrace.updateTurn(tid) { trace in
                if case .running = trace.outcome {
                    trace.outcome = .interrupted(reason: reason)
                }
            }
            debugTrace.persistSnapshotIfDebug()
            activeTraceID = nil
        }
        let wasActive = isWorking || pendingGuardrail != nil || awaitingScreenChange
        isWorking = false
        awaitingScreenChange = false
        pendingGuardrail = nil
        if recordInTimeline && wasActive {
            timeline.record("interrupted", reason, frameID: latestFrame?.id)
        }
    }

    private func submitUserInstruction(_ text: String, isSpoken: Bool) {
        let now = ContinuousClock.now
        var resolvedInstruction = text
        var stitchedContinuation = false

        if isSpoken,
            let prevTime = lastSpokenInstructionAt,
            turnsUsedForInstruction <= 1
        {
            let gapSeconds = DebugTraceStore.ms(prevTime.duration(to: now)) / 1000.0
            if let merged = VoiceBoundary.shouldStitchContinuation(
                previous: currentInstructionText,
                continuation: text,
                gapSeconds: gapSeconds
            ) {
                resolvedInstruction = merged
                stitchedContinuation = true
                debugTrace.logEvent("VOICE", "短停顿尾音自动拼接 -> \"\(merged.prefix(80))\"")
            }
        }

        let savedRef = isSpoken ? referenceFrame : nil
        cancelActiveTurnAndActions(
            recordInTimeline: !stitchedContinuation && (isWorking || pendingGuardrail != nil),
            reason: "被用户新指令覆盖"
        )
        referenceFrame = savedRef
        if isSpoken {
            lastSpokenInstructionAt = now
        } else {
            lastSpokenInstructionAt = nil
        }
        currentInstructionText = resolvedInstruction
        heardTranscript = resolvedInstruction
        turnsUsedForInstruction = 0
        lastBatchSteps = []
        recentExecutedBatches = []
        preBatchSignature = nil
        consecutiveNoEffectRepeats = 0
        consecutiveStepFailures = 0
        completedNoOpVerifyCount = 0
        timeline.record("user", resolvedInstruction, frameID: latestFrame?.id)
        scheduleDecisionTurn(trigger: isSpoken ? (stitchedContinuation ? "语音续句拼接" : "语音指令") : "文字指令")
    }

    func approveGuardrail() {
        guard isSessionActive, let pending = pendingGuardrail, !isWorking else { return }
        pendingGuardrail = nil
        Stage.record(.guardrailApproved)
        debugTrace.logEvent("GUARDRAIL", "用户已确认执行：\(pending.step.summary)")
        canopy.clearAnnotations()
        canopy.setBannerState(.acting)

        let freshTicket = gate.issue()
        let gen = turnGeneration
        isWorking = true
        activeTraceID = pending.traceID
        statusMessage = "已确认，正在执行 · \(pending.step.summary)"

        turnTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.turnGeneration == gen {
                    self.setActuationPassthrough(false)
                }
            }
            do {
                let allSteps = [pending.step] + pending.remainingSteps
                var effectiveStatus = pending.planStatusAfterBatch
                let completed = try await self.runStepBatch(
                    allSteps,
                    planStatus: pending.planStatusAfterBatch,
                    effectiveStatusOut: &effectiveStatus,
                    ticket: freshTicket,
                    geometry: PrimaryScreen.currentGeometry() ?? pending.geometry,
                    uiContext: pending.uiContext,
                    bypassFirstStepConfirm: true,
                    generation: gen,
                    traceID: pending.traceID,
                    turnStartedClock: pending.turnStartedClock
                )
                if completed {
                    await self.advanceAfterBatch(
                        executedSteps: allSteps,
                        status: effectiveStatus,
                        ticket: freshTicket,
                        generation: gen,
                        traceID: pending.traceID,
                        turnStartedClock: pending.turnStartedClock
                    )
                }
            } catch is CancellationError {
                // Interrupted mid-execution
            } catch {
                self.handleTurnFailure(error, generation: gen, traceID: pending.traceID, turnStartedClock: pending.turnStartedClock)
            }
        }
    }

    func cancelGuardrail() {
        guard let pending = pendingGuardrail else { return }
        let blockedSummary = pending.step.summary
        pendingGuardrail = nil
        Stage.record(.guardrailCancelled)
        debugTrace.logEvent("GUARDRAIL", "用户拒绝执行：\(blockedSummary)")
        if let tid = pending.traceID {
            debugTrace.updateTurn(tid) { trace in
                trace.outcome = .interrupted(reason: "用户取消了敏感操作：\(blockedSummary)")
                trace.totalWallMs = DebugTraceStore.ms(pending.turnStartedClock.duration(to: .now))
            }
        }
        gate.interrupt()
        canopy.clearAnnotations()
        canopy.setBannerState(useScreen ? .activeListening : .hidden)
        timeline.record("user_declined", "User declined confirmation for: \(blockedSummary)", frameID: latestFrame?.id)
        statusMessage = "已取消「\(blockedSummary)」。你可以告诉我要怎么改。"
    }

    // MARK: - Core Observation -> Model -> Safety -> Actuation Loop (with Full Millisecond Tracing)

    private func scheduleDecisionTurn(trigger: String) {
        guard isSessionActive, turnTask == nil else { return }
        let gen = turnGeneration
        isWorking = true
        canopy.setBannerState(useScreen ? .acting : .hidden)
        statusMessage = "正在观察主屏并思考下一步…"

        let speechTimings = pendingSpeechTimings
        pendingSpeechTimings = nil
        let traceID = debugTrace.beginTurn(
            trigger: trigger,
            userText: currentInstructionText,
            provider: provider,
            model: modelName,
            effort: reasoningEffort,
            speechDurationMs: speechTimings?.speechMs,
            endpointToFinalMs: speechTimings?.endpointMs
        )
        activeTraceID = traceID
        let turnStartClock = ContinuousClock.now

        turnTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.executeSingleDecisionTurn(
                    generation: gen,
                    traceID: traceID,
                    turnStartedClock: turnStartClock
                )
            } catch is CancellationError {
                self.debugTrace.updateTurn(traceID) { trace in
                    if case .running = trace.outcome {
                        trace.outcome = .interrupted(reason: "轮次被取消")
                    }
                    trace.totalWallMs = DebugTraceStore.ms(turnStartClock.duration(to: .now))
                }
            } catch {
                self.handleTurnFailure(error, generation: gen, traceID: traceID, turnStartedClock: turnStartClock)
            }
        }
    }

    private func executeSingleDecisionTurn(
        generation: UInt64,
        traceID: UUID,
        turnStartedClock: ContinuousClock.Instant
    ) async throws {
        guard maxTurnsPerInstruction == 0 || turnsUsedForInstruction < maxTurnsPerInstruction else {
            throw PlumeError("已达到单次指令连续执行上限（\(maxTurnsPerInstruction) 步）。可继续说话补充，或在设置中调高上限。")
        }

        let ticket = gate.issue()
        let geometry = PrimaryScreen.currentGeometry() ?? PrimaryScreen.fallbackGeometry()

        // 1. Capture freshest Main Display frame + aligned Accessibility @ref snapshot
        var currentFrame: LiveScreenFrame?
        var uiContext: UIContextSnapshot?
        var frameCaptureMs = 0.0
        var axScanMs = 0.0
        var usedPrewarmedAX = false

        if useScreen {
            let tFrame0 = ContinuousClock.now
            if let stream = screenStream {
                currentFrame = stream.snapshotLatest(forceFreshEncode: true) ?? latestFrame
                if currentFrame == nil {
                    let waitStart = ContinuousClock.now
                    while currentFrame == nil, waitStart.duration(to: .now) < .milliseconds(1500) {
                        try Task.checkCancellation()
                        try await Task.sleep(for: .milliseconds(40))
                        currentFrame = stream.snapshotLatest(forceFreshEncode: true) ?? latestFrame
                    }
                }
                if let currentFrame {
                    latestFrame = currentFrame
                    observedFrameCount = currentFrame.id
                    recordFrameTelemetry(currentFrame, source: "决策快照")
                }
            }
            frameCaptureMs = DebugTraceStore.ms(tFrame0.duration(to: .now))

            let obsID = currentFrame?.id ?? (observedFrameCount &+ 1)
            let hudNorm = (onHUDFrameProvider?()).flatMap { geometry.toNormalized($0) }
            if let prewarmed = prewarmedContext {
                uiContext = prewarmed.snapshot
                axScanMs = prewarmed.durationMs
                usedPrewarmedAX = true
                prewarmedContext = nil
            } else {
                let tPercept0 = ContinuousClock.now
                let cgForParallel = (lastNativeAXElementCount < 12) ? currentFrame?.cgImage : nil
                let hintBox = lastKnownWindowBox
                let speculativeVisionTask: Task<(items: [VisionPerception.DetectedItem], durationMs: Double), Never>? = cgForParallel.map { img in
                    Task.detached(priority: .userInitiated) {
                        VisionPerception.detect(cgImage: img, hintWindowBox: hintBox, excludedHUDRect: hudNorm)
                    }
                }

                let timed = await axInspector.snapshotTimed(observationID: obsID, geometry: geometry)
                uiContext = timed.snapshot
                lastNativeAXElementCount = uiContext?.elements.count ?? 0
                lastKnownWindowBox = uiContext?.windowBox

                if VisionPerception.shouldAugment(context: uiContext), let cf = currentFrame {
                    if let speculativeVisionTask {
                        let det = await speculativeVisionTask.value
                        let merged = VisionPerception.merge(detected: det.items, into: uiContext, observationID: obsID)
                        uiContext = merged.snapshot
                        axScanMs = DebugTraceStore.ms(tPercept0.duration(to: .now))
                        if merged.addedCount > 0 {
                            debugTrace.logEvent(
                                "VISION_SOM",
                                String(format: "并行端侧视觉感知补齐 %d 个 #ID 控件 (总感知 %.1f ms)", merged.addedCount, axScanMs)
                            )
                        }
                    } else {
                        let cgImg = cf.cgImage
                        let existingContext = uiContext
                        let visionTask = Task.detached(priority: .userInitiated) {
                            VisionPerception.augment(
                                context: existingContext,
                                cgImage: cgImg,
                                observationID: obsID,
                                excludedHUDRect: hudNorm
                            )
                        }
                        let fused = await visionTask.value
                        uiContext = fused.snapshot
                        axScanMs = DebugTraceStore.ms(tPercept0.duration(to: .now))
                        if fused.addedCount > 0 {
                            debugTrace.logEvent(
                                "VISION_SOM",
                                String(format: "端侧视觉感知补齐 %d 个 #ID 控件 (%.1f ms)", fused.addedCount, fused.durationMs)
                            )
                        }
                    }
                } else {
                    speculativeVisionTask?.cancel()
                    axScanMs = timed.durationMs
                }
            }

            // If prewarmed snapshot still had sparse AX coverage (e.g. frame hadn't arrived yet when speech began), top up via Vision
            if usedPrewarmedAX, let cf = currentFrame, VisionPerception.shouldAugment(context: uiContext) {
                let cgImg = cf.cgImage
                let existingContext = uiContext
                let visionTask = Task.detached(priority: .userInitiated) {
                    VisionPerception.augment(
                        context: existingContext,
                        cgImage: cgImg,
                        observationID: obsID,
                        excludedHUDRect: hudNorm
                    )
                }
                let fused = await visionTask.value
                uiContext = fused.snapshot
                axScanMs += fused.durationMs
            }

            if let snap = uiContext {
                frontmostAppName = snap.frontmostApp
                debugTrace.liveAXApp = snap.frontmostApp
                debugTrace.liveAXElementCount = snap.elements.count
                debugTrace.liveAXScanMs = axScanMs
            }
        }

        try ensureTurnAlive(ticket: ticket, generation: generation)

        // 2. Render Set-of-Mark (#ID) badges + calibrated 0..1000 edge rulers + last-pointer reticle (`⊕`) onto current frame
        let imageW = currentFrame?.pixelWidth ?? max(1, Int(geometry.quartzFrame.width))
        let imageH = currentFrame?.pixelHeight ?? max(1, Int(geometry.quartzFrame.height))
        var modelFrameJPEG: Data? = currentFrame?.jpeg
        let somCount = uiContext?.elements.count ?? 0
        if let cf = currentFrame {
            let tSom0 = ContinuousClock.now
            let elems = uiContext?.elements ?? []
            if let annotated = SoMAnnotator.annotate(
                cgImage: cf.cgImage,
                elements: elems,
                lastPointerPoint: lastActuatedPoint
            ) {
                modelFrameJPEG = annotated
            }
            frameCaptureMs += DebugTraceStore.ms(tSom0.duration(to: .now))
        }

        let tPrompt0 = ContinuousClock.now
        let stateful = await planner.hasStatefulContext(for: provider) && turnsUsedForInstruction > 0
        // Single-image fast path: send ONLY the fresh Set-of-Mark current frame to avoid doubling upload & ViT patch tokens!
        referenceFrame = nil
        let refJPEG: Data? = nil
        let sysInstruction = PromptBuilder.systemInstruction(mode: executionMode)
        let promptText = try PromptBuilder.buildTurnPrompt(
            timeline: timeline,
            activeGoal: currentInstructionText,
            uiContext: uiContext,
            frameID: currentFrame?.id,
            imageWidth: imageW,
            imageHeight: imageH,
            hasReferenceFrame: false,
            incrementalOnly: stateful
        )
        let promptBuildMs = DebugTraceStore.ms(tPrompt0.duration(to: .now))

        let query = PlannerRequest(
            provider: provider,
            model: modelName,
            effort: reasoningEffort,
            baseURL: customBaseURL,
            systemInstruction: sysInstruction,
            turnPrompt: promptText,
            referenceFrameJPEG: nil,
            currentFrameJPEG: modelFrameJPEG,
            isIncrementalTurn: stateful
        )

        let curInfo: String
        if let cf = currentFrame {
            let bytes = modelFrameJPEG?.count ?? cf.jpeg.count
            curInfo = String(format: "#%llu %d×%d SoM=%d (%.1f KB)", cf.id, cf.pixelWidth, cf.pixelHeight, somCount, Double(bytes) / 1024.0)
        } else {
            curInfo = "无画面"
        }
        let refInfo: String? = nil

        debugTrace.updateTurn(traceID) { trace in
            trace.isIncremental = stateful
            trace.frameCaptureEncodeMs = frameCaptureMs
            trace.axSnapshotMs = axScanMs
            trace.axElementCount = somCount
            trace.axPrewarmed = usedPrewarmedAX
            trace.promptBuildMs = promptBuildMs
            trace.systemInstruction = sysInstruction
            trace.turnPrompt = promptText
            trace.jsonSchema = query.jsonSchema
            trace.currentFrameJPEG = modelFrameJPEG
            trace.currentFrameInfo = curInfo
            trace.referenceFrameJPEG = refJPEG
            trace.referenceFrameInfo = refInfo
            trace.outcome = .running(stage: "等待模型首字 (TTFT)…")
        }
        debugTrace.logEvent(
            "MODEL_REQ",
            String(format: "发送请求 -> %@ | 图=%@ | AX=%d项 (%.1fms) | prompt=%d字", modelName, curInfo, uiContext?.elements.count ?? 0, axScanMs, promptText.count)
        )

        Stage.record(.modelTurnStarted)
        turnsUsedForInstruction += 1

        // 3. Call Model & Measure TTFT + Streaming Generation Time
        let tModel0 = ContinuousClock.now
        let firstTokenInstant = Latest<ContinuousClock.Instant>()
        let chunkCounter = Latest<Int>(0)

        let rawReply = try await planner.complete(query) { [weak self] partialJSON in
            let now = ContinuousClock.now
            var recordedFirst: Double?
            if firstTokenInstant.load() == nil {
                firstTokenInstant.replace(now)
                recordedFirst = DebugTraceStore.ms(tModel0.duration(to: now))
            }
            let nextCount = (chunkCounter.load() ?? 0) + 1
            chunkCounter.replace(nextCount)
            let preview = Self.extractStreamingNarrationPreview(from: partialJSON)

            Task { @MainActor [weak self] in
                guard let self else { return }
                if let ttft = recordedFirst {
                    self.debugTrace.logEvent("MODEL_TTFT", String(format: "收到首个流式 Token (TTFT = %.1f ms)", ttft))
                }
                self.debugTrace.updateTurn(traceID) { trace in
                    if let ttft = recordedFirst {
                        trace.ttftMs = ttft
                        trace.outcome = .running(stage: "模型流式输出中…")
                    }
                    trace.rawStreamingOutput = partialJSON
                    trace.deltaChunkCount = nextCount
                    trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                }
                if let preview, self.turnGeneration == generation, self.isWorking {
                    self.statusMessage = preview
                }
            }
        }

        let tModelDone = ContinuousClock.now
        let modelTotalMs = DebugTraceStore.ms(tModel0.duration(to: tModelDone))
        let ttftVal = firstTokenInstant.load().map { DebugTraceStore.ms(tModel0.duration(to: $0)) } ?? modelTotalMs
        let streamGenMs = max(0, modelTotalMs - ttftVal)

        try ensureTurnAlive(ticket: ticket, generation: generation)

        // 4. Parse & Validate Plan
        let tParse0 = ContinuousClock.now
        let plan = try AgentTurnPlan.parse(rawReply)
        let parseMs = DebugTraceStore.ms(tParse0.duration(to: .now))
        Stage.record(.modelPlanParsed)

        let planSummaryLines = [
            "status: \(plan.status.rawValue)",
            "narration: \(plan.narration)",
            "annotations: \(plan.annotations.count)",
            "steps (\(plan.steps.count)): " + (plan.steps.isEmpty ? "无" : plan.steps.map(\.summary).joined(separator: "  →  ")),
        ].joined(separator: "\n")

        debugTrace.updateTurn(traceID) { trace in
            trace.rawStreamingOutput = rawReply
            trace.ttftMs = ttftVal
            trace.streamGenerationMs = streamGenMs
            trace.modelTotalMs = modelTotalMs
            trace.parseMs = parseMs
            trace.parsedPlanText = planSummaryLines
            trace.outcome = .running(stage: plan.steps.isEmpty ? "模型回复完成" : "执行动作队列…")
            trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
        }
        debugTrace.logEvent(
            "MODEL_DONE",
            String(format: "推理完成 (总计 %.1f ms = TTFT %.1f ms + 流 %.1f ms) -> %@ (%d 步)", modelTotalMs, ttftVal, streamGenMs, plan.status.rawValue, plan.steps.count)
        )

        statusMessage = plan.narration
        timeline.record("assistant", plan.narration, frameID: currentFrame?.id)

        if useScreen && !plan.annotations.isEmpty {
            let persistDuration: Double? = (executionMode == .guideOnly || plan.status != .acting) ? 10.0 : 4.5
            canopy.showAnnotations(
                plan.annotations,
                geometry: geometry,
                autoClearSeconds: persistDuration
            )
        }

        // 4b. Anti-Stuck & Anti-Oscillation Loop Breaker:
        // Catches both period-1 (`A -> A -> A`) and period-2/3 (`A -> B -> A -> B`) unproductive cycles,
        // while allowing legitimate repeated directional scrolling or arrow-key navigation!
        let isRepeatableNavigationOnly = Self.isRepeatableNavigationBatch(plan.steps)
        let recentIdenticalCount = recentExecutedBatches.suffix(5).filter { $0 == plan.steps }.count
        if !plan.steps.isEmpty && !isRepeatableNavigationOnly
            && ((plan.steps == lastBatchSteps && consecutiveNoEffectRepeats >= 2) || recentIdenticalCount >= 2)
        {
            let stopMsg = "检测到连续重复或往复震荡操作但未推进任务，已自动停下等待你补充说明。"
            debugTrace.updateTurn(traceID) { trace in
                trace.outcome = .completed(status: "防震荡循环熔断暂停")
                trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
            }
            debugTrace.logEvent("LOOP_GUARD", "检测到周期重复/震荡动作，自动熔断：\(plan.steps.map(\.summary).joined(separator: " -> "))")
            debugTrace.persistSnapshotIfDebug()
            statusMessage = stopMsg
            isWorking = false
            turnTask = nil
            activeTraceID = nil
            canopy.setBannerState(useScreen ? .activeListening : .hidden)
            canopy.hidePointer()
            return
        }

        // 5. Execute Micro-Batch Steps
        preBatchSignature = currentFrame?.signature ?? latestFrame?.signature
        var effectiveStatus = plan.status
        let finishedAllSteps = try await runStepBatch(
            plan.steps,
            planStatus: plan.status,
            effectiveStatusOut: &effectiveStatus,
            ticket: ticket,
            geometry: geometry,
            uiContext: uiContext,
            bypassFirstStepConfirm: false,
            generation: generation,
            traceID: traceID,
            turnStartedClock: turnStartedClock
        )

        if finishedAllSteps {
            await advanceAfterBatch(
                executedSteps: plan.steps,
                status: effectiveStatus,
                ticket: ticket,
                generation: generation,
                traceID: traceID,
                turnStartedClock: turnStartedClock
            )
        }
    }

    private func runStepBatch(
        _ steps: [AgentStep],
        planStatus: PlanStatus,
        effectiveStatusOut: inout PlanStatus,
        ticket: ActionGate.Ticket,
        geometry: CaptureGeometry,
        uiContext: UIContextSnapshot?,
        bypassFirstStepConfirm: Bool,
        generation: UInt64,
        traceID: UUID?,
        turnStartedClock: ContinuousClock.Instant
    ) async throws -> Bool {
        guard !steps.isEmpty else { return true }
        referenceFrame = nil

        for (index, step) in steps.enumerated() {
            try ensureTurnAlive(ticket: ticket, generation: generation)

            var safetyLabel = "已确认放行"
            if !(bypassFirstStepConfirm && index == 0) {
                var safety = SafetyPolicy.evaluate(step: step, context: uiContext, mode: executionMode)
                if safety == .allow {
                    safety = await actuator.dynamicSafetyRecheck(
                        for: step,
                        geometry: geometry,
                        mode: executionMode
                    )
                }

                switch safety {
                case .allow:
                    safetyLabel = "自动放行"

                case .deny(let reason):
                    timeline.record("blocked", "\(step.summary) blocked: \(reason)", frameID: latestFrame?.id)
                    if let tid = traceID {
                        debugTrace.updateTurn(tid) { trace in
                            trace.stepTraces.append(
                                StepTrace(index: trace.stepTraces.count + 1, summary: step.summary, safetyDecision: "拒绝", durationMs: 0, result: reason)
                            )
                            trace.outcome = .completed(status: "安全策略拒绝")
                            trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                        }
                    }
                    debugTrace.logEvent("SAFETY_DENY", "\(step.summary) -> \(reason)")
                    statusMessage = reason
                    isWorking = false
                    turnTask = nil
                    activeTraceID = nil
                    canopy.setBannerState(useScreen ? .activeListening : .hidden)
                    return false

                case .confirm(let reason):
                    Stage.record(.guardrailTriggered)
                    let highlight = Self.annotationForStep(step, context: uiContext)
                    if let highlight, useScreen {
                        canopy.showAnnotations(
                            [highlight],
                            geometry: geometry,
                            amberHighlight: true,
                            autoClearSeconds: nil
                        )
                    }
                    canopy.setBannerState(.awaitingConfirmation)
                    let tail = Array(steps.dropFirst(index + 1))
                    pendingGuardrail = PendingGuardrail(
                        traceID: traceID,
                        turnStartedClock: turnStartedClock,
                        step: step,
                        remainingSteps: tail,
                        planStatusAfterBatch: planStatus,
                        reason: reason,
                        ticket: ticket,
                        geometry: geometry,
                        uiContext: uiContext,
                        highlightBox: highlight
                    )
                    if let tid = traceID {
                        debugTrace.updateTurn(tid) { trace in
                            trace.outcome = .awaitingConfirmation(reason: reason)
                            trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                        }
                    }
                    debugTrace.logEvent("GUARDRAIL", "暂停等待确认：\(step.summary) (\(reason))")
                    isWorking = false
                    turnTask = nil
                    statusMessage = "安全拦截：\(reason) → 即将执行「\(step.summary)」"
                    return false
                }
            }

            statusMessage = "正在执行 · \(step.summary)"
            let tStep0 = ContinuousClock.now
            setActuationPassthrough(true)
            let receiptText: String
            do {
                let execResult = try await actuator.execute(
                    step,
                    ticket: ticket,
                    gate: gate,
                    geometry: geometry,
                    uiContext: uiContext
                )
                receiptText = execResult.receipt
                if let pt = execResult.actuatedPoint {
                    lastActuatedPoint = pt
                } else if case .openApp = step {
                    lastActuatedPoint = nil
                } else if case .openURL = step {
                    lastActuatedPoint = nil
                }
                consecutiveStepFailures = 0
            } catch let stepErr as PlumeError where consecutiveStepFailures < 1 {
                setActuationPassthrough(false)
                consecutiveStepFailures += 1
                let stepMs = DebugTraceStore.ms(tStep0.duration(to: .now))
                let errReceipt = "\(step.summary) 未成功：\(stepErr.message)"
                timeline.record("step_error", errReceipt, frameID: latestFrame?.id)
                if let tid = traceID {
                    debugTrace.updateTurn(tid) { trace in
                        trace.actuationTotalMs += stepMs
                        trace.stepTraces.append(
                            StepTrace(
                                index: trace.stepTraces.count + 1,
                                summary: step.summary,
                                safetyDecision: safetyLabel,
                                durationMs: stepMs,
                                result: "失败回退 -> \(stepErr.message)"
                            )
                        )
                    }
                }
                debugTrace.logEvent("STEP_FALLBACK", errReceipt)
                effectiveStatusOut = .acting
                return true
            } catch {
                setActuationPassthrough(false)
                throw error
            }
            setActuationPassthrough(false)
            let stepMs = DebugTraceStore.ms(tStep0.duration(to: .now))

            lastActionReceipt = receiptText
            timeline.record("executed", receiptText, frameID: latestFrame?.id)

            if let tid = traceID {
                debugTrace.updateTurn(tid) { trace in
                    trace.actuationTotalMs += stepMs
                    trace.stepTraces.append(
                        StepTrace(
                            index: trace.stepTraces.count + 1,
                            summary: step.summary,
                            safetyDecision: safetyLabel,
                            durationMs: stepMs,
                            result: receiptText
                        )
                    )
                    trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                }
            }
            debugTrace.logEvent("ACTUATOR", String(format: "%@ 完成 (%.1f ms)", step.summary, stepMs))
        }

        return true
    }

    private func advanceAfterBatch(
        executedSteps: [AgentStep],
        status: PlanStatus,
        ticket: ActionGate.Ticket,
        generation: UInt64,
        traceID: UUID?,
        turnStartedClock: ContinuousClock.Instant
    ) async {
        guard turnGeneration == generation, isSessionActive else { return }

        switch status {
        case .acting:
            let tWait0 = ContinuousClock.now
            await waitForPostActionFrame(maxWaitMs: 360)
            let waitMs = DebugTraceStore.ms(tWait0.duration(to: .now))
            let newFrame = screenStream?.snapshotLatest(forceFreshEncode: false) ?? latestFrame
            if let preSig = preBatchSignature, let postSig = newFrame?.signature, !executedSteps.isEmpty {
                let changed = postSig.diff(from: preSig).isMaterialChange
                if !changed {
                    if executedSteps == lastBatchSteps {
                        consecutiveNoEffectRepeats += 1
                    } else {
                        consecutiveNoEffectRepeats = 1
                    }
                    if consecutiveNoEffectRepeats >= 1 {
                        timeline.record(
                            "system_hint",
                            "Observation: Previous action (\(executedSteps.map(\.summary).joined(separator: ", "))) produced NO visual change on the Primary Display. Do NOT repeat the same action—switch strategy (e.g. open_app for a secondary-screen browser, open_url, or click a different #ref).",
                            frameID: newFrame?.id
                        )
                    }
                } else {
                    consecutiveNoEffectRepeats = 0
                }
            }
            if !executedSteps.isEmpty {
                let priorMatch = recentExecutedBatches.suffix(4).contains(executedSteps)
                recentExecutedBatches.append(executedSteps)
                if recentExecutedBatches.count > 8 {
                    recentExecutedBatches.removeFirst(recentExecutedBatches.count - 8)
                }
                if priorMatch && !Self.isRepeatableNavigationBatch(executedSteps) {
                    timeline.record(
                        "system_hint",
                        "Observation: You already executed (\(executedSteps.map(\.summary).joined(separator: ", "))) recently during this instruction. Do NOT cycle back to the same shortcut/click—choose a different #ref, use single-shot shortcuts (e.g. command+p / command+shift+p), or set status=needs_user.",
                        frameID: newFrame?.id
                    )
                }
            }
            lastBatchSteps = executedSteps
            if let tid = traceID {
                debugTrace.updateTurn(tid) { trace in
                    trace.postActionWaitMs = waitMs
                    trace.outcome = .completed(status: "acting → 续接下一轮")
                    trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                }
                debugTrace.persistSnapshotIfDebug()
            }
            guard turnGeneration == generation, isSessionActive, gate.isValid(ticket) else { return }
            turnTask = nil
            activeTraceID = nil
            scheduleDecisionTurn(trigger: "自动续步 (acting)")

        case .waiting:
            if let tid = traceID {
                debugTrace.updateTurn(tid) { trace in
                    trace.outcome = .completed(status: "waiting (等待主屏变化)")
                    trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                }
                debugTrace.persistSnapshotIfDebug()
            }
            isWorking = false
            turnTask = nil
            activeTraceID = nil
            awaitingScreenChange = true
            canopy.setBannerState(useScreen ? .activeListening : .hidden)
            canopy.hidePointer()
            waitFallbackTask?.cancel()
            waitFallbackTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, self.isSessionActive,
                    self.turnGeneration == generation, self.awaitingScreenChange, !self.isWorking
                else { return }
                self.awaitingScreenChange = false
                self.scheduleDecisionTurn(trigger: "等待超时复查 (waiting)")
            }

        case .completed:
            // Engine-level closed-loop outcome verification:
            // If an interactive UI mutation (e.g. click, drag, type) was optimistically marked `completed`
            // yet produced ZERO localized screen feedback within 240ms, automatically run 1 fast verification turn
            // (with the magenta `⊕` reticle showing where the pointer landed) instead of silently succeeding on a dead click.
            let canVerifyTurnLimit = (maxTurnsPerInstruction == 0 || turnsUsedForInstruction < maxTurnsPerInstruction)
            if useScreen,
                completedNoOpVerifyCount < 1,
                canVerifyTurnLimit,
                Self.shouldVerifyCompletedOutcome(steps: executedSteps)
            {
                let tWait0 = ContinuousClock.now
                await waitForPostActionFrame(maxWaitMs: 240)
                let waitMs = DebugTraceStore.ms(tWait0.duration(to: .now))
                let postFrame = screenStream?.snapshotLatest(forceFreshEncode: false) ?? latestFrame
                if let preSig = preBatchSignature,
                    let postSig = postFrame?.signature,
                    !postSig.diff(from: preSig).hasAnyLocalizedFeedback
                {
                    completedNoOpVerifyCount += 1
                    lastBatchSteps = executedSteps
                    recentExecutedBatches.append(executedSteps)
                    if recentExecutedBatches.count > 8 {
                        recentExecutedBatches.removeFirst(recentExecutedBatches.count - 8)
                    }
                    timeline.record(
                        "system_hint",
                        "Observation: Previous action (\(executedSteps.map(\.summary).joined(separator: ", "))) produced ZERO pixel change on the Primary Display—the UI did NOT respond (check the magenta ⊕ reticle on the screenshot for where your pointer landed). Do NOT return empty steps claiming completion: execute an alternative #ref, double-click (count=2), keyboard shortcut, or set status=needs_user if no suitable control is visible.",
                        frameID: postFrame?.id
                    )
                    if let tid = traceID {
                        debugTrace.updateTurn(tid) { trace in
                            trace.postActionWaitMs = waitMs
                            trace.outcome = .completed(status: "completed 无画面响应 → 闭环复核")
                            trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                        }
                        debugTrace.persistSnapshotIfDebug()
                    }
                    debugTrace.logEvent(
                        "CLOSED_LOOP",
                        "completed 动作在 \(Int(waitMs))ms 内未产生任何画面反馈，自动触发 1 次闭环核验：\(executedSteps.map(\.summary).joined(separator: ", "))"
                    )
                    guard turnGeneration == generation, isSessionActive, gate.isValid(ticket) else { return }
                    turnTask = nil
                    activeTraceID = nil
                    scheduleDecisionTurn(trigger: "闭环无响应复核 (completed→verify)")
                    return
                } else if let tid = traceID {
                    debugTrace.updateTurn(tid) { trace in
                        trace.postActionWaitMs = waitMs
                    }
                }
            }

            lastBatchSteps = executedSteps
            consecutiveNoEffectRepeats = 0
            if let tid = traceID {
                debugTrace.updateTurn(tid) { trace in
                    trace.outcome = .completed(status: status.rawValue)
                    trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                }
                debugTrace.persistSnapshotIfDebug()
            }
            isWorking = false
            turnTask = nil
            activeTraceID = nil
            awaitingScreenChange = false
            canopy.setBannerState(useScreen ? .activeListening : .hidden)
            canopy.hidePointer()

        case .needsUser:
            lastBatchSteps = executedSteps
            consecutiveNoEffectRepeats = 0
            if let tid = traceID {
                debugTrace.updateTurn(tid) { trace in
                    trace.outcome = .completed(status: status.rawValue)
                    trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
                }
                debugTrace.persistSnapshotIfDebug()
            }
            isWorking = false
            turnTask = nil
            activeTraceID = nil
            awaitingScreenChange = false
            canopy.setBannerState(useScreen ? .activeListening : .hidden)
            canopy.hidePointer()
        }
    }

    private func waitForPostActionFrame(maxWaitMs: Int) async {
        let beforeID = latestFrame?.id
        try? await Task.sleep(for: .milliseconds(95))
        if latestFrame?.id != beforeID {
            return
        }
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(max(40, maxWaitMs - 95)))
            if let waiter = self?.postActionWakeContinuation {
                self?.postActionWakeContinuation = nil
                waiter.resume()
            }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.postActionWakeContinuation = cont
        }
        timeoutTask.cancel()
    }

    private func ensureTurnAlive(ticket: ActionGate.Ticket, generation: UInt64) throws {
        try Task.checkCancellation()
        guard isSessionActive, turnGeneration == generation, gate.isValid(ticket) else {
            throw CancellationError()
        }
    }

    private func handleTurnFailure(
        _ error: any Error,
        generation: UInt64,
        traceID: UUID?,
        turnStartedClock: ContinuousClock.Instant
    ) {
        guard turnGeneration == generation, isSessionActive else { return }
        Stage.record(.modelTurnFailed)
        setActuationPassthrough(false)
        isWorking = false
        turnTask = nil
        activeTraceID = nil
        canopy.setBannerState(useScreen ? .activeListening : .hidden)
        canopy.hidePointer()
        statusMessage = error.localizedDescription
        timeline.record("error", error.localizedDescription, frameID: latestFrame?.id)
        if let tid = traceID {
            debugTrace.updateTurn(tid) { trace in
                trace.outcome = .failed(error: error.localizedDescription)
                trace.totalWallMs = DebugTraceStore.ms(turnStartedClock.duration(to: .now))
            }
            debugTrace.persistSnapshotIfDebug()
        }
        debugTrace.logEvent("ERROR", error.localizedDescription)
    }

    // MARK: - Helpers

    nonisolated private static func isRepeatableNavigationBatch(_ steps: [AgentStep]) -> Bool {
        !steps.isEmpty && steps.allSatisfy { step in
            switch step {
            case .scroll, .wait:
                return true
            case .hotkey(let key, let mods):
                return mods.isEmpty && [
                    "up", "down", "left", "right",
                    "arrowup", "arrowdown", "arrowleft", "arrowright",
                    "pagedown", "pageup",
                ].contains(key.lowercased())
            default:
                return false
            }
        }
    }

    nonisolated private static func shouldVerifyCompletedOutcome(steps: [AgentStep]) -> Bool {
        guard !steps.isEmpty else { return false }
        return steps.contains { step in
            switch step {
            case .click, .drag, .scroll, .type, .openApp, .openURL:
                return true
            case .hotkey(let key, let mods):
                let k = key.lowercased()
                // Clipboard copy or app/window hide/quit shortcuts need not trigger visual verification
                if mods.contains(.command) && ["c", "q", "h", "m"].contains(k) {
                    return false
                }
                return true
            case .move, .wait:
                return false
            }
        }
    }

    private static func annotationForStep(
        _ step: AgentStep,
        context: UIContextSnapshot?
    ) -> OverlayAnnotation? {
        switch step {
        case .click(let ref, let x, let y, _, _, _),
            .move(let ref, let x, let y),
            .scroll(let ref, let x, let y, _, _),
            .type(_, let ref, let x, let y, _, _):
            if let ref, let el = context?.element(forRef: ref) {
                return OverlayAnnotation(
                    kind: .box,
                    x: el.box.x,
                    y: el.box.y,
                    width: max(12, el.box.width),
                    height: max(12, el.box.height),
                    text: step.summary
                )
            }
            if let x, let y {
                return OverlayAnnotation(kind: .circle, x: x, y: y, width: 48, height: 48, text: step.summary)
            }
            return nil

        default:
            return nil
        }
    }

    nonisolated private static func extractStreamingNarrationPreview(from partialJSON: String) -> String? {
        guard let keyRange = partialJSON.range(of: "\"narration\"") else { return nil }
        let afterKey = partialJSON[keyRange.upperBound...]
        guard let colonIdx = afterKey.firstIndex(of: ":") else { return nil }
        let afterColon = afterKey[afterKey.index(after: colonIdx)...].drop(while: { $0.isWhitespace })
        guard afterColon.first == "\"" else { return nil }
        let body = afterColon.dropFirst()
        var out = ""
        var escaped = false
        for ch in body {
            if escaped {
                if ch == "n" { out.append(" ") } else { out.append(ch) }
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "\"" {
                break
            }
            out.append(ch)
            if out.count >= 160 { break }
        }
        let clean = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.count >= 2 ? clean : nil
    }
}
