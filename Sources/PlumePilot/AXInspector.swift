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
        let inContentArea: Bool
        let clipRect: CGRect
        let occludingRects: [CGRect]
    }

    private struct CandidateControl {
        let handle: AXUIElement
        let role: String
        let label: String
        let value: String?
        let box: NormalizedRect
        let enabled: Bool
        let focused: Bool
        let secure: Bool
        let pressable: Bool
        let editable: Bool
    }

    private var preparedPIDs: Set<pid_t> = []
    private var confirmedSparseAXPIDs: Set<pid_t> = []
    private var latestObservationID: UInt64 = 0
    private var refElements: [String: AXUIElement] = [:]
    private var latestSnapshot: UIContextSnapshot?
    private var lastExternalPID: pid_t?

    func recordExternalFrontApp(pid: pid_t) {
        if pid != getpid() {
            lastExternalPID = pid
        }
    }

    func resolveTargetApp(geometry: CaptureGeometry) -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            lastExternalPID = front.processIdentifier
            return front
        }
        // If PlumePilot's HUD or Debug Panel is currently focused, find the topmost visible user app on the Primary Display!
        let ownPID = getpid()
        if let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in entries {
                guard entry[kCGWindowLayer as String] as? Int == 0,
                    let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                    pid != ownPID,
                    !Self.isSystemOverlayProcess(entry[kCGWindowOwnerName as String] as? String),
                    (entry[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.1,
                    let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                    let rect = CGRect(dictionaryRepresentation: boundsDict),
                    rect.width >= 60, rect.height >= 40,
                    rect.intersects(geometry.quartzFrame),
                    let app = NSRunningApplication(processIdentifier: pid)
                else { continue }
                return app
            }
        }
        if let pid = lastExternalPID, let app = NSRunningApplication(processIdentifier: pid) {
            return app
        }
        return nil
    }

    func resolveExternalApp(at quartzPoint: CGPoint, geometry: CaptureGeometry) -> NSRunningApplication? {
        if let pid = externalWindowOwnerPID(at: quartzPoint),
            pid != getpid(),
            let app = NSRunningApplication(processIdentifier: pid)
        {
            return app
        }
        return resolveTargetApp(geometry: geometry)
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

        // 1. Open right-click context menus (`AXMenu` children directly under `axApp`)
        //    + open menu-bar dropdown menus get highest priority (never occluded!)
        if let appChildren = copyArray(axApp, kAXChildrenAttribute) {
            for child in appChildren where copyString(child, kAXRoleAttribute) == "AXMenu" {
                queue.append(
                    TraversalItem(
                        element: child,
                        logicalDepth: 0,
                        isPopupMenu: true,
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
            for item in menuItems {
                if let subMenus = copyArray(item, kAXChildrenAttribute), !subMenus.isEmpty {
                    for sub in subMenus {
                        queue.append(
                            TraversalItem(
                                element: sub,
                                logicalDepth: 0,
                                isPopupMenu: true,
                                inContentArea: true,
                                clipRect: geometry.quartzFrame,
                                occludingRects: []
                            )
                        )
                    }
                }
            }
        }

        // 2. WindowServer Z-order occlusion rectangles sitting strictly IN FRONT OF target `pid`'s frontmost window
        let externalOccludingRects = Self.occludingWindowRectsInFront(ofPID: pid, geometry: geometry)

        // 3. Select ONLY the single frontmost standard window + any active transient sheets/dialogs/popovers!
        //    Never traverse background standard windows (`kAXStandardWindowSubrole`) stacked behind the active window.
        var primaryStandardWin: AXUIElement?
        if let focusedWin = copyElement(axApp, kAXFocusedWindowAttribute) {
            let winRect = copyBounds(focusedWin)
            if winRect == nil || winRect!.intersects(geometry.quartzFrame) {
                primaryStandardWin = focusedWin
            }
        }

        let allWins = copyArray(axApp, kAXWindowsAttribute) ?? []
        if primaryStandardWin == nil {
            primaryStandardWin = allWins.first { w in
                guard let rect = copyBounds(w) else { return false }
                return rect.intersects(geometry.quartzFrame)
            }
        }

        // Collect transient modal dialogs / sheets / popovers belonging to this app (placed in front of standard window)
        var modalOccludingRects: [CGRect] = []
        for w in allWins.prefix(6) {
            if let primary = primaryStandardWin, CFEqual(primary, w) { continue }
            let role = copyString(w, kAXRoleAttribute) ?? ""
            let subrole = copyString(w, kAXSubroleAttribute) ?? ""
            let isTransientOverlay = ["AXSheet", "AXPopover"].contains(role)
                || ["AXDialog", "AXSystemDialog", "AXFloatingWindow"].contains(subrole)
            guard isTransientOverlay,
                let rect = copyBounds(w),
                rect.intersects(geometry.quartzFrame)
            else { continue }
            windowRoots.append(w)
            let clipped = rect.intersection(geometry.quartzFrame)
            modalOccludingRects.append(clipped)
            queue.append(
                TraversalItem(
                    element: w,
                    logicalDepth: 0,
                    isPopupMenu: false,
                    inContentArea: true,
                    clipRect: clipped,
                    occludingRects: externalOccludingRects
                )
            )
        }

        // Enqueue the single frontmost standard window, culling any region covered by higher-Z windows or modal dialogs
        if let mainWin = primaryStandardWin {
            windowRoots.append(mainWin)
            windowTitle = copyString(mainWin, kAXTitleAttribute)
            let winRect = copyBounds(mainWin)
            if let rect = winRect {
                windowBox = geometry.toNormalized(rect)
            }
            let clip = winRect.map { $0.intersection(geometry.quartzFrame) } ?? geometry.quartzFrame
            queue.append(
                TraversalItem(
                    element: mainWin,
                    logicalDepth: 0,
                    isPopupMenu: false,
                    inContentArea: false,
                    clipRect: clip,
                    occludingRects: externalOccludingRects + modalOccludingRects
                )
            )
        }

        if windowBox == nil, let cgBounds = Self.frontmostWindowBounds(ofPID: pid, geometry: geometry) {
            windowBox = geometry.toNormalized(cgBounds)
        }

        var merged = traverseWindowRoots(
            initialQueue: queue,
            focusedElement: focusedElement,
            geometry: geometry,
            budgetMs: 155
        )

        if merged.count > 4 {
            confirmedSparseAXPIDs.remove(pid)
        }

        // Electron/Chromium reflow resilience: if a full-sized standard window returned <= 4 shell controls
        // (e.g., only Close/Minimize/Zoom traffic-light buttons while AXWebArea was rebuilding after a shortcut),
        // wait 90ms and re-sample once—unless this PID was already confirmed to be a sparse/non-AX custom UI app.
        if primaryStandardWin != nil, merged.count <= 4, !confirmedSparseAXPIDs.contains(pid), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(90))
            let retryFocused = copyElement(axApp, kAXFocusedUIElementAttribute) ?? focusedElement
            let retryMerged = traverseWindowRoots(
                initialQueue: queue,
                focusedElement: retryFocused,
                geometry: geometry,
                budgetMs: 155
            )
            if retryMerged.count > merged.count {
                merged = retryMerged
                if merged.count > 4 {
                    confirmedSparseAXPIDs.remove(pid)
                }
            } else {
                confirmedSparseAXPIDs.insert(pid)
            }
        }

        var elements: [UIElementSnapshot] = []
        elements.reserveCapacity(merged.count)
        var handleMap: [String: AXUIElement] = [:]
        var focusedRef: String?

        for (idx, item) in merged.enumerated() {
            let refID = "\(idx + 1)"
            let snap = UIElementSnapshot(
                ref: refID,
                role: item.role,
                label: item.label,
                value: item.value,
                box: item.box,
                enabled: item.enabled,
                focused: item.focused,
                secure: item.secure,
                pressable: item.pressable,
                editable: item.editable
            )
            elements.append(snap)
            handleMap[refID] = item.handle
            if item.focused {
                focusedRef = refID
            }
        }

        self.latestObservationID = observationID
        self.refElements = handleMap
        let (runningApps, openWindows) = Self.collectWorkspaceSummary(geometry: geometry)
        let ctx = UIContextSnapshot(
            observationID: observationID,
            frontmostApp: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            windowBox: windowBox,
            focusedRef: focusedRef,
            focusedSecure: focusedSecure,
            runningApps: runningApps,
            openWindows: openWindows,
            elements: elements
        )
        self.latestSnapshot = ctx
        return ctx
    }

    private static func isSystemOverlayProcess(_ ownerName: String?) -> Bool {
        guard let name = ownerName else { return false }
        return ["WindowManager", "Window Server", "Dock", "Control Center", "Notification Center", "Wallpaper"].contains(name)
    }

    /// WindowServer fallback bounds for custom/borderless apps that do not expose an `AXWindow` geometry attribute.
    private static func frontmostWindowBounds(ofPID targetPID: pid_t, geometry: CaptureGeometry) -> CGRect? {
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for entry in entries {
            guard let wPID = entry[kCGWindowOwnerPID as String] as? Int32,
                wPID == targetPID,
                let layer = entry[kCGWindowLayer as String] as? Int,
                layer >= 0 && layer <= 20,
                (entry[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.1,
                let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict),
                rect.width >= 80, rect.height >= 80,
                rect.intersects(geometry.quartzFrame)
            else { continue }
            return rect.intersection(geometry.quartzFrame)
        }
        return nil
    }

    /// Returns WindowServer bounds of any visible opaque external windows sitting strictly ABOVE `targetPID`'s frontmost window.
    private static func occludingWindowRectsInFront(ofPID targetPID: pid_t, geometry: CaptureGeometry) -> [CGRect] {
        let ownPID = getpid()
        var occluders: [CGRect] = []
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        for entry in entries {
            guard let wPID = entry[kCGWindowOwnerPID as String] as? Int32,
                wPID != ownPID,
                let layer = entry[kCGWindowLayer as String] as? Int,
                layer >= 0 && layer <= 20,
                !isSystemOverlayProcess(entry[kCGWindowOwnerName as String] as? String),
                (entry[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.1,
                let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict),
                rect.width >= 60, rect.height >= 40,
                rect.intersects(geometry.quartzFrame)
            else { continue }

            if wPID == targetPID {
                // Reached target app's frontmost window in WindowServer Z-order!
                break
            }
            occluders.append(rect.intersection(geometry.quartzFrame))
        }
        return occluders
    }

    private static func collectWorkspaceSummary(geometry: CaptureGeometry) -> (runningApps: [String], openWindows: [String]) {
        let ownPID = getpid()
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID }
            .compactMap { $0.localizedName.map { UIElementSnapshot.sanitizeText($0, maxLength: 40) } }
            .filter { !$0.isEmpty }
        let uniqueApps = Array(NSOrderedSet(array: apps)) as? [String] ?? apps

        var windowSummaries: [String] = []
        if let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in entries {
                guard entry[kCGWindowLayer as String] as? Int == 0,
                    let wPID = entry[kCGWindowOwnerPID as String] as? Int32,
                    wPID != ownPID,
                    let rawOwner = entry[kCGWindowOwnerName as String] as? String,
                    !isSystemOverlayProcess(rawOwner),
                    (entry[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.1,
                    let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                    let rect = CGRect(dictionaryRepresentation: boundsDict),
                    rect.width >= 120, rect.height >= 80
                else { continue }
                let owner = UIElementSnapshot.sanitizeText(rawOwner, maxLength: 36)
                guard !owner.isEmpty else { continue }
                let rawTitle = (entry[kCGWindowName as String] as? String) ?? ""
                let title = UIElementSnapshot.sanitizeText(rawTitle, maxLength: 48)
                let screenTag = rect.intersects(geometry.quartzFrame) ? "主屏" : "副屏"
                let summary = title.isEmpty
                    ? "\(owner) [\(screenTag)]"
                    : "\(owner): \"\(title)\" [\(screenTag)]"
                if !windowSummaries.contains(summary) {
                    windowSummaries.append(summary)
                }
                if windowSummaries.count >= 12 { break }
            }
        }
        return (uniqueApps, windowSummaries)
    }

    /// Resolves a `#ref` to its live Quartz center point and verifies the element still exists on the primary display.
    func resolveCenter(forRef rawRef: String, geometry: CaptureGeometry) -> (point: CGPoint, secure: Bool)? {
        let ref = UIElementSnapshot.normalizeRef(rawRef)
        guard let el = refElements[ref],
            let rect = copyBounds(el),
            rect.intersects(geometry.quartzFrame)
        else { return nil }
        let clipped = rect.intersection(geometry.quartzFrame)
        guard !clipped.isEmpty else { return nil }
        let center = CGPoint(x: clipped.midX, y: clipped.midY)
        return (center, isSecureElement(el))
    }

    /// Tier-1 Zero-Offset Native Action:
    /// - For buttons, links, menu items, checkboxes, radios, and tabs: invokes `kAXPressAction` directly on the live `AXUIElement`
    ///   (zero coordinate offset, works even on small icons or partially overlapped controls!).
    /// - For editable text fields: sets `kAXFocusedAttribute = true` and returns `pressed = false` so `DesktopActuator`
    ///   also delivers a crisp click at `center` to place the text caret reliably.
    func performNativePressIfSupported(
        forRef rawRef: String,
        geometry: CaptureGeometry
    ) -> (pressed: Bool, center: CGPoint, secure: Bool)? {
        let ref = UIElementSnapshot.normalizeRef(rawRef)
        guard let el = refElements[ref],
            let rect = copyBounds(el),
            rect.intersects(geometry.quartzFrame)
        else { return nil }

        let clipped = rect.intersection(geometry.quartzFrame)
        guard !clipped.isEmpty else { return nil }
        let center = CGPoint(x: clipped.midX, y: clipped.midY)

        let rawRole = copyString(el, kAXRoleAttribute) ?? ""
        let subrole = copyString(el, kAXSubroleAttribute) ?? ""
        let secure = isSecureRole(rawRole: rawRole, subrole: subrole)
        if secure {
            return (false, center, true)
        }

        let editable = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(rawRole)
            || subrole == "AXSearchField"
        if editable {
            _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return (false, center, false)
        }

        let actions = copyActions(el)
        if actions.contains(kAXPressAction),
            AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
        {
            return (true, center, false)
        }
        return (false, center, false)
    }

    /// Hit-tests a Quartz global coordinate against the topmost EXTERNAL application (`ownerPID != getpid()`)
    /// at that location. Never uses `AXUIElementCreateSystemWide()` so we never hit our own fullscreen Canopy/HUD
    /// and never trigger in-process AppKit `NSAccessibility` callbacks on a background Swift Actor thread!
    func inspectHit(at quartzPoint: CGPoint) -> (label: String, role: String, secure: Bool)? {
        guard AXIsProcessTrusted() else { return nil }
        guard let targetPID = externalWindowOwnerPID(at: quartzPoint),
            targetPID != getpid()
        else { return nil }

        let targetApp = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(targetApp, 0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(targetApp, Float(quartzPoint.x), Float(quartzPoint.y), &hit) == .success,
            let target = hit
        else { return nil }
        let role = copyString(target, kAXRoleAttribute) ?? ""
        let secure = isSecureElement(target)
        let label = aggregatedLabel(for: target, rawRole: role)
        return (label, role, secure)
    }

    private func externalWindowOwnerPID(at quartzPoint: CGPoint) -> pid_t? {
        let ownPID = getpid()
        if let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in entries {
                guard let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                    pid != ownPID,
                    !Self.isSystemOverlayProcess(entry[kCGWindowOwnerName as String] as? String),
                    (entry[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.1,
                    let layer = entry[kCGWindowLayer as String] as? Int,
                    layer >= 0 && layer <= 105,
                    let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                    let rect = CGRect(dictionaryRepresentation: boundsDict),
                    rect.contains(quartzPoint)
                else { continue }
                return pid
            }
        }
        if let pid = lastExternalPID, pid != ownPID {
            return pid
        }
        return nil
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
        initialQueue: [TraversalItem],
        focusedElement: AXUIElement?,
        geometry: CaptureGeometry,
        budgetMs: Int
    ) -> [CandidateControl] {
        let maxTotalElements = 130
        let maxPriorityElements = 95
        let maxChromeInitial = 35
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(budgetMs))
        var queue = initialQueue
        var visited = 0

        var priorityCandidates: [CandidateControl] = []
        var chromeCandidates: [CandidateControl] = []
        priorityCandidates.reserveCapacity(maxPriorityElements)
        chromeCandidates.reserveCapacity(50)

        var head = 0
        while head < queue.count,
            visited < 2800,
            priorityCandidates.count < maxPriorityElements,
            ContinuousClock.now < deadline
        {
            let current = queue[head]
            head += 1
            visited += 1

            let node = current.element
            let rawRole = copyString(node, kAXRoleAttribute) ?? ""
            let subrole = copyString(node, kAXSubroleAttribute) ?? ""
            let isFocused = focusedElement.map { CFEqual($0, node) } ?? false

            let entersPopupMenu = current.isPopupMenu || rawRole == "AXMenu"
            let entersContent = current.inContentArea
                || entersPopupMenu
                || ["AXWebArea", "AXScrollArea", "AXLayoutArea", "AXOutline", "AXTable", "AXList", "AXSheet", "AXPopover"].contains(rawRole)
            let isMenuControl = entersPopupMenu || rawRole == "AXMenuItem"

            if let candidate = buildCandidate(
                node: node,
                rawRole: rawRole,
                subrole: subrole,
                isFocused: isFocused,
                clipRect: current.clipRect,
                occludingRects: entersPopupMenu ? [] : current.occludingRects,
                geometry: geometry
            ) {
                if isFocused || isMenuControl || entersContent {
                    priorityCandidates.append(candidate)
                } else if chromeCandidates.count < 60 {
                    chromeCandidates.append(candidate)
                }
            }

            guard current.logicalDepth < 18 else { continue }
            // Skip descending into leaf controls whose child StaticText we already aggregated.
            // Note: `AXTab` and `AXRadioButton` (used for browser/IDE tabs) are allowed to descend up to 4 children
            // so inline tab action buttons (such as a tab's `×` Close button) are discovered!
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
                let isTransparentWrapper = isAnonymousWrapper(node: node, rawRole: rawRole)
                let nextDepth = isTransparentWrapper ? current.logicalDepth : (current.logicalDepth + 1)
                let remainingCap = max(0, 3000 - queue.count)
                let isTabOrRow = ["AXRow", "AXCell", "AXTab", "AXRadioButton"].contains(rawRole)
                let childLimit = isTabOrRow ? 5 : 80
                let childSlice = children.prefix(min(childLimit, remainingCap))
                for child in childSlice {
                    queue.append(
                        TraversalItem(
                            element: child,
                            logicalDepth: nextDepth,
                            isPopupMenu: entersPopupMenu,
                            inContentArea: entersContent,
                            clipRect: childClip,
                            occludingRects: entersPopupMenu ? [] : current.occludingRects
                        )
                    )
                }
            }
        }

        let chromeQuota = max(maxChromeInitial, maxTotalElements - priorityCandidates.count)
        let rawMerged = priorityCandidates + chromeCandidates.prefix(min(chromeQuota, max(0, maxTotalElements - priorityCandidates.count)))
        return Self.deduplicateOverlappingCandidates(rawMerged)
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
                if AXUIElementSetAttributeValue(axApp, attr as CFString, kCFBooleanTrue) == .success {
                    enabledAny = true
                }
            }
        }
        return enabledAny
    }

    private func buildCandidate(
        node: AXUIElement,
        rawRole: String,
        subrole: String,
        isFocused: Bool,
        clipRect: CGRect,
        occludingRects: [CGRect],
        geometry: CaptureGeometry
    ) -> CandidateControl? {
        // Never emit entire containers/windows/webAreas/lists/tabgroups themselves as leaf badges
        if ["AXWindow", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXToolbar", "AXMenuBar", "AXMenu", "AXOutline", "AXTable", "AXList", "AXTabGroup"].contains(rawRole) {
            return nil
        }

        let secure = isSecureRole(rawRole: rawRole, subrole: subrole)
        let actions = copyActions(node)
        let pressable = actions.contains(kAXPressAction) || actions.contains(kAXConfirmAction) || actions.contains(kAXPickAction)
        let editable = secure || ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(rawRole)
            || subrole == "AXSearchField"
        let isTreeOrListRow = rawRole == "AXRow" || rawRole == "AXCell" || subrole == "AXOutlineRow" || subrole == "AXTableRow"
        let interactiveRole = Self.interestingRoles.contains(rawRole) || isTreeOrListRow

        guard pressable || editable || isFocused || interactiveRole else { return nil }
        guard let quartzBounds = copyBounds(node) else { return nil }

        let visibleBounds = quartzBounds.intersection(clipRect)
        guard !visibleBounds.isNull,
            visibleBounds.width >= 6,
            visibleBounds.height >= 6,
            // Tree/list rows must look like selectable rows (not giant multi-pane containers)
            (!isTreeOrListRow || visibleBounds.height <= 96),
            // Cull controls whose center point is physically occluded by a higher-Z window or modal sheet
            !occludingRects.contains(where: { $0.contains(CGPoint(x: visibleBounds.midX, y: visibleBounds.midY)) }),
            // Ignore huge full-window background groups that accidentally expose AXPress
            !(["AXGroup", "AXGenericElement", "AXUnknown"].contains(rawRole)
                && visibleBounds.width > geometry.quartzFrame.width * 0.65
                && visibleBounds.height > geometry.quartzFrame.height * 0.55),
            let normBox = geometry.toNormalized(visibleBounds)
        else { return nil }

        var label = aggregatedLabel(for: node, rawRole: rawRole)
        if label.isEmpty {
            switch subrole {
            case "AXCloseButton": label = "关闭窗口"
            case "AXMinimizeButton": label = "最小化窗口"
            case "AXFullScreenButton", "AXZoomButton": label = "缩放或全屏窗口"
            default: break
            }
        }
        let rawVal = secure ? nil : copyString(node, kAXValueAttribute)

        // Filter out completely unlabeled generic containers or unlabeled tree/table structural rows (even if focused wrapper!)
        let isGenericContainer = ["AXGroup", "AXGenericElement", "AXUnknown"].contains(rawRole)
        if label.isEmpty && rawVal == nil && !editable && (isGenericContainer || isTreeOrListRow) {
            return nil
        }

        let enabled = (copyValue(node, kAXEnabledAttribute) as? Bool) ?? true
        let cleanRole = Self.shortRoleName(rawRole: rawRole, subrole: subrole)
        let trimmedVal: String?
        if secure {
            trimmedVal = nil
        } else if let v = rawVal?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            trimmedVal = String(v.prefix(80))
        } else {
            trimmedVal = nil
        }

        return CandidateControl(
            handle: node,
            role: cleanRole,
            label: label,
            value: trimmedVal,
            box: normBox,
            enabled: enabled,
            focused: isFocused,
            secure: secure,
            pressable: pressable,
            editable: editable
        )
    }

    /// Eliminates redundant wrapper `[group]` badges that sit on the exact same center (`<= 6` normalized units)
    /// as a concrete interactive child control (`button`, `link`, `textfield`, `menuitem`, `radiobutton`, etc.),
    /// cutting noisy duplicate badges by ~30% in Electron/Web apps.
    private static func deduplicateOverlappingCandidates(_ list: [CandidateControl]) -> [CandidateControl] {
        guard list.count > 1 else { return list }
        var kept: [CandidateControl] = []
        kept.reserveCapacity(list.count)

        for candidate in list {
            let cCenter = candidate.box.center
            let cIsGroup = (candidate.role == "group" || candidate.role == "genericelement" || candidate.role == "unknown")

            if let existingIdx = kept.firstIndex(where: { existing in
                let eCenter = existing.box.center
                let closeCenter = abs(eCenter.x - cCenter.x) <= 6 && abs(eCenter.y - cCenter.y) <= 6
                guard closeCenter else { return false }
                let eIsGroup = (existing.role == "group" || existing.role == "genericelement" || existing.role == "unknown")
                if cIsGroup != eIsGroup {
                    return true
                }
                return existing.role == candidate.role && existing.label == candidate.label
            }) {
                let existing = kept[existingIdx]
                let eIsGroup = (existing.role == "group" || existing.role == "genericelement" || existing.role == "unknown")
                // Replace generic wrapper group with concrete child control!
                if eIsGroup && !cIsGroup {
                    kept[existingIdx] = candidate
                }
                continue
            }
            kept.append(candidate)
        }
        return kept
    }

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
        guard ["AXGroup", "AXLayoutArea", "AXSplitGroup", "AXScrollArea", "AXWebArea", "AXList", "AXOutline", "AXTable"].contains(rawRole) else {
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
        // Look up to 2 levels down for child static text labels inside buttons/links/tabs/menu items
        if let children = copyArray(element, kAXChildrenAttribute) {
            var pieces: [String] = []
            for child in children.prefix(6) {
                let cRole = copyString(child, kAXRoleAttribute) ?? ""
                if cRole == kAXStaticTextRole,
                    let v = (copyString(child, kAXValueAttribute) ?? copyString(child, kAXTitleAttribute))?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    !v.isEmpty
                {
                    pieces.append(v)
                } else if let grand = copyArray(child, kAXChildrenAttribute) {
                    for g in grand.prefix(4) where copyString(g, kAXRoleAttribute) == kAXStaticTextRole {
                        if let v = copyString(g, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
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
