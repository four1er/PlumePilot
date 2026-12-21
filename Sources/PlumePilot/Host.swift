import AppKit
import Carbon.HIToolbox
import PlumeCore
import SwiftUI

/// Pure borderless floating HUD window with explicit `.accessory`-app click activation
/// so there is ZERO macOS titlebar or traffic-light chrome while preserving full SwiftUI TextField focus,
/// clipboard shortcuts (⌘C/⌘V/⌘A), and Chinese Pinyin IME candidate windows.
final class FloatingHUDWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !ignoresMouseEvents {
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            if !isKeyWindow {
                makeKey()
            }
        }
        super.sendEvent(event)
    }
}

private let carbonHotKeyHandler: EventHandlerUPP = { _, event, _ in
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard hotKeyID.signature == 0x504C_554D else { return OSStatus(eventNotHandledErr) }
    let id = hotKeyID.id
    Task { @MainActor in
        guard let delegate = NSApp.delegate as? AppHost else { return }
        if id == 1 {
            delegate.toggleHUD()
        } else {
            delegate.session.emergencyInterrupt(reason: "已通过全局快捷键 ⌃⌥ . 停止。")
        }
    }
    return noErr
}

@MainActor
final class AppHost: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let session = SessionController()
    let hudWindow = FloatingHUDWindow(
        contentRect: NSRect(x: 0, y: 0, width: 546, height: 210),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    private var debugWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var hasPositionedHUD = false
    private let runningSelfTest = CommandLine.arguments.contains("--self-test")

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStandardEditAndDebugMainMenu()
        configureHUDWindow()

        session.onHUDFrameProvider = { [weak self] in
            self?.currentHUDQuartzFrame() ?? .zero
        }
        session.onDefocusHUD = { [weak self] in
            self?.hudWindow.makeFirstResponder(nil)
        }
        session.onSetHUDClickThrough = { [weak self] passthrough in
            guard let self else { return }
            self.hudWindow.ignoresMouseEvents = passthrough
            self.hudWindow.alphaValue = passthrough ? 0.72 : 1.0
        }

        if runningSelfTest {
            hudWindow.alphaValue = 0
            hudWindow.orderFrontRegardless()
            Task { await runSelfTest() }
            return
        }

        registerSystemNotifications()
        setupMenuBarItem()
        registerGlobalHotKeys()

        if CommandLine.arguments.contains("--settings") {
            openSettings()
        } else {
            if CommandLine.arguments.contains("--debug") {
                openDebugPanel()
            }
            if !CommandLine.arguments.contains("--background") {
                showHUD()
            }
        }
    }

    /// Ensures `⌘C`, `⌘V`, `⌘X`, `⌘A`, `⌘Z`, and `⌘D` work natively inside all TextFields of an `.accessory` app.
    private func installStandardEditAndDebugMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "打开全链路调试面板", action: #selector(openDebugPanel), keyEquivalent: "d").target = self
        appMenu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 PlumePilot", action: #selector(quitApp), keyEquivalent: "q").target = self
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    private func configureHUDWindow() {
        hudWindow.isOpaque = false
        hudWindow.level = .floating
        hudWindow.isMovable = true
        // Keep false so clicking the TextField never gets hijacked by window background drag!
        hudWindow.isMovableByWindowBackground = false
        hudWindow.hidesOnDeactivate = false
        hudWindow.backgroundColor = .clear
        hudWindow.hasShadow = true
        hudWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hudWindow.isReleasedWhenClosed = false
        hudWindow.delegate = self

        let rootView = HUDPanelView(
            session: session,
            openDebug: { [weak self] in self?.openDebugPanel() },
            openSettings: { [weak self] in self?.openSettings() },
            hidePanel: { [weak self] in self?.closeAndHideHUD() },
            onSizeChange: { [weak self] size in
                Task { @MainActor in self?.resizeHUD(to: size) }
            }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hudWindow.contentView = hosting
        resizeHUD(to: hosting.fittingSize)
        positionHUDOnPrimaryScreen()
    }

    func windowDidMove(_ notification: Notification) {
        if (notification.object as? NSWindow) === hudWindow {
            clampHUDInsidePrimaryScreen()
            session.updateHUDQuartzFrame(currentHUDQuartzFrame())
        }
    }

    private func currentHUDQuartzFrame() -> CGRect {
        let primaryHeight = PrimaryScreen.quartzBounds.height
        let f = hudWindow.frame
        return CGRect(
            x: f.minX,
            y: primaryHeight - f.maxY,
            width: f.width,
            height: f.height
        )
    }

    private func clampHUDInsidePrimaryScreen() {
        guard let visible = PrimaryScreen.nsScreen?.visibleFrame else { return }
        var f = hudWindow.frame
        f.origin.x = min(visible.maxX - f.width - 8, max(visible.minX + 8, f.origin.x))
        f.origin.y = min(visible.maxY - f.height - 8, max(visible.minY + 8, f.origin.y))
        if f != hudWindow.frame {
            hudWindow.setFrame(f, display: true)
        }
    }

    func resizeHUD(to size: CGSize) {
        let targetW = ceil(max(320, size.width))
        let targetH = ceil(max(36, size.height))
        guard abs(hudWindow.frame.width - targetW) > 0.5 || abs(hudWindow.frame.height - targetH) > 0.5 else {
            return
        }
        var frame = hudWindow.frame
        let anchorMidX = frame.midX
        let anchorTopY = frame.maxY
        frame.size = CGSize(width: targetW, height: targetH)
        frame.origin.x = round(anchorMidX - targetW / 2)
        frame.origin.y = anchorTopY - targetH
        hudWindow.setFrame(frame, display: true)
        clampHUDInsidePrimaryScreen()
        session.updateHUDQuartzFrame(currentHUDQuartzFrame())
    }

    func positionHUDOnPrimaryScreen() {
        guard let visible = PrimaryScreen.nsScreen?.visibleFrame else { return }
        hudWindow.setFrameTopLeftPoint(
            NSPoint(x: round(visible.midX - hudWindow.frame.width / 2), y: visible.maxY - 12)
        )
        hasPositionedHUD = true
        session.updateHUDQuartzFrame(currentHUDQuartzFrame())
    }

    func showHUD() {
        if !hasPositionedHUD {
            positionHUDOnPrimaryScreen()
        } else {
            clampHUDInsidePrimaryScreen()
        }
        NSApp.activate(ignoringOtherApps: true)
        hudWindow.makeKeyAndOrderFront(nil)
        session.focusTrigger += 1
    }

    func closeAndHideHUD() {
        session.stopSession(reason: "已关闭会话 · 麦克风与主屏观察均已停止。")
        hudWindow.orderOut(nil)
    }

    @objc func toggleHUD() {
        if hudWindow.isVisible && session.isSessionActive && !session.isHUDTextExpanded {
            // Pressing ⌃⌥ Space while in compact capsule mode pops open the text input drawer!
            session.isHUDTextExpanded = true
            showHUD()
        } else if hudWindow.isVisible && hudWindow.isKeyWindow {
            if session.isSessionActive {
                session.isHUDTextExpanded = false
                hudWindow.makeFirstResponder(nil)
            } else {
                hudWindow.orderOut(nil)
            }
        } else {
            showHUD()
        }
    }

    @objc func emergencyStopFromMenu() {
        session.emergencyInterrupt(reason: "已从菜单栏停止当前操作。")
    }

    @objc func quitApp() {
        session.stopSession()
        NSApp.terminate(nil)
    }

    // MARK: - Non-Intrusive Multi-Monitor Live Debug Panel

    @objc func openDebugPanel() {
        if let existing = debugWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "PlumePilot · 全链路耗时与模型输入/返回调试面板"
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: DebugPanelView(traceStore: session.debugTrace))
        win.delegate = self

        // Place on a secondary monitor automatically when available so Primary Display stays clean!
        let primaryID = PrimaryScreen.displayID
        let secondaryScreen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) != primaryID
        }
        let targetVisible = (secondaryScreen ?? PrimaryScreen.nsScreen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 80, y: 80, width: 1200, height: 800)

        let w = min(980, targetVisible.width - 40)
        let h = min(680, targetVisible.height - 40)
        win.setFrame(
            NSRect(
                x: round(targetVisible.midX - w / 2),
                y: round(targetVisible.midY - h / 2),
                width: w,
                height: h
            ),
            display: true
        )

        self.debugWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    @objc func openSettings() {
        if let existing = settingsWindow, existing.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        session.stopSession(reason: "进入设置，当前会话已关闭。")
        hudWindow.orderOut(nil)

        let win = FloatingHUDWindow(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 720),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "PlumePilot · 设置"
        win.isReleasedWhenClosed = false
        win.hidesOnDeactivate = false
        win.level = .floating
        win.contentView = NSHostingView(
            rootView: PreferencesView(
                session: session,
                permissions: PermissionModel(),
                onDone: { [weak self, weak win] in
                    win?.close()
                    self?.showHUD()
                },
                onRestart: { [weak self] in
                    self?.restartAppIntoSettings()
                }
            )
        )
        win.delegate = self
        if let visible = PrimaryScreen.nsScreen?.visibleFrame {
            win.setFrameOrigin(
                NSPoint(
                    x: round(visible.midX - win.frame.width / 2),
                    y: round(visible.midY - win.frame.height / 2)
                )
            )
        }
        settingsWindow?.close()
        settingsWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow else { return }
        if closed === settingsWindow {
            settingsWindow = nil
        } else if closed === debugWindow {
            debugWindow = nil
        }
    }

    private func registerSystemNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDisplayConfigurationChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(handleSystemSuspend),
                name: name,
                object: nil
            )
        }
    }

    @objc private func handleDisplayConfigurationChanged() {
        session.stopSession(reason: "主显示器配置已变化，已安全停止会话。")
        positionHUDOnPrimaryScreen()
    }

    @objc private func handleSystemSuspend() {
        session.stopSession(reason: "系统休眠或会话切换，已关闭采集。")
    }

    func applicationWillTerminate(_ notification: Notification) {
        session.stopSession()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showHUD()
        return true
    }

    private func setupMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "paperplane.fill", accessibilityDescription: "PlumePilot")
        let menu = NSMenu()
        menu.addItem(withTitle: "PlumePilot · 主屏实时桌面助手", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        let entries: [(String, Selector)] = [
            ("显示 / 聚焦面板   ⌃⌥ Space", #selector(toggleHUD)),
            ("打开全链路调试面板   ⌘D", #selector(openDebugPanel)),
            ("立即打断操作   ⌃⌥ . / 双击 Esc", #selector(emergencyStopFromMenu)),
            ("设置…", #selector(openSettings)),
            ("退出 PlumePilot", #selector(quitApp)),
        ]
        for (title, sel) in entries {
            let m = menu.addItem(withTitle: title, action: sel, keyEquivalent: "")
            m.target = self
        }
        item.menu = menu
        self.statusItem = item
    }

    private func registerGlobalHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), carbonHotKeyHandler, 1, &spec, nil, nil)
        for (idx, vk) in [kVK_Space, kVK_ANSI_Period].enumerated() {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: 0x504C_554D, id: UInt32(idx + 1))
            RegisterEventHotKey(UInt32(vk), UInt32(controlKey | optionKey), hkID, GetApplicationEventTarget(), 0, &ref)
            if let ref { hotKeyRefs.append(ref) }
        }
    }

    private func restartAppIntoSettings() {
        session.stopSession()
        for ref in hotKeyRefs { UnregisterEventHotKey(ref) }
        hotKeyRefs.removeAll()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        config.arguments = ["--settings"]
        Task {
            do {
                _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
                NSApp.terminate(nil)
            } catch {
                let alert = NSAlert()
                alert.messageText = "自动重启失败，请从菜单栏退出后重新打开应用。"
                alert.runModal()
            }
        }
    }

    private func runSelfTest() async {
        guard hudWindow.frame.width == 546,
            hudWindow.canBecomeKey,
            hudWindow.standardWindowButton(.closeButton) == nil,
            hudWindow.standardWindowButton(.miniaturizeButton) == nil,
            hudWindow.standardWindowButton(.zoomButton) == nil,
            !session.isSessionActive,
            PlannerRequest.isValidModelName(session.modelName)
        else { exit(1) }

        // Verify SoMAnnotator (28px ViT patch grid downscaling 1344x756 -> 1064x588 + crisp vector #ID badges + reticle) & VisionPerception hybrid fusion
        if let hiResCtx = CGContext(
            data: nil,
            width: 1344,
            height: 756,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ), let hiImg = hiResCtx.makeImage(),
            let downscaledCanvas = SoMAnnotator.prepareBaseCanvas(cgImage: hiImg)
        {
            guard downscaledCanvas.width == 1064, downscaledCanvas.height == 588 else { exit(1) }
        } else {
            exit(1)
        }

        if let ctx = CGContext(
            data: nil,
            width: 640,
            height: 360,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) {
            ctx.setFillColor(CGColor(red: 0.11, green: 0.12, blue: 0.15, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 22),
                .foregroundColor: NSColor.white,
            ]
            // Top-center search header (`y ≈ 125` in `0..1000` top-left space, inside HUD projection `x=345..630, y=39..194`)
            // + midpoint content button (`y ≈ 500` in `0..1000` top-left space)
            ("搜索音乐" as NSString).draw(at: NSPoint(x: 260, y: 302), withAttributes: attrs)
            ("播放全部" as NSString).draw(at: NSPoint(x: 260, y: 170), withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()

            guard let testImg = ctx.makeImage() else { exit(1) }
            let shellOnlyCtx = UIContextSnapshot(
                observationID: 1,
                frontmostApp: "CustomDirectUIApp",
                pid: 42,
                windowBox: NormalizedRect(x: 100, y: 80, width: 800, height: 840),
                runningApps: ["CustomDirectUIApp"],
                installedApps: ["Visual Studio Code", "QQ音乐"],
                elements: [
                    UIElementSnapshot(ref: "1", role: "button", label: "缩放或全屏窗口", box: NormalizedRect(x: 120, y: 95, width: 24, height: 24), pressable: true),
                ]
            )
            guard shellOnlyCtx.axCoverage != .rich,
                VisionPerception.shouldAugment(context: shellOnlyCtx)
            else { exit(1) }
            let simulatedHUDProjection = NormalizedRect(x: 345, y: 39, width: 285, height: 155)
            let fused = VisionPerception.augment(
                context: shellOnlyCtx,
                cgImage: testImg,
                observationID: 1,
                excludedHUDRect: simulatedHUDProjection
            )
            guard fused.addedCount >= 2,
                fused.snapshot.installedApps == ["Visual Studio Code", "QQ音乐"],
                let topSearch = fused.snapshot.elements.first(where: { $0.role == "text" && $0.label.contains("搜索") }),
                topSearch.ref == "2",
                (350...620).contains(topSearch.box.center.x),
                (95...175).contains(topSearch.box.center.y),
                let detected = fused.snapshot.elements.first(where: { $0.role == "text" && $0.label.contains("播放") }),
                detected.ref == "3",
                (350...620).contains(detected.box.center.x),
                (420...580).contains(detected.box.center.y)
            else { exit(1) }

            guard let baseCanvas = SoMAnnotator.prepareBaseCanvas(cgImage: testImg),
                let stagedJPEG = SoMAnnotator.finalizeOverlayAndEncode(
                    canvas: baseCanvas,
                    elements: fused.snapshot.elements,
                    lastPointerPoint: NormalizedPoint(x: 500, y: 483)
                ),
                stagedJPEG.count > 400,
                let somJPEG = SoMAnnotator.annotate(
                    cgImage: testImg,
                    elements: fused.snapshot.elements,
                    lastPointerPoint: NormalizedPoint(x: 500, y: 483)
                ),
                somJPEG.count == stagedJPEG.count
            else { exit(1) }

            // Verify 3×3 Temporal Filmstrip JPEG renderer (`1344×756` composite with trajectory & timestamp badges)
            let flatBGRA = Array(repeating: UInt8(64), count: TemporalFrameSample.defaultWidth * TemporalFrameSample.defaultHeight * 4)
            let flatSig = LumaSignature(samples: Array(repeating: 64, count: LumaSignature.count))!
            let synthSamples = (0..<9).compactMap { idx in
                TemporalFrameSample(seq: UInt64(idx + 1), elapsedMs: idx * 120, bgra: flatBGRA, signature: flatSig)
            }
            let synthAnalysis = TemporalObjectTracker.analyze(frames: synthSamples)
            guard let filmstripData = TemporalObserver.renderFilmstripJPEG(frames: synthSamples, analysis: synthAnalysis),
                filmstripData.count > 1000,
                let zoomedData = SoMAnnotator.renderZoomedROIJPEG(
                    cgImage: testImg,
                    roi: NormalizedRect(x: 200, y: 200, width: 320, height: 260),
                    lastPointerPoint: NormalizedPoint(x: 360, y: 330)
                ),
                zoomedData.count > 400
            else { exit(1) }
        }

        // Verify unified InstalledAppCatalog OS-native app resolution (Bundle ID + localized FileManager/Cryptexes Bundle lookup)
        let discoveredInstalledApps = InstalledAppCatalog.userFacingAppNames()
        guard !discoveredInstalledApps.isEmpty,
            DesktopActuator.resolveInstalledApp(named: "com.apple.finder") != nil,
            DesktopActuator.resolveInstalledApp(named: "Finder") != nil,
            DesktopActuator.resolveInstalledApp(named: "Safari") != nil
        else { exit(1) }
        if FileManager.default.fileExists(atPath: "/Applications/Visual Studio Code.app") {
            guard discoveredInstalledApps.contains(where: { $0.caseInsensitiveCompare("Visual Studio Code") == .orderedSame }),
                DesktopActuator.resolveInstalledApp(named: "Visual Studio Code")?.lastPathComponent == "Visual Studio Code.app",
                DesktopActuator.resolveInstalledApp(named: "VS Code")?.lastPathComponent == "Visual Studio Code.app",
                DesktopActuator.resolveInstalledApp(named: "vscode")?.lastPathComponent == "Visual Studio Code.app"
            else { exit(1) }
        }

        session.useScreen = false
        // Verify manual Full-Duplex switch reminder prompt gates enabling Full-Duplex
        let savedDuplex = session.speculativeFullDuplex
        if savedDuplex {
            session.requestSetFullDuplex(false)
        }
        guard !session.speculativeFullDuplex, !session.pendingFullDuplexPrompt else { exit(1) }
        session.requestSetFullDuplex(true)
        guard !session.speculativeFullDuplex, session.pendingFullDuplexPrompt else { exit(1) }
        session.cancelEnableFullDuplex()
        guard !session.speculativeFullDuplex, !session.pendingFullDuplexPrompt else { exit(1) }
        if savedDuplex {
            session.requestSetFullDuplex(true)
            session.confirmEnableFullDuplex()
        }

        session.startSession(withVoice: false)
        guard session.isSessionActive, !session.isWorking else { exit(1) }
        session.emergencyInterrupt()
        guard session.isSessionActive else { exit(1) }
        closeAndHideHUD()
        guard !session.isSessionActive, !hudWindow.isVisible else { exit(1) }
        print("PASS self-test lifecycle + SoMAnnotator", session.provider.id, session.modelName, session.executionMode.rawValue)
        exit(0)
    }
}

@main
struct PlumePilotApp {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--permissions") {
            print(AccessState.read().report)
            return
        }
        if CommandLine.arguments.contains("--dump-ax") {
            Task {
                let inspector = AXInspector()
                let geometry = await MainActor.run {
                    PrimaryScreen.currentGeometry() ?? PrimaryScreen.fallbackGeometry()
                }
                let timed = await inspector.snapshotTimed(observationID: 1, geometry: geometry)
                if let snap = timed.snapshot {
                    print("coverage=\(snap.axCoverage) durationMs=\(String(format: "%.1f", timed.durationMs)) count=\(snap.elements.count)")
                    print(snap.compactSummary())
                } else {
                    print("snapshot=nil")
                }
                exit(0)
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let host = AppHost()
        app.delegate = host
        withExtendedLifetime(host) {
            app.run()
        }
    }
}
