import CoreGraphics
import Foundation
import PlumeCore

func runChecks() async throws {
    var passedCount = 0
    func check(_ name: String, _ ok: Bool) {
        if !ok {
            fputs("FAIL: \(name)\n", stderr)
            exit(1)
        }
        passedCount += 1
        print("PASS [\(passedCount)] \(name)")
    }
        // 1. Primary Display Geometry, Strict Main-Screen Clamping & Secondary-Display Window Relocation
        let mainGeo = CaptureGeometry(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            quartzWorkArea: CGRect(x: 0, y: 25, width: 1920, height: 995),
            primaryDisplayHeight: 1080,
            pixelScale: 2.0
        )

        check(
            "normalized center maps to primary display center",
            mainGeo.toQuartz(NormalizedPoint(x: 500, y: 500)) == CGPoint(x: 960, y: 540)
        )
        check(
            "native 1280x720 screenshot pixel center (640, 360) maps directly to primary display (960, 540)",
            mainGeo.toQuartzFromImagePixel(x: 640, y: 360, imageWidth: 1280, imageHeight: 720) == CGPoint(x: 960, y: 540)
        )
        check(
            "native 1280x720 screenshot pixel (960, 540) maps to 75% primary display (1440, 810)",
            mainGeo.toQuartzFromImagePixel(x: 960, y: 540, imageWidth: 1280, imageHeight: 720) == CGPoint(x: 1440, y: 810)
        )
        let topLeftClamped = mainGeo.toQuartz(NormalizedPoint(x: 0, y: 0))
        let bottomRightClamped = mainGeo.toQuartz(NormalizedPoint(x: 1000, y: 1000))
        check(
            "synthetic pointer coordinates strictly stay inside primary display bounds",
            mainGeo.quartzFrame.contains(topLeftClamped) && mainGeo.quartzFrame.contains(bottomRightClamped)
        )
        check(
            "Quartz to AppKit Y-axis inversion",
            mainGeo.quartzToAppKit(CGRect(x: 100, y: 80, width: 300, height: 200))
                == CGRect(x: 100, y: 800, width: 300, height: 200)
        )

        // Decision #1: Window already on primary display is NOT moved
        let onPrimaryWin = CGRect(x: 120, y: 90, width: 1000, height: 700)
        check(
            "window already on primary display requires no relocation",
            mainGeo.relocationDestinationIfOffPrimary(for: onPrimaryWin) == nil
        )

        // Decision #1: Target app's active window on left secondary monitor (-1600, 100) is relocated & centered on primary work area
        let secondaryLeftWin = CGRect(x: -1600, y: 100, width: 1200, height: 800)
        let relocated = mainGeo.relocationDestinationIfOffPrimary(for: secondaryLeftWin)
        check(
            "active window on secondary monitor relocates into primary work area",
            relocated != nil && mainGeo.quartzWorkArea.contains(relocated!)
                && relocated!.size == CGSize(width: 1200, height: 800)
        )

        // Decision #1: Oversized 4K secondary-monitor window shrinks to fit primary display work area
        let hugeSecondaryWin = CGRect(x: 2200, y: -200, width: 3200, height: 2000)
        let shrunk = mainGeo.relocationDestinationIfOffPrimary(for: hugeSecondaryWin)
        check(
            "oversized secondary-monitor window shrinks to primary work area",
            shrunk == mainGeo.quartzWorkArea
        )

        // 2. Perceptual LumaSignature Screen Change Gating (fast 32x18 grid)
        let baseGrid = Array(repeating: UInt8(100), count: LumaSignature.count)
        let sigA = LumaSignature(samples: baseGrid)!
        var clockTickGrid = baseGrid
        clockTickGrid[0] = 115 // single cell clock/caret blink
        let sigClock = LumaSignature(samples: clockTickGrid)!
        check(
            "1-cell clock/caret blink does not trigger redundant frame emission",
            !sigClock.diff(from: sigA).isMaterialChange
        )

        var singleButtonGrid = baseGrid
        singleButtonGrid[200] = 124 // localized single-button/row-selection visual feedback (delta = 24)
        let sigSingleBtn = LumaSignature(samples: singleButtonGrid)!
        check(
            "dead 0-delta frame rejects feedback while localized 1-cell button change passes closed-loop check",
            !sigA.diff(from: sigA).hasAnyLocalizedFeedback
                && sigSingleBtn.diff(from: sigA).hasAnyLocalizedFeedback
        )

        var popupGrid = baseGrid
        for i in 120..<140 { popupGrid[i] = 210 } // ~3.4% area localized popup menu
        let sigPopup = LumaSignature(samples: popupGrid)!
        check(
            "localized popup menu or dialog immediately triggers material screen change",
            sigPopup.diff(from: sigA).isMaterialChange
        )

        // 3. UIContextSnapshot @ref Lookup & Password Redaction
        let searchBox = UIElementSnapshot(
            ref: "@e1",
            role: "searchfield",
            label: "搜索或输入网址",
            value: "https://openai.com",
            box: NormalizedRect(x: 250, y: 50, width: 500, height: 36),
            focused: true,
            pressable: true,
            editable: true
        )
        let passwordBox = UIElementSnapshot(
            ref: "e2",
            role: "password",
            label: "Account Password",
            value: "super-secret-12345",
            box: NormalizedRect(x: 300, y: 400, width: 400, height: 36),
            secure: true,
            editable: true
        )
        check("password field value is strictly stripped at snapshot construction", passwordBox.value == nil)
        let watermarked = UIElementSnapshot(
            ref: "3",
            role: "link",
            label: "\u{200B}\u{2062}\u{FEFF}项目文档｜质检\u{200D}\u{2064}",
            box: NormalizedRect(x: 100, y: 100, width: 120, height: 30)
        )
        check(
            "Unicode format/zero-width watermark scalars (Cf/Cc) are universally stripped from UI labels",
            watermarked.label == "项目文档｜质检"
        )

        let uiCtx = UIContextSnapshot(
            observationID: 7,
            frontmostApp: "Safari",
            bundleID: "com.apple.Safari",
            pid: 999,
            windowTitle: "Start Page",
            windowBox: NormalizedRect(x: 50, y: 40, width: 900, height: 900),
            focusedRef: "e1",
            focusedSecure: false,
            elements: [searchBox, passwordBox]
        )
        check(
            "#ref lookup normalizes '#1', '@e1', 'e1', and '1' identically",
            uiCtx.element(forRef: "#1") == searchBox
                && uiCtx.element(forRef: "@e1") == searchBox
                && uiCtx.element(forRef: "e1") == searchBox
                && uiCtx.element(forRef: "1") == searchBox
        )
        let summaryNorm = uiCtx.compactSummary()
        check(
            "compact SoM summary formats #ID and unified 0..1000 normalized @(x,y) anchor without leaking password",
            summaryNorm.contains("coordSpace=0..1000x0..1000")
                && summaryNorm.contains("#1 [searchfield]")
                && summaryNorm.contains("@(500,68)")
                && !summaryNorm.contains("super-secret-12345")
        )

        // 4. Universal AgentTurnPlan Schema & 3-Tier SoM + Unified 0..1000 Normalized Micro-Batch Parsing
        let schemaData = Data(AgentTurnPlan.jsonSchemaString.utf8)
        let schemaObj = try JSONSerialization.jsonObject(with: schemaData) as? [String: Any]
        check("strict JSON schema parses cleanly", schemaObj?["additionalProperties"] as? Bool == false)

        let samplePlanJSON = """
        ```json
        {
          "narration": "正在通过 #1 聚焦搜索栏并点击画布归一化坐标",
          "status": "acting",
          "annotations": [
            {"kind": "box", "x": 250, "y": 50, "width": 500, "height": 36, "toX": null, "toY": null, "text": "搜索栏"}
          ],
          "steps": [
            {
              "action": "click", "ref": "#1", "x": null, "y": null, "toX": null, "toY": null, "direction": null,
              "deltaX": null, "deltaY": null, "button": "left", "count": 1, "modifiers": null,
              "text": null, "key": null, "clearFirst": null, "submit": null, "waitMs": null
            },
            {
              "action": "type", "ref": "1", "x": null, "y": null, "toX": null, "toY": null, "direction": null,
              "deltaX": null, "deltaY": null, "button": null, "count": null, "modifiers": null,
              "text": "OpenAI Skydive 架构", "key": null, "clearFirst": true, "submit": true, "waitMs": null
            },
            {
              "action": "click", "ref": null, "x": 782, "y": 602, "toX": null, "toY": null, "direction": null,
              "deltaX": null, "deltaY": null, "button": "left", "count": 1, "modifiers": null,
              "text": null, "key": null, "clearFirst": null, "submit": null, "waitMs": null
            }
          ]
        }
        ```
        """
        let plan = try AgentTurnPlan.parse(samplePlanJSON)
        check(
            "AgentTurnPlan parses #ID SoM steps (x/y null) AND unified 0..1000 normalized coordinates (782, 602)",
            plan.status == .acting && plan.steps.count == 3 && plan.annotations.count == 1
        )
        check(
            "out-of-bounds normalized coordinates (>1000) are rejected",
            (try? AgentTurnPlan.parse(#"{"narration":"bad","status":"acting","annotations":[],"steps":[{"action":"click","ref":null,"x":1280,"y":50,"toX":null,"toY":null,"deltaX":null,"deltaY":null,"button":"left","count":1,"modifiers":null,"text":null,"key":null,"clearFirst":null,"submit":null,"waitMs":null}]}"#)) == nil
        )

        // 4b. DeepSeek V4.1 Flash Compact JSON (omitted null fields) & Provider Defaults
        check(
            "DeepSeek V4.1 Flash provider defaults to deepseek-flash with thinking disabled (.none)",
            ProviderKind.deepSeek.suggestedModel == "deepseek-flash"
                && ProviderKind.deepSeek.defaultBaseURL == "https://api.deepseek.com"
                && ProviderKind.deepSeek.defaultEffort == .none
                && ProviderKind.deepSeek.envKeyName == "DEEPSEEK_API_KEY"
        )
        let scrollDirJSON = #"{"narration":"往下滑","status":"completed","annotations":[],"steps":[{"action":"scroll","x":500,"y":600,"direction":"down","deltaY":-520},{"action":"scroll","ref":"12","direction":"up","deltaY":400}]}"#
        let scrollDirPlan = try AgentTurnPlan.parse(scrollDirJSON)
        check(
            "explicit scroll direction ('down'/'up') overrides ambiguous negative/positive VLM deltaY signs",
            scrollDirPlan.steps[0] == .scroll(ref: nil, x: 500, y: 600, deltaX: 0, deltaY: 520)
                && scrollDirPlan.steps[1] == .scroll(ref: "12", x: nil, y: nil, deltaX: 0, deltaY: -400)
                && scrollDirPlan.steps[0].summary == "向下滚动 (500, 600) (520px)"
                && scrollDirPlan.steps[1].summary == "向上滚动 #12 (400px)"
        )
        let compactDeepSeekJSON = #"{"narration":"双击确认","status":"completed","annotations":[],"steps":[{"action":"click","ref":"14","count":2},{"action":"hotkey","key":"left"}]}"#
        let compactPlan = try AgentTurnPlan.parse(compactDeepSeekJSON)
        check(
            "compact DeepSeek JSON supports double-click on #ref without null filler fields",
            compactPlan.status == .completed
                && compactPlan.steps.count == 2
                && compactPlan.steps[0] == .click(ref: "14", x: nil, y: nil, button: .left, count: 2, modifiers: [])
                && compactPlan.steps[1] == .hotkey(key: "left", modifiers: [])
        )

        // 5. SafetyPolicy: "平时不烦人、关键处必拦"
        check(
            "routine search click & type flow freely without nagging in Co-Pilot mode",
            SafetyPolicy.evaluate(step: plan.steps[0], context: uiCtx, mode: .copilot) == .allow
                && SafetyPolicy.evaluate(step: plan.steps[1], context: uiCtx, mode: .copilot) == .allow
        )

        let typeInPassword = AgentStep.type(text: "123456", ref: "e2", x: nil, y: nil, clearFirst: false, submit: true)
        if case .deny = SafetyPolicy.evaluate(step: typeInPassword, context: uiCtx, mode: .copilot) {
            check("typing into password field is hard-denied and handed back to user", true)
        } else {
            check("typing into password field is hard-denied and handed back to user", false)
        }

        let deleteBtn = UIElementSnapshot(
            ref: "e9",
            role: "button",
            label: "彻底删除项目",
            box: NormalizedRect(x: 400, y: 500, width: 120, height: 32),
            pressable: true
        )
        let payBtn = UIElementSnapshot(
            ref: "e10",
            role: "button",
            label: "Confirm Purchase & Pay",
            box: NormalizedRect(x: 600, y: 500, width: 160, height: 32),
            pressable: true
        )
        let ascendBtn = UIElementSnapshot(
            ref: "e11",
            role: "button",
            label: "Sort Ascending",
            box: NormalizedRect(x: 100, y: 100, width: 100, height: 28),
            pressable: true
        )
        let riskyCtx = UIContextSnapshot(
            observationID: 8,
            frontmostApp: "Chrome",
            pid: 1001,
            elements: [deleteBtn, payBtn, ascendBtn]
        )

        if case .confirm = SafetyPolicy.evaluate(
            step: .click(ref: "e9", x: 460, y: 516, button: .left, count: 1, modifiers: []),
            context: riskyCtx,
            mode: .copilot
        ) {
            check("destructive delete button triggers mandatory guardrail confirmation", true)
        } else {
            check("destructive delete button triggers mandatory guardrail confirmation", false)
        }

        if case .confirm = SafetyPolicy.evaluate(
            step: .click(ref: "e10", x: 680, y: 516, button: .left, count: 1, modifiers: []),
            context: riskyCtx,
            mode: .copilot
        ) {
            check("payment button triggers mandatory guardrail confirmation", true)
        } else {
            check("payment button triggers mandatory guardrail confirmation", false)
        }

        check(
            "harmless 'Ascending' button does NOT false-positive on 'send' word boundary",
            SafetyPolicy.evaluate(
                step: .click(ref: "e11", x: 150, y: 114, button: .left, count: 1, modifiers: []),
                context: riskyCtx,
                mode: .copilot
            ) == .allow
        )

        if case .confirm = SafetyPolicy.evaluate(
            step: .type(text: "sudo rm -rf /tmp/build", ref: nil, x: nil, y: nil, clearFirst: false, submit: true),
            context: riskyCtx,
            mode: .copilot
        ) {
            check("high-risk shell command triggers guardrail confirmation", true)
        } else {
            check("high-risk shell command triggers guardrail confirmation", false)
        }

        if case .deny = SafetyPolicy.evaluate(step: plan.steps[0], context: uiCtx, mode: .guideOnly) {
            check("Guide-Only mode blocks all OS input mutations", true)
        } else {
            check("Guide-Only mode blocks all OS input mutations", false)
        }

        // 6. ActionGate Two-Stage Freeze -> Transient Noise Unfreeze vs Confirmed Barge-In Interrupt
        let gate = ActionGate()
        let t1 = gate.issue()
        check("fresh ticket admits initial step", gate.admitStep(t1))

        // Stage 1: Onset freezes local OS dispatch
        gate.setFrozen(true)
        check("frozen gate blocks synchronous admitStep", !gate.admitStep(t1))

        // Transient tap/cough recovery: unfreezing within 80ms lets suspended awaitReady proceed!
        Task {
            try? await Task.sleep(for: .milliseconds(70))
            gate.setFrozen(false)
        }
        let resumedAfterNoise = await gate.awaitReady(t1)
        check("awaitReady resumes cleanly when transient tap/cough unfreezes", resumedAfterNoise && gate.admitStep(t1))

        // Confirmed barge-in while frozen immediately aborts awaitReady!
        gate.setFrozen(true)
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            gate.interrupt()
        }
        let abortedOnBargeIn = await gate.awaitReady(t1)
        check("awaitReady aborts immediately when Stage-2 barge-in interrupts", !abortedOnBargeIn && !gate.isValid(t1))

        // 7. VoiceBoundary Adaptive Noise Floor & Instant Stop/Confirm Shortcuts
        var vb = VoiceBoundary()
        check("speech onset detected at 50ms", vb.input(rms: 0.045, seconds: 0.05) == .onset)
        for _ in 0..<8 {
            _ = vb.input(rms: 0.05, seconds: 0.05, stableFor: 0.1)
        }
        check("activeSpeechSeconds exceeds 220ms Stage-2 confirmation threshold", vb.activeSpeechSeconds >= 0.22)
        for _ in 0..<18 where vb.speaking {
            _ = vb.input(rms: 0.0008, seconds: 0.05)
        }
        check("natural silence endpoints utterance", !vb.speaking && vb.reason == .quiet)

        check(
            "canonicalIntentKey strips punctuation, whitespace, and format scalars without dropping human-language characters",
            VoiceBoundary.canonicalIntentKey("  帮我往下滑！\u{200B} ") == "帮我往下滑"
                && VoiceBoundary.canonicalIntentKey("Open Safari.") == "opensafari"
                && VoiceBoundary.canonicalIntentKey("嗯嗯嗯。") == "嗯嗯嗯"
                && VoiceBoundary.canonicalIntentKey("  …！？ ") == ""
        )
        check(
            "hasTerminalSentencePunctuation detects decoder end-of-sentence punctuation across CJK and Latin",
            VoiceBoundary.hasTerminalSentencePunctuation("帮我打开浏览器。")
                && VoiceBoundary.hasTerminalSentencePunctuation("往下滑？")
                && VoiceBoundary.hasTerminalSentencePunctuation("Open Chrome!")
                && !VoiceBoundary.hasTerminalSentencePunctuation("帮我打开浏览器，")
                && !VoiceBoundary.hasTerminalSentencePunctuation("帮我打开")
        )

        // 8. ConversationTimeline Retains Latest User Intent Across Long Multi-Step Runs
        var timeline = ConversationTimeline(maxEntries: 12)
        timeline.record("user", "打开 Safari 搜索 OpenAI Skydive", frameID: 1)
        for stepIdx in 1...30 {
            timeline.record("executed", "Step \(stepIdx) done", frameID: UInt64(stepIdx))
        }
        check(
            "rolling timeline preserves current user instruction across 30+ action receipts",
            timeline.entries.count == 12 && timeline.entries.first?.role == "user"
        )

        // 9. v0.7 Full-Duplex Superscalar Pipeline: Streaming Step Extraction, Speculative Matching & 3-Way Barge-In
        let halfStreamBeforeClose = #"{"narration":"双击播放","steps":[{"action":"click","ref":"14","count":2"#
        let halfStreamAfterFirstStep = #"{"narration":"双击播放","steps":[{"action":"click","ref":"14","count":2},{"action":"type","text":"未完"#
        let emptyStepsStream = #"{"narration":"已就绪","steps":[],"status":"completed"}"#
        check(
            "SSE incremental first-step extractor parses steps[0] immediately upon closing '}' before full JSON completes",
            AgentTurnPlan.extractFirstStreamingStep(from: halfStreamBeforeClose) == nil
                && AgentTurnPlan.extractFirstStreamingStep(from: emptyStepsStream) == nil
                && AgentTurnPlan.extractFirstStreamingStep(from: halfStreamAfterFirstStep)
                    == .click(ref: "14", x: nil, y: nil, button: .left, count: 2, modifiers: [])
        )

        check(
            "Decision #2 co-speech prefix safety boundary allows only reversible open_app/open_url/scroll/move steps",
            AgentStep.openApp(name: "Safari").isSafeCoSpeechPrefixStep
                && AgentStep.scroll(ref: "8", x: nil, y: nil, deltaX: 0, deltaY: 260).isSafeCoSpeechPrefixStep
                && !AgentStep.click(ref: "8", x: nil, y: nil, button: .left, count: 1, modifiers: []).isSafeCoSpeechPrefixStep
                && !AgentStep.type(text: "abc", ref: "3", x: nil, y: nil, clearFirst: false, submit: true).isSafeCoSpeechPrefixStep
                && !AgentStep.hotkey(key: "w", modifiers: [.command]).isSafeCoSpeechPrefixStep
        )

        check(
            "speculative canonical intent key normalizes trailing punctuation and whitespace for 0ms preflight cache hits",
            VoiceBoundary.canonicalIntentKey("帮我往下滑。") == VoiceBoundary.canonicalIntentKey(" 帮我往下滑！ ")
                && VoiceBoundary.canonicalIntentKey("往下滑！") == "往下滑"
        )

        check(
            "neuro-prosodic endpointing & speculative signal gate rely purely on VAD offset, volatile convergence, and sentence punctuation (zero word tables)",
            VoiceBoundary.recommendedQuietEndpointSeconds(
                forPartial: "往下滑。",
                stableFor: 0.14,
                neuralSpeechEnded: true,
                volatileConverged: true,
                fullDuplex: false
            ) == 0.42
                && VoiceBoundary.recommendedQuietEndpointSeconds(
                    forPartial: "帮我把这个空浏览器",
                    stableFor: 0.05,
                    decoderFinalized: false,
                    neuralSpeechEnded: false,
                    volatileConverged: false,
                    fullDuplex: false
                ) == 0.84
                && VoiceBoundary.recommendedQuietEndpointSeconds(
                    forPartial: "往下滑",
                    stableFor: 0.14,
                    neuralSpeechEnded: true,
                    volatileConverged: false,
                    fullDuplex: false
                ) == 0.42
                && VoiceBoundary.recommendedQuietEndpointSeconds(
                    forPartial: "往下滑",
                    stableFor: 0.14,
                    neuralSpeechEnded: true,
                    volatileConverged: true,
                    fullDuplex: true
                ) == 0.36
                && VoiceBoundary.recommendedQuietEndpointSeconds(
                    forPartial: "帮我打开",
                    stableFor: 0.05,
                    decoderFinalized: false,
                    neuralSpeechEnded: false,
                    volatileConverged: false,
                    fullDuplex: true
                ) == 0.64
                && VoiceBoundary.shouldTriggerSpeculativePreflight(
                    partial: "往下滑",
                    quietSeconds: 0.19,
                    stableSeconds: 0.12,
                    volatileConverged: true
                )
                && !VoiceBoundary.shouldTriggerSpeculativePreflight(
                    partial: "帮我把这个空浏览器",
                    quietSeconds: 0.22,
                    stableSeconds: 0.15,
                    volatileConverged: false
                )
        )

        let clauseSplit = VoiceBoundary.extractCompletedCoSpeechClause("先帮我打开 Safari，然后搜索周杰伦")
        let shortPrefixSplit = VoiceBoundary.extractCompletedCoSpeechClause("好的，然后搜索周杰伦")
        check(
            "prosodic clause-boundary pipelining splits completed clauses on decoder punctuation without discourse word lists",
            clauseSplit?.prefixClause == "先帮我打开 Safari"
                && clauseSplit?.remainder == "然后搜索周杰伦"
                && shortPrefixSplit == nil
        )

        // 10. Crisp Acoustic Empty-Partial Endpoint & Semantic Loop Signature
        check(
            "empty partial endpoint uses patient 720ms in default non-duplex and crisp 400ms burst in full-duplex",
            VoiceBoundary.recommendedQuietEndpointSeconds(forPartial: "", stableFor: nil, activeSpeechSeconds: 0.42) == 0.72
                && VoiceBoundary.recommendedQuietEndpointSeconds(forPartial: "", stableFor: nil, activeSpeechSeconds: 0.42, fullDuplex: true) == 0.40
                && VoiceBoundary.recommendedQuietEndpointSeconds(forPartial: "", stableFor: nil, activeSpeechSeconds: 1.30, fullDuplex: true) == 0.68
        )

        let newFolderBtnA = UIElementSnapshot(
            ref: "5",
            role: "button",
            label: "新建文件夹...",
            box: NormalizedRect(x: 120, y: 80, width: 22, height: 22),
            pressable: true,
            editable: false
        )
        let newFolderBtnShifted = UIElementSnapshot(
            ref: "9",
            role: "button",
            label: "新建文件夹...",
            box: NormalizedRect(x: 120, y: 80, width: 22, height: 22),
            pressable: true,
            editable: false
        )
        let ctxA = UIContextSnapshot(observationID: 21, frontmostApp: "Code", pid: 77, elements: [newFolderBtnA])
        let ctxB = UIContextSnapshot(observationID: 22, frontmostApp: "Code", pid: 77, elements: [newFolderBtnShifted])
        check(
            "semanticLoopSignature collapses volatile #ref shifts on identical creation triggers & inline rename payloads",
            AgentStep.click(ref: "5", x: nil, y: nil, button: .left, count: 1, modifiers: []).semanticLoopSignature(in: ctxA)
                == AgentStep.click(ref: "9", x: nil, y: nil, button: .left, count: 1, modifiers: []).semanticLoopSignature(in: ctxB)
                && AgentStep.type(text: "demo_dir", ref: "12", x: nil, y: nil, clearFirst: false, submit: true).semanticLoopSignature(in: ctxA)
                    == AgentStep.type(text: "demo_dir", ref: "14", x: nil, y: nil, clearFirst: false, submit: true).semanticLoopSignature(in: ctxB)
                && AgentStep.type(text: "demo_dir", ref: "12", x: nil, y: nil, clearFirst: false, submit: true).semanticLoopSignature(in: ctxA)
                    != AgentStep.type(text: "other_dir", ref: "12", x: nil, y: nil, clearFirst: false, submit: true).semanticLoopSignature(in: ctxA)
        )

        // 11. v0.8 System-Level Invariants: TurnStateMachine FIFO Drain, GoalLedger, invoke_menu & Spatial/Compose Safety
        var sm = TurnStateMachine()
        let g1 = sm.commitGoal("往左", isSpoken: true)
        sm.enterPlanning(observationID: 101)
        sm.enterActuating(observationID: 101, isCompletedStatus: true)
        let qDown = QueuedUtterance(text: "往下", speechDurationMs: 420, endpointToFinalMs: 95)
        let qRight = QueuedUtterance(text: "往右", speechDurationMs: 390, endpointToFinalMs: 88)
        let dDown = sm.arbitrateFinalUtterance(qDown, alreadyMarkedAppending: false, speculativeFullDuplex: true)
        let dRight = sm.arbitrateFinalUtterance(qRight, alreadyMarkedAppending: false, speculativeFullDuplex: true)
        check(
            "TurnStateMachine queues rapid commands in strict FIFO while a completed batch is finishing",
            g1.resolvedGoal == "往左"
                && dDown == .enqueuedInFIFO(queueDepth: 1)
                && dRight == .enqueuedInFIFO(queueDepth: 2)
        )
        let popped1 = sm.popQueuedFollowUpOrBecomeIdle(terminalStatus: .completed)
        let g2 = sm.commitGoal(popped1!.text, isSpoken: true)
        let popped2 = sm.popQueuedFollowUpOrBecomeIdle(terminalStatus: .completed)
        let poppedEmpty = sm.popQueuedFollowUpOrBecomeIdle(terminalStatus: .completed)
        check(
            "TurnStateMachine unified exit funnel drains FIFO queue atomically without snowballing or orphaning items",
            popped1?.text == "往下"
                && g2.resolvedGoal == "往下"
                && popped2?.text == "往右"
                && poppedEmpty == nil
                && sm.phase == .idle
        )

        // Preemption during multi-turn `planning` clears stale FIFO queue
        _ = sm.commitGoal("打开 VS Code 创建项目", isSpoken: true)
        sm.enterPlanning(observationID: 102)
        _ = sm.arbitrateFinalUtterance(
            QueuedUtterance(text: "然后再运行测试", speechDurationMs: 600, endpointToFinalMs: 90),
            alreadyMarkedAppending: true,
            speculativeFullDuplex: true
        )
        let preemptDisp = sm.arbitrateFinalUtterance(
            QueuedUtterance(text: "不对，先打开终端", speechDurationMs: 700, endpointToFinalMs: 85),
            alreadyMarkedAppending: false,
            speculativeFullDuplex: true
        )
        check(
            "mid-turn correction preempts active planning turn and purges stale queued follow-ups",
            preemptDisp == .preemptAndExecuteImmediately && sm.ledger.queuedFollowUps.isEmpty
        )

        // Closed-loop no-op immediately blocks repeating the dead batch on the verification turn
        let deadDrag = [AgentStep.drag(fromX: 500, fromY: 500, toX: 250, toY: 500)]
        let deadSig = deadDrag.map { $0.semanticLoopSignature(in: nil) }
        sm.recordClosedLoopVerification(steps: deadDrag, semanticSignatures: deadSig, regime: .none)
        let clEval = sm.evaluateLoopGuard(steps: deadDrag, semanticSignatures: deadSig, isRepeatableNavigationOnly: false)
        check(
            "TurnStateMachine blocks CLOSED_LOOP verification turn from replaying an identical 0-effect batch",
            clEval.shouldTrip && clEval.isClosedLoopDuplicate
        )

        // Structured CommittedCoSpeechPrefix rendering in PromptBuilder (zero string-hacking of primaryGoal!)
        let prefixLedger = CommittedCoSpeechPrefix(
            prefixClause: "先帮我打开 Safari",
            executedSteps: [.openApp(name: "Safari")],
            receipts: ["已打开 Safari"]
        )
        let ledgerPrompt = try PromptBuilder.buildTurnPrompt(
            timeline: ConversationTimeline(),
            activeGoal: "先帮我打开 Safari，然后搜索 PlumePilot",
            committedPrefix: prefixLedger,
            uiContext: nil,
            frameID: 88,
            hasReferenceFrame: false,
            incrementalOnly: false
        )
        check(
            "PromptBuilder renders CommittedCoSpeechPrefix as a clean structured section without mutating activeGoal",
            ledgerPrompt.contains("=== COMMITTED CO-SPEECH PREFIX")
                && ledgerPrompt.contains("打开应用「Safari」")
                && ledgerPrompt.contains("先帮我打开 Safari，然后搜索 PlumePilot\n")
        )

        // Native `invoke_menu` parsing, `appMenus` context summary & menu safety guardrails
        let menuPlan = try AgentTurnPlan.parse(
            #"{"narration":"打开文件夹","steps":[{"action":"invoke_menu","text":"文件 > 打开文件夹…"}],"status":"acting","annotations":[]}"#
        )
        let menuCtx = UIContextSnapshot(
            observationID: 55,
            frontmostApp: "Code",
            pid: 9701,
            menuCommands: ["文件 > 新建文本文件 (⌘N)", "文件 > 打开文件夹… (⌘O)"],
            elements: []
        )
        check(
            "invoke_menu action parses cleanly, exposes appMenus in compactSummary, and enforces high-stakes menu guardrails",
            menuPlan.steps == [.invokeMenu(path: "文件 > 打开文件夹…")]
                && menuCtx.compactSummary().contains("appMenus=[文件 > 新建文本文件 (⌘N) | 文件 > 打开文件夹… (⌘O)]")
                && SafetyPolicy.evaluate(step: .invokeMenu(path: "文件 > 打开文件夹…"), context: menuCtx, mode: .copilot) == .allow
                && SafetyPolicy.evaluate(step: .invokeMenu(path: "文件 > 移到废纸篓"), context: menuCtx, mode: .copilot) != .allow
        )

        // Spatial Vision OCR coordinate safety & Compose auto-send (`submit: true`) guardrail
        let visionPayLabel = UIElementSnapshot(
            ref: "31",
            role: "text",
            label: "确认支付 ¥199",
            box: NormalizedRect(x: 600, y: 700, width: 140, height: 40),
            pressable: false,
            editable: false
        )
        let chatInput = UIElementSnapshot(
            ref: "1",
            role: "textarea",
            label: "消息输入框",
            box: NormalizedRect(x: 300, y: 820, width: 500, height: 80),
            focused: true,
            editable: true
        )
        let chatSendBtn = UIElementSnapshot(
            ref: "2",
            role: "button",
            label: "发送",
            box: NormalizedRect(x: 820, y: 860, width: 70, height: 32),
            pressable: true
        )
        let chatSearchInput = UIElementSnapshot(
            ref: "3",
            role: "searchfield",
            label: "搜索聊天记录",
            box: NormalizedRect(x: 80, y: 60, width: 180, height: 28),
            editable: true
        )
        let chatAndCanvasCtx = UIContextSnapshot(
            observationID: 66,
            frontmostApp: "CustomChat",
            pid: 1234,
            focusedRef: "1",
            elements: [chatInput, chatSendBtn, chatSearchInput, visionPayLabel]
        )
        let coordClickOnVisionPay = SafetyPolicy.evaluate(
            step: .click(ref: nil, x: 650, y: 720, button: .left, count: 1, modifiers: []),
            context: chatAndCanvasCtx,
            mode: .copilot
        )
        let chatTypeWithSubmit = SafetyPolicy.evaluate(
            step: .type(text: "今晚八点见", ref: "1", x: nil, y: nil, clearFirst: false, submit: true),
            context: chatAndCanvasCtx,
            mode: .copilot
        )
        let chatTypeDraftOnly = SafetyPolicy.evaluate(
            step: .type(text: "今晚八点见", ref: "1", x: nil, y: nil, clearFirst: false, submit: false),
            context: chatAndCanvasCtx,
            mode: .copilot
        )
        let searchTypeWithSubmit = SafetyPolicy.evaluate(
            step: .type(text: "项目纪要", ref: "3", x: nil, y: nil, clearFirst: true, submit: true),
            context: chatAndCanvasCtx,
            mode: .copilot
        )
        check(
            "spatial SafetyPolicy catches coordinate clicks on Vision OCR pay labels and guards compose auto-send without nagging search bars",
            coordClickOnVisionPay != .allow
                && chatTypeWithSubmit != .allow
                && chatTypeDraftOnly == .allow
                && searchTypeWithSubmit == .allow
        )

        // Neural decoder segment-finality endpoint: steady 0.62s when decoderFinalized alone in non-duplex, 0.40s in full-duplex (0.36s with terminal punct)
        check(
            "neural speech decoder segment finality stays steady (620ms) without VAD offset in default non-duplex and accelerates in full-duplex",
            VoiceBoundary.recommendedQuietEndpointSeconds(forPartial: "往下滑", stableFor: 0.04, decoderFinalized: true, fullDuplex: false) == 0.62
                && VoiceBoundary.recommendedQuietEndpointSeconds(forPartial: "往下滑", stableFor: 0.04, decoderFinalized: true, fullDuplex: true) == 0.40
                && VoiceBoundary.recommendedQuietEndpointSeconds(forPartial: "往下滑。", stableFor: 0.04, decoderFinalized: true, fullDuplex: true) == 0.36
        )

        // 12. v0.9 System-Level Abstractions: TaskThread Multi-Turn Clarification, FrameWatermark, 3-Regime Feedback, SceneGraphGeometry & SceneVocabulary
        var threadSM = TurnStateMachine()
        let c1 = threadSM.commitGoal("把这个文件删了", isSpoken: true)
        threadSM.enterPlanning(observationID: 201)
        // Declarative clarification statement WITHOUT '?' still stays open purely because terminalStatus == .needsUser!
        _ = threadSM.popQueuedFollowUpOrBecomeIdle(terminalStatus: .needsUser, assistantNarration: "请直接说出你要删除的目标文件名。")
        let c2 = threadSM.commitGoal("0.py", isSpoken: true)
        threadSM.enterPlanning(observationID: 202)
        _ = threadSM.popQueuedFollowUpOrBecomeIdle(terminalStatus: .needsUser, assistantNarration: "确认将 0.py 移到废纸篓吗？")
        let c3 = threadSM.commitGoal("确认删除", isSpoken: true)
        threadSM.enterPlanning(observationID: 203)
        _ = threadSM.popQueuedFollowUpOrBecomeIdle(terminalStatus: .completed, assistantNarration: "已删除 0.py")
        let cFresh = threadSM.commitGoal("打开 QQ音乐", isSpoken: true)
        check(
            "TaskThread preserves multi-turn needs_user clarification context across N turns and closes cleanly upon completed",
            !c1.continuedClarification
                && c2.continuedClarification
                && c3.continuedClarification
                && c3.resolvedGoal.contains("把这个文件删了")
                && c3.resolvedGoal.contains("0.py")
                && c3.resolvedGoal.contains("确认删除")
                && !cFresh.continuedClarification
                && cFresh.resolvedGoal == "打开 QQ音乐"
        )

        // Monotonic FrameWatermark + 3-Regime LumaSignature feedback classification
        let baseSamples = [UInt8](repeating: 80, count: LumaSignature.count)
        var microSamples = baseSamples
        microSamples[120] = 135  // 1 localized cell highlight (<1.8% area, peakDelta = 55)
        var materialSamples = baseSamples
        for idx in 40..<110 { materialSamples[idx] = 160 }  // ~12% area transition

        let sigBase = LumaSignature(samples: baseSamples)!
        let sigMicro = LumaSignature(samples: microSamples)!
        let sigMaterial = LumaSignature(samples: materialSamples)!
        let wm = FrameWatermark(frameID: 10, signature: sigBase)
        check(
            "LumaSignature 3-regime feedback and FrameWatermark separate dead clicks, micro row highlights, and material transitions",
            sigBase.diff(from: sigBase).regime == .none
                && sigMicro.diff(from: sigBase).regime == .microHighlightOnly
                && sigMaterial.diff(from: sigBase).regime == .materialTransition
                && !wm.hasMaterialChangeOccurred(latestFrameID: 10, latestSignature: sigMaterial)
                && !wm.hasMaterialChangeOccurred(latestFrameID: 11, latestSignature: sigBase)
                && wm.hasMaterialChangeOccurred(latestFrameID: 11, latestSignature: sigMaterial)
        )

        // 2D `8x6` Grid `AXCoverage` computation (zero magic titlebar offsets or button label strings)
        let stdWindow = NormalizedRect(x: 80, y: 40, width: 840, height: 820)
        let outerTrafficLightsOnly = [
            NormalizedRect(x: 92, y: 50, width: 12, height: 12),
            NormalizedRect(x: 108, y: 50, width: 12, height: 12),
            NormalizedRect(x: 124, y: 50, width: 12, height: 12),
        ]
        var headerToolbarOnly = outerTrafficLightsOnly
        for i in 0..<12 {
            headerToolbarOnly.append(NormalizedRect(x: 140 + i * 55, y: 96, width: 42, height: 24))
        }
        var richIDEBoxes = headerToolbarOnly
        for row in 0..<6 {
            richIDEBoxes.append(NormalizedRect(x: 150, y: 220 + row * 70, width: 120, height: 22))
            richIDEBoxes.append(NormalizedRect(x: 460, y: 220 + row * 70, width: 260, height: 28))
        }
        check(
            "2D spatial grid AXCoverage classifies border-only windows as .none, canvas-below-toolbar windows as .sparseInterior, and distributed UIs as .rich",
            SceneGraphGeometry.computeAXCoverage(controlBoxes: outerTrafficLightsOnly, windowBox: stdWindow) == .none
                && SceneGraphGeometry.computeAXCoverage(controlBoxes: headerToolbarOnly, windowBox: stdWindow) == .sparseInterior
                && SceneGraphGeometry.computeAXCoverage(controlBoxes: richIDEBoxes, windowBox: stdWindow) == .rich
        )

        // Universal Spatial-Semantic Dominance NMS + Spatial Salience Tiering
        let nmsCandidates: [UIElementSnapshot] = [
            UIElementSnapshot(ref: "1", role: "group", label: "播放", box: NormalizedRect(x: 300, y: 500, width: 44, height: 30)),
            UIElementSnapshot(ref: "2", role: "button", label: "播放", box: NormalizedRect(x: 300, y: 500, width: 42, height: 28), pressable: true),
            UIElementSnapshot(ref: "3", role: "treeitem", label: "0.py", box: NormalizedRect(x: 100, y: 170, width: 140, height: 22), pressable: true),
            UIElementSnapshot(ref: "4", role: "cell", label: "0.py", box: NormalizedRect(x: 100, y: 170, width: 138, height: 22)),
            UIElementSnapshot(ref: "5", role: "button", label: "+", box: NormalizedRect(x: 500, y: 100, width: 14, height: 14), pressable: true),
            UIElementSnapshot(ref: "6", role: "button", label: "-", box: NormalizedRect(x: 505, y: 100, width: 14, height: 14), pressable: true),
        ]
        let nmsResult = SceneGraphGeometry.deduplicateBySpatialDominance(
            nmsCandidates,
            box: \.box,
            role: \.role,
            label: \.label,
            editable: \.editable,
            focused: \.focused
        )
        let editorTabTier = SceneGraphGeometry.spatialSalienceTier(
            box: NormalizedRect(x: 320, y: 95, width: 90, height: 26),
            role: "tab",
            editable: false,
            focused: false,
            isOverlayOrMenu: false,
            windowBox: stdWindow
        )
        let bottomStatusBadgeTier = SceneGraphGeometry.spatialSalienceTier(
            box: NormalizedRect(x: 780, y: 846, width: 48, height: 18),
            role: "button",
            editable: false,
            focused: false,
            isOverlayOrMenu: false,
            windowBox: stdWindow
        )
        check(
            "Spatial-Semantic Dominance NMS collapses group/button and treeitem/cell overlaps while preserving distinct adjacent buttons and prioritizing tabs over status bars",
            nmsResult.map(\.ref) == ["2", "3", "5", "6"]
                && editorTabTier < bottomStatusBadgeTier
        )

        // General discourse/prosodic co-speech clause split + high-purity cross-modal SceneVocabulary extraction
        let coSplit1 = VoiceBoundary.extractCompletedCoSpeechClause("先帮我打开 QQ音乐，再往下滑一点")
        let coSplit2 = VoiceBoundary.extractCompletedCoSpeechClause("打开浏览器，接着进入 GitHub 仓库")
        let vocabSnap = UIContextSnapshot(
            observationID: 77,
            frontmostApp: "Google Chrome",
            pid: 551,
            windowTitle: "0.py — skydive",
            menuCommands: ["文件 > 打开文件夹… (⌘O)"],
            roleDescriptions: ["标签页", "按钮"],
            elements: [
                UIElementSnapshot(ref: "1", role: "tab", label: "0.py - 内存用量 - 167 MB", box: NormalizedRect(x: 240, y: 90, width: 80, height: 26)),
                UIElementSnapshot(ref: "2", role: "button", label: "双击播放", box: NormalizedRect(x: 420, y: 310, width: 90, height: 30)),
                UIElementSnapshot(ref: "3", role: "button", label: "此按钮也可以执行缩放窗口的操作", box: NormalizedRect(x: 188, y: 81, width: 14, height: 14)),
                UIElementSnapshot(ref: "4", role: "text", label: "正在跳转型steam.. 99%6", box: NormalizedRect(x: 487, y: 490, width: 180, height: 22)),
            ]
        )
        let extractedVocab = vocabSnap.extractSceneVocabulary()
        check(
            "discourse co-speech splitter and high-purity extractSceneVocabulary keep OS role nouns & clean tabs while rejecting noisy OCR/sentences",
            coSplit1?.prefixClause == "先帮我打开 QQ音乐"
                && coSplit2?.prefixClause == "打开浏览器"
                && extractedVocab.contains("标签页")
                && extractedVocab.contains("0.py")
                && extractedVocab.contains("双击播放")
                && extractedVocab.contains("打开文件夹")
                && !extractedVocab.contains(where: { $0.contains("此按钮也可以") || $0.contains("steam") })
        )

        // 13. Full-Duplex Hardening: ActionGate Multi-Ticket Monotonic Revocation Watermark & Task-Scoped Timeline Hints
        let duplexGate = ActionGate()
        let turnTicket = duplexGate.issue()
        let coSpeechTicket = duplexGate.issue(invalidatePrior: false)
        let bothLive = duplexGate.isValid(turnTicket) && duplexGate.isValid(coSpeechTicket)
        duplexGate.revoke(coSpeechTicket)
        let targetedRevokeOK = duplexGate.isValid(turnTicket) && !duplexGate.isValid(coSpeechTicket)
        let coSpeechTicket2 = duplexGate.issue(invalidatePrior: false)
        _ = duplexGate.interrupt()
        let globalInterruptRevokesAll = !duplexGate.isValid(turnTicket) && !duplexGate.isValid(coSpeechTicket2)
        check(
            "ActionGate monotonic revocation watermark isolates concurrent co-speech tickets and atomically revokes all tickets on interrupt",
            bothLive && targetedRevokeOK && globalInterruptRevokesAll
        )

        var scopedTimeline = ConversationTimeline()
        scopedTimeline.record("user", "往左吧", frameID: 1)
        scopedTimeline.record("executed", "快捷键 left 已触发", frameID: 1)
        scopedTimeline.record("system_hint", "Hint 1", frameID: 2)
        scopedTimeline.record("system_hint", "Hint 2", frameID: 2)
        scopedTimeline.record("system_hint", "Hint 3", frameID: 2)
        let cappedAtTwo = scopedTimeline.entries.filter { $0.role == "system_hint" }.map(\.text) == ["Hint 2", "Hint 3"]
        scopedTimeline.purgeEphemeralHintsForNewTask()
        scopedTimeline.record("user", "打开第一个标签页", frameID: 3)
        let purgedCleanly = scopedTimeline.entries.allSatisfy { $0.role != "system_hint" }
            && scopedTimeline.entries.contains { $0.role == "executed" }
            && scopedTimeline.entries.last?.text == "打开第一个标签页"
        check(
            "ConversationTimeline caps intra-task system_hint entries at 2 and purges stale hints on new TaskThread open",
            cappedAtTwo && purgedCleanly
        )

        // 14. Interactive Voice N-Best Lattice, Fullscreen Scene Summary & Top-Level Forbidden Dead Actions
        var nbestSM = TurnStateMachine()
        let dedupedNBest = VoiceBoundary.deduplicateDistinctAlternatives(
            primary: "走廊角的返回。",
            candidates: ["走廊角的返回", "左上角的返回", "走上角的返回"]
        )
        let nbestCommit = nbestSM.commitGoal(
            "走廊角的返回。",
            alternatives: dedupedNBest,
            isSpoken: true
        )
        check(
            "VoiceBoundary and TaskThread deduplicate punctuation N-best variants and project distinct phonetic candidates",
            nbestCommit.resolvedGoal.contains("走廊角的返回。")
                && nbestCommit.resolvedGoal.contains("\"左上角的返回\"")
                && nbestCommit.resolvedGoal.contains("\"走上角的返回\"")
                && !nbestCommit.resolvedGoal.contains("\"走廊角的返回\"")
        )

        let failedHotkey = [AgentStep.hotkey(key: "f", modifiers: [.control, .command])]
        nbestSM.recordClosedLoopVerification(
            steps: failedHotkey,
            semanticSignatures: failedHotkey.map { $0.semanticLoopSignature(in: nil) },
            regime: .none
        )
        let recoveryPrompt = try PromptBuilder.buildTurnPrompt(
            timeline: ConversationTimeline(),
            activeGoal: nbestSM.ledger.primaryGoal,
            forbiddenDeadActions: nbestSM.ledger.forbiddenDeadActions,
            uiContext: nil,
            frameID: 974,
            hasReferenceFrame: false,
            incrementalOnly: false
        )
        _ = nbestSM.commitGoal("新指令", isSpoken: false)
        check(
            "GoalLedger tracks 0-response dead actions, PromptBuilder renders FORBIDDEN DEAD ACTIONS header, and new goals reset it",
            recoveryPrompt.contains("=== FORBIDDEN DEAD ACTIONS")
                && recoveryPrompt.contains("快捷键 control+command+f")
                && nbestSM.ledger.forbiddenDeadActions.isEmpty
        )

        let thirtyMenus = (1...30).map { "菜单 > 命令\($0)" } + ["显示 > 退出全屏幕 (fn⌃F)"]
        let fsCtx = UIContextSnapshot(
            observationID: 99,
            frontmostApp: "Google Chrome",
            pid: 19911,
            windowTitle: "BeatStage",
            isFullScreen: true,
            menuCommands: thirtyMenus,
            elements: []
        )
        let fsSummary = fsCtx.compactSummary()
        check(
            "UIContextSnapshot exposes fullscreen=true and retains >=31 balanced appMenus items including View > Exit Full Screen",
            fsSummary.contains("fullscreen=true")
                && fsSummary.contains("显示 > 退出全屏幕 (fn⌃F)")
        )

        // 15. Phase-Structural Non-Full-Duplex vs Full-Duplex Arbitration Safety
        var nonDuplexSM = TurnStateMachine()
        _ = nonDuplexSM.commitGoal("往下滑", isSpoken: true)
        nonDuplexSM.enterPlanning(observationID: 301)
        nonDuplexSM.enterActuating(observationID: 301, isCompletedStatus: true)
        let nonDuplexFollowUp = nonDuplexSM.arbitrateFinalUtterance(
            QueuedUtterance(text: "再往下滑", speechDurationMs: 500, endpointToFinalMs: 80),
            alreadyMarkedAppending: false,
            speculativeFullDuplex: false
        )
        check(
            "non-full-duplex arbitration strictly preempts active batches rather than queueing parallel follow-ups",
            nonDuplexFollowUp == .preemptAndExecuteImmediately
        )

        // 16. TimeIndexedTranscriptAssembler (CMTimeRange Anti-Duplication) & TaskThread Passive-Stop Closure
        var asrAssembler = VoiceBoundary.TimeIndexedTranscriptAssembler()
        _ = asrAssembler.upsert(startSeconds: 0.0, endSeconds: 0.65, text: "往下", alternatives: [], isFinal: false)
        let firstFinal = asrAssembler.upsert(startSeconds: 0.0, endSeconds: 1.02, text: "往下拉", alternatives: ["往下滑"], isFinal: true)
        let punctFinal = asrAssembler.upsert(startSeconds: 0.0, endSeconds: 1.05, text: "往下拉。", alternatives: ["往下滑。"], isFinal: true)

        var multiSegAssembler = VoiceBoundary.TimeIndexedTranscriptAssembler()
        _ = multiSegAssembler.upsert(startSeconds: 0.0, endSeconds: 1.80, text: "打开新标签页", alternatives: [], isFinal: true)
        let seqJoined = multiSegAssembler.upsert(
            startSeconds: 1.82,
            endSeconds: 3.40,
            text: "然后关闭其他表情页",
            alternatives: ["然后关闭其他标签页"],
            isFinal: true
        )
        let supersededMerge = multiSegAssembler.upsert(
            startSeconds: 0.0,
            endSeconds: 3.42,
            text: "打开新标签页，然后关闭其他标签页。",
            alternatives: [],
            isFinal: true
        )
        check(
            "TimeIndexedTranscriptAssembler replaces overlapping CMTimeRange finals in-place (zero S+S duplication) while concatenating sequential spans",
            firstFinal.fullText == "往下拉"
                && punctFinal.fullText == "往下拉。"
                && punctFinal.alternatives == ["往下滑。"]
                && seqJoined.fullText == "打开新标签页然后关闭其他表情页"
                && seqJoined.alternatives.contains("打开新标签页然后关闭其他标签页")
                && supersededMerge.fullText == "打开新标签页，然后关闭其他标签页。"
        )

        var standbySM = TurnStateMachine()
        _ = standbySM.commitGoal("没让你点这个", isSpoken: true)
        standbySM.enterPlanning(observationID: 401)
        _ = standbySM.popQueuedFollowUpOrBecomeIdle(terminalStatus: .completed, assistantNarration: "好的，已停下。")
        let freshAfterStop = standbySM.commitGoal("往下拉", isSpoken: true)
        let ctxVocab = VoiceBoundary.buildContextualVocabulary(sceneTerms: ["Google Chrome", "2048", "google chrome"])
        check(
            "structured completed status closes TaskThread cleanly and dynamic contextual vocabulary deduplicates live scene terms without hardcoded word tables",
            !standbySM.ledger.thread.awaitingUserClarification
                && !freshAfterStop.continuedClarification
                && freshAfterStop.resolvedGoal == "往下拉"
                && !freshAfterStop.resolvedGoal.contains("好的，已停下")
                && ctxVocab == ["Google Chrome", "2048"]
        )

        // 17. Word-Level Acoustic Confidence Spans (`transcriptionConfidence`) & Running-App English Brand Token Extraction
        let lowConfSpans = VoiceBoundary.extractLowConfidenceSpans(
            from: [
                ("，", 0.18),
                ("帮我创建一个新的", 0.96),
                ("科目", 0.24),
                ("标签", 0.93),
                ("也。", 0.42),
            ]
        )
        var confSM = TurnStateMachine()
        let confCommit = confSM.commitGoal(
            "帮我创建一个新的科目标签也。",
            alternatives: ["帮我创建一个新的科目标签页。"],
            lowConfidenceSpans: lowConfSpans,
            isSpoken: true
        )
        check(
            "extractLowConfidenceSpans ignores fillers/high-conf runs and projects low-confidence acoustic spans alongside N-best in TaskThread",
            lowConfSpans.map(\.token) == ["科目", "也"]
                && confCommit.resolvedGoal.contains("ASR phonetic N-best alternatives:")
                && confCommit.resolvedGoal.contains("ASR low-confidence acoustic spans: [\"科目\"(0.24), \"也\"(0.42)]")
        )

        let bilingualScene = UIContextSnapshot(
            observationID: 120,
            frontmostApp: "Google Chrome",
            pid: 901,
            runningApps: ["访达", "Safari浏览器", "T3 Code (Beta)", "OBS Studio", "Obsidian"],
            roleDescriptions: ["标签页"],
            elements: []
        )
        let bilingualVocab = bilingualScene.extractSceneVocabulary()
        check(
            "extractSceneVocabulary dynamically extracts embedded English app brand tokens ('Chrome', 'Safari', 'OBS', 'Obsidian') while filtering 'Beta'",
            bilingualVocab.contains("Google Chrome")
                && bilingualVocab.contains("Chrome")
                && bilingualVocab.contains("Safari")
                && bilingualVocab.contains("OBS")
                && bilingualVocab.contains("Obsidian")
                && !bilingualVocab.contains("Beta")
        )

        // 18. Active Modal Surface Geometry, Neuro-Linguistic VAD+Volatile Endpointing & Universal Node Schema Normalization
        let modalBox = NormalizedRect(x: 380, y: 440, width: 280, height: 210)
        let modalControls = [
            UIElementSnapshot(ref: "1", role: "textfield", label: "存储为", value: "total.py", box: NormalizedRect(x: 420, y: 460, width: 200, height: 24), editable: true),
            UIElementSnapshot(ref: "2", role: "textfield", label: "标签", box: NormalizedRect(x: 420, y: 498, width: 200, height: 24), editable: true),
            UIElementSnapshot(ref: "3", role: "popupbutton", label: "位置", box: NormalizedRect(x: 420, y: 534, width: 170, height: 24), pressable: true),
            UIElementSnapshot(ref: "4", role: "disclosuretriangle", label: "展开", box: NormalizedRect(x: 615, y: 534, width: 22, height: 22), pressable: true),
            UIElementSnapshot(ref: "5", role: "popupbutton", label: "格式", box: NormalizedRect(x: 420, y: 575, width: 180, height: 24), pressable: true),
            UIElementSnapshot(ref: "6", role: "button", label: "取消", box: NormalizedRect(x: 545, y: 618, width: 48, height: 24), pressable: true),
            UIElementSnapshot(ref: "7", role: "button", label: "保存", box: NormalizedRect(x: 602, y: 618, width: 48, height: 24), pressable: true),
        ]
        let modalCtx = UIContextSnapshot(
            observationID: 130,
            frontmostApp: "Code",
            pid: 902,
            windowBox: NormalizedRect(x: 100, y: 80, width: 820, height: 860),
            activeSurfaceBox: modalBox,
            elements: modalControls
        )
        let emptyCustomModalCtx = UIContextSnapshot(
            observationID: 131,
            frontmostApp: "CustomDirectUI",
            pid: 903,
            windowBox: NormalizedRect(x: 100, y: 80, width: 820, height: 860),
            activeSurfaceBox: modalBox,
            elements: [modalControls[6]]
        )
        check(
            "activeSurfaceBox evaluates 2D AXCoverage over active modal sheet (.rich, 0ms OCR) while keeping sparse custom modals eligible for Vision OCR",
            modalCtx.axCoverage == .rich && emptyCustomModalCtx.axCoverage != .rich
        )

        check(
            "neuro-prosodic joint VAD offset + volatileRange convergence commits at 420ms while holding unstabilized mid-breath pauses at 840ms",
            VoiceBoundary.recommendedQuietEndpointSeconds(
                forPartial: "打开新的标签页",
                stableFor: 0.08,
                neuralSpeechEnded: true,
                volatileConverged: true,
                fullDuplex: false
            ) == 0.42
                && VoiceBoundary.recommendedQuietEndpointSeconds(
                    forPartial: "帮我把这个浏览器",
                    stableFor: 0.06,
                    decoderFinalized: false,
                    neuralSpeechEnded: false,
                    volatileConverged: false,
                    fullDuplex: false
                ) == 0.84
        )

        let dirtyNodeA = UIElementSnapshot(
            ref: "1",
            role: "button",
            label: "GitLens &mdash;&nbsp;[$(question) Help](command:gitlens.launchpad.indicator.action)",
            value: "GitLens — Help",
            box: NormalizedRect(x: 200, y: 900, width: 80, height: 20),
            pressable: true
        )
        let dirtyNodeB = UIElementSnapshot(
            ref: "2",
            role: "textfield",
            label: "$(terminal) 搜索框",
            value: "2048",
            box: NormalizedRect(x: 400, y: 120, width: 200, height: 28),
            editable: true
        )
        let cleanSummary = UIContextSnapshot(
            observationID: 132,
            frontmostApp: "Code",
            pid: 904,
            elements: [dirtyNodeA, dirtyNodeB]
        ).compactSummary()
        check(
            "UIElementSnapshot schema normalizer strips URI schemes, codicon macros & HTML entities and deduplicates val==label",
            dirtyNodeA.label == "GitLens — Help"
                && !cleanSummary.contains("command:gitlens")
                && !cleanSummary.contains("$(")
                && !cleanSummary.contains("val=\"GitLens — Help\"")
                && cleanSummary.contains("val=\"2048\"")
        )

        // 19. 2D Constructive Solid Geometry (CSG) Clickable Surface Solver & Scale Invariance
        // (a) L-shaped compound link card with notched sibling controls (#43 + #44 "翻译此页" + #58 "⋮"):
        //     Outer AABB center (295, 353) falls in the dead concave notch; CSG projects onto the unobstructed headline (295, 380).
        let cardOuter = NormalizedRect(x: 188, y: 312, width: 214, height: 83)
        let topCitation = NormalizedRect(x: 188, y: 312, width: 97, height: 34)
        let bottomHeadline = NormalizedRect(x: 188, y: 365, width: 214, height: 30)
        let translateSibling = NormalizedRect(x: 290, y: 326, width: 26, height: 24)
        let moreMenuSibling = NormalizedRect(x: 320, y: 326, width: 16, height: 24)
        let cardActivation = SceneGraphGeometry.resolveCSGActivationPoint(
            outerBox: cardOuter,
            primitives: [topCitation, bottomHeadline],
            competitors: [translateSibling, moreMenuSibling]
        )
        let cardElement = UIElementSnapshot(
            ref: "43",
            role: "link",
            label: "2048 • Play the Free Online Game 2048 https://play2048.co",
            box: cardOuter,
            activationPoint: cardActivation,
            pressable: true
        )
        let cardSummary = UIContextSnapshot(
            observationID: 140,
            frontmostApp: "Google Chrome",
            pid: 905,
            elements: [cardElement]
        ).compactSummary()
        check(
            "2D CSG projects L-shaped compound link with notched sibling controls onto primary unobstructed primitive and formats activationPoint in prompt",
            cardActivation == NormalizedPoint(x: 295, y: 380)
                && cardSummary.contains("@(295,380)")
                && !cardSummary.contains("@(295,353)")
        )

        // (b) Zero height-threshold dependence & homogeneous scale invariance:
        //     A tiny 16pt-tall two-line wrapped inline link (line 1 at right end, line 2 at left start)
        //     never clicks the empty middle paragraph space at any DPI/font scale (0.5x, 1.0x, 3.0x).
        func wrappedInlineAnchor(scale: CGFloat) -> CGPoint {
            let outer = CGRect(x: 100 * scale, y: 200 * scale, width: 480 * scale, height: 16 * scale)
            let line1 = CGRect(x: 510 * scale, y: 200 * scale, width: 70 * scale, height: 7 * scale)
            let line2 = CGRect(x: 100 * scale, y: 209 * scale, width: 110 * scale, height: 7 * scale)
            return SceneGraphGeometry.resolveCSGActivationPoint(
                outerBox: outer,
                primitives: [line1, line2],
                competitors: []
            )
        }
        let anchor1x = wrappedInlineAnchor(scale: 1.0)
        let anchorHalf = wrappedInlineAnchor(scale: 0.5)
        let anchor3x = wrappedInlineAnchor(scale: 3.0)
        check(
            "2D CSG resolves tiny 16pt two-line wrapped inline link onto wider line box with exact scale invariance across 0.5x/1x/3x DPI",
            abs(anchor1x.x - 155.0) < 0.01
                && abs(anchor1x.y - 212.5) < 0.01
                && abs(anchorHalf.x - anchor1x.x * 0.5) < 0.01
                && abs(anchorHalf.y - anchor1x.y * 0.5) < 0.01
                && abs(anchor3x.x - anchor1x.x * 3.0) < 0.01
                && abs(anchor3x.y - anchor1x.y * 3.0) < 0.01
        )

        // (c) Competing sub-control subtraction on a narrow tab/row while preserving atomic button centers:
        let narrowTab = NormalizedRect(x: 200, y: 70, width: 56, height: 22)
        let embeddedCloseButton = NormalizedRect(x: 224, y: 73, width: 28, height: 16)
        let tabAnchor = SceneGraphGeometry.resolveCSGActivationPoint(
            outerBox: narrowTab,
            primitives: [narrowTab],
            competitors: [embeddedCloseButton]
        )
        let atomicButton = NormalizedRect(x: 400, y: 500, width: 120, height: 52)
        let atomicAnchor = SceneGraphGeometry.resolveCSGActivationPoint(
            outerBox: atomicButton,
            primitives: [atomicButton],
            competitors: []
        )
        check(
            "2D CSG subtracts embedded close button hole from narrow tab while preserving exact geometric center for unobstructed atomic controls",
            tabAnchor.x < 224 && tabAnchor.x >= 205 && tabAnchor.y == 81
                && atomicAnchor == atomicButton.center
        )

        // 20. Hybrid Custom-Shell + Inner WebView Regional AXCoverage & Persistent Dead-Action Timeline Tagging
        let hybridWindow = NormalizedRect(x: 220, y: 80, width: 680, height: 760)
        var hybridWebViewControls = [
            // Window traffic light in top-left corner only
            NormalizedRect(x: 245, y: 96, width: 12, height: 12)
        ]
        // 24 dense WebView links confined strictly to the right-center content pane (x=355..860, y=248..790),
        // leaving the custom DirectUI top search header (y=80..247) and left navigation sidebar (x=220..354) devoid of AX nodes
        for r in 0..<6 {
            for c in 0..<4 {
                hybridWebViewControls.append(
                    NormalizedRect(x: 355 + c * 125, y: 248 + r * 85, width: 110, height: 42)
                )
            }
        }
        check(
            "hybrid window with dense inner WebView links but unpopulated custom top header / left sidebar triggers .sparseInterior for Vision OCR",
            SceneGraphGeometry.computeAXCoverage(controlBoxes: hybridWebViewControls, windowBox: hybridWindow) == .sparseInterior
        )

        var deadTimeline = ConversationTimeline()
        deadTimeline.record("user", "帮我搜索周杰伦", frameID: 10)
        deadTimeline.record("executed", "点击 (480, 140) 已执行", frameID: 10)
        deadTimeline.markLatestExecutedStepsAsNoResponse(count: 1)
        deadTimeline.markLatestExecutedStepsAsNoResponse(count: 1)  // idempotent
        deadTimeline.purgeEphemeralHintsForNewTask()
        deadTimeline.record("user", "在搜索框搜周杰伦", frameID: 12)
        let deadPrompt = try PromptBuilder.buildTurnPrompt(
            timeline: deadTimeline,
            activeGoal: "在搜索框搜周杰伦",
            uiContext: nil,
            frameID: 12,
            hasReferenceFrame: false,
            incrementalOnly: false
        )
        let sysPromptCheck = PromptBuilder.systemInstruction(mode: .copilot)
        check(
            "zero-response executed receipts persist '[未引起界面响应]' across new TaskThreads and system prompt enforces closed-history isolation",
            deadPrompt.contains("点击 (480, 140) 已执行 [未引起界面响应]")
                && !deadPrompt.contains("[未引起界面响应] [未引起界面响应]")
                && sysPromptCheck.contains("ACTIVE TASK THREAD")
                && sysPromptCheck.contains("RECENT TIMELINE EVENTS")
        )

        // 21. Action-First JSON Contract, Prefix-Cache Prompt Ordering & Non-Full-Duplex Read-Only Tail Preflight Gate
        let actionFirstPartial = #"{"steps":[{"action":"click","ref":"70"},{"action":"type","text":"brew"#
        let contractStepsIdx = PromptBuilder.compactJSONContract.range(of: "\"steps\"")?.lowerBound
        let contractNarrationIdx = PromptBuilder.compactJSONContract.range(of: "\"narration\"")?.lowerBound
        let schemaRequired = (schemaObj?["required"] as? [String]) ?? []
        let obsIdx = deadPrompt.range(of: "=== LIVE SCREEN OBSERVATION")?.lowerBound
        let timelineIdx = deadPrompt.range(of: "=== RECENT TIMELINE EVENTS ===")?.lowerBound
        let goalIdx = deadPrompt.range(of: "=== ACTIVE TASK THREAD")?.lowerBound
        check(
            "Action-First JSON contract & strict schema place 'steps' before 'narration', and prompt header excludes volatile currentFrame integer for KV prefix caching",
            AgentTurnPlan.extractFirstStreamingStep(from: actionFirstPartial)
                == .click(ref: "70", x: nil, y: nil, button: .left, count: 1, modifiers: [])
                && contractStepsIdx != nil && contractNarrationIdx != nil && contractStepsIdx! < contractNarrationIdx!
                && schemaRequired.first == "steps"
                && !deadPrompt.contains("currentFrame=#")
                && obsIdx != nil && timelineIdx != nil && goalIdx != nil
                && obsIdx! < timelineIdx! && timelineIdx! < goalIdx!
        )

        // =========================================================================================
        // FROZEN CORE STABILITY CONTRACTS (APPEND-ONLY — NEVER WEAKEN OR DELETE EXISTING CONTRACTS)
        // Every contract below locks down a battle-tested architectural invariant from real traces
        // so future additive features can never cause "拆东墙补西墙" regressions.
        // =========================================================================================

        // Frozen Contract A: Mode Isolation — Default Non-Full-Duplex Baseline Never Fires Network Speculation
        check(
            "[FROZEN-A] non-full-duplex steady baseline strictly suppresses mid-utterance speculative HTTP preflight while full-duplex activates on pause convergence",
            !VoiceBoundary.shouldTriggerSpeculativePreflight(
                partial: "向上滑动",
                quietSeconds: 0.35,
                stableSeconds: 0.25,
                volatileConverged: true,
                neuralSpeechEnded: true,
                fullDuplex: false
            )
                && VoiceBoundary.recommendedQuietEndpointSeconds(
                    forPartial: "向上滑动",
                    stableFor: 0.24,
                    decoderFinalized: false,
                    neuralSpeechEnded: false,
                    volatileConverged: false,
                    fullDuplex: false
                ) == 0.78
                && VoiceBoundary.recommendedQuietEndpointSeconds(
                    forPartial: "向上滑动。",
                    stableFor: 0.18,
                    decoderFinalized: false,
                    neuralSpeechEnded: false,
                    volatileConverged: false,
                    fullDuplex: false
                ) == 0.42
                && VoiceBoundary.shouldTriggerSpeculativePreflight(
                    partial: "向上滑动",
                    quietSeconds: 0.22,
                    stableSeconds: 0.14,
                    volatileConverged: true,
                    neuralSpeechEnded: false,
                    fullDuplex: true
                )
        )

        // Frozen Contract B: Pure 2D CSG Maximum-Clearance Invariance Over Grazing Outer-Box Centroid (Turn #51 Compound Link)
        let compoundLinkOuter = NormalizedRect(x: 205, y: 402, width: 188, height: 82) // raw center = (299, 443)
        let citationRowPrim = NormalizedRect(x: 205, y: 402, width: 132, height: 22)
        let headingRowPrim = NormalizedRect(x: 205, y: 442, width: 188, height: 42) // (299, 443) grazes 1pt inside top border!
        let siblingThreeDotBtn = NormalizedRect(x: 341, y: 406, width: 12, height: 16)
        let solvedCompoundAnchor = SceneGraphGeometry.resolveCSGActivationPoint(
            outerBox: compoundLinkOuter,
            primitives: [citationRowPrim, headingRowPrim],
            competitors: [siblingThreeDotBtn]
        )
        check(
            "[FROZEN-B] 2D CSG ranks maximum-clearance painted primitive center (299,463) ahead of grazing outer-box midpoint (299,443)",
            solvedCompoundAnchor.x == 299 && (461...465).contains(solvedCompoundAnchor.y)
        )

        // Frozen Contract C: Hard `forbiddenDeadActions` Single-Turn Gate & Material-Change Reset (Turns #53-#58 Loop Prevention)
        var deadGateSM = TurnStateMachine()
        _ = deadGateSM.commitGoal("点这个链接", isSpoken: true)
        let deadClick31 = [AgentStep.click(ref: "31", x: nil, y: nil, button: .left, count: 1, modifiers: [])]
        let deadClickCtx = UIContextSnapshot(
            observationID: 270,
            frontmostApp: "Google Chrome",
            pid: 777,
            elements: [
                UIElementSnapshot(ref: "31", role: "link", label: "Playhop 免费在线玩", box: compoundLinkOuter, pressable: true),
                UIElementSnapshot(ref: "32", role: "link", label: "Playhop 免费在线玩", box: compoundLinkOuter, pressable: true),
            ]
        )
        let deadSig31 = deadClick31.map { $0.semanticLoopSignature(in: deadClickCtx) }
        _ = deadGateSM.recordExecutedBatch(steps: deadClick31, semanticSignatures: deadSig31, hadMaterialVisualChange: false)
        let firstRepeatEval = deadGateSM.evaluateLoopGuard(
            steps: deadClick31,
            semanticSignatures: deadSig31,
            isRepeatableNavigationOnly: false
        )
        // Even if DOM renumbered #31 -> #32 on the identical dead link, semantic signature gate still blocks immediately!
        let shiftedRefStep = [AgentStep.click(ref: "32", x: nil, y: nil, button: .left, count: 1, modifiers: [])]
        let shiftedRefSig = shiftedRefStep.map { $0.semanticLoopSignature(in: deadClickCtx) }
        let shiftedRepeatEval = deadGateSM.evaluateLoopGuard(
            steps: shiftedRefStep,
            semanticSignatures: shiftedRefSig,
            isRepeatableNavigationOnly: false
        )
        let scrollStep = [AgentStep.scroll(ref: nil, x: 500, y: 600, deltaX: 0, deltaY: 560)]
        _ = deadGateSM.recordExecutedBatch(steps: scrollStep, semanticSignatures: ["scroll:down"], hadMaterialVisualChange: true)
        check(
            "[FROZEN-C] forbiddenDeadActions + semantic signatures block dead-action repeats on the very first retry and clear upon material visual change",
            firstRepeatEval.shouldTrip && firstRepeatEval.isClosedLoopDuplicate
                && shiftedRepeatEval.shouldTrip && shiftedRepeatEval.isClosedLoopDuplicate
                && deadGateSM.ledger.forbiddenDeadActions.isEmpty
                && deadGateSM.ledger.forbiddenDeadSignatures.isEmpty
        )

        // Frozen Contract D: Stateful Micro-Batch `SafetyPolicy` & Button-Role Compose Guard (Turn #62 `.publish.arm64` Immunity)
        let finderDmgCtx = UIContextSnapshot(
            observationID: 291,
            frontmostApp: "访达",
            pid: 888,
            elements: [
                UIElementSnapshot(ref: "10", role: "searchfield", label: "搜索", box: NormalizedRect(x: 680, y: 184, width: 68, height: 20), editable: true),
                UIElementSnapshot(ref: "22", role: "treeitem", label: "TencentMeeting_0300000000_3.50.0.440.publish.arm64", box: NormalizedRect(x: 240, y: 548, width: 98, height: 22), pressable: true),
                UIElementSnapshot(ref: "23", role: "link", label: "Publish release notes", box: NormalizedRect(x: 420, y: 310, width: 140, height: 22), pressable: true),
                UIElementSnapshot(ref: "24", role: "textarea", label: "备注编辑器", box: NormalizedRect(x: 420, y: 400, width: 260, height: 120), editable: true),
            ]
        )
        let finderSearchBatch: [AgentStep] = [
            .click(ref: "10", x: nil, y: nil, button: .left, count: 1, modifiers: []),
            .type(text: "Visual Studio Code", ref: nil, x: nil, y: nil, clearFirst: false, submit: true),
        ]
        let finderBatchDecisions = SafetyPolicy.evaluateBatch(finderSearchBatch, context: finderDmgCtx, mode: .copilot)
        let nonButtonEditorSubmit = SafetyPolicy.evaluate(
            step: .type(text: "hello", ref: "24", x: nil, y: nil, clearFirst: false, submit: true),
            context: finderDmgCtx,
            mode: .copilot
        )
        let realChatCtx = UIContextSnapshot(
            observationID: 292,
            frontmostApp: "Slack",
            pid: 889,
            elements: [
                UIElementSnapshot(ref: "1", role: "textarea", label: "Message #general", box: NormalizedRect(x: 300, y: 820, width: 500, height: 80), focused: true, editable: true),
                UIElementSnapshot(ref: "2", role: "button", label: "Publish", box: NormalizedRect(x: 820, y: 840, width: 60, height: 28), pressable: true),
            ]
        )
        let realChatSubmit = SafetyPolicy.evaluate(
            step: .type(text: "ship it", ref: nil, x: nil, y: nil, clearFirst: false, submit: true),
            context: realChatCtx,
            mode: .copilot
        )
        check(
            "[FROZEN-D] stateful batch SafetyPolicy inherits clicked searchfield focus, ignores non-button/filename '.publish.arm64', and confirms real Send/Publish buttons",
            finderBatchDecisions == [.allow, .allow]
                && nonButtonEditorSubmit == .allow
                && realChatSubmit != .allow
        )

        // Frozen Contract E: Unified `installedApps` Grounding, Frozen Prompt Invariants, Timeline Coalescing & Icon-Scale Buckets
        let catalogCtx = UIContextSnapshot(
            observationID: 300,
            frontmostApp: "Google Chrome",
            pid: 900,
            runningApps: ["访达", "Google Chrome", "T3 Code (Beta)"],
            installedApps: ["Google Chrome", "Visual Studio Code", "QQ音乐"]
        )
        let catalogSummary = catalogCtx.compactSummary()
        let catalogVocab = catalogCtx.extractSceneVocabulary()
        let frozenSys = PromptBuilder.systemInstruction(
            mode: .copilot,
            extensionRules: ["- EXTENSION_TEST: Optional additive feature rule."]
        )
        var batchTimeline = ConversationTimeline()
        batchTimeline.record("user", "搜索周杰伦", frameID: 1)
        batchTimeline.record("executed", "点击 #40 已执行", frameID: 1)
        batchTimeline.record("executed", "输入「周杰伦」 并回车 已完成", frameID: 2)
        let coalescedPrompt = try PromptBuilder.buildTurnPrompt(
            timeline: batchTimeline,
            activeGoal: "双击播放发如雪",
            uiContext: catalogCtx,
            frameID: 3,
            hasReferenceFrame: false,
            incrementalOnly: false
        )
        let sig588 = AgentStep.click(ref: nil, x: 588, y: 128, button: .left, count: 1, modifiers: []).semanticLoopSignature(in: nil)
        let sig589 = AgentStep.click(ref: nil, x: 589, y: 128, button: .left, count: 1, modifiers: []).semanticLoopSignature(in: nil)
        let sig570 = AgentStep.click(ref: nil, x: 570, y: 128, button: .left, count: 1, modifiers: []).semanticLoopSignature(in: nil)
        let sig548 = AgentStep.click(ref: nil, x: 548, y: 128, button: .left, count: 1, modifiers: []).semanticLoopSignature(in: nil)
        check(
            "[FROZEN-E] installedApps deduplicates runningApps, conditions ASR vocabulary, preserves frozen open_app/missing-target prompt rules, and coalesces timeline",
            catalogSummary.contains("installedApps=[Visual Studio Code, QQ音乐]")
                && !catalogSummary.contains("installedApps=[Google Chrome")
                && catalogVocab.contains("Visual Studio Code")
                && catalogVocab.contains("Code")
                && catalogVocab.contains("QQ音乐")
                && frozenSys.contains("installedApps")
                && frozenSys.contains("LaunchServices")
                && frozenSys.contains("MISSING-TARGET HONESTY")
                && frozenSys.contains("EXTENSION_TEST")
                && coalescedPrompt.contains("EXECUTED: 点击 #40 已执行 -> 输入「周杰伦」 并回车 已完成")
                && !coalescedPrompt.contains("ms]")
                && sig588 == sig589
                && sig588 != sig570
                && sig570 != sig548
        )

        // Frozen Contract F: Rank-Stratified N-Best Assembler & Local Span Alternatives (Turns #45, #49, #54 ASR Accuracy Contract)
        var tabAssembler = VoiceBoundary.TimeIndexedTranscriptAssembler()
        _ = tabAssembler.upsert(startSeconds: 0.0, endSeconds: 0.45, text: "关闭当前", alternatives: ["关闭当前"], isFinal: true)
        _ = tabAssembler.upsert(
            startSeconds: 0.45,
            endSeconds: 0.85,
            text: "表现",
            alternatives: ["表现", "表情", "标签"],
            lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan(token: "现", confidence: 0.68)],
            isFinal: true
        )
        let tabAssembled = tabAssembler.upsert(
            startSeconds: 0.85,
            endSeconds: 1.15,
            text: "页",
            alternatives: ["页", "也", "业", "液"],
            lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan(token: "页", confidence: 0.32)],
            isFinal: true
        )

        var fileAssembler = VoiceBoundary.TimeIndexedTranscriptAssembler()
        _ = fileAssembler.upsert(startSeconds: 0.0, endSeconds: 0.50, text: "命名为 ", alternatives: ["命名为 "], isFinal: true)
        _ = fileAssembler.upsert(
            startSeconds: 0.50,
            endSeconds: 0.85,
            text: "tes",
            alternatives: ["tes", "test"],
            lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan(token: "tes", confidence: 0.31)],
            isFinal: true
        )
        _ = fileAssembler.upsert(
            startSeconds: 0.85,
            endSeconds: 1.05,
            text: "给",
            alternatives: ["给", "的", "蝶", "碟"],
            lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan(token: "给", confidence: 0.13)],
            isFinal: true
        )
        let fileAssembled = fileAssembler.upsert(startSeconds: 1.05, endSeconds: 1.45, text: " PY", alternatives: [" PY"], isFinal: true)
        let midThoughtHold = VoiceBoundary.recommendedQuietEndpointSeconds(
            forPartial: "然后帮我写一个",
            stableFor: 0.28,
            decoderFinalized: false,
            neuralSpeechEnded: false,
            volatileConverged: false,
            fullDuplex: false
        )
        check(
            "[FROZEN-F] rank-stratified N-best assembler prevents trailing particle homophones from evicting content-word candidates ('关闭当前标签页', 'test') and holds mid-thought pauses >=780ms",
            tabAssembled.alternatives.contains("关闭当前标签页")
                && tabAssembled.lowConfidenceSpans.contains(where: { $0.token == "现" && $0.alternatives.contains("标签") })
                && fileAssembled.alternatives.first == "命名为 test给 PY"
                && fileAssembled.lowConfidenceSpans.contains(where: { $0.token == "tes" && $0.compactBadge.contains("\"test\"") })
                && midThoughtHold >= 0.78
        )

        // Frozen Contract G: Main-Window vs Child-Popup Anchor Invariance, Parallel Vision ROI Coverage Gate & Snapshot Field Fidelity (Turns #88-#93)
        let qqMainWin = NormalizedRect(x: 218, y: 86, width: 667, height: 809)
        let qqSearchDropdownPopup = NormalizedRect(x: 400, y: 148, width: 135, height: 487)
        let protrudingDropdownPopup = NormalizedRect(x: 400, y: 650, width: 135, height: 280) // bottom = 930 > 895
        let selectedAnchorWithDropdown = SceneGraphGeometry.selectPrimaryWorkspaceWindowIndex(
            normalizedBounds: [qqSearchDropdownPopup, qqMainWin],
            layers: [0, 0]
        )
        // Multi-window non-regression: an independent focused 420×560 workspace window in front of a maximized 1000×975 window MUST stay selected (index 0)
        let independentFrontWin = NormalizedRect(x: 120, y: 110, width: 420, height: 560)
        let backgroundMaxWin = NormalizedRect(x: 0, y: 25, width: 1000, height: 975)
        let selectedIndependentMultiWin = SceneGraphGeometry.selectPrimaryWorkspaceWindowIndex(
            normalizedBounds: [independentFrontWin, backgroundMaxWin],
            layers: [0, 0]
        )
        let unionedWorkspaceBox = SceneGraphGeometry.composeWorkspaceWindowBox(
            primaryBox: qqMainWin,
            samePIDOverlayBoxes: [qqSearchDropdownPopup, protrudingDropdownPopup]
        )
        let topSearchBarCenter = NormalizedPoint(x: 426, y: 128)
        let protrudingItemCenter = NormalizedPoint(x: 431, y: 915)
        let unionContainsBoth = unionedWorkspaceBox.map { wb in
            topSearchBarCenter.x >= wb.x && topSearchBarCenter.x <= (wb.x + wb.width)
                && topSearchBarCenter.y >= wb.y && topSearchBarCenter.y <= (wb.y + wb.height)
                && protrudingItemCenter.y <= (wb.y + wb.height)
                && wb.x == 218 && wb.y == 86 && wb.width == 667 && wb.height == 844
        } ?? false

        // Turn #90 -> #91 regression: narrow dropdown ROI `(400,148,135,487)` covers only 12.2% of `qqMainWin` and MUST fail coverage check
        let stalePopupCoversMain = SceneGraphGeometry.doesSpeculativeROICoverWindow(
            hintROI: qqSearchDropdownPopup,
            actualWindowBox: qqMainWin
        )
        let fullHintCoversMain = SceneGraphGeometry.doesSpeculativeROICoverWindow(
            hintROI: qqMainWin,
            actualWindowBox: qqMainWin
        )
        let nilHintCoversMain = SceneGraphGeometry.doesSpeculativeROICoverWindow(
            hintROI: nil,
            actualWindowBox: qqMainWin
        )

        let modalSurface = NormalizedRect(x: 310, y: 200, width: 380, height: 260)
        let preFusionCtx = UIContextSnapshot(
            observationID: 390,
            frontmostApp: "QQ音乐",
            bundleID: "com.tencent.QQMusicMac",
            pid: 991,
            windowTitle: "QQ音乐",
            windowBox: qqMainWin,
            activeSurfaceBox: modalSurface,
            runningApps: ["访达", "QQ音乐"],
            installedApps: ["Visual Studio Code", "QQ音乐", "Google Chrome"],
            menuCommands: ["编辑 > 搜索 (⌘F)"],
            elements: [
                UIElementSnapshot(ref: "1", role: "button", label: "缩放或全屏窗口", box: NormalizedRect(x: 246, y: 97, width: 8, height: 9), pressable: true)
            ]
        )
        let postFusionCtx = preFusionCtx.replacingElements(
            preFusionCtx.elements + [
                UIElementSnapshot(ref: "2", role: "text", label: "Q 周杰伦", box: NormalizedRect(x: 392, y: 120, width: 68, height: 16))
            ]
        )
        let frozenSysG = PromptBuilder.systemInstruction(mode: .copilot)
        check(
            "[FROZEN-G] child popup never hijacks primary window anchor, speculative ROI rejects cropped popup hints (<94% coverage), and Vision fusion preserves top-center controls + installedApps",
            selectedAnchorWithDropdown == 1
                && selectedIndependentMultiWin == 0
                && unionContainsBoth
                && !stalePopupCoversMain
                && fullHintCoversMain
                && nilHintCoversMain
                && postFusionCtx.installedApps == ["Visual Studio Code", "QQ音乐", "Google Chrome"]
                && postFusionCtx.activeSurfaceBox == modalSurface
                && postFusionCtx.compactSummary().contains("installedApps=[Visual Studio Code, Google Chrome]")
                && frozenSysG.contains("invoke_menu")
                && frozenSysG.contains("clearFirst")
        )

        // Frozen Contract H: Perimeter-Only Custom Shell `.sparseInterior` Coverage, Central Editor `.rich` Non-Regression & Unmasked Textfield Dominance
        let perimeterShellWin = NormalizedRect(x: 218, y: 86, width: 667, height: 809)
        let perimeterOnlyControls: [NormalizedRect] = [
            // Top header buttons + unmasked search textfield (`y = 94..138`)
            NormalizedRect(x: 222, y: 94, width: 9, height: 14),
            NormalizedRect(x: 234, y: 94, width: 9, height: 14),
            NormalizedRect(x: 246, y: 94, width: 9, height: 14),
            NormalizedRect(x: 357, y: 118, width: 12, height: 20),
            NormalizedRect(x: 379, y: 118, width: 12, height: 20),
            NormalizedRect(x: 402, y: 118, width: 12, height: 20),
            NormalizedRect(x: 422, y: 119, width: 94, height: 19),
            // Left navigation sidebar (`x = 244..315, y = 223..426`)
            NormalizedRect(x: 245, y: 223, width: 14, height: 24),
            NormalizedRect(x: 298, y: 223, width: 14, height: 24),
            NormalizedRect(x: 249, y: 322, width: 65, height: 19),
            NormalizedRect(x: 249, y: 365, width: 65, height: 19),
            NormalizedRect(x: 249, y: 407, width: 65, height: 19),
            // Bottom playback transport bar (`y = 823..852`)
            NormalizedRect(x: 542, y: 823, width: 16, height: 28),
            NormalizedRect(x: 570, y: 823, width: 16, height: 28),
            NormalizedRect(x: 598, y: 823, width: 21, height: 28),
            NormalizedRect(x: 631, y: 823, width: 16, height: 28),
            NormalizedRect(x: 808, y: 834, width: 16, height: 28),
            NormalizedRect(x: 852, y: 834, width: 16, height: 28),
        ]
        let perimeterCoverage = SceneGraphGeometry.computeAXCoverage(
            controlBoxes: perimeterOnlyControls,
            windowBox: perimeterShellWin
        )
        // Adding a single central editor `[textarea]` occupying the 6×4 main canvas immediately restores `.rich` (`0ms` Vision OCR on IDEs/editors)
        let editorWithPerimeterControls = perimeterOnlyControls + [
            NormalizedRect(x: 360, y: 190, width: 510, height: 610)
        ]
        let editorCoverage = SceneGraphGeometry.computeAXCoverage(
            controlBoxes: editorWithPerimeterControls,
            windowBox: perimeterShellWin
        )
        let unmaskedSearchDom = SceneGraphGeometry.deduplicateBySpatialDominance(
            [
                UIElementSnapshot(
                    ref: "1",
                    role: "textfield",
                    label: "搜索",
                    value: "周杰伦",
                    box: NormalizedRect(x: 422, y: 119, width: 94, height: 19),
                    editable: true
                ),
                UIElementSnapshot(
                    ref: "2",
                    role: "text",
                    label: "周杰伦",
                    box: NormalizedRect(x: 425, y: 121, width: 38, height: 15)
                ),
            ],
            box: \.box,
            role: \.role,
            label: \.label,
            editable: \.editable,
            focused: \.focused
        )
        check(
            "[FROZEN-H] perimeter-only custom shell triggers .sparseInterior for main-canvas OCR, central editor stays .rich, and unmasked editable textfield dominates overlapping OCR text",
            perimeterCoverage == .sparseInterior
                && editorCoverage == .rich
                && unmaskedSearchDom.count == 1
                && unmaskedSearchDom.first?.role == "textfield"
                && unmaskedSearchDom.first?.editable == true
                && unmaskedSearchDom.first?.label == "搜索"
                && unmaskedSearchDom.first?.value == "周杰伦"
        )

    print("ALL \(passedCount) ARCHITECTURE CHECKS PASSED")
}

try await runChecks()
