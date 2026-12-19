import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import PlumeCore

/// Main-Screen Co-Pilot Actuator (Decision #1 + Decision #2 Scheme A):
/// - Drives pointer, clicks, hovers, drags, smooth pixel scrolling, Unicode typing, hotkeys, and app/URL opening.
/// - Every coordinate is strictly clamped inside `CGMainDisplayID()`.
/// - Every synthetic `CGEvent` carries `SkydiveSyntheticEventTag` so `InputArbiter` never self-triggers.
/// - Opening/activating an app (`openApp`) relocates ONLY that app's active window onto the Primary Display if it opened on a secondary screen.
actor DesktopActuator {
    private let axInspector: AXInspector
    private let showPointerCallback: @MainActor @Sendable (CGPoint, CaptureGeometry, Bool) -> Void
    private let defocusHUDCallback: @MainActor @Sendable () -> Void
    private let notifySyntheticPointer: @Sendable (CGPoint) -> Void

    init(
        axInspector: AXInspector,
        showPointer: @escaping @MainActor @Sendable (CGPoint, CaptureGeometry, Bool) -> Void,
        defocusHUD: @escaping @MainActor @Sendable () -> Void = {},
        notifySyntheticPointer: @escaping @Sendable (CGPoint) -> Void = { _ in }
    ) {
        self.axInspector = axInspector
        self.showPointerCallback = showPointer
        self.defocusHUDCallback = defocusHUD
        self.notifySyntheticPointer = notifySyntheticPointer
    }

    /// Dynamic pre-flight check for coordinate-based actions that didn't carry a static `#ref`
    /// (catches password fields or high-stakes buttons discovered via live spatial hit-testing).
    func dynamicSafetyRecheck(
        for step: AgentStep,
        geometry: CaptureGeometry,
        mode: ExecutionMode
    ) async -> SafetyPolicy.Decision {
        if mode == .guideOnly {
            return .deny(reason: "当前为「仅视觉引导」模式，不执行实际键鼠操作。")
        }
        switch step {
        case .click(let ref, let x, let y, _, _, _) where ref == nil && x != nil && y != nil:
            let pt = geometry.toQuartz(NormalizedPoint(x: x!, y: y!))
            if let hit = await axInspector.inspectHit(at: pt) {
                if hit.secure {
                    return .confirm(reason: "目标位置是密码安全输入框")
                }
                if !hit.label.isEmpty {
                    let normPt = geometry.toNormalized(pt) ?? NormalizedPoint(x: 500, y: 500)
                    let syntheticEl = UIElementSnapshot(
                        ref: "hit",
                        role: hit.role,
                        label: hit.label,
                        box: NormalizedRect(x: normPt.x, y: normPt.y, width: 20, height: 20),
                        secure: hit.secure,
                        pressable: true
                    )
                    let syntheticCtx = UIContextSnapshot(
                        observationID: 0,
                        frontmostApp: "",
                        pid: 0,
                        elements: [syntheticEl]
                    )
                    let checkStep = AgentStep.click(ref: "hit", x: x, y: y, button: .left, count: 1, modifiers: [])
                    return SafetyPolicy.evaluate(step: checkStep, context: syntheticCtx, mode: mode)
                }
            }
        default:
            break
        }
        return .allow
    }

    func execute(
        _ step: AgentStep,
        ticket: ActionGate.Ticket,
        gate: ActionGate,
        geometry: CaptureGeometry,
        uiContext: UIContextSnapshot?
    ) async throws -> (receipt: String, actuatedPoint: NormalizedPoint?) {
        guard await gate.awaitReady(ticket) else {
            throw CancellationError()
        }
        guard CGMainDisplayID() == geometry.displayID else {
            throw PlumeError("主显示器配置已变化，已中止当前操作。")
        }

        switch step {
        case .wait(let ms):
            let slices = max(1, ms / 60)
            for _ in 0..<slices {
                guard await gate.awaitReady(ticket) else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(60))
            }
            return ("等待 \(ms)ms 完成", nil)

        case .openApp(let name):
            let res = try await performOpenApp(name: name, ticket: ticket, gate: gate, geometry: geometry)
            return (res, nil)

        case .openURL(let rawURL):
            let res = try await performOpenURL(rawURL: rawURL, ticket: ticket, gate: gate, geometry: geometry)
            return (res, nil)

        case .move(let ref, let x, let y):
            try requireAccessibility()
            let target = try await resolvePoint(
                ref: ref, x: x, y: y,
                geometry: geometry, uiContext: uiContext
            )
            try await smoothGlidePointer(to: target, geometry: geometry, ticket: ticket, gate: gate)
            Stage.record(.stepExecuted)
            return ("已移动指针至 (\(Int(target.x)), \(Int(target.y)))", geometry.toNormalized(target))

        case .click(let ref, let x, let y, let button, let count, let modifiers):
            try requireAccessibility()
            // Resolve exact live zero-offset AX control center (or Vision #ID center / 0..1000 fallback coordinate)
            let target = try await resolvePoint(
                ref: ref, x: x, y: y,
                geometry: geometry, uiContext: uiContext
            )
            await activateExternalAppAtPointIfNeeded(target, geometry: geometry)
            try await smoothGlidePointer(to: target, geometry: geometry, ticket: ticket, gate: gate)
            guard gate.admitStep(ticket, condition: !Task.isCancelled) else {
                throw CancellationError()
            }
            let cb = showPointerCallback
            await MainActor.run { cb(target, geometry, true) }

            // Use AXPress ONLY for native popup `menuitem` items; for all standard buttons/links/tabs/rows/custom views,
            // dispatch a real hardware-level CGEvent mouse click at the live AX center so custom NSButton/Electron/Web
            // subclasses with no-op `accessibilityPerformPress` stubs NEVER silently swallow clicks!
            let isMenuItemRef = ref.flatMap { uiContext?.element(forRef: $0)?.role == "menuitem" } ?? false
            if let ref, isMenuItemRef, button == .left, count == 1, modifiers.isEmpty,
                let nativeResult = await axInspector.performNativePressIfSupported(forRef: ref, geometry: geometry),
                nativeResult.pressed
            {
                Stage.record(.stepExecuted)
                try? await Task.sleep(for: .milliseconds(60))
                return ("\(step.summary) 已精准触发", geometry.toNormalized(target))
            }

            try postClick(at: target, button: button, count: count, modifiers: modifiers)
            Stage.record(.stepExecuted)
            try? await Task.sleep(for: .milliseconds(60))
            return ("\(step.summary) 已执行", geometry.toNormalized(target))

        case .drag(let fromX, let fromY, let toX, let toY):
            try requireAccessibility()
            let startPt = geometry.toQuartz(NormalizedPoint(x: fromX, y: fromY))
            let endPt = geometry.toQuartz(NormalizedPoint(x: toX, y: toY))
            await activateExternalAppAtPointIfNeeded(startPt, geometry: geometry)
            try await smoothGlidePointer(to: startPt, geometry: geometry, ticket: ticket, gate: gate)
            guard gate.admitStep(ticket, condition: !Task.isCancelled) else {
                throw CancellationError()
            }
            try await performDrag(from: startPt, to: endPt, geometry: geometry, ticket: ticket, gate: gate)
            Stage.record(.stepExecuted)
            return ("已完成拖拽", geometry.toNormalized(endPt))

        case .scroll(let ref, let x, let y, let deltaX, let deltaY):
            try requireAccessibility()
            let target: CGPoint
            if ref != nil || (x != nil && y != nil) {
                target = try await resolvePoint(
                    ref: ref, x: x, y: y,
                    geometry: geometry, uiContext: uiContext
                )
            } else {
                target = CGPoint(x: geometry.quartzWorkArea.midX, y: geometry.quartzWorkArea.midY)
            }
            await activateExternalAppAtPointIfNeeded(target, geometry: geometry)
            try await smoothGlidePointer(to: target, geometry: geometry, ticket: ticket, gate: gate)
            guard gate.admitStep(ticket, condition: !Task.isCancelled) else {
                throw CancellationError()
            }
            try await performSmoothScroll(at: target, deltaX: deltaX, deltaY: deltaY, ticket: ticket, gate: gate)
            Stage.record(.stepExecuted)
            return ("\(step.summary) 已执行", geometry.toNormalized(target))

        case .type(let text, let ref, let x, let y, let clearFirst, let submit):
            try requireAccessibility()
            var typedTargetNorm: NormalizedPoint?
            if ref != nil || (x != nil && y != nil) {
                let target = try await resolvePoint(
                    ref: ref, x: x, y: y,
                    geometry: geometry, uiContext: uiContext
                )
                typedTargetNorm = geometry.toNormalized(target)
                await activateExternalAppAtPointIfNeeded(target, geometry: geometry)
                try await smoothGlidePointer(to: target, geometry: geometry, ticket: ticket, gate: gate)
                guard gate.admitStep(ticket, condition: !Task.isCancelled) else { throw CancellationError() }
                if let ref {
                    _ = await axInspector.performNativePressIfSupported(forRef: ref, geometry: geometry)
                }
                let cb = showPointerCallback
                await MainActor.run { cb(target, geometry, true) }
                try postClick(at: target, button: .left, count: 1, modifiers: [])
                try await Task.sleep(for: .milliseconds(90))
            } else {
                await ensureExternalTargetAppActiveIfNeeded(geometry: geometry)
            }
            // Re-verify we did not land inside a password field!
            if let hit = await axInspector.inspectHit(at: currentMouseQuartzLocation(in: geometry)), hit.secure {
                throw PlumeError("目标为密码安全输入框，已停止自动输入，请亲自输入密码。")
            }
            guard gate.admitStep(ticket, condition: !Task.isCancelled) else { throw CancellationError() }
            if clearFirst {
                try postKey(key: "a", modifiers: [.command])
                try await Task.sleep(for: .milliseconds(35))
                try postKey(key: "delete", modifiers: [])
                try await Task.sleep(for: .milliseconds(35))
            }
            try await pasteTextPreservingClipboard(text, ticket: ticket, gate: gate)
            if submit {
                guard await gate.awaitReady(ticket), gate.admitStep(ticket) else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(45))
                try postKey(key: "return", modifiers: [])
            }
            Stage.record(.stepExecuted)
            return ("\(step.summary) 已完成", typedTargetNorm)

        case .hotkey(let key, let modifiers):
            try requireAccessibility()
            await ensureExternalTargetAppActiveIfNeeded(geometry: geometry)
            guard gate.admitStep(ticket, condition: !Task.isCancelled) else {
                throw CancellationError()
            }
            try postKey(key: key, modifiers: modifiers)
            Stage.record(.stepExecuted)
            try? await Task.sleep(for: .milliseconds(50))
            return ("\(step.summary) 已触发", nil)
        }
    }

    // MARK: - App Launch & Secondary-Monitor Window Relocation (Decision #1)

    private func performOpenApp(
        name: String,
        ticket: ActionGate.Ticket,
        gate: ActionGate,
        geometry: CaptureGeometry
    ) async throws -> String {
        guard let appURL = Self.resolveInstalledApp(named: name) else {
            throw PlumeError("未在系统中找到本地应用「\(name)」（若这是网站、在线工具或网页小游戏，请改用 open_url 打开对应网址或搜索页）。")
        }
        guard gate.admitStep(ticket, condition: !Task.isCancelled) else {
            throw CancellationError()
        }
        let defocus = defocusHUDCallback
        let targetBundleID = Bundle(url: appURL)?.bundleIdentifier
        await MainActor.run {
            defocus()
            if let targetBundleID {
                NSApp.yieldActivation(toApplicationWithBundleIdentifier: targetBundleID)
            }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let runningApp = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
        await axInspector.recordExternalFrontApp(pid: runningApp.processIdentifier)
        await yieldAndActivate(runningApp)
        try? await Task.sleep(for: .milliseconds(180))

        // Decision #1: If the explicitly requested app's active window opened on a secondary monitor,
        // move and resize ONLY that active window into the Primary Display's visible work area.
        let relocated = await axInspector.relocateActiveWindowToPrimaryIfNeeded(
            pid: runningApp.processIdentifier,
            geometry: geometry
        )
        Stage.record(.stepExecuted)
        let displayName = runningApp.localizedName ?? appURL.deletingPathExtension().lastPathComponent
        return relocated
            ? "已打开「\(displayName)」并将活动窗口归位至主屏"
            : "已在主屏激活「\(displayName)」"
    }

    private func performOpenURL(
        rawURL: String,
        ticket: ActionGate.Ticket,
        gate: ActionGate,
        geometry: CaptureGeometry
    ) async throws -> String {
        guard let url = URL(string: rawURL) else {
            throw PlumeError("URL 格式无效。")
        }
        guard gate.admitStep(ticket, condition: !Task.isCancelled) else {
            throw CancellationError()
        }
        let defocus = defocusHUDCallback
        var relocated = false

        if let browserURL = NSWorkspace.shared.urlForApplication(toOpen: url) {
            let browserBundleID = Bundle(url: browserURL)?.bundleIdentifier
            await MainActor.run {
                defocus()
                if let browserBundleID {
                    NSApp.yieldActivation(toApplicationWithBundleIdentifier: browserBundleID)
                }
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            let runningBrowser = try await NSWorkspace.shared.open([url], withApplicationAt: browserURL, configuration: config)
            await axInspector.recordExternalFrontApp(pid: runningBrowser.processIdentifier)
            await yieldAndActivate(runningBrowser)
            try? await Task.sleep(for: .milliseconds(240))
            relocated = await axInspector.relocateActiveWindowToPrimaryIfNeeded(
                pid: runningBrowser.processIdentifier,
                geometry: geometry
            )
        } else {
            await MainActor.run {
                defocus()
                _ = NSWorkspace.shared.open(url)
            }
            try? await Task.sleep(for: .milliseconds(260))
            if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
                await axInspector.recordExternalFrontApp(pid: front.processIdentifier)
                relocated = await axInspector.relocateActiveWindowToPrimaryIfNeeded(
                    pid: front.processIdentifier,
                    geometry: geometry
                )
            }
        }

        Stage.record(.stepExecuted)
        return relocated
            ? "已在主屏打开链接 \(rawURL.prefix(50))（浏览器窗口已从副屏归位主屏）"
            : "已打开链接 \(rawURL.prefix(50))"
    }

    static func resolveInstalledApp(named query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("..") else { return nil }

        let aliases: [String: String] = [
            "浏览器": "com.apple.Safari",
            "safari": "com.apple.Safari",
            "chrome": "com.google.Chrome",
            "谷歌浏览器": "com.google.Chrome",
            "访达": "com.apple.finder",
            "finder": "com.apple.finder",
            "终端": "com.apple.Terminal",
            "terminal": "com.apple.Terminal",
            "备忘录": "com.apple.Notes",
            "notes": "com.apple.Notes",
            "设置": "com.apple.systempreferences",
            "系统设置": "com.apple.systempreferences",
            "system settings": "com.apple.systempreferences",
            "计算器": "com.apple.calculator",
            "calculator": "com.apple.calculator",
            "日历": "com.apple.iCal",
            "calendar": "com.apple.iCal",
            "微信": "com.tencent.xinWeChat",
            "wechat": "com.tencent.xinWeChat",
            "vscode": "com.microsoft.VSCode",
            "visual studio code": "com.microsoft.VSCode",
        ]

        if let mappedBundleID = aliases[trimmed.lowercased()],
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: mappedBundleID)
        {
            return url
        }

        if trimmed.contains("."),
            let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed)
        {
            return byBundle
        }

        let stripped = (trimmed as NSString).pathExtension.lowercased() == "app"
            ? (trimmed as NSString).deletingPathExtension
            : trimmed

        let fm = FileManager.default
        let searchRoots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/Applications/Utilities",
            "/System/Library/CoreServices",
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
        ]

        var exactMatches: [URL] = []
        var partialMatches: [URL] = []

        for root in searchRoots {
            guard let items = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in items where url.pathExtension.lowercased() == "app" {
                guard let bundle = Bundle(url: url),
                    bundle.bundleIdentifier != Bundle.main.bundleIdentifier
                else { continue }
                let candidates = [
                    url.deletingPathExtension().lastPathComponent,
                    bundle.bundleIdentifier,
                    bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                    bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
                ].compactMap { $0 }

                if candidates.contains(where: { $0.localizedCaseInsensitiveCompare(stripped) == .orderedSame }) {
                    exactMatches.append(url.resolvingSymlinksInPath())
                } else if candidates.contains(where: { $0.localizedCaseInsensitiveContains(stripped) }) {
                    partialMatches.append(url.resolvingSymlinksInPath())
                }
            }
        }
        return exactMatches.first ?? partialMatches.first
    }

    // MARK: - Target Resolution & Tagged CGEvent Synthesis

    private func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw PlumeError("尚未授予「辅助功能」权限，请在设置中开启后再执行桌面操作。")
        }
    }

    private func yieldAndActivate(_ targetApp: NSRunningApplication) async {
        guard targetApp.processIdentifier != getpid() else { return }
        let defocus = defocusHUDCallback
        await MainActor.run {
            defocus()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
                NSApp.yieldActivation(to: targetApp)
            }
            _ = targetApp.activate()
        }
    }

    /// Ensures the external window on the Primary Display at `quartzPoint` holds active focus
    /// whenever focus is currently on PlumePilot's HUD OR on a secondary-monitor application
    /// (critical for `scroll`, which unlike `leftMouseDown` does not auto-activate unfocused custom scroll views!).
    private func activateExternalAppAtPointIfNeeded(_ quartzPoint: CGPoint, geometry: CaptureGeometry) async {
        let defocus = defocusHUDCallback
        let frontPID = await MainActor.run {
            defocus()
            return NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        if let targetApp = await axInspector.resolveExternalApp(at: quartzPoint, geometry: geometry),
            targetApp.processIdentifier != getpid()
        {
            if frontPID != targetApp.processIdentifier {
                await yieldAndActivate(targetApp)
                try? await Task.sleep(for: .milliseconds(65))
            }
        } else if frontPID == getpid(),
            let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        {
            await yieldAndActivate(finder)
            try? await Task.sleep(for: .milliseconds(45))
        }
    }

    private func ensureExternalTargetAppActiveIfNeeded(geometry: CaptureGeometry) async {
        let defocus = defocusHUDCallback
        let frontPID = await MainActor.run {
            defocus()
            return NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        if let targetApp = await axInspector.resolveTargetApp(geometry: geometry),
            targetApp.processIdentifier != getpid()
        {
            if frontPID != targetApp.processIdentifier {
                await yieldAndActivate(targetApp)
                try? await Task.sleep(for: .milliseconds(75))
            }
        } else if frontPID == getpid(),
            let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        {
            await yieldAndActivate(finder)
            try? await Task.sleep(for: .milliseconds(45))
        }
    }

    private func resolvePoint(
        ref: String?,
        x: Int?,
        y: Int?,
        geometry: CaptureGeometry,
        uiContext: UIContextSnapshot?
    ) async throws -> CGPoint {
        if let ref {
            if let resolved = await axInspector.resolveCenter(forRef: ref, geometry: geometry) {
                return clampToPrimary(resolved.point, geometry: geometry)
            }
            if let el = uiContext?.element(forRef: ref) {
                return clampToPrimary(geometry.toQuartz(el.box.center), geometry: geometry)
            }
        }
        if let x, let y {
            return geometry.toQuartz(NormalizedPoint(x: x, y: y))
        }
        throw PlumeError("目标控件 #\(ref ?? "?") 已不在主屏当前视图中，请重新观察后再操作。")
    }

    private func clampToPrimary(_ point: CGPoint, geometry: CaptureGeometry) -> CGPoint {
        let safe = geometry.quartzFrame.insetBy(dx: 1, dy: 1)
        return CGPoint(
            x: min(safe.maxX, max(safe.minX, point.x)),
            y: min(safe.maxY, max(safe.minY, point.y))
        )
    }

    private func currentMouseQuartzLocation(in geometry: CaptureGeometry) -> CGPoint {
        if let ev = CGEvent(source: nil) {
            return clampToPrimary(ev.location, geometry: geometry)
        }
        return CGPoint(x: geometry.quartzFrame.midX, y: geometry.quartzFrame.midY)
    }

    private func makeTaggedEventSource() -> CGEventSource? {
        let src = CGEventSource(stateID: .hidSystemState)
        src?.userData = SkydiveSyntheticEventTag
        return src
    }

    private func stampAndPost(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: SkydiveSyntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    private func smoothGlidePointer(
        to destination: CGPoint,
        geometry: CaptureGeometry,
        ticket: ActionGate.Ticket,
        gate: ActionGate
    ) async throws {
        let clampedDest = clampToPrimary(destination, geometry: geometry)
        let start = currentMouseQuartzLocation(in: geometry)
        let dist = hypot(clampedDest.x - start.x, clampedDest.y - start.y)
        let steps = min(8, max(1, Int(dist / 90.0)))
        let src = makeTaggedEventSource()
        let cb = showPointerCallback

        for i in 1...steps {
            guard await gate.awaitReady(ticket) else { throw CancellationError() }
            let t = CGFloat(i) / CGFloat(steps)
            let eased = 1.0 - pow(1.0 - t, 2.0)
            let pt = clampToPrimary(
                CGPoint(
                    x: start.x + (clampedDest.x - start.x) * eased,
                    y: start.y + (clampedDest.y - start.y) * eased
                ),
                geometry: geometry
            )
            if let moveEvent = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                notifySyntheticPointer(pt)
                stampAndPost(moveEvent)
            }
            if i == steps {
                await MainActor.run { cb(pt, geometry, false) }
            }
            if steps > 1 {
                try await Task.sleep(for: .milliseconds(7))
            }
        }
    }

    private func postClick(
        at point: CGPoint,
        button: MouseButton,
        count: Int,
        modifiers: [KeyModifier]
    ) throws {
        let src = makeTaggedEventSource()
        let cgButton: CGMouseButton
        let downType: CGEventType
        let upType: CGEventType

        switch button {
        case .left:
            cgButton = .left
            downType = .leftMouseDown
            upType = .leftMouseUp
        case .right:
            cgButton = .right
            downType = .rightMouseDown
            upType = .rightMouseUp
        case .middle:
            cgButton = .center
            downType = .otherMouseDown
            upType = .otherMouseUp
        }

        let flags = Self.cgFlags(from: modifiers)
        for clickIndex in 1...max(1, count) {
            guard let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
                let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton)
            else {
                throw PlumeError("无法创建合成鼠标点击事件。")
            }
            down.flags = flags
            up.flags = flags
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            notifySyntheticPointer(point)
            stampAndPost(down)
            usleep(18_000)
            notifySyntheticPointer(point)
            stampAndPost(up)
            if clickIndex < count {
                usleep(32_000)
            }
        }
    }

    private func performDrag(
        from start: CGPoint,
        to end: CGPoint,
        geometry: CaptureGeometry,
        ticket: ActionGate.Ticket,
        gate: ActionGate
    ) async throws {
        let src = makeTaggedEventSource()
        guard let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) else {
            throw PlumeError("无法创建拖拽事件。")
        }
        notifySyntheticPointer(start)
        stampAndPost(down)
        try await Task.sleep(for: .milliseconds(35))

        let segments = 12
        let cb = showPointerCallback
        for i in 1...segments {
            guard gate.isValid(ticket), !Task.isCancelled else {
                let loc = currentMouseQuartzLocation(in: geometry)
                if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: loc, mouseButton: .left) {
                    notifySyntheticPointer(loc)
                    stampAndPost(up)
                }
                throw CancellationError()
            }
            let t = CGFloat(i) / CGFloat(segments)
            let pt = clampToPrimary(
                CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t),
                geometry: geometry
            )
            if let drag = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                notifySyntheticPointer(pt)
                stampAndPost(drag)
            }
            if i == segments {
                await MainActor.run { cb(pt, geometry, false) }
            }
            try await Task.sleep(for: .milliseconds(14))
        }

        if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            notifySyntheticPointer(end)
            stampAndPost(up)
        }
    }

    private func performSmoothScroll(
        at point: CGPoint,
        deltaX: Int,
        deltaY: Int,
        ticket: ActionGate.Ticket,
        gate: ActionGate
    ) async throws {
        // Brief hover settle after smoothGlidePointer's final mouseMoved so NSScrollView/WKWebView hit-testing locks onto the hovered container
        try await Task.sleep(for: .milliseconds(24))

        let src = makeTaggedEventSource()
        // Positive deltaY in model coordinates ("direction: down") corresponds to negative wheel1 in macOS scroll events
        let totalWheelY = -Int32(deltaY)
        let totalWheelX = -Int32(deltaX)
        let dominant = max(abs(totalWheelY), abs(totalWheelX))
        let ticks: Int32 = min(6, max(2, dominant / 24))
        let stepY = totalWheelY / ticks
        let stepX = totalWheelX / ticks

        for i in 0..<ticks {
            guard gate.isValid(ticket), !Task.isCancelled else { throw CancellationError() }
            let wy = (i == ticks - 1) ? (totalWheelY - stepY * (ticks - 1)) : stepY
            let wx = (i == ticks - 1) ? (totalWheelX - stepX * (ticks - 1)) : stepX
            if let scroll = CGEvent(
                scrollWheelEvent2Source: src,
                units: .pixel,
                wheelCount: 2,
                wheel1: wy,
                wheel2: wx,
                wheel3: 0
            ) {
                // Full trackpad gesture phase lifecycle (`1 = kCGScrollPhaseBegan`, `2 = kCGScrollPhaseChanged`)
                // plus both smooth pixel deltas (AppKit/WebKit/Electron) and non-zero line deltas (Qt/DirectUI/SDL)
                let phase: Int64 = (i == 0) ? 1 : 2
                let lineY: Int64 = wy > 0 ? max(1, Int64(wy / 10)) : (wy < 0 ? min(-1, Int64(wy / 10)) : 0)
                let lineX: Int64 = wx > 0 ? max(1, Int64(wx / 10)) : (wx < 0 ? min(-1, Int64(wx / 10)) : 0)
                scroll.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                scroll.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: lineY)
                scroll.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: lineX)
                scroll.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(wy))
                scroll.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(wx))
                scroll.location = point
                stampAndPost(scroll)
            }
            try await Task.sleep(for: .milliseconds(16))
        }

        // Cleanly terminate trackpad scroll gesture (`4 = kCGScrollPhaseEnded`)
        if let endScroll = CGEvent(
            scrollWheelEvent2Source: src,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ) {
            endScroll.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4)
            endScroll.location = point
            stampAndPost(endScroll)
        }
    }

    /// Universal IME-agnostic text insertion via transactional system pasteboard (`⌘V`):
    /// 1. Snapshots all multi-type `NSPasteboardItem` payloads currently on the user's clipboard.
    /// 2. Writes `text` with standard `org.nspasteboard.TransientType` / `AutoGeneratedType` markers so clipboard managers ignore it.
    /// 3. Dispatches `⌘V` (bypasses CJK/Pinyin/dead-key IME pre-edit buffers across all native, web, Electron, and terminal apps).
    /// 4. Restores the user's exact prior clipboard items once the target app has consumed the paste.
    private func pasteTextPreservingClipboard(
        _ text: String,
        ticket: ActionGate.Ticket,
        gate: ActionGate
    ) async throws {
        guard await gate.awaitReady(ticket) else { throw CancellationError() }

        let savedSnapshotAndCount: (items: [[(String, Data)]], changeCount: Int) = await MainActor.run {
            let pb = NSPasteboard.general
            var snapshot: [[(String, Data)]] = []
            for item in pb.pasteboardItems ?? [] {
                var representations: [(String, Data)] = []
                for type in item.types {
                    if let data = item.data(forType: type) {
                        representations.append((type.rawValue, data))
                    }
                }
                if !representations.isEmpty {
                    snapshot.append(representations)
                }
            }

            pb.clearContents()
            let transientItem = NSPasteboardItem()
            transientItem.setString(text, forType: .string)
            transientItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            transientItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
            pb.writeObjects([transientItem])
            return (snapshot, pb.changeCount)
        }

        defer {
            let snapshotToRestore = savedSnapshotAndCount.items
            let expectedCount = savedSnapshotAndCount.changeCount
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                let pb = NSPasteboard.general
                guard pb.changeCount == expectedCount else { return }
                pb.clearContents()
                guard !snapshotToRestore.isEmpty else { return }
                let restoredObjects: [NSPasteboardItem] = snapshotToRestore.map { reps in
                    let item = NSPasteboardItem()
                    for (rawType, data) in reps {
                        item.setData(data, forType: NSPasteboard.PasteboardType(rawType))
                    }
                    return item
                }
                pb.writeObjects(restoredObjects)
            }
        }

        try await Task.sleep(for: .milliseconds(18))
        try postKey(key: "v", modifiers: [.command])
        try await Task.sleep(for: .milliseconds(75))
    }

    private func postKey(key: String, modifiers: [KeyModifier]) throws {
        guard let keyCode = Self.virtualKeyCode(for: key) else {
            throw PlumeError("不支持的按键名称：\(key)")
        }
        let src = makeTaggedEventSource()
        let flags = Self.cgFlags(from: modifiers)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        else {
            throw PlumeError("无法创建快捷键事件。")
        }
        down.flags = flags
        up.flags = flags
        stampAndPost(down)
        usleep(16_000)
        stampAndPost(up)
    }

    private static func cgFlags(from modifiers: [KeyModifier]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for m in modifiers {
            switch m {
            case .command: flags.insert(.maskCommand)
            case .shift: flags.insert(.maskShift)
            case .option: flags.insert(.maskAlternate)
            case .control: flags.insert(.maskControl)
            }
        }
        return flags
    }

    private static func virtualKeyCode(for raw: String) -> CGKeyCode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "return", "enter": return CGKeyCode(kVK_Return)
        case "tab": return CGKeyCode(kVK_Tab)
        case "space": return CGKeyCode(kVK_Space)
        case "delete", "backspace": return CGKeyCode(kVK_Delete)
        case "forwarddelete": return CGKeyCode(kVK_ForwardDelete)
        case "esc", "escape": return CGKeyCode(kVK_Escape)
        case "up", "arrowup": return CGKeyCode(kVK_UpArrow)
        case "down", "arrowdown": return CGKeyCode(kVK_DownArrow)
        case "left", "arrowleft": return CGKeyCode(kVK_LeftArrow)
        case "right", "arrowright": return CGKeyCode(kVK_RightArrow)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup": return CGKeyCode(kVK_PageUp)
        case "pagedown": return CGKeyCode(kVK_PageDown)
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
        case "-", "minus": return CGKeyCode(kVK_ANSI_Minus)
        case "=", "equal", "plus": return CGKeyCode(kVK_ANSI_Equal)
        case "[", "leftbracket": return CGKeyCode(kVK_ANSI_LeftBracket)
        case "]", "rightbracket": return CGKeyCode(kVK_ANSI_RightBracket)
        case "/", "slash": return CGKeyCode(kVK_ANSI_Slash)
        case ".", "period": return CGKeyCode(kVK_ANSI_Period)
        case ",", "comma": return CGKeyCode(kVK_ANSI_Comma)
        case "`", "grave": return CGKeyCode(kVK_ANSI_Grave)
        case "f1": return CGKeyCode(kVK_F1)
        case "f2": return CGKeyCode(kVK_F2)
        case "f3": return CGKeyCode(kVK_F3)
        case "f4": return CGKeyCode(kVK_F4)
        case "f5": return CGKeyCode(kVK_F5)
        default: return nil
        }
    }
}
