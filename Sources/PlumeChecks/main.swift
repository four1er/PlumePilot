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
            "compact SoM summary formats #ID and unified 0..1000 normalized center without leaking password",
            summaryNorm.contains("coordSpace=0..1000x0..1000")
                && summaryNorm.contains("#1 [searchfield]")
                && summaryNorm.contains("center=(500,68)")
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
            "mixed-language short suffix utterance continuation stitches without swallowing stop commands",
            VoiceBoundary.shouldStitchContinuation(previous: "帮我打开 total=0。", continuation: "PY。", gapSeconds: 0.7) == "帮我打开 total=0 PY。"
                && VoiceBoundary.shouldStitchContinuation(previous: "打开", continuation: "终端并查看目录", gapSeconds: 0.9) == "打开终端并查看目录"
                && VoiceBoundary.shouldStitchContinuation(previous: "打开浏览器", continuation: "停一下", gapSeconds: 0.5) == nil
        )

        check(
            "instant stop voice commands recognized without false positives",
            VoiceBoundary.isImmediateStopCommand("停一下！")
                && VoiceBoundary.isImmediateStopCommand("Stop.")
                && !VoiceBoundary.isImmediateStopCommand("停在第二个标签页上")
        )
        check(
            "instant voice approval commands recognized accurately",
            VoiceBoundary.isImmediateConfirmCommand("确认执行")
                && VoiceBoundary.isImmediateConfirmCommand("Yes")
                && !VoiceBoundary.isImmediateConfirmCommand("确认一下今天星期几")
        )
        check(
            "pure vocal fillers ('啊', '呃', 'um') are filtered without blocking valid short commands ('停', '好')",
            VoiceBoundary.isNonInstructionalFiller("啊。")
                && VoiceBoundary.isNonInstructionalFiller("呃")
                && VoiceBoundary.isNonInstructionalFiller("Um...")
                && !VoiceBoundary.isNonInstructionalFiller("停")
                && !VoiceBoundary.isNonInstructionalFiller("好")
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

    print("ALL \(passedCount) ARCHITECTURE CHECKS PASSED")
}

try await runChecks()
