import AppKit
import ApplicationServices
import Foundation
import PlumeCore

/// Background Accessibility engine:
/// 1. Captures Set-of-Mark (`#1`, `#2`, ...) snapshots of the active target app on the Primary Display
///    using Content-First Dual-Bucket traversal (`AXWebArea` & scroll content prioritized over browser tab/toolbar chrome,
///    with scroll-container viewport clipping so offscreen DOM nodes never pollute the badge overlay).
/// 2. Executes zero-offset native `AXPress` when supported, or resolves exact live control bounds for `CGEvent` fallback.
/// 3. Relocates a newly opened/activated target app's active window from a secondary display onto the Primary Display work area,
///    never touching unrelated windows on secondary displays.
actor AXInspector {
    private struct TraversalItem {
        let element: AXUIElement
        let logicalDepth: Int
        let isPopupMenu: Bool
        let isModalOverlay: Bool
        let inContentArea: Bool
        let clipRect: CGRect
        let occludingRects: [CGRect]
    }

    private struct CandidateControl {
        let handle: AXUIElement
        let rawRole: String
        let role: String
        let label: String
        let value: String?
        let visibleQuartzBounds: CGRect
        let box: NormalizedRect
        let enabled: Bool
        let focused: Bool
        let secure: Bool
        let pressable: Bool
        let editable: Bool
        let isOverlayOrMenu: Bool
    }

    nonisolated let handleStore = ObservationHandleStore()

    private var preparedPIDs: Set<pid_t> = []
    private var supportsManualAXPIDs: Set<pid_t> = []
    private var confirmedSparseAXPIDs: Set<pid_t> = []
    private var latestSnapshot: UIContextSnapshot?

    nonisolated func recordExternalFrontApp(pid: pid_t) {
        handleStore.recordExternalFrontApp(pid: pid)
    }

    nonisolated func resolveTargetApp(geometry: CaptureGeometry) -> NSRunningApplication? {
        handleStore.resolveTargetApp(geometry: geometry)
    }

    nonisolated func resolveExternalApp(at quartzPoint: CGPoint, geometry: CaptureGeometry) -> NSRunningApplication? {
        handleStore.resolveExternalApp(at: quartzPoint, geometry: geometry)
    }

    nonisolated func appHasOnScreenPrimaryWindow(pid: pid_t, geometry: CaptureGeometry) -> Bool {
        handleStore.appHasOnScreenPrimaryWindow(pid: pid, geometry: geometry)
    }

    nonisolated func focusOnScreenPrimaryWindow(
        of targetApp: NSRunningApplication,
        at pointHint: CGPoint?,
        geometry: CaptureGeometry
    ) -> Bool {
        handleStore.focusOnScreenPrimaryWindow(of: targetApp, at: pointHint, geometry: geometry)
    }

    nonisolated func currentPrimaryWindowFullScreen(geometry: CaptureGeometry) -> Bool? {
        handleStore.currentPrimaryWindowFullScreen(geometry: geometry)
    }

    nonisolated func setPrimaryWindowFullScreen(desired: Bool?, geometry: CaptureGeometry) -> String? {
        handleStore.setPrimaryWindowFullScreen(desired: desired, geometry: geometry)
    }

    nonisolated func togglePrimaryWindowFullScreen(geometry: CaptureGeometry) -> String? {
        handleStore.togglePrimaryWindowFullScreen(geometry: geometry)
    }

    func snapshotTimed(observationID: UInt64, geometry: CaptureGeometry) async -> (snapshot: UIContextSnapshot?, durationMs: Double) {
        let t0 = ContinuousClock.now
        let snap = await snapshot(observationID: observationID, geometry: geometry)
        return (snap, DebugTraceStore.ms(t0.duration(to: .now)))
    }

    func snapshot(observationID: UInt64, geometry: CaptureGeometry) async -> UIContextSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        guard let frontApp = resolveTargetApp(geometry: geometry),
            frontApp.processIdentifier != getpid()
        else { return nil }

        let pid = frontApp.processIdentifier
        let appName = frontApp.localizedName ?? "当前应用"
        let bundleID = frontApp.bundleIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.09)

        // First-time Chromium/Electron accessibility tree activation needs ~180ms once per process to populate AXWebArea
        if ensureEnhancedAccessibilityIfNeeded(axApp: axApp, pid: pid) {
            try? await Task.sleep(for: .milliseconds(180))
        }

        let focusedElement = copyElement(axApp, kAXFocusedUIElementAttribute)
        let focusedSecure = focusedElement.map(isSecureElement) ?? false

        // Collect primary window + any active sheets/dialogs/popups on the Primary Display
        var queue: [TraversalItem] = []
        var windowRoots: [AXUIElement] = []
        var windowTitle: String?
        var windowBox: NormalizedRect?
        var isWindowFullScreen = false

        // 1. Open right-click context menus (`AXMenu` children directly under `axApp`)
        //    + open menu-bar dropdown menus get highest priority (never occluded!)
        if let appChildren = copyArray(axApp, kAXChildrenAttribute) {
            for child in appChildren where copyString(child, kAXRoleAttribute) == "AXMenu" {
                queue.append(
                    TraversalItem(
                        element: child,
                        logicalDepth: 0,
                        isPopupMenu: true,
                        isModalOverlay: true,
                        inContentArea: true,
                        clipRect: geometry.quartzFrame,
                        occludingRects: []
                    )
                )
            }
        }
        if let menuBar = copyElement(axApp, kAXMenuBarAttribute),
            let menuItems = copyArray(menuBar, kAXChildrenAttribute)
        {
            for item in menuItems where (copyValue(item, kAXSelectedAttribute) as? Bool) == true {
                if let subMenus = copyArray(item, kAXChildrenAttribute), !subMenus.isEmpty {
                    for sub in subMenus {
                        guard let menuBounds = copyBounds(sub),
                            menuBounds.width >= 20,
                            menuBounds.height >= 16,
                            menuBounds.intersects(geometry.quartzFrame)
                        else { continue }
                        queue.append(
                            TraversalItem(
                                element: sub,
                                logicalDepth: 0,
                                isPopupMenu: true,
                                isModalOverlay: true,
                                inContentArea: true,
                                clipRect: menuBounds.intersection(geometry.quartzFrame),
                                occludingRects: []
                            )
                        )
                    }
                }
            }
        }

        // 2. Authoritative On-Screen Primary-Display Window Binding (`ObservationHandleStore.topmostOnScreenPrimaryWindow`):
        //    Filters out empty 0-child auxiliary AppKit/Chromium fullscreen toolbar host shells (`AXUnknown`, `children == 0`)
        //    so perception always locks onto the substantive `AXStandardWindow`!
        let primaryWins = ObservationHandleStore.onScreenPrimaryWindows(geometry: geometry)
        let anchorCGWin = ObservationHandleStore.topmostOnScreenPrimaryWindow(ofPID: pid, geometry: geometry)

        let rawWins = (copyArray(axApp, kAXWindowsAttribute) ?? []).filter {
            let r = copyString($0, kAXRoleAttribute) ?? ""
            return !["AXApplication", "AXMenuBar", "AXMenuBarItem"].contains(r)
        }
        let substantiveWins = rawWins.filter(ObservationHandleStore.isSubstantiveAXWindow)
        let allWins = substantiveWins.isEmpty ? rawWins : substantiveWins
        let standardWins = allWins.filter { (copyString($0, kAXSubroleAttribute) ?? "") == kAXStandardWindowSubrole }
        let primaryWinPool = standardWins.isEmpty ? allWins : standardWins
        var primaryStandardWin: AXUIElement?

        func isValidWindowElement(_ win: AXUIElement) -> Bool {
            let r = copyString(win, kAXRoleAttribute) ?? ""
            return !["", "AXApplication", "AXMenuBar", "AXMenuBarItem"].contains(r)
        }

        func isSubstantiallyOnPrimary(_ rect: CGRect?) -> Bool {
            guard let rect else { return false }
            let inter = rect.intersection(geometry.quartzFrame)
            return !inter.isNull && inter.width >= 180 && inter.height >= 140
        }

        if let anchor = anchorCGWin {
            var candidates = primaryWinPool
            if let focusedWin = copyElement(axApp, kAXFocusedWindowAttribute),
                isValidWindowElement(focusedWin),
                ObservationHandleStore.isSubstantiveAXWindow(focusedWin),
                (standardWins.isEmpty || (copyString(focusedWin, kAXSubroleAttribute) ?? "") == kAXStandardWindowSubrole),
                !candidates.contains(where: { CFEqual($0, focusedWin) })
            {
                candidates.insert(focusedWin, at: 0)
            }
            if let matched = candidates.max(by: { a, b in
                let ra = copyBounds(a) ?? .zero
                let rb = copyBounds(b) ?? .zero
                return ObservationHandleStore.rectMatchScore(ra, anchor.bounds)
                    < ObservationHandleStore.rectMatchScore(rb, anchor.bounds)
            }), let mr = copyBounds(matched), ObservationHandleStore.rectMatchScore(mr, anchor.bounds) >= 0.25 {
                primaryStandardWin = matched
            }
        }

        if primaryStandardWin == nil {
            if let focusedWin = copyElement(axApp, kAXFocusedWindowAttribute),
                isValidWindowElement(focusedWin),
                ObservationHandleStore.isSubstantiveAXWindow(focusedWin),
                (standardWins.isEmpty || (copyString(focusedWin, kAXSubroleAttribute) ?? "") == kAXStandardWindowSubrole),
                isSubstantiallyOnPrimary(copyBounds(focusedWin))
            {
                primaryStandardWin = focusedWin
            } else {
                primaryStandardWin = primaryWinPool.first { isSubstantiallyOnPrimary(copyBounds($0)) }
                    ?? allWins.first { isSubstantiallyOnPrimary(copyBounds($0)) }
            }
        }

        // Spatial `anchorCGWin -> AXUIElementCopyElementAtPosition -> kAXWindowAttribute` Recovery:
        // Some custom macOS apps return `[AXApplication]` or `[]` from `kAXWindowsAttribute` while inactive/backgrounded
        // on the Primary Display (e.g. when a Secondary-Display window holds focus), yet their live `NSWindow` still answers
        // spatial hit-testing and exposes its full `AXWindow` subtree via `kAXWindowAttribute`!
        if primaryStandardWin == nil, let anchor = anchorCGWin {
            let ab = anchor.bounds.intersection(geometry.quartzFrame)
            if !ab.isNull, ab.width >= 160, ab.height >= 120 {
                let probePoints = [
                    CGPoint(x: ab.minX + min(36, ab.width * 0.15), y: ab.minY + min(16, ab.height * 0.10)),
                    CGPoint(x: ab.midX, y: ab.minY + min(38, ab.height * 0.18)),
                    CGPoint(x: ab.midX, y: ab.maxY - min(26, ab.height * 0.12)),
                ]
                for pt in probePoints {
                    var hitEl: AXUIElement?
                    guard AXUIElementCopyElementAtPosition(axApp, Float(pt.x), Float(pt.y), &hitEl) == .success,
                        let hit = hitEl
                    else { continue }
                    let candidateWin: AXUIElement?
                    if (copyString(hit, kAXRoleAttribute) ?? "") == kAXWindowRole {
                        candidateWin = hit
                    } else {
                        candidateWin = copyElement(hit, kAXWindowAttribute) ?? copyElement(hit, kAXTopLevelUIElementAttribute)
                    }
                    if let win = candidateWin, isValidWindowElement(win), isSubstantiallyOnPrimary(copyBounds(win)) {
                        primaryStandardWin = win
                        break
                    }
                }
            }
        }

        let targetWinQuartzBounds = primaryStandardWin.flatMap(copyBounds) ?? anchorCGWin?.bounds
        let otherSubstantiveSamePIDRects: [CGRect] = allWins.compactMap { w in
            if let primary = primaryStandardWin, CFEqual(primary, w) { return nil }
            let sub = copyString(w, kAXSubroleAttribute) ?? ""
            guard sub == kAXStandardWindowSubrole else { return nil }
            return copyBounds(w)
        }

        // 3. WindowServer Z-order occlusion rectangles sitting strictly IN FRONT OF our chosen `primaryStandardWin`:
        //    - Any higher-Z window of ANOTHER app (`win.pid != pid`) occludes `primaryStandardWin`.
        //    - A higher-Z window of the SAME app (`win.pid == pid`) ONLY occludes `primaryStandardWin` if it matches a DIFFERENT
        //      `AXStandardWindow` of `pid` (never occluding an app's own fullscreen companion toolbar `NSWindow` strip!).
        var externalOccludingRects: [CGRect] = []
        var samePIDFrontOverlayRects: [CGRect] = []
        for win in primaryWins {
            if win.pid == pid {
                if let targetRect = targetWinQuartzBounds,
                    ObservationHandleStore.rectMatchScore(win.bounds, targetRect) >= 0.55
                {
                    break
                }
                let matchesAnotherStandardWin = otherSubstantiveSamePIDRects.contains {
                    ObservationHandleStore.rectMatchScore(win.bounds, $0) >= 0.55
                }
                if matchesAnotherStandardWin {
                    externalOccludingRects.append(win.bounds.intersection(geometry.quartzFrame))
                } else {
                    let clippedOverlay = win.bounds.intersection(geometry.quartzFrame)
                    if !clippedOverlay.isNull, clippedOverlay.width >= 60, clippedOverlay.height >= 36 {
                        samePIDFrontOverlayRects.append(clippedOverlay)
                    }
                }
                continue
            }
            externalOccludingRects.append(win.bounds.intersection(geometry.quartzFrame))
        }

        // Collect transient modal dialogs / sheets / popovers belonging to this app (placed in front of standard window).
        // Includes BOTH top-level transient windows in `kAXWindowsAttribute` AND attached child `AXSheet`/`AXPopover`
        // inside `primaryStandardWin` (such as macOS `NSOpenPanel` / `NSSavePanel` file sheets in AppKit & Electron apps!).
        var modalOccludingRects: [CGRect] = []
        var discoveredModals: [AXUIElement] = []

        for w in allWins.prefix(8) {
            if let primary = primaryStandardWin, CFEqual(primary, w) { continue }
            let role = copyString(w, kAXRoleAttribute) ?? ""
            let subrole = copyString(w, kAXSubroleAttribute) ?? ""
            let isTransientOverlay = ["AXSheet", "AXPopover"].contains(role)
                || ["AXDialog", "AXSystemDialog", "AXFloatingWindow"].contains(subrole)
            if isTransientOverlay {
                discoveredModals.append(w)
            }
        }

        if let mainWin = primaryStandardWin {
            if let sheets = copyArray(mainWin, "AXSheets") {
                for s in sheets where !discoveredModals.contains(where: { CFEqual($0, s) }) {
                    discoveredModals.append(s)
                }
            }
            if let winChildren = copyArray(mainWin, kAXChildrenAttribute) {
                for child in winChildren.prefix(24) {
                    let cRole = copyString(child, kAXRoleAttribute) ?? ""
                    let cSub = copyString(child, kAXSubroleAttribute) ?? ""
                    let isAttachedModal = ["AXSheet", "AXPopover"].contains(cRole)
                        || ["AXDialog", "AXSystemDialog"].contains(cSub)
                    if isAttachedModal, !discoveredModals.contains(where: { CFEqual($0, child) }) {
                        discoveredModals.append(child)
                    }
                }
            }
        }

        for modal in discoveredModals {
            guard let rect = copyBounds(modal),
                rect.intersects(geometry.quartzFrame)
            else { continue }
            windowRoots.append(modal)
            let clipped = rect.intersection(geometry.quartzFrame)
            modalOccludingRects.append(clipped)
            queue.append(
                TraversalItem(
                    element: modal,
                    logicalDepth: 0,
                    isPopupMenu: false,
                    isModalOverlay: true,
                    inContentArea: true,
                    clipRect: clipped,
                    occludingRects: externalOccludingRects
                )
            )
        }

        // Enqueue the single frontmost standard window, culling any region covered by higher-Z windows or modal sheets/dialogs.
        // Note: In macOS Full-Screen mode (`AXFullScreen == true`), apps like Chrome host their top toolbar child at `y = 0..124`
        // above `mainWin`'s content frame `y = 88..1080`—so use full `geometry.quartzFrame` clipping when `isWindowFullScreen`!
        if let mainWin = primaryStandardWin {
            windowRoots.append(mainWin)
            windowTitle = copyString(mainWin, kAXTitleAttribute)
            isWindowFullScreen = (copyValue(mainWin, "AXFullScreen") as? Bool) ?? false
            let winRect = copyBounds(mainWin)
            if isWindowFullScreen {
                windowBox = NormalizedRect(x: 0, y: 0, width: 1000, height: 1000)
            } else if let rect = winRect {
                windowBox = geometry.toNormalized(rect)
            }
            let clip = isWindowFullScreen
                ? geometry.quartzFrame
                : (winRect.map { $0.intersection(geometry.quartzFrame) } ?? geometry.quartzFrame)
            queue.append(
                TraversalItem(
                    element: mainWin,
                    logicalDepth: 0,
                    isPopupMenu: false,
                    isModalOverlay: false,
                    inContentArea: false,
                    clipRect: clip,
                    occludingRects: externalOccludingRects + modalOccludingRects
                )
            )
        }

        if windowBox == nil, let cgBounds = anchorCGWin?.bounds {
            windowBox = geometry.toNormalized(cgBounds.intersection(geometry.quartzFrame))
        }

        let basePrimaryWindowBox = windowBox
        if !isWindowFullScreen, !samePIDFrontOverlayRects.isEmpty {
            // Traverse any visible on-screen non-standard child overlay `AXWindow` (e.g. custom autocomplete dropdowns)
            // and union all visible same-PID child popup rects into `windowBox` so neither parent controls nor protruding popups are clipped.
            for w in allWins.prefix(8) {
                if let primary = primaryStandardWin, CFEqual(primary, w) { continue }
                if discoveredModals.contains(where: { CFEqual($0, w) }) { continue }
                let subrole = copyString(w, kAXSubroleAttribute) ?? ""
                guard subrole != kAXStandardWindowSubrole,
                    let wRect = copyBounds(w),
                    samePIDFrontOverlayRects.contains(where: { ObservationHandleStore.rectMatchScore(wRect, $0) >= 0.45 })
                else { continue }
                let clipped = wRect.intersection(geometry.quartzFrame)
                windowRoots.append(w)
                queue.append(
                    TraversalItem(
                        element: w,
                        logicalDepth: 0,
                        isPopupMenu: true,
                        isModalOverlay: false,
                        inContentArea: true,
                        clipRect: clipped,
                        occludingRects: externalOccludingRects
                    )
                )
            }
            windowBox = SceneGraphGeometry.composeWorkspaceWindowBox(
                primaryBox: windowBox,
                samePIDOverlayBoxes: samePIDFrontOverlayRects.compactMap(geometry.toNormalized)
            )
        }

        // Active Unoccluded Interaction Root: when modal sheets/dialogs/popovers are present,
        // the active interaction surface IS the modal union box rather than the dimmed parent window behind it.
        let activeSurfaceBox: NormalizedRect?
        if !modalOccludingRects.isEmpty {
            let unionQuartz = modalOccludingRects.reduce(CGRect.null) { $0.union($1) }
            activeSurfaceBox = unionQuartz.isNull ? basePrimaryWindowBox : geometry.toNormalized(unionQuartz)
        } else {
            activeSurfaceBox = basePrimaryWindowBox
        }

        // Launch concurrent menu-bar indexing, workspace window summary, & cached OS application catalog on a background task while BFS traverses!
        let storeRef = handleStore
        let winTitleCopy = windowTitle
        async let concurrentMetaTask: (menus: [String], runningApps: [String], installedApps: [String], openWindows: [String]) = Task.detached(priority: .userInitiated) {
            let menus = storeRef.indexMenuCommands(pid: pid, windowTitle: winTitleCopy)
            let (apps, installed, wins) = Self.collectWorkspaceSummary(geometry: geometry)
            return (menus, apps, installed, wins)
        }.value

        var traversed = traverseWindowRoots(
            axApp: axApp,
            initialQueue: queue,
            focusedElement: focusedElement,
            windowBox: activeSurfaceBox,
            isWindowFullScreen: isWindowFullScreen,
            geometry: geometry,
            budgetMs: 175,
            maxVisited: 3800
        )

        if traversed.merged.count > 4 {
            confirmedSparseAXPIDs.remove(pid)
        }

        // Budget-Truncation Adaptive Expansion: if a deeply nested SPA (e.g. React `#subgroups` placed deeper than `<footer>`)
        // hit the initial BFS deadline (`truncatedByBudget == true`), retry once immediately with expanded budget (`380ms / 6800 nodes`)
        // regardless of how many header/footer controls were already collected!
        if primaryStandardWin != nil,
            traversed.truncatedByBudget,
            !Task.isCancelled
        {
            let expanded = traverseWindowRoots(
                axApp: axApp,
                initialQueue: queue,
                focusedElement: focusedElement,
                windowBox: activeSurfaceBox,
                isWindowFullScreen: isWindowFullScreen,
                geometry: geometry,
                budgetMs: 380,
                maxVisited: 6800
            )
            if expanded.merged.count >= traversed.merged.count {
                traversed = expanded
            }
        }

        // Lazy DOM/AX reflow resilience: ONLY processes that expose `AXManualAccessibility` / `AXEnhancedUserInterface`
        // (Chromium, Electron, Web engines) rebuild `AXWebArea` asynchronously; non-manual AX apps never pay this 90ms retry!
        if primaryStandardWin != nil,
            traversed.merged.count <= 4,
            supportsManualAXPIDs.contains(pid),
            !confirmedSparseAXPIDs.contains(pid),
            !Task.isCancelled
        {
            try? await Task.sleep(for: .milliseconds(90))
            let retryFocused = copyElement(axApp, kAXFocusedUIElementAttribute) ?? focusedElement
            let retryTraversed = traverseWindowRoots(
                axApp: axApp,
                initialQueue: queue,
                focusedElement: retryFocused,
                windowBox: activeSurfaceBox,
                isWindowFullScreen: isWindowFullScreen,
                geometry: geometry,
                budgetMs: 260,
                maxVisited: 5200
            )
            if retryTraversed.merged.count > traversed.merged.count {
                traversed = retryTraversed
                if traversed.merged.count > 4 {
                    confirmedSparseAXPIDs.remove(pid)
                }
            } else {
                confirmedSparseAXPIDs.insert(pid)
            }
        }

        let merged = traversed.merged
        let axCoverage = traversed.coverage
        let roleDescriptions = traversed.roleDescriptions

        var elements: [UIElementSnapshot] = []
        elements.reserveCapacity(merged.count)
        var handleEntries: [String: LiveAXHandleEntry] = [:]
        handleEntries.reserveCapacity(merged.count)
        var focusedRef: String?

        let csgDeadline = ContinuousClock.now.advanced(by: .milliseconds(45))
        for (idx, item) in merged.enumerated() {
            let refID = "\(idx + 1)"
            let itemBounds = item.visibleQuartzBounds
            let itemArea = itemBounds.width * itemBounds.height

            var siblingCompetitors: [CGRect] = []
            for (otherIdx, other) in merged.enumerated() where otherIdx != idx {
                let ob = other.visibleQuartzBounds
                let otherArea = ob.width * ob.height
                if otherArea > 0, otherArea < itemArea, ob.intersects(itemBounds) {
                    siblingCompetitors.append(ob)
                }
            }

            // Editable inputs (`AXTextField`, `AXTextArea`, `AXSearchField`) and atomic value widgets (`AXCheckBox`, `AXRadioButton`,
            // `AXSlider`, `AXSwitch`, `AXDisclosureTriangle`, `AXMenuItem`) have convex outer hit boxes that do not wrap into
            // L-shaped inline text fragments—skipping deep child-token IPC on 500-line `AXTextArea` editors while still subtracting `siblingCompetitors`!
            // A strict 45ms wall-clock budget prevents busy main threads (e.g. Finder opening `/Applications`) from stalling snapshot assembly,
            // because `DesktopActuator` always executes exact `<1.5ms` live CSG + `AXUIElementCopyElementAtPosition` verification on the clicked `#ref`!
            let isConvexAtomicWidget = item.editable
                || ["AXCheckBox", "AXRadioButton", "AXSlider", "AXSwitch", "AXDisclosureTriangle", "AXMenuItem"].contains(item.rawRole)
            let withinCSGBudget = ContinuousClock.now < csgDeadline
            let csgSurface: ObservationHandleStore.CSGSubtreeSurface
            if isConvexAtomicWidget || !withinCSGBudget {
                csgSurface = ObservationHandleStore.CSGSubtreeSurface(
                    primitives: [itemBounds],
                    nestedCompetitors: [],
                    hasSubtreePrimitives: false
                )
            } else {
                csgSurface = ObservationHandleStore.extractCSGSubtreeSurface(
                    root: item.handle,
                    rootRawRole: item.rawRole,
                    clippedBounds: itemBounds,
                    alwaysDecomposeText: false
                )
            }
            let allCompetitors = csgSurface.nestedCompetitors + siblingCompetitors
            let hasCompetingGeometry = !withinCSGBudget || !allCompetitors.isEmpty || csgSurface.primitives.count > 1
            let csgQuartzPoint = SceneGraphGeometry.resolveCSGActivationPoint(
                outerBox: itemBounds,
                primitives: csgSurface.primitives,
                competitors: allCompetitors
            )
            let activationPoint = geometry.toNormalized(csgQuartzPoint) ?? item.box.center

            let snap = UIElementSnapshot(
                ref: refID,
                role: item.role,
                label: item.label,
                value: item.value,
                box: item.box,
                activationPoint: activationPoint,
                enabled: item.enabled,
                focused: item.focused,
                secure: item.secure,
                pressable: item.pressable,
                editable: item.editable
            )
            elements.append(snap)
            handleEntries[refID] = LiveAXHandleEntry(
                handle: item.handle,
                rawRole: item.rawRole,
                role: item.role,
                label: snap.label,
                snapshotBox: item.box,
                snapshotActivationPoint: activationPoint,
                hasCompetingGeometry: hasCompetingGeometry,
                secure: item.secure,
                editable: item.editable,
                pressable: item.pressable
            )
            if item.focused {
                focusedRef = refID
            }
        }

        handleStore.publishFrame(
            VersionedHandleFrame(
                observationID: observationID,
                pid: pid,
                windowTitle: windowTitle,
                modalCount: discoveredModals.count,
                handles: handleEntries
            )
        )
        let meta = await concurrentMetaTask
        let menuCommands = meta.menus
        let runningApps = meta.runningApps
        let installedApps = meta.installedApps
        let openWindows = meta.openWindows
        let ctx = UIContextSnapshot(
            observationID: observationID,
            frontmostApp: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            windowBox: windowBox,
            activeSurfaceBox: activeSurfaceBox,
            isFullScreen: isWindowFullScreen,
            axCoverage: axCoverage,
            focusedRef: focusedRef,
            focusedSecure: focusedSecure,
            runningApps: runningApps,
            installedApps: installedApps,
            openWindows: openWindows,
            menuCommands: menuCommands,
            roleDescriptions: roleDescriptions,
            elements: elements
        )
        self.latestSnapshot = ctx
        return ctx
    }

    private static func collectWorkspaceSummary(geometry: CaptureGeometry) -> (runningApps: [String], installedApps: [String], openWindows: [String]) {
        let ownPID = getpid()
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID }
            .compactMap { $0.localizedName.map { UIElementSnapshot.sanitizeText($0, maxLength: 40) } }
            .filter { !$0.isEmpty }
        let uniqueApps = Array(NSOrderedSet(array: apps)) as? [String] ?? apps
        let installedApps = InstalledAppCatalog.userFacingAppNames()

        var windowSummaries: [String] = []
        let workspaceWindows = ObservationHandleStore.onScreenWorkspaceWindows(geometry: geometry)
        for win in workspaceWindows where win.layer == 0 && win.bounds.width >= 160 && win.bounds.height >= 100 {
            let owner = UIElementSnapshot.sanitizeText(win.ownerName, maxLength: 36)
            guard !owner.isEmpty else { continue }
            let title = UIElementSnapshot.sanitizeText(win.title, maxLength: 48)
            let screenTag = win.isOnPrimary ? "主屏" : "副屏"
            let summary = title.isEmpty
                ? "\(owner) [\(screenTag)]"
                : "\(owner): \"\(title)\" [\(screenTag)]"
            if !windowSummaries.contains(summary) {
                windowSummaries.append(summary)
            }
            if windowSummaries.count >= 12 { break }
        }
        return (uniqueApps, installedApps, windowSummaries)
    }

    // MARK: - Zero-Actor-Contention Versioned Resolution Forwarding (`ObservationHandleStore`)

    nonisolated func resolveCenter(
        forRef rawRef: String,
        observationID: UInt64?,
        geometry: CaptureGeometry
    ) -> (point: CGPoint, secure: Bool)? {
        handleStore.resolveCenter(forRef: rawRef, observationID: observationID, geometry: geometry)
    }

    nonisolated func performNativePressIfSupported(
        forRef rawRef: String,
        observationID: UInt64?,
        geometry: CaptureGeometry
    ) -> (pressed: Bool, center: CGPoint, secure: Bool)? {
        handleStore.performNativePressIfSupported(forRef: rawRef, observationID: observationID, geometry: geometry)
    }

    nonisolated func focusEditableElementIfSupported(
        forRef rawRef: String,
        observationID: UInt64?,
        geometry: CaptureGeometry
    ) -> Bool {
        handleStore.focusEditableElementIfSupported(forRef: rawRef, observationID: observationID, geometry: geometry)
    }

    nonisolated func inspectLiveFocus(
        targetRef rawRef: String? = nil,
        observationID: UInt64? = nil,
        geometry: CaptureGeometry
    ) -> LiveFocusSnapshot {
        handleStore.inspectLiveFocus(targetRef: rawRef, observationID: observationID, geometry: geometry)
    }

    nonisolated func hasFocusedEditableInput(geometry: CaptureGeometry) -> Bool {
        handleStore.hasFocusedEditableInput(geometry: geometry)
    }

    nonisolated func focusedEditableInputInfo(geometry: CaptureGeometry) -> (isSingleLine: Bool, boxHeightNorm: Int)? {
        handleStore.focusedEditableInputInfo(geometry: geometry)
    }

    nonisolated func awaitEditableFocusSettle(geometry: CaptureGeometry, maxWaitMs: Int = 160) async -> Bool {
        await handleStore.awaitEditableFocusSettle(geometry: geometry, maxWaitMs: maxWaitMs)
    }

    nonisolated func focusedNonEditableContainerRole(geometry: CaptureGeometry) -> String? {
        handleStore.focusedNonEditableContainerRole(geometry: geometry)
    }

    nonisolated func editableElementStillHasNonEmptyText(
        forRef rawRef: String?,
        observationID: UInt64?,
        geometry: CaptureGeometry
    ) -> Bool {
        handleStore.editableElementStillHasNonEmptyText(
            forRef: rawRef,
            observationID: observationID,
            geometry: geometry
        )
    }

    nonisolated func inspectHit(at quartzPoint: CGPoint) -> (label: String, role: String, secure: Bool)? {
        handleStore.inspectHit(at: quartzPoint)
    }

    nonisolated func currentWindowTopology(geometry: CaptureGeometry) -> WindowTopologyFingerprint? {
        handleStore.currentWindowTopology(geometry: geometry)
    }

    nonisolated func invokeMenuCommand(path: String, geometry: CaptureGeometry) throws -> String {
        try handleStore.invokeMenuCommand(path: path, geometry: geometry)
    }

    /// Rule #1: Only called when the user explicitly opens/switches to an app (`open_app`).
    /// If that app's active window currently resides on a secondary display (or overhangs outside the primary display),
    /// moves and resizes ONLY that active window into the primary display's visible work area.
    /// Never touches any other window on any secondary display.
    func relocateActiveWindowToPrimaryIfNeeded(pid: pid_t, geometry: CaptureGeometry) async -> Bool {
        guard AXIsProcessTrusted(), pid != getpid() else { return false }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.2)

        for _ in 0..<22 {
            if Task.isCancelled { return false }
            if let win = activeStandardWindow(of: axApp),
                let rect = copyBounds(win)
            {
                if geometry.containsWindow(rect) {
                    return false
                }
                guard let dest = geometry.relocationDestinationIfOffPrimary(for: rect) else {
                    return false
                }
                var targetSize = dest.size
                var targetOrigin = dest.origin
                if dest.size != rect.size, let axSize = AXValueCreate(.cgSize, &targetSize) {
                    _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, axSize)
                }
                if let axPos = AXValueCreate(.cgPoint, &targetOrigin) {
                    _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, axPos)
                }
                if let axSize = AXValueCreate(.cgSize, &targetSize) {
                    _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, axSize)
                }
                Stage.record(.windowRelocatedToPrimary)
                return true
            }
            try? await Task.sleep(for: .milliseconds(90))
        }
        return false
    }

    // MARK: - Internal AX Helpers

    private func traverseWindowRoots(
        axApp: AXUIElement,
        initialQueue: [TraversalItem],
        focusedElement: AXUIElement?,
        windowBox: NormalizedRect?,
        isWindowFullScreen: Bool,
        geometry: CaptureGeometry,
        budgetMs: Int,
        maxVisited: Int = 3800
    ) -> (merged: [CandidateControl], coverage: AXCoverage, roleDescriptions: [String], truncatedByBudget: Bool) {
        let maxTotalElements = 130
        let maxRawCollected = 260
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(budgetMs))
        var overlayQueue: [TraversalItem] = initialQueue.filter { $0.isPopupMenu || $0.isModalOverlay }
        var contentQueue: [TraversalItem] = initialQueue.filter { !($0.isPopupMenu || $0.isModalOverlay) && $0.inContentArea }
        var chromeQueue: [TraversalItem] = initialQueue.filter { !($0.isPopupMenu || $0.isModalOverlay) && !$0.inContentArea }
        var overlayHead = 0
        var contentHead = 0
        var chromeHead = 0
        var visited = 0
        var collected: [CandidateControl] = []
        collected.reserveCapacity(180)
        var roleDescByRawRole: [String: String] = [:]
        var uniqueRoleDescs: [String] = []
        var truncatedByBudget = false

        func totalQueued() -> Int {
            (overlayQueue.count - overlayHead) + (contentQueue.count - contentHead) + (chromeQueue.count - chromeHead)
        }
        func popNext() -> TraversalItem? {
            if overlayHead < overlayQueue.count {
                let item = overlayQueue[overlayHead]
                overlayHead += 1
                return item
            }
            if contentHead < contentQueue.count {
                let item = contentQueue[contentHead]
                contentHead += 1
                return item
            }
            if chromeHead < chromeQueue.count {
                let item = chromeQueue[chromeHead]
                chromeHead += 1
                return item
            }
            return nil
        }

        while collected.count < maxRawCollected, let current = popNext() {
            if visited >= maxVisited || ContinuousClock.now >= deadline {
                truncatedByBudget = true
                break
            }
            visited += 1

            let node = current.element
            let rawRole = copyString(node, kAXRoleAttribute) ?? ""
            // Hard cycle guard: never traverse cyclic `AXApplication` or top `AXMenuBar` back-references inside window trees!
            if ["AXApplication", "AXMenuBar", "AXMenuBarItem"].contains(rawRole) {
                continue
            }
            let isFocused = focusedElement.map { CFEqual($0, node) } ?? false

            let entersPopupMenu = current.isPopupMenu || rawRole == "AXMenu"
            let entersModal = current.isModalOverlay || ["AXSheet", "AXPopover"].contains(rawRole)
            let entersContent = current.inContentArea
                || entersPopupMenu
                || entersModal
                || ["AXWebArea", "AXScrollArea", "AXLayoutArea", "AXOutline", "AXTable", "AXList", "AXTabGroup", "AXToolbar"].contains(rawRole)

            // Fast-Path Anonymous Wrapper Skip:
            // In Chromium/Electron/Web DOMs, hundreds of anonymous `AXGroup`/`<div>` containers expose `kAXPressAction`.
            // Checking direct title & description upfront skips ~11 Mach IPC calls (`copyActions`, `copyBounds`, 2-level child `StaticText`) per anonymous wrapper!
            let isGenericGroupRole = ["AXGroup", "AXGenericElement", "AXUnknown"].contains(rawRole)
            var knownAnonymousWrapper = false
            var preloadedDirectLabel: String?

            if isGenericGroupRole && !isFocused {
                let directTitle = copyString(node, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !directTitle.isEmpty {
                    preloadedDirectLabel = directTitle
                } else {
                    let directDesc = copyString(node, kAXDescriptionAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !directDesc.isEmpty {
                        preloadedDirectLabel = directDesc
                    } else {
                        knownAnonymousWrapper = true
                    }
                }
            }

            if !knownAnonymousWrapper {
                let subrole = copyString(node, kAXSubroleAttribute) ?? ""
                // In macOS Full-Screen mode (`AXFullScreen == true`), the sliding titlebar's standard traffic-light buttons
                // (`AXCloseButton`, `AXMinimizeButton`, `AXFullScreenButton`, `AXZoomButton`) are auto-hidden off-screen
                // behind `y≈19` (overlapping the app's own top tab bar) until the menu bar is explicitly revealed.
                let isAutoHiddenFullScreenTrafficLight = isWindowFullScreen
                    && !entersPopupMenu
                    && !entersModal
                    && ["AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXZoomButton"].contains(subrole)
                if !isAutoHiddenFullScreenTrafficLight,
                    let candidate = buildCandidate(
                        axApp: axApp,
                        node: node,
                        rawRole: rawRole,
                        subrole: subrole,
                        preloadedLabel: preloadedDirectLabel,
                        focusedElement: focusedElement,
                        isFocused: isFocused,
                        isOverlayOrMenu: entersPopupMenu || entersModal || rawRole == "AXMenuItem",
                        clipRect: current.clipRect,
                        occludingRects: entersPopupMenu ? [] : current.occludingRects,
                        geometry: geometry
                    )
                {
                    collected.append(candidate)
                    let roleSubKey = "\(rawRole):\(subrole)"
                    if uniqueRoleDescs.count < 16 && roleDescByRawRole[roleSubKey] == nil {
                        let desc = copyString(node, kAXRoleDescriptionAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        roleDescByRawRole[roleSubKey] = desc
                        if desc.count >= 2 && desc.count <= 10 && !uniqueRoleDescs.contains(desc) {
                            uniqueRoleDescs.append(desc)
                        }
                    }
                }
            }

            guard current.logicalDepth < 18 else { continue }
            // Skip descending into leaf controls whose child StaticText we already aggregated,
            // AND skip re-traversing attached `AXSheet`/`AXPopover` children that were already elevated ahead of `mainWin`!
            if current.logicalDepth > 0 && ["AXSheet", "AXPopover"].contains(rawRole) {
                continue
            }
            if ["AXButton", "AXTextField", "AXSecureTextField", "AXCheckBox", "AXMenuItem", "AXLink"].contains(rawRole) {
                continue
            }

            // Narrow viewport clipping when entering scrollable, list, or web document containers so offscreen DOM/tree nodes are discarded
            var childClip = current.clipRect
            if ["AXWebArea", "AXScrollArea", "AXOutline", "AXList"].contains(rawRole), let containerBounds = copyBounds(node) {
                let narrowed = current.clipRect.intersection(containerBounds)
                if narrowed.isNull || narrowed.width < 8 || narrowed.height < 8 {
                    continue
                }
                childClip = narrowed
            }

            if let children = copyArray(node, kAXChildrenAttribute), !children.isEmpty {
                let isTransparentWrapper = knownAnonymousWrapper
                    || (preloadedDirectLabel == nil && isAnonymousWrapper(node: node, rawRole: rawRole))
                let nextDepth = isTransparentWrapper ? current.logicalDepth : (current.logicalDepth + 1)
                let remainingCap = max(0, (maxVisited + 400) - totalQueued())
                let isTabOrRow = ["AXRow", "AXCell", "AXTab", "AXRadioButton"].contains(rawRole)
                let childLimit = isTabOrRow ? 5 : 80
                let childSlice = children.prefix(min(childLimit, remainingCap))
                for child in childSlice {
                    let nextItem = TraversalItem(
                        element: child,
                        logicalDepth: nextDepth,
                        isPopupMenu: entersPopupMenu,
                        isModalOverlay: entersModal,
                        inContentArea: entersContent,
                        clipRect: childClip,
                        occludingRects: entersPopupMenu ? [] : current.occludingRects
                    )
                    if entersPopupMenu || entersModal {
                        overlayQueue.append(nextItem)
                    } else if entersContent {
                        contentQueue.append(nextItem)
                    } else {
                        chromeQueue.append(nextItem)
                    }
                }
            }
        }
        if !truncatedByBudget && totalQueued() > 0 && collected.count < maxRawCollected {
            truncatedByBudget = true
        }

        // 1. Universal Spatial-Semantic Dominance NMS across all parent/child/duplicate AX candidates
        let deduplicated = SceneGraphGeometry.deduplicateBySpatialDominance(
            collected,
            box: \.box,
            role: \.role,
            label: \.label,
            editable: \.editable,
            focused: \.focused
        )

        // 2. Compute empirical 2D spatial grid `AXCoverage` across the full deduplicated window scene graph
        let coverage = SceneGraphGeometry.computeAXCoverage(
            controlBoxes: deduplicated.map(\.box),
            windowBox: windowBox
        )

        guard deduplicated.count > maxTotalElements else {
            return (deduplicated, coverage, uniqueRoleDescs, truncatedByBudget)
        }

        // 3. Spatial Salience Ranking: ensure focused/menu/modal (Tier 0), tabs/inputs (Tier 1), and main workspace controls (Tier 2)
        //    are never evicted by bottom peripheral status-bar badges (Tier 3), then restore natural BFS discovery order.
        let indexed = deduplicated.enumerated().map { (idx, item) in
            (
                idx: idx,
                tier: SceneGraphGeometry.spatialSalienceTier(
                    box: item.box,
                    role: item.role,
                    editable: item.editable,
                    focused: item.focused,
                    isOverlayOrMenu: item.isOverlayOrMenu,
                    windowBox: windowBox
                ),
                item: item
            )
        }
        let selected = indexed
            .sorted { lhs, rhs in
                if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                return lhs.idx < rhs.idx
            }
            .prefix(maxTotalElements)
            .sorted { $0.idx < $1.idx }
            .map(\.item)

        return (selected, coverage, uniqueRoleDescs, truncatedByBudget)
    }

    private func activeStandardWindow(of axApp: AXUIElement) -> AXUIElement? {
        if let focused = copyElement(axApp, kAXFocusedWindowAttribute) {
            return focused
        }
        if let main = copyElement(axApp, kAXMainWindowAttribute) {
            return main
        }
        if let wins = copyArray(axApp, kAXWindowsAttribute) {
            return wins.first { copyString($0, kAXSubroleAttribute) == kAXStandardWindowSubrole } ?? wins.first
        }
        return nil
    }

    @discardableResult
    private func ensureEnhancedAccessibilityIfNeeded(axApp: AXUIElement, pid: pid_t) -> Bool {
        guard !preparedPIDs.contains(pid) else { return false }
        preparedPIDs.insert(pid)
        _ = copyString(axApp, kAXRoleAttribute)
        var enabledAny = false
        for attr in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(axApp, attr as CFString, &settable) == .success,
                settable.boolValue
            {
                supportsManualAXPIDs.insert(pid)
                if AXUIElementSetAttributeValue(axApp, attr as CFString, kCFBooleanTrue) == .success {
                    enabledAny = true
                }
            }
        }
        return enabledAny
    }

    private func buildCandidate(
        axApp: AXUIElement,
        node: AXUIElement,
        rawRole: String,
        subrole: String,
        preloadedLabel: String? = nil,
        focusedElement: AXUIElement?,
        isFocused: Bool,
        isOverlayOrMenu: Bool,
        clipRect: CGRect,
        occludingRects: [CGRect],
        geometry: CaptureGeometry
    ) -> CandidateControl? {
        // Never emit entire containers/windows/webAreas/lists/tabgroups themselves as leaf badges
        if ["AXWindow", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXToolbar", "AXMenuBar", "AXMenu", "AXOutline", "AXTable", "AXList", "AXTabGroup"].contains(rawRole) {
            return nil
        }

        var effectiveNode = node
        var effectiveRawRole = rawRole
        var effectiveSubrole = subrole
        var effectiveSecure = isSecureRole(rawRole: rawRole, subrole: subrole)
        let actions = copyActions(node)
        var effectivePressable = actions.contains(kAXPressAction) || actions.contains(kAXConfirmAction) || actions.contains(kAXPickAction)
        var effectiveEditable = effectiveSecure
            || ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(rawRole)
            || subrole == "AXSearchField"
        let isTreeOrListRow = rawRole == "AXRow" || rawRole == "AXCell" || subrole == "AXOutlineRow" || subrole == "AXTableRow"
        var interactiveRole = Self.interestingRoles.contains(rawRole) || isTreeOrListRow
        var effectiveFocused = isFocused
        var customCleanRoleOverride: String?
        var prevalidatedBounds: CGRect?

        // Custom-Engine Leaf Control & Unmasked Hit-Test Promotion (`AXUnknown` / `AXGenericElement`):
        // Custom macOS views (AppKit informal accessibility subclasses, DirectUI, Qt) often expose `AXUnknown` leaves
        // with `actions == []` (and sometimes `accessibilityChildren == nil` masking an embedded `NSTextField`/`NSControl`),
        // while still answering `AXUIElementCopyElementAtPosition` and/or providing OS-localized `AXRoleDescription`!
        if !effectivePressable && !effectiveEditable && !effectiveFocused && !interactiveRole {
            guard ["AXUnknown", "AXGenericElement"].contains(rawRole),
                let directLabel = preloadedLabel,
                !directLabel.isEmpty,
                (copyArray(node, kAXChildrenAttribute) ?? []).isEmpty,
                let outerBounds = copyBounds(node),
                outerBounds.width <= 420,
                outerBounds.height <= 84
            else {
                return nil
            }
            let outerVisible = outerBounds.intersection(clipRect)
            guard !outerVisible.isNull,
                outerVisible.width >= 6,
                outerVisible.height >= 6,
                !occludingRects.contains(where: { $0.contains(CGPoint(x: outerVisible.midX, y: outerVisible.midY)) })
            else {
                return nil
            }

            var promotedFromHit = false
            var hitRef: AXUIElement?
            if AXUIElementCopyElementAtPosition(axApp, Float(outerVisible.midX), Float(outerVisible.midY), &hitRef) == .success,
                let hitEl = hitRef,
                !CFEqual(hitEl, node)
            {
                let hitRole = copyString(hitEl, kAXRoleAttribute) ?? ""
                let hitSub = copyString(hitEl, kAXSubroleAttribute) ?? ""
                if !["", "AXWindow", "AXApplication"].contains(hitRole),
                    let hitBounds = copyBounds(hitEl),
                    outerBounds.insetBy(dx: -6, dy: -6).contains(hitBounds)
                {
                    let hitSec = isSecureRole(rawRole: hitRole, subrole: hitSub)
                    let hitEdit = hitSec || ObservationHandleStore.supportsDirectTextEditing(hitEl, rawRole: hitRole, subrole: hitSub)
                    let hitActs = copyActions(hitEl)
                    let hitPress = hitActs.contains(kAXPressAction) || hitActs.contains(kAXConfirmAction) || hitActs.contains(kAXPickAction)
                    let hitInteractive = Self.interestingRoles.contains(hitRole)
                    if hitEdit || hitPress || hitInteractive {
                        effectiveNode = hitEl
                        effectiveRawRole = hitRole
                        effectiveSubrole = hitSub
                        effectiveSecure = hitSec
                        effectiveEditable = hitEdit
                        effectivePressable = hitPress
                        interactiveRole = hitInteractive
                        effectiveFocused = isFocused || (focusedElement.map { CFEqual($0, hitEl) } ?? false)
                        prevalidatedBounds = hitBounds
                        promotedFromHit = true
                    }
                }
            }

            if !promotedFromHit {
                let roleDesc = (copyString(node, kAXRoleDescriptionAttribute) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if Self.localizedContainerRoleDescriptions.contains(roleDesc) {
                    return nil
                }
                if ObservationHandleStore.supportsDirectTextEditing(node, rawRole: rawRole, subrole: subrole)
                    || Self.localizedEditableRoleDescriptions.contains(roleDesc)
                {
                    effectiveEditable = true
                    customCleanRoleOverride = "textfield"
                    prevalidatedBounds = outerBounds
                } else if Self.localizedButtonRoleDescriptions.contains(roleDesc)
                    || (roleDesc.isEmpty && outerVisible.width <= 48 && outerVisible.height <= 48)
                {
                    effectivePressable = true
                    customCleanRoleOverride = "button"
                    prevalidatedBounds = outerBounds
                } else {
                    return nil
                }
            }
        }

        guard effectivePressable || effectiveEditable || effectiveFocused || interactiveRole else { return nil }
        guard let quartzBounds = prevalidatedBounds ?? copyBounds(effectiveNode) else { return nil }

        let visibleBounds = quartzBounds.intersection(clipRect)
        guard !visibleBounds.isNull,
            visibleBounds.width >= 6,
            visibleBounds.height >= 6,
            // Tree/list rows must look like selectable rows (not giant multi-pane containers)
            (!isTreeOrListRow || visibleBounds.height <= 96),
            // Cull controls whose center point is physically occluded by a higher-Z window or modal sheet
            !occludingRects.contains(where: { $0.contains(CGPoint(x: visibleBounds.midX, y: visibleBounds.midY)) }),
            // Ignore huge full-window background groups that accidentally expose AXPress
            !(["AXGroup", "AXGenericElement", "AXUnknown"].contains(effectiveRawRole)
                && visibleBounds.width > geometry.quartzFrame.width * 0.65
                && visibleBounds.height > geometry.quartzFrame.height * 0.55),
            let normBox = geometry.toNormalized(visibleBounds)
        else { return nil }

        var label: String
        if !CFEqual(effectiveNode, node) {
            let innerLabel = aggregatedLabel(for: effectiveNode, rawRole: effectiveRawRole)
            label = innerLabel.isEmpty ? (preloadedLabel ?? "") : innerLabel
        } else {
            label = preloadedLabel ?? aggregatedLabel(for: effectiveNode, rawRole: effectiveRawRole)
        }
        if label.isEmpty {
            switch effectiveSubrole {
            case "AXCloseButton": label = "关闭窗口"
            case "AXMinimizeButton": label = "最小化窗口"
            case "AXFullScreenButton", "AXZoomButton": label = "缩放或全屏窗口"
            default: break
            }
        }
        let rawVal = effectiveSecure ? nil : copyString(effectiveNode, kAXValueAttribute)

        // Filter out completely unlabeled generic containers or unlabeled tree/table structural rows (even if focused wrapper!)
        let isGenericContainer = ["AXGroup", "AXGenericElement", "AXUnknown"].contains(effectiveRawRole) && customCleanRoleOverride == nil
        if label.isEmpty && rawVal == nil && !effectiveEditable && (isGenericContainer || isTreeOrListRow) {
            return nil
        }

        let enabled = (copyValue(effectiveNode, kAXEnabledAttribute) as? Bool) ?? true
        let cleanRole = customCleanRoleOverride ?? Self.shortRoleName(rawRole: effectiveRawRole, subrole: effectiveSubrole)
        let trimmedVal: String?
        if effectiveSecure {
            trimmedVal = nil
        } else if let v = rawVal?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            trimmedVal = String(v.prefix(80))
        } else {
            trimmedVal = nil
        }

        return CandidateControl(
            handle: effectiveNode,
            rawRole: effectiveRawRole,
            role: cleanRole,
            label: label,
            value: trimmedVal,
            visibleQuartzBounds: visibleBounds,
            box: normBox,
            enabled: enabled,
            focused: effectiveFocused,
            secure: effectiveSecure,
            pressable: effectivePressable,
            editable: effectiveEditable,
            isOverlayOrMenu: isOverlayOrMenu
        )
    }

    private static let localizedEditableRoleDescriptions: Set<String> = {
        var set: Set<String> = ["text field", "search field", "search text field", "text area", "文本框", "文本栏", "搜索栏", "搜索文本栏", "编辑框"]
        for desc in [
            NSAccessibility.Role.textField.description(with: nil),
            NSAccessibility.Role.textField.description(with: .searchField),
            NSAccessibility.Role.textArea.description(with: nil),
            NSAccessibility.Role.comboBox.description(with: nil),
        ] {
            if let s = desc?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty {
                set.insert(s)
            }
        }
        return set
    }()

    private static let localizedButtonRoleDescriptions: Set<String> = {
        var set: Set<String> = ["button", "pop up button", "menu button", "radio button", "check box", "tab", "按钮", "弹出式按钮", "单选按钮", "复选框"]
        for desc in [
            NSAccessibility.Role.button.description(with: nil),
            NSAccessibility.Role.popUpButton.description(with: nil),
            NSAccessibility.Role.menuButton.description(with: nil),
            NSAccessibility.Role.radioButton.description(with: nil),
            NSAccessibility.Role.checkBox.description(with: nil),
        ] {
            if let s = desc?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty {
                set.insert(s)
            }
        }
        return set
    }()

    private static let localizedContainerRoleDescriptions: Set<String> = {
        var set: Set<String> = ["group", "panel", "outline", "scroll area", "split group", "window", "面板", "组", "外框", "滚动区域"]
        for desc in [
            NSAccessibility.Role.group.description(with: nil),
            NSAccessibility.Role.outline.description(with: nil),
            NSAccessibility.Role.scrollArea.description(with: nil),
            NSAccessibility.Role.splitGroup.description(with: nil),
            NSAccessibility.Role.window.description(with: nil),
        ] {
            if let s = desc?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty {
                set.insert(s)
            }
        }
        return set
    }()

    private static let interestingRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXSecureTextField", "AXTextArea",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
        "AXTab", "AXRadioGroup", "AXComboBox", "AXSlider", "AXRow", "AXCell",
    ]

    private static func shortRoleName(rawRole: String, subrole: String) -> String {
        if subrole == "AXSearchField" { return "searchfield" }
        if subrole == "AXSecureTextField" || rawRole == "AXSecureTextField" { return "password" }
        if subrole == "AXOutlineRow" { return "treeitem" }
        if rawRole.hasPrefix("AX") {
            return String(rawRole.dropFirst(2)).lowercased()
        }
        return rawRole.lowercased()
    }

    private func isSecureElement(_ el: AXUIElement) -> Bool {
        let role = copyString(el, kAXRoleAttribute) ?? ""
        let sub = copyString(el, kAXSubroleAttribute) ?? ""
        return isSecureRole(rawRole: role, subrole: sub)
    }

    private func isSecureRole(rawRole: String, subrole: String) -> Bool {
        rawRole == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    private func isAnonymousWrapper(node: AXUIElement, rawRole: String) -> Bool {
        guard ["AXGroup", "AXLayoutArea", "AXSplitGroup", "AXScrollArea", "AXWebArea", "AXList", "AXOutline", "AXTable", "AXTabGroup", "AXToolbar"].contains(rawRole) else {
            return false
        }
        let title = copyString(node, kAXTitleAttribute) ?? ""
        let desc = copyString(node, kAXDescriptionAttribute) ?? ""
        return title.isEmpty && desc.isEmpty
    }

    /// Aggregates AXTitle, AXDescription, AXHelp (macOS toolTip), AXPlaceholderValue, or child AXStaticText.
    private func aggregatedLabel(for element: AXUIElement, rawRole: String) -> String {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, "AXPlaceholderValue"] {
            if let s = copyString(element, key)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        if rawRole == kAXStaticTextRole,
            let v = copyString(element, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !v.isEmpty
        {
            return v
        }
        // Look up to 2 levels down for child static text or leaf custom-view text labels inside buttons/links/tabs/rows
        if let children = copyArray(element, kAXChildrenAttribute) {
            var pieces: [String] = []
            for child in children.prefix(6) {
                let cRole = copyString(child, kAXRoleAttribute) ?? ""
                if cRole == kAXStaticTextRole || (cRole == "AXUnknown" && (copyArray(child, kAXChildrenAttribute) ?? []).isEmpty),
                    let v = (copyString(child, kAXValueAttribute) ?? copyString(child, kAXTitleAttribute) ?? copyString(child, kAXDescriptionAttribute))?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    !v.isEmpty
                {
                    pieces.append(v)
                } else if let grand = copyArray(child, kAXChildrenAttribute) {
                    for g in grand.prefix(4) {
                        let gRole = copyString(g, kAXRoleAttribute) ?? ""
                        guard gRole == kAXStaticTextRole || (gRole == "AXUnknown" && (copyArray(g, kAXChildrenAttribute) ?? []).isEmpty) else {
                            continue
                        }
                        if let v = (copyString(g, kAXValueAttribute) ?? copyString(g, kAXTitleAttribute) ?? copyString(g, kAXDescriptionAttribute))?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                            !v.isEmpty
                        {
                            pieces.append(v)
                        }
                    }
                }
                if pieces.count >= 3 { break }
            }
            if !pieces.isEmpty {
                return pieces.joined(separator: " ")
            }
        }
        return ""
    }

    private func copyValue(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private func copyString(_ element: AXUIElement, _ key: String) -> String? {
        copyValue(element, key) as? String
    }

    private func copyElement(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        guard let v = copyValue(element, key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func copyArray(_ element: AXUIElement, _ key: String) -> [AXUIElement]? {
        copyValue(element, key) as? [AXUIElement]
    }

    private func copyActions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    private func copyBounds(_ element: AXUIElement) -> CGRect? {
        guard let posVal = copyValue(element, kAXPositionAttribute), CFGetTypeID(posVal) == AXValueGetTypeID(),
            let sizeVal = copyValue(element, kAXSizeAttribute), CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
            AXValueGetValue(sizeVal as! AXValue, .cgSize, &size),
            size.width > 0, size.height > 0
        else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
