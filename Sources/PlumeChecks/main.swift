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

        // Frozen Contract I: 30fps Spatio-Temporal Continuous Observation — 180-Frame Identical-Cup Shell Game Physics Simulation
        let observeBatchJSON = """
        {"steps":[{"action":"click","ref":"4"},{"action":"observe","roi":{"x":160,"y":180,"width":680,"height":620},"minObserveMs":2600,"settleMs":720,"maxWaitMs":15000}],"status":"acting","narration":"点击开始并持续盯屏追踪"}
        """
        let parsedObservePlan = try AgentTurnPlan.parse(observeBatchJSON)
        let observeStepOnly: AgentStep = .observe(
            roi: NormalizedRect(x: 160, y: 180, width: 680, height: 620),
            anchors: [],
            minObserveMs: 2600,
            settleMs: 720,
            maxWaitMs: 15000
        )
        let observeAllowedInAllModes = SafetyPolicy.evaluate(step: observeStepOnly, context: nil, mode: .copilot) == .allow
            && SafetyPolicy.evaluate(step: observeStepOnly, context: nil, mode: .confirmEach) == .allow
            && SafetyPolicy.evaluate(step: observeStepOnly, context: nil, mode: .guideOnly) == .allow

        // Synthesize a 180-frame (`6.0s @ 30fps`, `448×252`) Shell Game round with:
        // - 3 100% pixel-identical opaque cups at initial normalized centers T1=(300,520), T2=(500,520), T3=(700,520),
        // - Ball revealed under middle cup T2 (`frames 12..34`),
        // - 530ms pre-shuffle still pause (`frames 35..50`) + distracting corner clock ticking every 10 frames,
        // - 6 rapid swaps (`frames 51..146`, 16 frames/swap) including a 100% head-on zero-vertical-offset eclipse (`Swap 3`),
        //   permuting `(T1@300, T2@500, T3@700)` -> `(T2@300, T3@500, T1@700)`,
        // - 1,090ms final settled phase (`frames 147..179`).
        let simW = TemporalFrameSample.defaultWidth
        let simH = TemporalFrameSample.defaultHeight
        let simROI = NormalizedRect(x: 160, y: 180, width: 680, height: 620)
        let dummySig = LumaSignature(samples: Array(repeating: 48, count: LumaSignature.count))!

        // Permutation trace of `(cupT1, cupT2_withBall, cupT3)` in normalized coordinates:
        let swapsSpec: [(startF: Int, endF: Int, cupA: Int, cupB: Int, arcY: Double)] = [
            (51, 66, 1, 2, 72.0),   // T2(500->700), T3(700->500)
            (67, 82, 0, 1, 68.0),   // T1(300->700), T2(700->300)
            (83, 98, 2, 1, 0.0),    // Head-on zero-offset horizontal eclipse! T3(500->300), T2(300->500)
            (99, 114, 1, 0, 70.0),  // T2(500->700), T1(700->500)
            (115, 130, 1, 2, 66.0), // Wide full-table swap across T1@500: T2(700->300), T3(300->700)
            (131, 146, 0, 2, 74.0), // T1(500->700), T3(700->500) => Final: T2@300, T3@500, T1@700!
        ]
        var homeX: [Double] = [300.0, 500.0, 700.0] // current resting X of [T1, T2, T3]
        var cupCentersPerFrame: [[(x: Double, y: Double)]] = []
        var activeSwapIdx = 0

        for f in 0..<180 {
            if activeSwapIdx < swapsSpec.count && f > swapsSpec[activeSwapIdx].endF {
                let sw = swapsSpec[activeSwapIdx]
                let tmp = homeX[sw.cupA]
                homeX[sw.cupA] = homeX[sw.cupB]
                homeX[sw.cupB] = tmp
                activeSwapIdx += 1
            }

            var centers: [(x: Double, y: Double)] = [
                (homeX[0], 520.0),
                (homeX[1], 520.0),
                (homeX[2], 520.0),
            ]
            if f >= 12 && f <= 34 {
                // Middle cup T2 lifts up vertically and lowers back over the ball
                let phase = Double(f - 12) / Double(34 - 12)
                let lift = sin(phase * .pi) * 145.0
                centers[1].y = 520.0 - lift
            } else if activeSwapIdx < swapsSpec.count {
                let sw = swapsSpec[activeSwapIdx]
                if f >= sw.startF && f <= sw.endF {
                    let t = Double(f - sw.startF) / Double(sw.endF - sw.startF)
                    let smooth = 0.5 - 0.5 * cos(t * .pi)
                    let xA0 = homeX[sw.cupA]
                    let xB0 = homeX[sw.cupB]
                    let arc = sin(t * .pi) * sw.arcY
                    centers[sw.cupA] = (xA0 + (xB0 - xA0) * smooth, 520.0 - arc)
                    centers[sw.cupB] = (xB0 + (xA0 - xB0) * smooth, 520.0 + arc)
                }
            }
            cupCentersPerFrame.append(centers)
        }

        // Base table buffer (deep emerald felt inside ROI, dark chrome outside)
        var baseTable = Array(repeating: UInt8(0), count: simW * simH * 4)
        for py in 0..<simH {
            for px in 0..<simW {
                let off = (py * simW + px) * 4
                let nx = px * 1000 / simW
                let ny = py * 1000 / simH
                if nx >= simROI.x && nx <= simROI.x + simROI.width && ny >= simROI.y && ny <= simROI.y + simROI.height {
                    baseTable[off] = 44     // B
                    baseTable[off + 1] = 74 // G
                    baseTable[off + 2] = 32 // R
                } else {
                    baseTable[off] = 24
                    baseTable[off + 1] = 24
                    baseTable[off + 2] = 26
                }
                baseTable[off + 3] = 255
            }
        }

        var shellFrames: [TemporalFrameSample] = []
        shellFrames.reserveCapacity(180)
        for f in 0..<180 {
            var buf = baseTable
            // Distracting ticking corner clock inside top-right of ROI (`800..822, 195..215`)
            if (f / 10) % 2 == 1 {
                let cx0 = 802 * simW / 1000
                let cx1 = 816 * simW / 1000
                let cy0 = 196 * simH / 1000
                let cy1 = 210 * simH / 1000
                for py in cy0...min(simH - 1, cy1) {
                    for px in cx0...min(simW - 1, cx1) {
                        let off = (py * simW + px) * 4
                        buf[off] = 230
                        buf[off + 1] = 230
                        buf[off + 2] = 230
                    }
                }
            }

            // Draw bright golden ball at `(500, 532)` during reveal frames `12..34` before drawing cups on top
            if f >= 12 && f <= 34 {
                let bx = 500 * simW / 1000
                let by = 532 * simH / 1000
                for py in max(0, by - 5)...min(simH - 1, by + 5) {
                    for px in max(0, bx - 5)...min(simW - 1, bx + 5) where (px - bx) * (px - bx) + (py - by) * (py - by) <= 25 {
                        let off = (py * simW + px) * 4
                        buf[off] = 60
                        buf[off + 1] = 240
                        buf[off + 2] = 255
                    }
                }
            }

            // Draw the 3 100% pixel-identical terracotta cups (`halfW = 13px, halfH = 15px`)
            for c in cupCentersPerFrame[f] {
                let cx = Int((c.x * Double(simW) / 1000.0).rounded())
                let cy = Int((c.y * Double(simH) / 1000.0).rounded())
                for dy in -15...15 {
                    let py = cy + dy
                    guard py >= 0, py < simH else { continue }
                    // Trapezoid cup silhouette
                    let rowHalfW = 10 + (dy + 15) * 4 / 30
                    for dx in -rowHalfW...rowHalfW {
                        let px = cx + dx
                        guard px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        let isRim = dy >= 12
                        buf[off] = isRim ? 72 : 52       // B
                        buf[off + 1] = isRim ? 140 : 96  // G
                        buf[off + 2] = isRim ? 238 : 208 // R
                    }
                }
            }

            shellFrames.append(
                TemporalFrameSample(
                    seq: UInt64(f + 1),
                    elapsedMs: f * 33,
                    width: simW,
                    height: simH,
                    bgra: buf,
                    signature: dummySig
                )!
            )
        }

        var motionStreamSim: [(elapsedMs: Int, motionRatio: Double)] = [(0, 0.0)]
        for f in 1..<shellFrames.count {
            let mr = TemporalMotionGate.roiMotionRatio(previous: shellFrames[f - 1], current: shellFrames[f], roi: simROI)
            motionStreamSim.append((shellFrames[f].elapsedMs, mr))
        }
        let midPauseGate = TemporalMotionGate.evaluateStream(
            samples: Array(motionStreamSim.prefix(49)), // t = 1.58s pre-shuffle pause
            observeStartMs: 0,
            minObserveMs: 2600,
            settleMs: 720,
            maxWaitMs: 15000
        )
        let finalSettleGate = TemporalMotionGate.evaluateStream(
            samples: motionStreamSim, // t = 5.91s settled (with ticking corner clock!)
            observeStartMs: 0,
            minObserveMs: 2600,
            settleMs: 720,
            maxWaitMs: 15000
        )

        let shellAnalysis = TemporalObjectTracker.analyze(
            frames: shellFrames,
            roi: simROI,
            explicitAnchors: [],
            settledCleanly: finalSettleGate.settledCleanly
        )
        let trackedT1 = shellAnalysis.tracks.first { $0.id == "T1" }
        let trackedT2 = shellAnalysis.tracks.first { $0.id == "T2" }
        let trackedT3 = shellAnalysis.tracks.first { $0.id == "T3" }

        check(
            "[FROZEN-I] 30fps TemporalObjectTracker autonomously discovers & tracks 3 identical cups across 6 crossing/eclipse swaps without ID switch, identifies ball-reveal cup T2 -> @(300,520), and ignores corner clock",
            parsedObservePlan.steps.count == 2
                && observeAllowedInAllModes
                && !midPauseGate.shouldFinish
                && finalSettleGate.shouldFinish && finalSettleGate.settledCleanly
                && shellAnalysis.tracks.count == 3
                && shellAnalysis.filmstripFrameIndices.count == 9
                && trackedT2?.hadPreMotionRevealActivity == true
                && trackedT1?.hadPreMotionRevealActivity == false
                && trackedT3?.hadPreMotionRevealActivity == false
                && trackedT1?.cycleConsistent == true
                && trackedT2?.cycleConsistent == true
                && trackedT3?.cycleConsistent == true
                && abs((trackedT2?.initialCenter.x ?? 0) - 500) <= 18
                && abs((trackedT2?.finalCenter.x ?? 0) - 300) <= 18
                && abs((trackedT2?.finalCenter.y ?? 0) - 520) <= 18
                && abs((trackedT1?.finalCenter.x ?? 0) - 700) <= 18
                && abs((trackedT3?.finalCenter.x ?? 0) - 500) <= 18
        )

        // Frozen Contract J: Real-World Web Shell Game Torture Benchmark (Full-Page Navigation Scene Cut + 40.8px Close-Spaced
        // Shadow-Bridged Cups + Simultaneous All-3-Cup Lift Gem Reveal + 1.3s Pre-Shuffle Pause + End-of-Round Pop-In Banner + 132ms Retrospective Rewind)
        let webROI = NormalizedRect(x: 180, y: 180, width: 640, height: 560)
        let webSwaps: [(startF: Int, endF: Int, cupA: Int, cupB: Int, arcY: Double)] = [
            (105, 118, 1, 2, 54.0), // T2(488->579), T3(579->488)
            (119, 132, 0, 2, 58.0), // T1(397->488), T3(488->397)
            (133, 146, 0, 1, 52.0), // T1(488->579), T2(579->488)
            (147, 160, 2, 0, 48.0), // Wide full-stage swap across T2@488: T3(397->579), T1(579->397)
            (161, 174, 1, 2, 0.0),  // 100% head-on zero-offset 40.8px close-spaced eclipse! T2(488->579), T3(579->488)
            (175, 188, 0, 1, 60.0), // T1(397->579), T2(579->397)
            (189, 202, 1, 2, 54.0), // T2(397->488), T3(488->397) => Final: T3_gem@397, T2@488, T1@579!
        ]
        var webHomeX: [Double] = [397.0, 488.0, 579.0]
        var webCupCenters: [[(x: Double, y: Double)]] = []
        var webSwapIdx = 0

        for f in 0..<250 {
            if webSwapIdx < webSwaps.count && f > webSwaps[webSwapIdx].endF {
                let sw = webSwaps[webSwapIdx]
                let tmp = webHomeX[sw.cupA]
                webHomeX[sw.cupA] = webHomeX[sw.cupB]
                webHomeX[sw.cupB] = tmp
                webSwapIdx += 1
            }
            var centers: [(x: Double, y: Double)] = [
                (webHomeX[0], 588.0),
                (webHomeX[1], 588.0),
                (webHomeX[2], 588.0),
            ]
            if f >= 42 && f <= 64 {
                // ALL THREE cups lift together (exposing empty board under T1/T2 and gem ONLY under right cup T3!)
                let phase = Double(f - 42) / Double(64 - 42)
                let lift = sin(phase * .pi) * 128.0
                centers[0].y = 588.0 - lift
                centers[1].y = 588.0 - lift
                centers[2].y = 588.0 - lift
            } else if webSwapIdx < webSwaps.count {
                let sw = webSwaps[webSwapIdx]
                if f >= sw.startF && f <= sw.endF {
                    let t = Double(f - sw.startF) / Double(sw.endF - sw.startF)
                    let smooth = 0.5 - 0.5 * cos(t * .pi)
                    let xA0 = webHomeX[sw.cupA]
                    let xB0 = webHomeX[sw.cupB]
                    let arc = sin(t * .pi) * sw.arcY
                    centers[sw.cupA] = (xA0 + (xB0 - xA0) * smooth, 588.0 - arc)
                    centers[sw.cupB] = (xB0 + (xA0 - xB0) * smooth, 588.0 + arc)
                }
            }
            webCupCenters.append(centers)
        }

        var landingPageBuf = Array(repeating: UInt8(0), count: simW * simH * 4)
        var gameBoardBuf = Array(repeating: UInt8(0), count: simW * simH * 4)
        for py in 0..<simH {
            for px in 0..<simW {
                let off = (py * simW + px) * 4
                // Landing page ("Play now" dark hero banner + promo layout before scene cut at frame 34)
                landingPageBuf[off] = UInt8(clamping: 55 + (px % 40))
                landingPageBuf[off + 1] = UInt8(clamping: 42 + (py % 50))
                landingPageBuf[off + 2] = 34
                landingPageBuf[off + 3] = 255

                // Light sage-cream Cleverini game stage (`#EDF3EA`)
                gameBoardBuf[off] = 234     // B
                gameBoardBuf[off + 1] = 243 // G
                gameBoardBuf[off + 2] = 237 // R
                gameBoardBuf[off + 3] = 255
            }
        }

        var webFrames: [TemporalFrameSample] = []
        webFrames.reserveCapacity(250)
        for f in 0..<250 {
            var buf: [UInt8]
            if f < 34 {
                buf = landingPageBuf
            } else {
                buf = gameBoardBuf

                // Continuous dark drop-shadow skirt beneath each cup (`halfW = 21px` on 40.8px spacing -> bridges all 3 cups!)
                for c in webCupCenters[f] {
                    let cx = Int((c.x * Double(simW) / 1000.0).rounded())
                    let baseY = Int((588.0 * Double(simH) / 1000.0).rounded()) + 10
                    for dy in -3...3 {
                        let py = baseY + dy
                        guard py >= 0, py < simH else { continue }
                        for dx in -21...21 {
                            let px = cx + dx
                            guard px >= 0, px < simW else { continue }
                            let off = (py * simW + px) * 4
                            // Translucent ambient shadow (`L1 diff ~72` vs `#EDF3EA`, bridging adjacent cups)
                            buf[off] = 208
                            buf[off + 1] = 218
                            buf[off + 2] = 211
                        }
                    }
                }

                // Emerald-cyan gem ONLY under initial right cup T3 `@(579, 594)` while all 3 cups lift (`frames 42..64`)
                if f >= 42 && f <= 64 {
                    let gx = Int((579.0 * Double(simW) / 1000.0).rounded())
                    let gy = Int((594.0 * Double(simH) / 1000.0).rounded())
                    for py in max(0, gy - 5)...min(simH - 1, gy + 5) {
                        for px in max(0, gx - 5)...min(simW - 1, gx + 5) where (px - gx) * (px - gx) + (py - gy) * (py - gy) <= 25 {
                            let off = (py * simW + px) * 4
                            buf[off] = 185     // B
                            buf[off + 1] = 210 // G
                            buf[off + 2] = 20  // R
                        }
                    }
                }

                // Draw the 3 identical close-spaced cups (`centers 178, 219, 259 px`, body width `25px`, height `24px`)
                for c in webCupCenters[f] {
                    let cx = Int((c.x * Double(simW) / 1000.0).rounded())
                    let cy = Int((c.y * Double(simH) / 1000.0).rounded())
                    for dy in -12...12 {
                        let py = cy + dy
                        guard py >= 0, py < simH else { continue }
                        let rowHalfW = 9 + (dy + 12) * 3 / 24
                        for dx in -rowHalfW...rowHalfW {
                            let px = cx + dx
                            guard px >= 0, px < simW else { continue }
                            let off = (py * simW + px) * 4
                            let isRim = dy >= 9
                            buf[off] = isRim ? 68 : 54       // B
                            buf[off + 1] = isRim ? 126 : 98  // G
                            buf[off + 2] = isRim ? 226 : 198 // R
                        }
                    }
                }

                // End-of-round pop-in instruction banner ("Where is the gem?" dark pill at top of board `frames 206..249`)
                if f >= 206 {
                    let bx0 = 425 * simW / 1000
                    let bx1 = 555 * simW / 1000
                    let by0 = 275 * simH / 1000
                    let by1 = 330 * simH / 1000
                    for py in by0...min(simH - 1, by1) {
                        for px in bx0...min(simW - 1, bx1) {
                            let off = (py * simW + px) * 4
                            buf[off] = 58
                            buf[off + 1] = 38
                            buf[off + 2] = 26
                        }
                    }
                }
            }

            webFrames.append(
                TemporalFrameSample(
                    seq: UInt64(1000 + f),
                    elapsedMs: f * 33,
                    width: simW,
                    height: simH,
                    bgra: buf,
                    signature: dummySig
                )!
            )
        }

        var webMetricsStream: [TemporalMotionGate.MotionSample] = [
            TemporalMotionGate.MotionSample(elapsedMs: 0, motionRatio: 0.0)
        ]
        for f in 1..<webFrames.count {
            let refIdx = max(0, f - 2)
            webMetricsStream.append(
                TemporalMotionGate.measureMotion(previous: webFrames[refIdx], current: webFrames[f], roi: webROI)
            )
        }

        // 1) At t = 2.67s (`frame 81`, exact failure point from user's Turn #4 & Turn #7!) AND t = 3.37s (`frame 102`, after 1.25s still pause):
        //    Gate MUST NOT prematurely terminate before shuffling!
        let prematureGateAt2680 = TemporalMotionGate.evaluateMetricsStream(
            samples: Array(webMetricsStream.prefix(82)),
            observeStartMs: 0,
            minObserveMs: 4200,
            settleMs: 1050,
            maxWaitMs: 18000
        )
        let prematureGateDuringLongRevealPause = TemporalMotionGate.evaluateMetricsStream(
            samples: Array(webMetricsStream.prefix(103)),
            observeStartMs: 0,
            minObserveMs: 1800,
            settleMs: 720,
            maxWaitMs: 18000
        )
        // 2) At t = 8.21s (`frame 249`, 1.5s after 7-swap shuffle settled): Gate finishes cleanly!
        let webFinalSettleGate = TemporalMotionGate.evaluateMetricsStream(
            samples: webMetricsStream,
            observeStartMs: 0,
            minObserveMs: 4200,
            settleMs: 1050,
            maxWaitMs: 18000
        )
        // 3) Retrospective Fast Return (`Turn #9` post-shuffle query at t = 8.08s -> returns at t = 8.21s in 132ms!)
        let retroFastGate = TemporalMotionGate.evaluateMetricsStream(
            samples: webMetricsStream,
            observeStartMs: 8085,
            minObserveMs: 4200,
            settleMs: 1050,
            maxWaitMs: 18000,
            allowRetrospectiveFastReturn: true
        )

        let webAnalysis = TemporalObjectTracker.analyze(
            frames: webFrames,
            roi: webROI,
            explicitAnchors: [],
            settledCleanly: webFinalSettleGate.settledCleanly
        )
        let webT1 = webAnalysis.tracks.first { $0.id == "T1" }
        let webT2 = webAnalysis.tracks.first { $0.id == "T2" }
        let webT3 = webAnalysis.tracks.first { $0.id == "T3" }

        check(
            "[FROZEN-J] Scene-cut-aware gate survives 76% page load + 1.3s pre-shuffle pause, Watershed splits 40.8px shadow-bridged cups, prunes end pop-in banner, tracks all-3-cup-lift gem T3 @(579,588)->@(397,588), and supports 132ms retrospective rewind",
            !prematureGateAt2680.shouldFinish
                && !prematureGateDuringLongRevealPause.shouldFinish
                && webFinalSettleGate.shouldFinish && webFinalSettleGate.settledCleanly
                && retroFastGate.shouldFinish && retroFastGate.settledCleanly
                && webAnalysis.tracks.count == 3
                && webAnalysis.preShuffleFrameIndex == 104
                && webT3?.hadPreMotionRevealActivity == true
                && webT1?.hadPreMotionRevealActivity == false
                && webT2?.hadPreMotionRevealActivity == false
                && (webT3?.confidence ?? 0) >= 0.75
                && abs((webT3?.initialCenter.x ?? 0) - 579) <= 16
                && abs((webT3?.finalCenter.x ?? 0) - 397) <= 16
                && abs((webT3?.finalCenter.y ?? 0) - 588) <= 16
                && abs((webT2?.finalCenter.x ?? 0) - 488) <= 16
                && abs((webT1?.finalCenter.x ?? 0) - 579) <= 16
        )

        // Frozen Contract K:
        // 1) Pre-Raised Cups (`Y = 506`) + Static Open Gem on Table (`Y = 605`) + Direct Lowering Into 6 Consecutive Flat CSS `translateX`
        //    (`arcY = 2.0` norm = `0.5px`) Co-Planar Swaps (including 3-cup wide horizontal eclipse) with 100% Forward-Backward Cycle Consistency;
        // 2) Rectangular PDF Diagram Ellipse Annotation Geometry (`resolvedNormalizedRect`) & All-Mode `annotations` Prompt Contract.
        let clevSwaps: [(startF: Int, endF: Int, cupA: Int, cupB: Int, arcY: Double)] = [
            (55, 68, 0, 1, 2.0),   // Flat adjacent swap: T1(397->488), T2(488->397)
            (69, 82, 0, 2, 2.0),   // Flat adjacent swap: T1(488->579), T3(579->488)
            (83, 96, 1, 2, 2.0),   // Flat adjacent swap: T2(397->488), T3(488->397)
            (97, 112, 0, 2, 2.0),  // Flat 3-cup wide co-planar eclipse across T2@488: T1(579->397), T3(397->579)
            (113, 126, 0, 1, 2.0), // Flat adjacent swap: T1(397->488), T2(488->397)
            (127, 140, 0, 2, 2.0), // Flat adjacent swap: T1(488->579), T3(579->488) => Final: T1_gem@579, T2@397, T3@488!
        ]
        var clevHomeX: [Double] = [397.0, 488.0, 579.0]
        var clevCupCenters: [[(x: Double, y: Double)]] = []
        var clevSwapIdx = 0

        for f in 0..<186 {
            if clevSwapIdx < clevSwaps.count && f > clevSwaps[clevSwapIdx].endF {
                let sw = clevSwaps[clevSwapIdx]
                let tmp = clevHomeX[sw.cupA]
                clevHomeX[sw.cupA] = clevHomeX[sw.cupB]
                clevHomeX[sw.cupB] = tmp
                clevSwapIdx += 1
            }
            var centers: [(x: Double, y: Double)] = [
                (clevHomeX[0], 605.0),
                (clevHomeX[1], 605.0),
                (clevHomeX[2], 605.0),
            ]
            if f <= 38 {
                // Exact Cleverini opening state (`Turn #35`): all 3 cups start ALREADY suspended at `Y = 506` with zero motion!
                centers[0].y = 506.0
                centers[1].y = 506.0
                centers[2].y = 506.0
            } else if f <= 54 {
                // Seamless vertical descent onto table `Y = 605` right before horizontal swaps start at `f = 55` (zero pre-shuffle pause!)
                let t = Double(f - 39) / Double(54 - 39)
                let smooth = 0.5 - 0.5 * cos(t * .pi)
                let curY = 506.0 + (605.0 - 506.0) * smooth
                centers[0].y = curY
                centers[1].y = curY
                centers[2].y = curY
            } else if clevSwapIdx < clevSwaps.count {
                let sw = clevSwaps[clevSwapIdx]
                if f >= sw.startF && f <= sw.endF {
                    let t = Double(f - sw.startF) / Double(sw.endF - sw.startF)
                    let smooth = 0.5 - 0.5 * cos(t * .pi)
                    let xA0 = clevHomeX[sw.cupA]
                    let xB0 = clevHomeX[sw.cupB]
                    let arc = sin(t * .pi) * sw.arcY
                    centers[sw.cupA] = (xA0 + (xB0 - xA0) * smooth, 605.0 - arc)
                    centers[sw.cupB] = (xB0 + (xA0 - xB0) * smooth, 605.0 + arc)
                }
            }
            clevCupCenters.append(centers)
        }

        var clevFrames: [TemporalFrameSample] = []
        clevFrames.reserveCapacity(186)
        for f in 0..<186 {
            var buf = gameBoardBuf

            // Continuous ambient shadow beneath each cup on table
            for c in clevCupCenters[f] {
                let cx = Int((c.x * Double(simW) / 1000.0).rounded())
                let baseY = Int((605.0 * Double(simH) / 1000.0).rounded()) + 10
                for dy in -3...3 {
                    let py = baseY + dy
                    guard py >= 0, py < simH else { continue }
                    for dx in -21...21 {
                        let px = cx + dx
                        guard px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        buf[off] = 208
                        buf[off + 1] = 218
                        buf[off + 2] = 211
                    }
                }
            }

            // Static open gem sitting completely still at `(397, 605)` from `frame 0` until descending cup `T1` covers it (`f <= 50`)!
            if f <= 50 {
                let gx = Int((397.0 * Double(simW) / 1000.0).rounded())
                let gy = Int((605.0 * Double(simH) / 1000.0).rounded())
                for py in max(0, gy - 5)...min(simH - 1, gy + 5) {
                    for px in max(0, gx - 5)...min(simW - 1, gx + 5) where (px - gx) * (px - gx) + (py - gy) * (py - gy) <= 25 {
                        let off = (py * simW + px) * 4
                        buf[off] = 192     // B
                        buf[off + 1] = 212 // G
                        buf[off + 2] = 24  // R
                    }
                }
            }

            // Draw the 3 identical cups (occluding the gem as `T1` lowers onto `(397, 605)`)
            for c in clevCupCenters[f] {
                let cx = Int((c.x * Double(simW) / 1000.0).rounded())
                let cy = Int((c.y * Double(simH) / 1000.0).rounded())
                for dy in -12...12 {
                    let py = cy + dy
                    guard py >= 0, py < simH else { continue }
                    let rowHalfW = 9 + (dy + 12) * 3 / 24
                    for dx in -rowHalfW...rowHalfW {
                        let px = cx + dx
                        guard px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        let isRim = dy >= 9
                        buf[off] = isRim ? 68 : 54
                        buf[off + 1] = isRim ? 126 : 98
                        buf[off + 2] = isRim ? 226 : 198
                    }
                }
            }

            clevFrames.append(
                TemporalFrameSample(
                    seq: UInt64(2000 + f),
                    elapsedMs: f * 33,
                    width: simW,
                    height: simH,
                    bgra: buf,
                    signature: dummySig
                )!
            )
        }

        let clevAnalysis = TemporalObjectTracker.analyze(
            frames: clevFrames,
            roi: webROI,
            explicitAnchors: [],
            settledCleanly: true
        )
        let clevT1 = clevAnalysis.tracks.first { $0.id == "T1" }
        let clevT2 = clevAnalysis.tracks.first { $0.id == "T2" }
        let clevT3 = clevAnalysis.tracks.first { $0.id == "T3" }

        let pdfCirclePlan = try AgentTurnPlan.parse(
            #"{"steps":[],"status":"completed","narration":"已圈出架构图","annotations":[{"kind":"circle","x":320,"y":175,"width":350,"height":470,"text":"Figure 1"}]}"#
        )
        let pdfCircleRect = pdfCirclePlan.annotations.first?.resolvedNormalizedRect()
        let pointCircleRect = OverlayAnnotation(kind: .circle, x: 488, y: 588).resolvedNormalizedRect(defaultPointSize: 76)
        let copilotAnnotationContract = PromptBuilder.systemInstruction(mode: .copilot)

        check(
            "[FROZEN-K] Triple-invariant column reveal detects static open gem under pre-raised cup T1 @(397,506), silhouette edge tracker preserves 100% cycle-consistent IDs across 6 flat co-planar CSS eclipses -> @(579,605), and PDF rectangular circle annotations preserve full [x,y,w,h] ellipse bounds",
            clevAnalysis.tracks.count == 3
                && clevT1?.hadPreMotionRevealActivity == true
                && clevT2?.hadPreMotionRevealActivity == false
                && clevT3?.hadPreMotionRevealActivity == false
                && clevT1?.cycleConsistent == true
                && clevT2?.cycleConsistent == true
                && clevT3?.cycleConsistent == true
                && abs((clevT1?.initialCenter.x ?? 0) - 397) <= 16
                && abs((clevT1?.initialCenter.y ?? 0) - 506) <= 16
                && abs((clevT1?.finalCenter.x ?? 0) - 579) <= 16
                && abs((clevT1?.finalCenter.y ?? 0) - 605) <= 16
                && abs((clevT2?.finalCenter.x ?? 0) - 397) <= 16
                && abs((clevT3?.finalCenter.x ?? 0) - 488) <= 16
                && pdfCircleRect == NormalizedRect(x: 320, y: 175, width: 350, height: 470)
                && pointCircleRect == NormalizedRect(x: 450, y: 550, width: 76, height: 76)
                && copilotAnnotationContract.contains("annotations")
                && copilotAnnotationContract.contains("circumscribing ellipse")
                && PromptBuilder.compactJSONContract.contains("\"annotations\"")
        )

        // Frozen Contract L (Option B Universal Foundation):
        // 1) Huge interior vertical gap (`Y=209..677`) triggers `.sparseInterior` OCR fallback + 4-cell subtle SPA delta triggers `isMaterialChange`;
        // 2) Cross-modal `EntityGrounder` resolves spoken repetitions/acronyms (`"tripe AI"`, `"三个A一个I"`, `"I triple E"`, `"072027"`) with zero hardcoded pairs
        //    and `extractSceneVocabulary()` captures concise `link` entities (`"AAAI"`);
        // 3) De-diluted `Channel A` payload mass detects a tiny 3×3/4×4 gem inside a tall hovering-cup column & emits anti-center-bias warning when unlocked;
        // 4) `zoom` two-stage ROI primitive & optional `"watch":true` parse safely and inject `ON-SCREEN ENTITY MATCHES` in dynamic suffix.
        let spaWin = NormalizedRect(x: 150, y: 50, width: 700, height: 780)
        var spaGapBoxes: [NormalizedRect] = [
            NormalizedRect(x: 165, y: 81, width: 20, height: 18),
            NormalizedRect(x: 265, y: 81, width: 90, height: 18),
            NormalizedRect(x: 488, y: 81, width: 90, height: 18),
            NormalizedRect(x: 166, y: 120, width: 24, height: 22),
            NormalizedRect(x: 478, y: 120, width: 160, height: 22),
            NormalizedRect(x: 230, y: 166, width: 90, height: 22),
            NormalizedRect(x: 246, y: 200, width: 110, height: 20), // grazes top of mainCanvas (`Y=209`)
            NormalizedRect(x: 354, y: 670, width: 110, height: 20), // grazes bottom of mainCanvas (`Y=677`)
            NormalizedRect(x: 484, y: 703, width: 90, height: 20),
            NormalizedRect(x: 614, y: 729, width: 90, height: 20),
        ]
        let spaGapCoverage = SceneGraphGeometry.computeAXCoverage(controlBoxes: spaGapBoxes, windowBox: spaWin)
        spaGapBoxes.append(NormalizedRect(x: 180, y: 345, width: 80, height: 24)) // link inside middle
        spaGapBoxes.append(NormalizedRect(x: 180, y: 455, width: 80, height: 24))
        let spaFilledCoverage = SceneGraphGeometry.computeAXCoverage(controlBoxes: spaGapBoxes, windowBox: spaWin)

        var spaTextDeltaGrid = baseGrid
        for idx in [198, 230, 262, 294] { spaTextDeltaGrid[idx] = 118 } // 4 thin cells (`0.69%` area), `peakDelta = 18`
        let sigSPAText = LumaSignature(samples: spaTextDeltaGrid)!

        let venueCtx = UIContextSnapshot(
            observationID: 99,
            frontmostApp: "Google Chrome",
            pid: 99,
            windowTitle: "Venues | OpenReview - Google Chrome",
            windowBox: spaWin,
            runningApps: ["Google Chrome"],
            elements: [
                UIElementSnapshot(ref: "55", role: "link", label: "3DV", box: NormalizedRect(x: 320, y: 770, width: 35, height: 20)),
                UIElementSnapshot(ref: "56", role: "link", label: "AAAI", box: NormalizedRect(x: 360, y: 770, width: 40, height: 20)),
                UIElementSnapshot(ref: "57", role: "link", label: "AABI", box: NormalizedRect(x: 402, y: 770, width: 40, height: 20)),
                UIElementSnapshot(ref: "58", role: "link", label: "IEEE", box: NormalizedRect(x: 450, y: 770, width: 40, height: 20)),
                UIElementSnapshot(ref: "59", role: "link", label: "AAAI 2027", box: NormalizedRect(x: 180, y: 340, width: 65, height: 22)),
            ]
        )
        let matchTripe = EntityGrounder.matchOnScreenEntities(
            utterance: "点击 tripe AI。",
            alternatives: ["点击 traple AI。", "点击 triple AI。"],
            in: venueCtx
        )
        let matchSpelled = EntityGrounder.matchOnScreenEntities(
            utterance: "对，就是那三个 A一个 I的那一个。",
            in: venueCtx
        )
        let matchIEEE = EntityGrounder.matchOnScreenEntities(utterance: "点一下 I triple E", in: venueCtx)
        let matchYearNoise = EntityGrounder.matchOnScreenEntities(utterance: "072027。", in: venueCtx)
        let venueVocab = venueCtx.extractSceneVocabulary()

        // Tiny subtle gem (`r = 2` -> ~13px, moderate contrast `dSettled ~ 92`) inside tall `47px` hovering column (`Y=506 -> Y=605`)
        var tinyGemFrames: [TemporalFrameSample] = []
        tinyGemFrames.reserveCapacity(120)
        for f in 0..<120 {
            var buf = gameBoardBuf
            var ys = [605.0, 605.0, 605.0]
            var xs = [397.0, 488.0, 579.0]
            if f <= 30 {
                ys = [506.0, 506.0, 506.0]
            } else if f <= 46 {
                let t = Double(f - 31) / 15.0
                let cy = 506.0 + (605.0 - 506.0) * (0.5 - 0.5 * cos(t * .pi))
                ys = [cy, cy, cy]
            } else if f >= 47 && f <= 66 {
                let t = Double(f - 47) / 19.0
                let s = 0.5 - 0.5 * cos(t * .pi)
                xs = [397.0, 488.0 + (579.0 - 488.0) * s, 579.0 + (488.0 - 579.0) * s]
            } else if f > 66 {
                xs = [397.0, 579.0, 488.0]
            }
            if f <= 42 {
                let gx = Int((579.0 * Double(simW) / 1000.0).rounded())
                let gy = Int((605.0 * Double(simH) / 1000.0).rounded())
                for py in max(0, gy - 2)...min(simH - 1, gy + 2) {
                    for px in max(0, gx - 2)...min(simW - 1, gx + 2) where (px - gx) * (px - gx) + (py - gy) * (py - gy) <= 4 {
                        let off = (py * simW + px) * 4
                        buf[off] = 205     // subtle teal-blue gem on light `#EDF3EA`
                        buf[off + 1] = 220
                        buf[off + 2] = 138
                    }
                }
            }
            for i in 0..<3 {
                let cx = Int((xs[i] * Double(simW) / 1000.0).rounded())
                let cy = Int((ys[i] * Double(simH) / 1000.0).rounded())
                for dy in -12...12 {
                    let py = cy + dy
                    guard py >= 0, py < simH else { continue }
                    let rowHalfW = 9 + (dy + 12) * 3 / 24
                    for dx in -rowHalfW...rowHalfW {
                        let px = cx + dx
                        guard px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        buf[off] = dy >= 9 ? 68 : 54
                        buf[off + 1] = dy >= 9 ? 126 : 98
                        buf[off + 2] = dy >= 9 ? 226 : 198
                    }
                }
            }
            tinyGemFrames.append(TemporalFrameSample(seq: UInt64(3000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let tinyGemAnalysis = TemporalObjectTracker.analyze(frames: tinyGemFrames, roi: webROI, explicitAnchors: [], settledCleanly: true)
        let tinyGemWinner = tinyGemAnalysis.tracks.first(where: \.hadPreMotionRevealActivity)

        // Unlocked reveal sequence (no gem at all, all 3 cups move symmetrically) -> must warn against guessing middle cup!
        var noGemFrames: [TemporalFrameSample] = []
        noGemFrames.reserveCapacity(90)
        for f in 0..<90 {
            var buf = gameBoardBuf
            var xs = [397.0, 488.0, 579.0]
            if f >= 10 && f <= 30 {
                let s = 0.5 - 0.5 * cos((Double(f - 10) / 20.0) * .pi)
                xs = [397.0 + (488.0 - 397.0) * s, 488.0 + (397.0 - 488.0) * s, 579.0]
            } else if f > 30 {
                xs = [488.0, 397.0, 579.0]
            }
            for x in xs {
                let cx = Int((x * Double(simW) / 1000.0).rounded())
                let cy = Int((605.0 * Double(simH) / 1000.0).rounded())
                for dy in -12...12 {
                    let py = cy + dy
                    guard py >= 0, py < simH else { continue }
                    let rowHalfW = 9 + (dy + 12) * 3 / 24
                    for dx in -rowHalfW...rowHalfW {
                        let px = cx + dx
                        guard px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        buf[off] = 54; buf[off + 1] = 98; buf[off + 2] = 198
                    }
                }
            }
            noGemFrames.append(TemporalFrameSample(seq: UInt64(4000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let noGemAnalysis = TemporalObjectTracker.analyze(frames: noGemFrames, roi: webROI, explicitAnchors: [], settledCleanly: true)

        let zoomPlan = try AgentTurnPlan.parse(
            #"{"steps":[{"action":"zoom","roi":{"x":150,"y":280,"width":220,"height":240}}],"status":"acting","narration":"放大定位","watch":true}"#
        )
        let suffixPrompt = try PromptBuilder.buildTurnPrompt(
            timeline: ConversationTimeline(),
            activeGoal: "点击 tripe AI",
            entityMatches: matchTripe,
            uiContext: venueCtx,
            frameID: 1,
            hasReferenceFrame: false,
            incrementalOnly: false
        )
        let elemIdx = suffixPrompt.range(of: "=== UI ELEMENTS")?.lowerBound
        let matchIdx = suffixPrompt.range(of: "=== ON-SCREEN ENTITY MATCHES")?.lowerBound

        check(
            "[FROZEN-L] SPA vertical gap OCR fallback + subtle 4-cell luma wakeup, cross-modal EntityGrounder ('tripe AI'/'三个A一个I'/'I triple E'/'072027') + link vocab, de-diluted tiny-gem reveal mass + anti-center-bias warning, and zoom/watch contract",
            spaGapCoverage == .sparseInterior
                && spaFilledCoverage == .rich
                && sigSPAText.diff(from: sigA).isMaterialChange
                && matchTripe.first?.ref == "56"
                && matchSpelled.first?.ref == "56"
                && matchIEEE.first?.ref == "58"
                && matchYearNoise.first?.ref == "59"
                && venueVocab.contains("AAAI")
                && tinyGemWinner?.id == "T3"
                && tinyGemAnalysis.hasHighConfidenceRevealWinner
                && !noGemAnalysis.hasHighConfidenceRevealWinner
                && noGemAnalysis.promptReport.contains("严禁盲猜中间位置")
                && zoomPlan.watch == true
                && zoomPlan.steps.count == 1
                && SafetyPolicy.evaluate(step: zoomPlan.steps[0], context: venueCtx, mode: .guideOnly) == .allow
                && !zoomPlan.steps[0].isSafeCoSpeechPrefixStep
                && elemIdx != nil && matchIdx != nil && elemIdx! < matchIdx!
        )

        // [FROZEN-M] Live-filmstrip regression guarantees (derived directly from real 133410 Cleverini & 133507/133535 SilverGames traces):
        // 1) Perimeter sidebars + navbar + footer surrounding an empty `<canvas>` hole -> `.sparseInterior` so Vision OCR runs for `"Play"`;
        // 2) Mid-shuffle start (frame 0 already moving, checkered black-white cups, zero ball) -> refuses to hallucinate `★`;
        // 3) Empty moving cup anti-aliased `(bg -> cup)` blend pixels score 0 false payload while a real green gem keeps strong SNR;
        // 4) Huge vertical arc (`Δy ≈ 180` norm) near the ROI bottom edge tracks cleanly without clipping, keeps tight zoomed `focusROI` (`width < 700`),
        //    and preserves EVEN global swap-count parity (`sum(swaps) % 2 == 0`).
        let silverWin = NormalizedRect(x: 155, y: 70, width: 660, height: 685)
        let silverBoxes: [NormalizedRect] = [
            NormalizedRect(x: 210, y: 155, width: 60, height: 18),
            NormalizedRect(x: 340, y: 155, width: 60, height: 18),
            NormalizedRect(x: 470, y: 155, width: 60, height: 18),
            NormalizedRect(x: 600, y: 155, width: 60, height: 18),
            NormalizedRect(x: 185, y: 245, width: 42, height: 22),
            NormalizedRect(x: 185, y: 410, width: 42, height: 22),
            NormalizedRect(x: 185, y: 575, width: 42, height: 22),
            NormalizedRect(x: 755, y: 245, width: 42, height: 22),
            NormalizedRect(x: 755, y: 410, width: 42, height: 22),
            NormalizedRect(x: 755, y: 575, width: 42, height: 22),
            NormalizedRect(x: 240, y: 725, width: 32, height: 20),
            NormalizedRect(x: 700, y: 725, width: 32, height: 20),
        ]
        let silverCoverage = SceneGraphGeometry.computeAXCoverage(controlBoxes: silverBoxes, windowBox: silverWin)

        func drawCheckeredCup(buf: inout [UInt8], cx: Int, cy: Int, hw: Int, hh: Int, bgB: Int, bgG: Int, bgR: Int) {
            for dy in -hh...hh {
                let py = cy + dy
                guard py >= 0, py < simH else { continue }
                for dx in -hw...hw {
                    let px = cx + dx
                    guard px >= 0, px < simW else { continue }
                    let off = (py * simW + px) * 4
                    let isBorder = (abs(dx) == hw || abs(dy) == hh)
                    let isLight = ((dx + hw) / 3 + (dy + hh) / 3) % 2 == 0
                    let cb = isLight ? 236 : 16
                    let cg = isLight ? 236 : 16
                    let cr = isLight ? 236 : 16
                    if isBorder {
                        // 50% anti-aliased edge blend against green felt background
                        buf[off] = UInt8((cb + bgB) / 2)
                        buf[off + 1] = UInt8((cg + bgG) / 2)
                        buf[off + 2] = UInt8((cr + bgR) / 2)
                    } else {
                        buf[off] = UInt8(cb)
                        buf[off + 1] = UInt8(cg)
                        buf[off + 2] = UInt8(cr)
                    }
                }
            }
        }
        var midShuffleFrames: [TemporalFrameSample] = []
        let feltB = 88, feltG = 100, feltR = 45
        for f in 0..<45 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count {
                buf[p] = UInt8(feltB); buf[p + 1] = UInt8(feltG); buf[p + 2] = UInt8(feltR); p += 4
            }
            let c1x: Int, c1y: Int, c2x: Int, c2y: Int, c3x: Int, c3y: Int
            if f < 22 {
                let t = Double(f) / 22.0
                c1x = 188 + Int((t * 36.0).rounded())
                c1y = 139 + Int((sin(t * .pi) * 20.0).rounded())
                c2x = 224 - Int((t * 36.0).rounded())
                c2y = 124 + Int((t * 15.0).rounded())
                c3x = 236 + Int((t * 12.0).rounded())
                c3y = 152 - Int((t * 13.0).rounded())
            } else {
                c1x = 224; c1y = 139; c2x = 188; c2y = 139; c3x = 248; c3y = 139
            }
            drawCheckeredCup(buf: &buf, cx: c1x, cy: c1y, hw: 9, hh: 12, bgB: feltB, bgG: feltG, bgR: feltR)
            drawCheckeredCup(buf: &buf, cx: c2x, cy: c2y, hw: 9, hh: 12, bgB: feltB, bgG: feltG, bgR: feltR)
            drawCheckeredCup(buf: &buf, cx: c3x, cy: c3y, hw: 9, hh: 12, bgB: feltB, bgG: feltG, bgR: feltR)
            midShuffleFrames.append(TemporalFrameSample(seq: UInt64(5000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let midShuffleAnalysis = TemporalObjectTracker.analyze(
            frames: midShuffleFrames,
            roi: NormalizedRect(x: 230, y: 150, width: 560, height: 560),
            explicitAnchors: [],
            settledCleanly: true
        )

        // Cleverini-style purple tray + green gem + anti-aliased orange cups + deep vertical arc near ROI bottom (`y=685` inside `roiMaxY=710`)
        var deepArcFrames: [TemporalFrameSample] = []
        let trayB = 95, trayG = 50, trayR = 115
        let cupB = 45, cupG = 130, cupR = 240
        for f in 0..<78 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count {
                buf[p] = UInt8(trayB); buf[p + 1] = UInt8(trayG); buf[p + 2] = UInt8(trayR); p += 4
            }
            let xs: [Int]
            let ys: [Int]
            let showGem: Bool
            if f < 14 {
                xs = [177, 217, 258]
                ys = [127, 127, 127]
                showGem = true
            } else if f < 22 {
                let t = Double(f - 14) / 8.0
                let curY = 127 + Int((t * 25.0).rounded())
                xs = [177, 217, 258]
                ys = [curY, curY, curY]
                showGem = f < 18
            } else if f < 56 {
                // Swap leftmost cup (177) and rightmost cup (258) with huge vertical arc (`130`..`172`, `Δy=42px=167` norm!)
                let t = Double(f - 22) / 34.0
                let s = t * t * (3.0 - 2.0 * t)
                let x0 = Int((177.0 + 81.0 * s).rounded())
                let y0 = Int((152.0 - 22.0 * sin(t * .pi)).rounded())
                let x2 = Int((258.0 - 81.0 * s).rounded())
                let y2 = Int((152.0 + 20.0 * sin(t * .pi)).rounded()) // reaches py=172 -> norm 683 inside roiMaxY=710!
                xs = [x0, 217, x2]
                ys = [y0, 152, y2]
                showGem = false
            } else {
                xs = [258, 217, 177]
                ys = [152, 152, 152]
                showGem = false
            }
            if showGem {
                for dy in -5...5 {
                    for dx in -5...5 {
                        let off = ((152 + dy) * simW + (258 + dx)) * 4
                        buf[off] = 95; buf[off + 1] = 225; buf[off + 2] = 45
                    }
                }
            }
            for i in 0..<3 {
                let cx = xs[i], cy = ys[i]
                for dy in -10...10 {
                    let py = cy + dy
                    guard py >= 0, py < simH else { continue }
                    for dx in -9...9 {
                        let px = cx + dx
                        guard px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        let edge = (abs(dx) == 9 || abs(dy) == 10)
                        if edge {
                            // 50% anti-aliased edge blend `(bg -> orange)`
                            buf[off] = UInt8((cupB + trayB) / 2)
                            buf[off + 1] = UInt8((cupG + trayG) / 2)
                            buf[off + 2] = UInt8((cupR + trayR) / 2)
                        } else {
                            buf[off] = UInt8(cupB); buf[off + 1] = UInt8(cupG); buf[off + 2] = UInt8(cupR)
                        }
                    }
                }
            }
            deepArcFrames.append(TemporalFrameSample(seq: UInt64(6000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let deepArcAnalysis = TemporalObjectTracker.analyze(
            frames: deepArcFrames,
            roi: NormalizedRect(x: 290, y: 380, width: 420, height: 330),
            explicitAnchors: [],
            settledCleanly: true
        )
        let deepArcWinner = deepArcAnalysis.tracks.first(where: \.hadPreMotionRevealActivity)
        let deepArcSwapSum = deepArcAnalysis.tracks.reduce(0) { $0 + $1.swapCount }
        let emptyCupScores = deepArcAnalysis.revealScores.prefix(2)

        check(
            "[FROZEN-M] SilverGames central-band `<canvas>` gap triggers .sparseInterior OCR, mid-shuffle checkered cups refuse hallucinated ★, anti-aliased edge blends score 0 false payload, and deep vertical arc near ROI bottom tracks with zoomed focusROI + even swap parity",
            silverCoverage == .sparseInterior
                && !midShuffleAnalysis.hasHighConfidenceRevealWinner
                && midShuffleAnalysis.promptReport.contains("未捕获起始显露帧")
                && deepArcAnalysis.hasHighConfidenceRevealWinner
                && deepArcWinner?.id == "T3"
                && deepArcWinner.map { abs($0.finalCenter.x - 395) <= 22 } == true
                && emptyCupScores.allSatisfy { $0 < 200.0 }
                && deepArcAnalysis.focusROI.width < 700
                && deepArcSwapSum % 2 == 0
                && deepArcAnalysis.tracks.allSatisfy(\.cycleConsistent)
        )

        // [FROZEN-N] Memory-Native Architecture Guarantees (Clean Refactor Replacing Stateless Patches):
        // 1) Read-only tools (`zoom`, `observe`, `wait`) are strictly excluded from mutating dead-action penalties & `forbiddenDeadActions`;
        // 2) Ephemeral `#57` resolves immediately into an immutable semantic receipt (`点击 [text] "Play" @(484,657)`) immune to OCR renumbering;
        // 3) Before/after `UIElementDelta` detects `"Play"` vanishing and `"Round"`/`"THREE CUPS"` appearing as structural transition evidence;
        // 4) `AgentHistoryTurn` Option-A retention keeps thumbnail image strictly on turn `N - 1` (`strippingImage()` clears older turns);
        // 5) `PromptBuilder.buildTurnPrompt` surfaces `LAST ACTION OUTCOME` cleanly without legacy coordinate-nag patches.
        let beforePlayCtx = UIContextSnapshot(
            observationID: 18,
            frontmostApp: "Google Chrome",
            pid: 100,
            windowTitle: "SilverGames",
            elements: [
                UIElementSnapshot(ref: "57", role: "text", label: "Play", box: NormalizedRect(x: 454, y: 642, width: 60, height: 30)),
                UIElementSnapshot(ref: "58", role: "text", label: "Wheel of Fortune", box: NormalizedRect(x: 740, y: 635, width: 70, height: 26)),
            ]
        )
        let afterRoundCtx = UIContextSnapshot(
            observationID: 19,
            frontmostApp: "Google Chrome",
            pid: 100,
            windowTitle: "SilverGames",
            elements: [
                UIElementSnapshot(ref: "57", role: "text", label: "Greyhound Racing", box: NormalizedRect(x: 160, y: 635, width: 70, height: 26)),
                UIElementSnapshot(ref: "54", role: "text", label: "Round", box: NormalizedRect(x: 380, y: 330, width: 52, height: 24)),
                UIElementSnapshot(ref: "59", role: "text", label: "THREE CUPS", box: NormalizedRect(x: 440, y: 648, width: 90, height: 24)),
            ]
        )
        let clickPlayRef57 = AgentStep.click(ref: "57", x: nil, y: nil, button: .left, count: 1, modifiers: [])
        let zoomStep = AgentStep.zoom(roi: NormalizedRect(x: 400, y: 560, width: 180, height: 160))
        let observeStep = AgentStep.observe(roi: nil, anchors: [], minObserveMs: 4200, settleMs: 1050, maxWaitMs: 18000)
        let waitStep = AgentStep.wait(milliseconds: 800)

        var roSM = TurnStateMachine()
        _ = roSM.commitGoal("开始玩", isSpoken: false)
        _ = roSM.recordExecutedBatch(steps: [zoomStep], semanticSignatures: [zoomStep.semanticLoopSignature(in: beforePlayCtx)], hadMaterialVisualChange: false)
        roSM.recordClosedLoopVerification(steps: [observeStep], semanticSignatures: [observeStep.semanticLoopSignature(in: beforePlayCtx)], regime: .none)
        _ = roSM.recordExecutedBatch(steps: [waitStep], semanticSignatures: ["wait"], hadMaterialVisualChange: false)

        let immutablePlayReceipt = clickPlayRef57.resolvedSemanticSummary(in: beforePlayCtx)
        let renumberedAfterReceipt = clickPlayRef57.resolvedSemanticSummary(in: afterRoundCtx)
        let playToRoundDelta = SceneGraphGeometry.computeElementDelta(before: beforePlayCtx, after: afterRoundCtx)

        let oldTurn = AgentHistoryTurn(userText: "turn 1", imageJPEG: Data([1, 2, 3]), assistantJSON: #"{"steps":[]}"#).strippingImage()
        let prevTurn = AgentHistoryTurn(userText: "turn 2", imageJPEG: Data([4, 5, 6]), assistantJSON: #"{"steps":[{"action":"click","x":480,"y":655}]}"#)
        let outcomePrompt = try PromptBuilder.buildTurnPrompt(
            timeline: ConversationTimeline(),
            activeGoal: "开始玩",
            lastActionOutcome: "\(immutablePlayReceipt) 已执行 | 画面显著变化 | \(playToRoundDelta.compactSummary)",
            uiContext: afterRoundCtx,
            frameID: 19,
            hasReferenceFrame: false,
            incrementalOnly: false
        )

        check(
            "[FROZEN-N] Memory-native architecture: read-only tools never trip dead-action penalties, #ref resolves to immutable semantic receipt, UIElementDelta tracks Play→Round transition, Option-A strips older images, and LAST ACTION OUTCOME replaces patches",
            zoomStep.isReadOnlyObservationTool
                && observeStep.isReadOnlyObservationTool
                && waitStep.isReadOnlyObservationTool
                && !clickPlayRef57.isReadOnlyObservationTool
                && roSM.ledger.forbiddenDeadActions.isEmpty
                && roSM.ledger.consecutiveNoEffectRepeats == 0
                && immutablePlayReceipt.contains("Play")
                && !immutablePlayReceipt.contains("#57")
                && immutablePlayReceipt != renumberedAfterReceipt
                && playToRoundDelta.hasStructuralChange
                && playToRoundDelta.removedLabels.contains("Play")
                && playToRoundDelta.addedLabels.contains("THREE CUPS")
                && oldTurn.imageJPEG == nil
                && prevTurn.imageJPEG != nil
                && outcomePrompt.contains("=== LAST ACTION OUTCOME")
                && outcomePrompt.contains("Play")
        )

        // [FROZEN-O] Adaptive continuation reasoning & single-source-of-truth multi-turn history prompt:
        // 1) Turn 1 keeps `.none` for instant fast-path; continuation turns (`historyTurnCount > 0`) auto-upgrade `.none` -> `.low`,
        //    while explicit `.medium`/`.high` user settings stay untouched;
        // 2) When real `historyTurns` are active (`hasActiveHistoryTurns == true`), `buildTurnPrompt` omits duplicate `RECENT TIMELINE EVENTS`
        //    while preserving `LAST ACTION OUTCOME` and `ACTIVE TASK THREAD`.
        var dupTimeline = ConversationTimeline()
        dupTimeline.record("user", "开始 play吧")
        dupTimeline.record("executed", "点击 [text] \"Play\" @(482,656) 已执行")
        let firstTurnPrompt = try PromptBuilder.buildTurnPrompt(
            timeline: dupTimeline,
            activeGoal: "开始 play吧",
            uiContext: afterRoundCtx,
            frameID: 19,
            hasReferenceFrame: false,
            incrementalOnly: false,
            hasActiveHistoryTurns: false
        )
        let contTurnPrompt = try PromptBuilder.buildTurnPrompt(
            timeline: dupTimeline,
            activeGoal: "开始 play吧",
            lastActionOutcome: "点击 [text] \"Play\" @(482,656) 已执行 | 画面显著变化 | UI变化: 消失=[\"Play\"] | 新增=[\"Round\"]",
            uiContext: afterRoundCtx,
            frameID: 19,
            hasReferenceFrame: false,
            incrementalOnly: false,
            hasActiveHistoryTurns: true
        )
        check(
            "[FROZEN-O] Adaptive continuation effort (.none -> .low only when historyTurnCount > 0) and deduplicated single-source multi-turn history prompt",
            PlannerRequest.effectiveEffortForTurn(configured: .none, historyTurnCount: 0) == .none
                && PlannerRequest.effectiveEffortForTurn(configured: .none, historyTurnCount: 1) == .low
                && PlannerRequest.effectiveEffortForTurn(configured: .medium, historyTurnCount: 2) == .medium
                && PlannerRequest.effectiveEffortForTurn(configured: .high, historyTurnCount: 0) == .high
                && firstTurnPrompt.contains("=== RECENT TIMELINE EVENTS ===")
                && !contTurnPrompt.contains("=== RECENT TIMELINE EVENTS ===")
                && contTurnPrompt.contains("=== LAST ACTION OUTCOME")
                && contTurnPrompt.contains("=== ACTIVE TASK THREAD ===")
        )

        // [FROZEN-P] Multi-round continuity regressions (from live Cleverini Round 1→2→3 trace & Turn #356/#366):
        // 1) Duplicated trailing JSON object (`{"steps":...}  {"steps":...}`) parses cleanly via balanced extraction;
        // 2) Back-to-back multi-round watch window where Round 2 win-reveal (`T1` bright checkmark) is followed by Round 3 reveal (`T3` gem)
        //    before shuffling strictly isolates the LATEST reveal episode (`T3`) instead of picking Round 2's brighter `T1`!
        let dupJSONPlan = try AgentTurnPlan.parse(
            #"{"steps":[{"action":"click","ref":"15"}],"status":"acting","narration":"打开游戏菜单"}  {"steps":[{"action":"click","ref":"15"}],"status":"acting","narration":"打开游戏菜单"}"#
        )
        var multiRoundFrames: [TemporalFrameSample] = []
        let mrTrayB = 95, mrTrayG = 50, mrTrayR = 115
        for f in 0..<86 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count {
                buf[p] = UInt8(mrTrayB); buf[p + 1] = UInt8(mrTrayG); buf[p + 2] = UInt8(mrTrayR); p += 4
            }
            let xs: [Int]
            let ys: [Int]
            if f < 24 {
                xs = [177, 217, 258]; ys = [127, 127, 127]
            } else if f < 34 {
                let t = Double(f - 24) / 10.0
                let cy = 127 + Int((t * 25.0).rounded())
                xs = [177, 217, 258]; ys = [cy, cy, cy]
            } else if f < 66 {
                let t = Double(f - 34) / 32.0
                let s = t * t * (3.0 - 2.0 * t)
                xs = [177, 217 + Int((41.0 * s).rounded()), 258 - Int((41.0 * s).rounded())]
                ys = [152, 152 - Int((16.0 * sin(t * .pi)).rounded()), 152 + Int((16.0 * sin(t * .pi)).rounded())]
            } else {
                xs = [177, 258, 217]; ys = [152, 152, 152]
            }
            // Frames 0..8: bright Round-2 win checkmark reveal under T1 (left cup, huge 9x9 bright green-white payload)
            if f <= 8 {
                for dy in -6...6 {
                    for dx in -6...6 {
                        let off = ((152 + dy) * simW + (177 + dx)) * 4
                        buf[off] = 240; buf[off + 1] = 250; buf[off + 2] = 60
                    }
                }
            }
            // Frames 14..26: Round-3 real smaller blue-teal gem reveal under T3 (right cup) right before lowering & shuffling
            if f >= 14 && f <= 26 {
                for dy in -4...4 {
                    for dx in -4...4 {
                        let off = ((152 + dy) * simW + (258 + dx)) * 4
                        buf[off] = 230; buf[off + 1] = 210; buf[off + 2] = 40
                    }
                }
            }
            for i in 0..<3 {
                let cx = xs[i], cy = ys[i]
                for dy in -10...10 {
                    for dx in -9...9 {
                        let py = cy + dy, px = cx + dx
                        guard py >= 0, py < simH, px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        buf[off] = 45; buf[off + 1] = 130; buf[off + 2] = 240
                    }
                }
            }
            multiRoundFrames.append(TemporalFrameSample(seq: UInt64(7000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let mrAnalysis = TemporalObjectTracker.analyze(
            frames: multiRoundFrames,
            roi: NormalizedRect(x: 290, y: 380, width: 420, height: 330),
            explicitAnchors: [],
            settledCleanly: true
        )
        let mrWinner = mrAnalysis.tracks.first(where: \.hadPreMotionRevealActivity)
        check(
            "[FROZEN-P] Duplicate JSON extraction recovers Turn #366 and multi-round latest-reveal isolation picks Round-3 T3 over brighter Round-2 win checkmark T1",
            dupJSONPlan.steps.count == 1
                && dupJSONPlan.status == .acting
                && mrAnalysis.hasHighConfidenceRevealWinner
                && mrWinner?.id == "T3"
                && mrWinner.map { abs($0.finalCenter.x - 484) <= 22 } == true
        )

        // [FROZEN-Q] Overflow-safety guarantee in `TemporalObjectTracker.stepTracks`:
        // Low-contrast moving objects (`L1 ≈ 68`, i.e. above blob threshold 54 yet strictly below core threshold 88)
        // previously triggered `Int.max + 5` Swift arithmetic overflow SIGTRAP crashes (DiagnosticReports 154929/163603/163654).
        var lowContrastFrames: [TemporalFrameSample] = []
        for f in 0..<30 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count {
                buf[p] = 100; buf[p + 1] = 100; buf[p + 2] = 100; p += 4
            }
            let shift = f < 15 ? f * 2 : 30
            for cx in [160 + shift, 230 - shift, 300] {
                for dy in -10...10 {
                    for dx in -9...9 {
                        let py = 126 + dy, px = cx + dx
                        guard py >= 0, py < simH, px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        // Exact L1 diff = 69 (23*3): passes `detectForegroundBlobs` (>=54) while having ZERO pixels >= `coreThresh` (88)!
                        buf[off] = 123; buf[off + 1] = 123; buf[off + 2] = 123
                    }
                }
            }
            lowContrastFrames.append(TemporalFrameSample(seq: UInt64(8000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let lcAnalysis = TemporalObjectTracker.analyze(frames: lowContrastFrames, roi: nil, explicitAnchors: [], settledCleanly: true)
        check(
            "[FROZEN-Q] Low-contrast blobs below coreThresh (0 pixels >= 88) never crash stepTracks with Int.max arithmetic overflow",
            lcAnalysis.totalFrames == 30 && lcAnalysis.motionDetected
        )

        // [FROZEN-R] Live 164042/164059 regression:
        // Sustained 16-frame reveal under T1 followed by a 2-frame shuffle-onset glitch in T3 right before shuffling
        // MUST keep T1 as the locked winner (never let a 1–3 frame onset artifact hijack a sustained reveal!).
        var glitchTailFrames: [TemporalFrameSample] = []
        for f in 0..<80 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count {
                buf[p] = 95; buf[p + 1] = 50; buf[p + 2] = 115; p += 4
            }
            let xs: [Int]
            let ys: [Int]
            if f < 22 {
                xs = [177, 217, 258]; ys = [127, 127, 127]
            } else if f < 30 {
                let t = Double(f - 22) / 8.0
                let cy = 127 + Int((t * 25.0).rounded())
                xs = [177, 217, 258]; ys = [cy, cy, cy]
            } else if f < 62 {
                let t = Double(f - 30) / 32.0
                let s = t * t * (3.0 - 2.0 * t)
                xs = [177 + Int((81.0 * s).rounded()), 217, 258 - Int((81.0 * s).rounded())]
                ys = [152 - Int((18.0 * sin(t * .pi)).rounded()), 152, 152 + Int((18.0 * sin(t * .pi)).rounded())]
            } else {
                xs = [258, 217, 177]; ys = [152, 152, 152]
            }
            // Frames 0..17: real sustained gem under T1 (left cup)
            if f <= 17 {
                for dy in -5...5 {
                    for dx in -5...5 {
                        let off = ((152 + dy) * simW + (177 + dx)) * 4
                        buf[off] = 225; buf[off + 1] = 215; buf[off + 2] = 45
                    }
                }
            }
            // Frames 29..30: 2-frame onset glitch inside T3 column (right cup) right as shuffle starts
            if f == 29 || f == 30 {
                for dy in -4...4 {
                    for dx in -4...4 {
                        let off = ((152 + dy) * simW + (258 + dx)) * 4
                        buf[off] = 235; buf[off + 1] = 220; buf[off + 2] = 40
                    }
                }
            }
            for i in 0..<3 {
                let cx = xs[i], cy = ys[i]
                for dy in -10...10 {
                    for dx in -9...9 {
                        let py = cy + dy, px = cx + dx
                        guard py >= 0, py < simH, px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        buf[off] = 45; buf[off + 1] = 130; buf[off + 2] = 240
                    }
                }
            }
            glitchTailFrames.append(TemporalFrameSample(seq: UInt64(9000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let gtAnalysis = TemporalObjectTracker.analyze(
            frames: glitchTailFrames,
            roi: NormalizedRect(x: 290, y: 380, width: 420, height: 330),
            explicitAnchors: [],
            settledCleanly: true
        )
        let gtWinner = gtAnalysis.tracks.first(where: \.hadPreMotionRevealActivity)
        check(
            "[FROZEN-R] Sustained T1 reveal rejects 2-frame shuffle-onset glitch in T3 and stops reveal scan on 3.5px horizontal onset",
            gtAnalysis.hasHighConfidenceRevealWinner
                && gtWinner?.id == "T1"
                && gtWinner.map { abs($0.finalCenter.x - 576) <= 22 } == true
        )

        // [FROZEN-S] Live 164505 Cleverini multi-stripe lowering-cup regression:
        // Orange cups with thin 1px bright-white & bright-gold horizontal stripes (which previously fell between coarse `step=3`
        // template grid samples!) lower slowly over 10 frames after a T1 blue-gem reveal; dense 1×1 union container palette must
        // keep empty lowering cups at `~0` false payload and lock T1 100% cleanly!
        var stripedCupFrames: [TemporalFrameSample] = []
        for f in 0..<86 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count {
                buf[p] = 95; buf[p + 1] = 50; buf[p + 2] = 115; p += 4
            }
            let xs: [Int]
            let ys: [Int]
            if f < 16 {
                xs = [177, 218, 259]; ys = [127, 127, 127]
            } else if f < 28 {
                // Slow 12-frame lowering + 2px bounce settle on T2 (exact 164505 f=16..27 pattern!)
                let t = Double(f - 16) / 11.0
                let baseY = 127 + Int((t * 25.0).rounded())
                let bounceT2 = (f >= 22 && f <= 27) ? -2 : 0
                xs = [177, 218, 259]
                ys = [baseY, baseY + bounceT2, baseY]
            } else if f < 64 {
                let t = Double(f - 28) / 36.0
                let s = t * t * (3.0 - 2.0 * t)
                xs = [177 + Int((82.0 * s).rounded()), 218, 259 - Int((82.0 * s).rounded())]
                ys = [152 - Int((18.0 * sin(t * .pi)).rounded()), 152, 152 + Int((18.0 * sin(t * .pi)).rounded())]
            } else {
                xs = [259, 218, 177]; ys = [152, 152, 152]
            }
            if f < 19 {
                for dy in -5...5 {
                    for dx in -5...5 {
                        let off = ((152 + dy) * simW + (177 + dx)) * 4
                        buf[off] = 225; buf[off + 1] = 205; buf[off + 2] = 50
                    }
                }
            }
            for i in 0..<3 {
                let cx = xs[i], cy = ys[i]
                for dy in -10...10 {
                    let py = cy + dy
                    guard py >= 0, py < simH else { continue }
                    for dx in -9...9 {
                        let px = cx + dx
                        guard px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        if dy == 4 {
                            // Thin 1px pure white horizontal stripe (skipped by coarse step=3!)
                            buf[off] = 250; buf[off + 1] = 250; buf[off + 2] = 250
                        } else if dy == 9 {
                            // Thin 1px bright gold bottom rim
                            buf[off] = 60; buf[off + 1] = 215; buf[off + 2] = 250
                        } else {
                            buf[off] = 45; buf[off + 1] = 130; buf[off + 2] = 240
                        }
                    }
                }
            }
            stripedCupFrames.append(TemporalFrameSample(seq: UInt64(9500 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let scAnalysis = TemporalObjectTracker.analyze(
            frames: stripedCupFrames,
            roi: NormalizedRect(x: 290, y: 380, width: 420, height: 330),
            explicitAnchors: [],
            settledCleanly: true
        )
        let scWinner = scAnalysis.tracks.first(where: \.hadPreMotionRevealActivity)
        let scEmptyMax = scAnalysis.revealScores.dropFirst().max() ?? 9999.0
        check(
            "[FROZEN-S] Dense 1x1 union container palette eliminates 1px white/gold cup-stripe false payload during lowering (164505 regression) and locks T1 -> right cup",
            scAnalysis.hasHighConfidenceRevealWinner
                && scWinner?.id == "T1"
                && scWinner.map { abs($0.finalCenter.x - 578) <= 22 } == true
                && scEmptyMax < 100.0
                && scAnalysis.tracks.allSatisfy(\.cycleConsistent)
        )

        // [FROZEN-T] Live 164943 vertical-descent start + static same-hue border artifact pruning regression:
        // Episode starts right as hovering cups begin pure vertical descent over an exposed T1 gem (`f=0..11` vertical lowering,
        // `firstHorizShuffleIdx >= 12`), WITH a static similar-hue non-cup wood/icon patch sitting on the bottom tray rim!
        // Tracker MUST NOT misclassify pure vertical descent as `startedMidShuffle`, MUST prune the static border artifact
        // via structural `templateSAD` (keeping exactly 3 cup tracks), and MUST lock `T1★` to its final destination!
        var vertStartFrames: [TemporalFrameSample] = []
        for f in 0..<72 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count {
                buf[p] = 95; buf[p + 1] = 50; buf[p + 2] = 115; p += 4
            }
            let xs: [Int]
            let ys: [Int]
            if f < 14 {
                // Immediate vertical descent from frame 0 (no horizontal motion yet!)
                let t = Double(f) / 13.0
                let cy = 127 + Int((t * 25.0).rounded())
                xs = [177, 218, 259]; ys = [cy, cy, cy]
            } else if f < 50 {
                let t = Double(f - 14) / 36.0
                let s = t * t * (3.0 - 2.0 * t)
                xs = [177 + Int((82.0 * s).rounded()), 218, 259 - Int((82.0 * s).rounded())]
                ys = [152 - Int((22.0 * sin(t * .pi)).rounded()), 152, 152 + Int((22.0 * sin(t * .pi)).rounded())]
            } else {
                xs = [259, 218, 177]; ys = [152, 152, 152]
            }
            // Exposed blue gem under T1 during vertical descent frames 0..8
            if f <= 8 {
                for dy in -5...5 {
                    for dx in -5...5 {
                        let off = ((152 + dy) * simW + (177 + dx)) * 4
                        buf[off] = 225; buf[off + 1] = 205; buf[off + 2] = 50
                    }
                }
            }
            // Draw 3 orange striped cups
            for i in 0..<3 {
                let cx = xs[i], cy = ys[i]
                for dy in -10...10 {
                    for dx in -9...9 {
                        let py = cy + dy, px = cx + dx
                        guard py >= 0, py < simH, px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        if dy == 4 {
                            buf[off] = 250; buf[off + 1] = 250; buf[off + 2] = 250
                        } else {
                            buf[off] = 45; buf[off + 1] = 130; buf[off + 2] = 240
                        }
                    }
                }
            }
            // Static similar-mean-hue wooden rim emblem at `(221, 196)` (`494, 778` norm, on the bottom tray border inside ROI)
            // that only changes briefly on f==40 (so bgBGR doesn't absorb it) yet has a hollow shape unlike the cups (`templateSAD > 95`)!
            if f != 40 {
                for dy in -7...7 {
                    for dx in -8...8 where abs(dx) >= 5 || abs(dy) >= 5 {
                        let py = 196 + dy, px = 221 + dx
                        guard py >= 0, py < simH, px >= 0, px < simW else { continue }
                        let off = (py * simW + px) * 4
                        buf[off] = 50; buf[off + 1] = 135; buf[off + 2] = 225
                    }
                }
            }
            vertStartFrames.append(TemporalFrameSample(seq: UInt64(9800 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let vsAnalysis = TemporalObjectTracker.analyze(
            frames: vertStartFrames,
            roi: NormalizedRect(x: 260, y: 360, width: 480, height: 460),
            explicitAnchors: [],
            settledCleanly: true
        )
        let vsWinner = vsAnalysis.tracks.first(where: \.hadPreMotionRevealActivity)
        check(
            "[FROZEN-T] Vertical-descent start preserves exposed T1 gem (not mid-horizontal-shuffle) and structural templateSAD prunes static same-hue rim artifact (3 clean tracks)",
            vsAnalysis.tracks.count == 3
                && vsAnalysis.hasHighConfidenceRevealWinner
                && vsWinner?.id == "T1"
                && vsWinner.map { abs($0.finalCenter.x - 578) <= 22 } == true
                && vsAnalysis.tracks.allSatisfy(\.cycleConsistent)
        )

        // [FROZEN-U] Systemic 4-Layer Architecture Regression:
        // 1. Optical-flow normal-energy phase separation (`isLateralMotion`):
        //    pure vertical striped-cup lift MUST NOT trigger retrospective fast-return (`164936`),
        //    horizontal arc swap MUST register `isLateralMotion == true`, and `exitOnLateSceneCut` bails out immediately on modal/Game Over (`170546`).
        // 2. Multi-round continuous buffer isolation: Round-1 shuffle + checkmark lift -> Round-2 blue gem (`T1`) -> Round-2 shuffle
        //    MUST isolate Round-2 cleanly and lock `T1★` to its Round-2 final position (`hasSustainedLateralMotion == true`).
        // 3. Hard Epistemic Safety Gate (`TemporalEpistemicGate`): blocks blind clicks onto tracked cups when unverified (`Turn #11`),
        //    never blocks unrelated buttons or `observe`/`wait`, and arms zero-latency post-click watch on high-confidence `.acting` clicks.
        // 4. Smart `effectiveEffortForTurn`: keeps fast structured continuations at `.none` while preserving `[FROZEN-O]` default `.low`.
        var vertLiftSamples: [TemporalFrameSample] = []
        var vertMotionStream: [TemporalMotionGate.MotionSample] = []
        let uROI = NormalizedRect(x: 260, y: 360, width: 480, height: 460)
        for f in 0..<36 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count { buf[p] = 95; buf[p + 1] = 50; buf[p + 2] = 115; p += 4 }
            let cy = 152 - Int((sin(Double(f) / 35.0 * .pi) * 28.0).rounded())
            for cx in [177, 218, 259] {
                for dy in -10...10 {
                    for dx in -9...9 {
                        let off = ((cy + dy) * simW + (cx + dx)) * 4
                        if dy == 4 || dy == -2 {
                            buf[off] = 250; buf[off + 1] = 250; buf[off + 2] = 250
                        } else {
                            buf[off] = 45; buf[off + 1] = 130; buf[off + 2] = 240
                        }
                    }
                }
            }
            let sample = TemporalFrameSample(seq: UInt64(9900 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!
            vertLiftSamples.append(sample)
            if f >= 2 {
                vertMotionStream.append(TemporalMotionGate.measureMotion(previous: vertLiftSamples[f - 2], current: sample, roi: uROI))
            }
        }
        let vertLateralCount = vertMotionStream.filter { $0.isLateralMotion() }.count
        let vertFastReturn = TemporalMotionGate.evaluateMetricsStream(
            samples: vertMotionStream + [TemporalMotionGate.MotionSample(elapsedMs: 2600, motionRatio: 0.0, lateralEnergy: 1, verticalEnergy: 1)],
            observeStartMs: 2400,
            minObserveMs: 4200,
            settleMs: 1050,
            maxWaitMs: 18_000,
            allowRetrospectiveFastReturn: true
        )
        let cutDecision = TemporalMotionGate.evaluateMetricsStream(
            samples: [
                TemporalMotionGate.MotionSample(elapsedMs: 100, motionRatio: 0.0, lateralEnergy: 1, verticalEnergy: 1),
                TemporalMotionGate.MotionSample(elapsedMs: 700, motionRatio: 0.85, changedPixels: 50_000, motionBoxWidth: 400, motionBoxHeight: 200, lateralEnergy: 100, verticalEnergy: 100),
                TemporalMotionGate.MotionSample(elapsedMs: 1000, motionRatio: 0.0, lateralEnergy: 1, verticalEnergy: 1),
            ],
            observeStartMs: 0,
            minObserveMs: 3600,
            settleMs: 1050,
            maxWaitMs: 18_000,
            allowRetrospectiveFastReturn: false,
            exitOnLateSceneCut: true
        )

        // Multi-round continuous buffer: Round 1 (f=0..49, shuffle + calm f=50..91 with T3 checkmark), then Round 2 (f=92..159, T1 gem + shuffle)
        var twoRoundFrames: [TemporalFrameSample] = []
        for f in 0..<168 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count { buf[p] = 95; buf[p + 1] = 50; buf[p + 2] = 115; p += 4 }
            let xs: [Int]
            let ys: [Int]
            if f < 34 {
                // Round 1 lateral shuffle (T1 <-> T2)
                let t = Double(f) / 33.0
                let s = t * t * (3.0 - 2.0 * t)
                xs = [177 + Int((41.0 * s).rounded()), 218 - Int((41.0 * s).rounded()), 259]
                ys = [152 - Int((20.0 * sin(t * .pi)).rounded()), 152 + Int((20.0 * sin(t * .pi)).rounded()), 152]
            } else if f < 78 {
                // Round 1 settled + calm gap >= 1.2s (f=34..77, 44 frames) with T3 answer-check highlight
                xs = [177, 218, 259]; ys = [152, 152, 152]
                if f >= 44 && f <= 60 {
                    for dy in -5...5 {
                        for dx in -5...5 {
                            let off = ((152 + dy) * simW + (259 + dx)) * 4
                            buf[off] = 60; buf[off + 1] = 230; buf[off + 2] = 60
                        }
                    }
                }
            } else if f < 98 {
                // Round 2 hover reveal with exposed blue gem under T1
                xs = [177, 218, 259]; ys = [128, 128, 128]
                for dy in -5...5 {
                    for dx in -5...5 {
                        let off = ((152 + dy) * simW + (177 + dx)) * 4
                        buf[off] = 225; buf[off + 1] = 205; buf[off + 2] = 50
                    }
                }
            } else if f < 108 {
                let t = Double(f - 98) / 9.0
                let cy = 128 + Int((t * 24.0).rounded())
                xs = [177, 218, 259]; ys = [cy, cy, cy]
            } else if f < 146 {
                // Round 2 lateral shuffle (T1 <-> T3)
                let t = Double(f - 108) / 37.0
                let s = t * t * (3.0 - 2.0 * t)
                xs = [177 + Int((82.0 * s).rounded()), 218, 259 - Int((82.0 * s).rounded())]
                ys = [152 - Int((22.0 * sin(t * .pi)).rounded()), 152, 152 + Int((22.0 * sin(t * .pi)).rounded())]
            } else {
                xs = [259, 218, 177]; ys = [152, 152, 152]
            }
            for i in 0..<3 {
                let cx = xs[i], cy = ys[i]
                for dy in -10...10 {
                    for dx in -9...9 {
                        let off = ((cy + dy) * simW + (cx + dx)) * 4
                        if dy == 4 {
                            buf[off] = 250; buf[off + 1] = 250; buf[off + 2] = 250
                        } else {
                            buf[off] = 45; buf[off + 1] = 130; buf[off + 2] = 240
                        }
                    }
                }
            }
            twoRoundFrames.append(TemporalFrameSample(seq: UInt64(10_000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let twoRoundAnalysis = TemporalObjectTracker.analyze(frames: twoRoundFrames, roi: uROI, explicitAnchors: [], settledCleanly: true)
        let r2Winner = twoRoundAnalysis.tracks.first(where: \.hadPreMotionRevealActivity)
        let r2LatCount = (110..<145).filter {
            TemporalMotionGate.measureMotion(previous: twoRoundFrames[$0 - 2], current: twoRoundFrames[$0], roi: uROI).isLateralMotion()
        }.count

        let unverifiedAnalysis = TemporalObservationAnalysis(
            roi: uROI,
            totalFrames: 120,
            durationMs: 4000,
            motionDetected: true,
            settledCleanly: true,
            peakMotionRatio: 0.14,
            revealFrameIndex: 0,
            preShuffleFrameIndex: 0,
            filmstripFrameIndices: [],
            tracks: [
                TrackedObjectTrajectory(id: "T1", initialCenter: NormalizedPoint(x: 396, y: 588), finalCenter: NormalizedPoint(x: 396, y: 588), finalBox: NormalizedRect(x: 375, y: 550, width: 42, height: 76), waypoints: [], swapCount: 2, hadPreMotionRevealActivity: false, revealScore: 0, cycleConsistent: true, confidence: 0.97),
                TrackedObjectTrajectory(id: "T2", initialCenter: NormalizedPoint(x: 488, y: 588), finalCenter: NormalizedPoint(x: 488, y: 588), finalBox: NormalizedRect(x: 467, y: 550, width: 42, height: 76), waypoints: [], swapCount: 2, hadPreMotionRevealActivity: false, revealScore: 0, cycleConsistent: true, confidence: 0.97),
                TrackedObjectTrajectory(id: "T3", initialCenter: NormalizedPoint(x: 579, y: 588), finalCenter: NormalizedPoint(x: 579, y: 588), finalBox: NormalizedRect(x: 558, y: 550, width: 42, height: 76), waypoints: [], swapCount: 2, hadPreMotionRevealActivity: false, revealScore: 0, cycleConsistent: true, confidence: 0.97),
            ],
            revealScores: [0, 0, 0],
            hasHighConfidenceRevealWinner: false,
            hasSustainedLateralMotion: true,
            startedMidShuffle: true,
            promptReport: ""
        )
        let uUI = UIContextSnapshot(
            observationID: 100,
            frontmostApp: "Google Chrome",
            bundleID: "com.google.Chrome",
            pid: 1234,
            windowTitle: "Shell Game",
            windowBox: NormalizedRect(x: 150, y: 60, width: 700, height: 800),
            elements: [
                UIElementSnapshot(ref: "14", role: "button", label: "Back to games", box: NormalizedRect(x: 200, y: 170, width: 72, height: 30)),
                UIElementSnapshot(ref: "16", role: "checkbox", label: "Cup 2", box: NormalizedRect(x: 467, y: 550, width: 42, height: 76)),
                UIElementSnapshot(ref: "18", role: "checkbox", label: "Cup 3", box: NormalizedRect(x: 558, y: 550, width: 42, height: 76)),
            ]
        )
        let unverifiedSnap = TemporalEpistemicGate.TrackSnapshot(analysis: unverifiedAnalysis)
        let highConfSnap = TemporalEpistemicGate.TrackSnapshot(analysis: twoRoundAnalysis)
        let blocksCupRef = TemporalEpistemicGate.shouldBlockBlindClick(steps: [.click(ref: "16", x: nil, y: nil, button: .left, count: 1, modifiers: [])], snapshot: unverifiedSnap, uiContext: uUI)
        let blocksCupXY = TemporalEpistemicGate.shouldBlockBlindClick(steps: [.click(ref: nil, x: 488, y: 588, button: .left, count: 1, modifiers: [])], snapshot: unverifiedSnap, uiContext: uUI)
        let allowsBackBtn = !TemporalEpistemicGate.shouldBlockBlindClick(steps: [.click(ref: "14", x: nil, y: nil, button: .left, count: 1, modifiers: [])], snapshot: unverifiedSnap, uiContext: uUI)
        let allowsObserve = !TemporalEpistemicGate.shouldBlockBlindClick(steps: [.observe(roi: uROI, anchors: [], minObserveMs: 4200, settleMs: 1050, maxWaitMs: 18_000)], snapshot: unverifiedSnap, uiContext: uUI)
        let autoRearmOnContinuous = TemporalEpistemicGate.shouldAutoRearmAfterClick(steps: [.click(ref: "18", x: nil, y: nil, button: .left, count: 1, modifiers: [])], status: .acting, continuousWatchRequested: true, snapshot: highConfSnap, uiContext: uUI) != nil
        let noRearmOnSingleRound = TemporalEpistemicGate.shouldAutoRearmAfterClick(steps: [.click(ref: "18", x: nil, y: nil, button: .left, count: 1, modifiers: [])], status: .acting, continuousWatchRequested: false, snapshot: highConfSnap, uiContext: uUI) == nil
        let noRearmOnCompleted = TemporalEpistemicGate.shouldAutoRearmAfterClick(steps: [.click(ref: "18", x: nil, y: nil, button: .left, count: 1, modifiers: [])], status: .completed, continuousWatchRequested: true, snapshot: highConfSnap, uiContext: uUI) == nil
        let fastEffortOK = PlannerRequest.effectiveEffortForTurn(configured: .none, historyTurnCount: 4, isFastStructuredContinuation: true) == .none
            && PlannerRequest.effectiveEffortForTurn(configured: .none, historyTurnCount: 4, isFastStructuredContinuation: false) == .low

        check(
            "[FROZEN-U] Optical-flow lateral phase separation rejects vertical-only fast-return, exits on late scene cut, isolates Round-2 reveal in continuous buffer, gates unverified blind clicks, auto-rearms only when continuous watch is requested (single-round stops after 1 win/loss), and keeps fast continuation effort=.none",
            vertLateralCount < 6
                && !vertFastReturn.shouldFinish
                && cutDecision.shouldFinish
                && cutDecision.exitBySceneCut
                && r2LatCount >= 18
                && twoRoundAnalysis.hasSustainedLateralMotion
                && twoRoundAnalysis.tracks.count == 3
                && twoRoundAnalysis.hasHighConfidenceRevealWinner
                && r2Winner?.id == "T1"
                && r2Winner.map { abs($0.finalCenter.x - 578) <= 22 } == true
                && twoRoundAnalysis.tracks.allSatisfy(\.cycleConsistent)
                && blocksCupRef
                && blocksCupXY
                && allowsBackBtn
                && allowsObserve
                && autoRearmOnContinuous
                && noRearmOnSingleRound
                && noRearmOnCompleted
                && fastEffortOK
        )

        // [FROZEN-V] Live 172522 / 172401 gem-shifted pre-shuffle seed + matching-color teal header decoy regression:
        // Hovering striped cups (`y=127`) sit above a bright cyan gem (`y=152`) under T1 (`x=177`) with a matching-color teal pill header (`y=82` = `325` norm)!
        // `forwardTracks` MUST snap onto the clean `settledFrame` cup template via `±18px` local refinement (NEVER extract a poisoned half-gem template
        // that jumps onto the teal header), keep every waypoint strictly inside the tray (`y >= 100 && y <= 190`), and achieve 100% cycle consistency!
        var decoyFrames: [TemporalFrameSample] = []
        for f in 0..<112 {
            var buf = [UInt8](repeating: 255, count: simW * simH * 4)
            var p = 0
            while p < buf.count { buf[p] = 95; buf[p + 1] = 50; buf[p + 2] = 115; p += 4 }
            // Matching cyan-teal header pill right above T1 column at `y = 82` (`325` norm) + bottom orange-teal border!
            for py in 76...89 {
                for px in 160...210 {
                    let off = (py * simW + px) * 4
                    buf[off] = 205; buf[off + 1] = 185; buf[off + 2] = 75
                }
            }
            for py in 204...214 {
                for px in 140...290 {
                    let off = (py * simW + px) * 4
                    buf[off] = 60; buf[off + 1] = 130; buf[off + 2] = 215
                }
            }
            let xs: [Int]
            let ys: [Int]
            if f < 30 {
                xs = [177, 218, 259]; ys = [127, 127, 127]
            } else if f < 40 {
                let t = Double(f - 30) / 9.0
                let cy = 127 + Int((t * 25.0).rounded())
                xs = [177, 218, 259]; ys = [cy, cy, cy]
            } else if f < 78 {
                let t = Double(f - 40) / 37.0
                let s = t * t * (3.0 - 2.0 * t)
                xs = [177 + Int((41.0 * s).rounded()), 218 - Int((41.0 * s).rounded()), 259]
                ys = [152 - Int((22.0 * sin(t * .pi)).rounded()), 152 + Int((22.0 * sin(t * .pi)).rounded()), 152]
            } else {
                xs = [218, 177, 259]; ys = [152, 152, 152]
            }
            // Exposed cyan gem touching directly below T1 during hover (`f=0..33`) to pull `preBlob` centroid downward!
            if f <= 33 {
                for dy in -12...4 {
                    for dx in -6...6 {
                        let off = ((152 + dy) * simW + (177 + dx)) * 4
                        buf[off] = 225; buf[off + 1] = 205; buf[off + 2] = 50
                    }
                }
            }
            for i in 0..<3 {
                let cx = xs[i], cy = ys[i]
                for dy in -10...10 {
                    for dx in -9...9 {
                        let off = ((cy + dy) * simW + (cx + dx)) * 4
                        if dy == 4 {
                            buf[off] = 250; buf[off + 1] = 250; buf[off + 2] = 250
                        } else {
                            buf[off] = 45; buf[off + 1] = 130; buf[off + 2] = 240
                        }
                    }
                }
            }
            decoyFrames.append(TemporalFrameSample(seq: UInt64(11_000 + f), elapsedMs: f * 33, width: simW, height: simH, bgra: buf, signature: dummySig)!)
        }
        let decoyAnalysis = TemporalObjectTracker.analyze(
            frames: decoyFrames,
            roi: NormalizedRect(x: 240, y: 260, width: 520, height: 600),
            explicitAnchors: [],
            settledCleanly: true
        )
        let decoyWin = decoyAnalysis.tracks.first(where: \.hadPreMotionRevealActivity)
        let noHeaderSpike = decoyAnalysis.tracks.allSatisfy { tr in
            tr.waypoints.allSatisfy { $0.y >= 400 && $0.y <= 760 }
        }
        check(
            "[FROZEN-V] Clean resting template refinement prevents cyan-gem-poisoned forward track from jumping to matching teal header (172522/172401 regression) and keeps 100% cycle consistency",
            decoyAnalysis.tracks.count == 3
                && decoyAnalysis.hasHighConfidenceRevealWinner
                && decoyWin?.id == "T1"
                && decoyWin.map { abs($0.finalCenter.x - 488) <= 22 } == true
                && decoyAnalysis.tracks.allSatisfy(\.cycleConsistent)
                && noHeaderSpike
        )

        // [FROZEN-W] Live 173359 Round-2 stale-ID hijack regression:
        // When Round 2 locks `T1★ -> #18` (right cup `(488,588)` in `decoyAnalysis`) on an automated watch turn,
        // `TemporalEpistemicGate.shouldBlockBlindClick(..., isAutomatedWatchTurn: true)` MUST block clicking a non-`★` tracked cup
        // (e.g. stale Round-1 `T3 -> #16`!), while allowing the true `★` locked winner (`#18`)!
        let wUI = UIContextSnapshot(
            observationID: 200,
            frontmostApp: "Google Chrome",
            bundleID: "com.google.Chrome",
            pid: 1234,
            windowTitle: "Shell Game",
            windowBox: NormalizedRect(x: 150, y: 60, width: 700, height: 800),
            elements: [
                UIElementSnapshot(ref: "16", role: "checkbox", label: "Cup 1", box: NormalizedRect(x: 375, y: 550, width: 42, height: 76)),
                UIElementSnapshot(ref: "18", role: "checkbox", label: "Cup 2", box: NormalizedRect(x: 467, y: 550, width: 42, height: 76)),
                UIElementSnapshot(ref: "17", role: "checkbox", label: "Cup 3", box: NormalizedRect(x: 558, y: 550, width: 42, height: 76)),
            ]
        )
        let wSnap = TemporalEpistemicGate.TrackSnapshot(analysis: decoyAnalysis)
        let blocksStaleNonWinner = TemporalEpistemicGate.shouldBlockBlindClick(
            steps: [.click(ref: "16", x: nil, y: nil, button: .left, count: 1, modifiers: [])],
            snapshot: wSnap,
            uiContext: wUI,
            isAutomatedWatchTurn: true
        )
        let allowsTrueWinner = !TemporalEpistemicGate.shouldBlockBlindClick(
            steps: [.click(ref: "18", x: nil, y: nil, button: .left, count: 1, modifiers: [])],
            snapshot: wSnap,
            uiContext: wUI,
            isAutomatedWatchTurn: true
        )
        let userTurnUnrestricted = !TemporalEpistemicGate.shouldBlockBlindClick(
            steps: [.click(ref: "16", x: nil, y: nil, button: .left, count: 1, modifiers: [])],
            snapshot: wSnap,
            uiContext: wUI,
            isAutomatedWatchTurn: false
        )
        check(
            "[FROZEN-W] Automated watch turn blocks clicks onto non-★ tracked containers (prevents stale Round-1 T3★ hijacking Round-2 T1★ in 173359) while allowing true ★ winner and user-directed clicks",
            blocksStaleNonWinner && allowsTrueWinner && userTurnUnrestricted
        )

        // [FROZEN-X] Live 174228/174243 continuous-play false LOOP_GUARD regression:
        // When a `[click #20, observe]` batch witnesses a full dynamic cycle whose settled endpoints return to identical slot coords,
        // `resetLoopHistoryForNewObservedCycle()` MUST clear dead-action & repeat history so consecutive winning clicks on `#20` never trip `LOOP_GUARD`!
        var smLoop = TurnStateMachine()
        let xGoal = smLoop.commitGoal("一直帮我玩下去吧", isSpoken: true)
        _ = xGoal
        let xClick: [AgentStep] = [.click(ref: "20", x: nil, y: nil, button: .left, count: 1, modifiers: [])]
        let xSig = ["click:checkbox:cup 1"]
        _ = smLoop.recordExecutedBatch(steps: xClick, semanticSignatures: xSig, hadMaterialVisualChange: false, deadSummaries: ["点击 [checkbox] \"Cup 1\""])
        let blockedBeforeCycle = smLoop.evaluateLoopGuard(steps: xClick, semanticSignatures: xSig, isRepeatableNavigationOnly: false).shouldTrip
        smLoop.resetLoopHistoryForNewObservedCycle()
        let allowedAfterDynamicCycle = !smLoop.evaluateLoopGuard(steps: xClick, semanticSignatures: xSig, isRepeatableNavigationOnly: false).shouldTrip
            && smLoop.ledger.forbiddenDeadActions.isEmpty
        check(
            "[FROZEN-X] Dynamic observed cycle resets dead-action and repeat-loop memory so consecutive rounds landing on the same winning slot (#20 in 174228/174243) never trip LOOP_GUARD",
            blockedBeforeCycle && allowedAfterDynamicCycle
        )

    print("ALL \(passedCount) ARCHITECTURE CHECKS PASSED")
}

try await runChecks()
