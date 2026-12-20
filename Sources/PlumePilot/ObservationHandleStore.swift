import AppKit
import ApplicationServices
import Foundation
import PlumeCore

struct LiveAXHandleEntry: @unchecked Sendable {
    let handle: AXUIElement
    let rawRole: String
    let role: String
    let label: String
    let snapshotBox: NormalizedRect
    let snapshotActivationPoint: NormalizedPoint
    let hasCompetingGeometry: Bool
    let secure: Bool
    let editable: Bool
    let pressable: Bool
}

struct LiveFocusSnapshot: Sendable {
    let pid: pid_t?
    let hasEditableFocus: Bool
    let isSingleLineEditable: Bool
    let editableBoxHeightNorm: Int
    let nonEditableFocusedRole: String?
    let matchesTargetHandle: Bool
    let isSecureFocus: Bool
}

struct VersionedHandleFrame: @unchecked Sendable {
    let observationID: UInt64
    let pid: pid_t
    let windowTitle: String?
    let modalCount: Int
    let handles: [String: LiveAXHandleEntry]
}

struct WindowTopologyFingerprint: Equatable, Sendable {
    let pid: pid_t
    let windowTitle: String
    let modalCount: Int
}

/// Unified OS Application Catalog (`InstalledAppCatalog`):
/// Single source of truth for installed macOS applications across:
/// 1. On-device ASR contextual vocabulary (`UIContextSnapshot.extractSceneVocabulary`),
/// 2. LLM prompt grounding (`UIContextSnapshot.installedApps`),
/// 3. `DesktopActuator.resolveInstalledApp(named:)` LaunchServices activation.
/// Discovered dynamically from standard macOS application directories + bundle `Info.plist` metadata (zero hardcoded alias tables)
/// and cached in memory (`0.0ms` per turn, re-indexed only when directory modification timestamps change).
enum InstalledAppCatalog {
    struct Entry: Sendable {
        let url: URL
        let primaryName: String
        let vocabularyNames: [String]
        let matchTokens: [String]
        let isUserFacingCatalogApp: Bool
    }

    private struct CacheSnapshot {
        let rootSignature: [TimeInterval]
        var checkedAt: ContinuousClock.Instant
        let entries: [Entry]
        let userFacingNames: [String]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: CacheSnapshot?

    private static var userCatalogRoots: [String] {
        [
            "/Applications",
            "/System/Applications",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
        ]
    }

    private static var auxiliarySearchRoots: [String] {
        [
            "/Applications/Utilities",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices",
        ]
    }

    static func userFacingAppNames() -> [String] {
        loadSnapshot().userFacingNames
    }

    static func resolve(named query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("..") else { return nil }

        // 1. Direct Bundle Identifier lookup
        if trimmed.contains("."),
            let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed)
        {
            return byBundle.resolvingSymlinksInPath()
        }

        let stripped = (trimmed as NSString).pathExtension.lowercased() == "app"
            ? (trimmed as NSString).deletingPathExtension
            : trimmed
        let collapsedQuery = compactIdentifier(stripped)

        // 2. Currently running regular applications
        let ownPID = getpid()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != ownPID {
            guard let bundleURL = app.bundleURL else { continue }
            let bundleSuffix = app.bundleIdentifier?.split(separator: ".").last.map(String.init)
            let names = [
                app.localizedName,
                bundleURL.deletingPathExtension().lastPathComponent,
                app.bundleIdentifier,
                bundleSuffix,
            ].compactMap { $0 }
            if names.contains(where: {
                $0.localizedCaseInsensitiveCompare(stripped) == .orderedSame
                    || (!collapsedQuery.isEmpty && compactIdentifier($0) == collapsedQuery)
            }) {
                return bundleURL.resolvingSymlinksInPath()
            }
        }

        // 3. Cached Unified OS Application Catalog
        let entries = loadSnapshot().entries
        var exactMatches: [URL] = []
        var compactOrInitialsMatches: [URL] = []
        var partialMatches: [URL] = []

        for entry in entries {
            if entry.matchTokens.contains(where: { $0.localizedCaseInsensitiveCompare(stripped) == .orderedSame }) {
                exactMatches.append(entry.url)
            } else if !collapsedQuery.isEmpty && entry.matchTokens.contains(where: {
                compactIdentifier($0) == collapsedQuery || wordInitials($0) == collapsedQuery
            }) {
                compactOrInitialsMatches.append(entry.url)
            } else if entry.matchTokens.contains(where: { $0.localizedCaseInsensitiveContains(stripped) }) {
                partialMatches.append(entry.url)
            }
        }
        return exactMatches.first ?? compactOrInitialsMatches.first ?? partialMatches.first
    }

    private static func loadSnapshot() -> CacheSnapshot {
        let now = ContinuousClock.now
        if let fastHit = lock.withLock({ () -> CacheSnapshot? in
            if let c = cached, c.checkedAt.duration(to: now) <= .seconds(5) {
                return c
            }
            return nil
        }) {
            return fastHit
        }

        let fm = FileManager.default
        let allRoots = userCatalogRoots + auxiliarySearchRoots
        let sig: [TimeInterval] = allRoots.map { path in
            ((try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date)?.timeIntervalSinceReferenceDate ?? 0
        }

        if let mtimeHit = lock.withLock({ () -> CacheSnapshot? in
            if var c = cached, c.rootSignature == sig {
                c.checkedAt = now
                cached = c
                return c
            }
            return nil
        }) {
            return mtimeHit
        }

        let userRootSet = Set(userCatalogRoots)
        let ownBundleID = Bundle.main.bundleIdentifier
        var seenURLs = Set<URL>()
        var entries: [Entry] = []
        var userNames: [String] = []
        var seenNameKeys = Set<String>()

        for root in allRoots {
            let isUserRoot = userRootSet.contains(root)
            guard let items = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in items where url.pathExtension.lowercased() == "app" {
                let resolved = url.resolvingSymlinksInPath()
                guard !seenURLs.contains(resolved),
                    let bundle = Bundle(url: resolved)
                else { continue }
                let bid = bundle.bundleIdentifier
                if let ownBundleID, bid == ownBundleID { continue }
                seenURLs.insert(resolved)

                var localizedFSName = fm.displayName(atPath: resolved.path)
                if (localizedFSName as NSString).pathExtension.lowercased() == "app" {
                    localizedFSName = (localizedFSName as NSString).deletingPathExtension
                }
                let resolvedBase = resolved.deletingPathExtension().lastPathComponent
                let linkBase = url.deletingPathExtension().lastPathComponent
                let bundleSuffix = bid?.split(separator: ".").last.map(String.init)
                let locDisplay = bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String
                let locName = bundle.localizedInfoDictionary?["CFBundleName"] as? String
                let infoDisplay = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                let infoName = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                let execName = bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String

                let tokens = [
                    localizedFSName,
                    resolvedBase,
                    linkBase,
                    bid,
                    bundleSuffix,
                    locDisplay,
                    locName,
                    infoDisplay,
                    infoName,
                    execName,
                ]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                let primary = UIElementSnapshot.sanitizeText(
                    locDisplay ?? (!localizedFSName.isEmpty ? localizedFSName : resolvedBase),
                    maxLength: 40
                )
                guard !primary.isEmpty else { continue }

                var vocab = [primary]
                let cleanBase = UIElementSnapshot.sanitizeText(resolvedBase, maxLength: 40)
                if !cleanBase.isEmpty && cleanBase.caseInsensitiveCompare(primary) != .orderedSame {
                    vocab.append(cleanBase)
                }

                let isCatalogVisible = isUserRoot || bid == "com.apple.finder"
                entries.append(
                    Entry(
                        url: resolved,
                        primaryName: primary,
                        vocabularyNames: vocab,
                        matchTokens: tokens,
                        isUserFacingCatalogApp: isCatalogVisible
                    )
                )
                if isCatalogVisible {
                    for name in vocab {
                        let key = name.lowercased()
                        if !seenNameKeys.contains(key) {
                            seenNameKeys.insert(key)
                            userNames.append(name)
                        }
                    }
                }
            }
        }

        let built = CacheSnapshot(
            rootSignature: sig,
            checkedAt: now,
            entries: entries,
            userFacingNames: userNames
        )
        lock.withLock {
            cached = built
        }
        return built
    }

    private static func compactIdentifier(_ raw: String) -> String {
        String(
            raw.lowercased().unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0)
                    || (0x4E00...0x9FFF).contains($0.value)
            }
        )
    }

    private static func wordInitials(_ raw: String) -> String {
        let parts = raw.split { !$0.isLetter && !$0.isNumber }
        guard parts.count >= 2 else { return "" }
        return parts.compactMap { $0.first?.lowercased() }.joined()
    }
}

/// Lock-guarded, zero-Actor-contention versioned Accessibility handle store & live OS query helper:
/// 1. Retains the latest `maxRetainedSnapshots` (`observationID -> VersionedHandleFrame`) immutable handle tables
///    so background `WorldStateCache` refreshes NEVER overwrite `#ref` handles belonging to an active turn (zero TOCTOU skew).
/// 2. Allows `DesktopActuator` (`preGlidePointer`, `execute`, `dynamicSafetyRecheck`, `invokeMenu`) to resolve live `AXBounds`
///    and check focus/modal topology in `<1ms` WITHOUT queueing behind a `150ms` `actor AXInspector` tree scan!
final class ObservationHandleStore: @unchecked Sendable {
    static let maxRetainedSnapshots = 8

    private struct MenuCacheRecord {
        let pid: pid_t
        let windowTitle: String
        let commands: [String]
        let cachedAt: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private var frames: [VersionedHandleFrame] = []
    private var lastExternalPID: pid_t?
    private var menuCache: MenuCacheRecord?

    init() {}

    func recordExternalFrontApp(pid: pid_t) {
        guard pid != getpid() else { return }
        lock.withLock {
            lastExternalPID = pid
        }
    }

    func publishFrame(_ frame: VersionedHandleFrame) {
        lock.withLock {
            if frame.pid != getpid() {
                lastExternalPID = frame.pid
            }
            frames.removeAll { $0.observationID == frame.observationID }
            frames.append(frame)
            if frames.count > Self.maxRetainedSnapshots {
                frames.removeFirst(frames.count - Self.maxRetainedSnapshots)
            }
        }
    }

    func cachedMenuCommands(forPID pid: pid_t, windowTitle: String?) -> [String]? {
        let titleKey = windowTitle ?? ""
        return lock.withLock {
            guard let cached = menuCache,
                cached.pid == pid,
                cached.windowTitle == titleKey,
                cached.cachedAt.duration(to: .now) < .seconds(5)
            else {
                return nil
            }
            return cached.commands
        }
    }

    func storeMenuCommands(_ commands: [String], forPID pid: pid_t, windowTitle: String?) {
        let titleKey = windowTitle ?? ""
        lock.withLock {
            menuCache = MenuCacheRecord(
                pid: pid,
                windowTitle: titleKey,
                commands: commands,
                cachedAt: .now
            )
        }
    }

    func staleMenuCommandsForSamePID(_ pid: pid_t) -> [String]? {
        lock.withLock {
            guard let cached = menuCache, cached.pid == pid else { return nil }
            return cached.commands
        }
    }

    private func lookupHandleWithPID(ref rawRef: String, observationID: UInt64?) -> (entry: LiveAXHandleEntry, pid: pid_t)? {
        guard let ctx = lookupHandleContext(ref: rawRef, observationID: observationID) else { return nil }
        return (ctx.entry, ctx.pid)
    }

    private func lookupHandleContext(
        ref rawRef: String,
        observationID: UInt64?
    ) -> (entry: LiveAXHandleEntry, siblingCompetitorHandles: [AXUIElement], pid: pid_t)? {
        let ref = UIElementSnapshot.normalizeRef(rawRef)
        return lock.withLock {
            let resolvedFrame: VersionedHandleFrame?
            if let obsID = observationID {
                resolvedFrame = frames.first(where: { $0.observationID == obsID })
            } else {
                resolvedFrame = frames.last
            }
            guard let frame = resolvedFrame, let entry = frame.handles[ref] else { return nil }

            let b = entry.snapshotBox
            let entryArea = max(1, b.width * b.height)
            var competitors: [AXUIElement] = []
            for (otherRef, other) in frame.handles where otherRef != ref && other.role != "text" {
                let ob = other.snapshotBox
                let otherArea = ob.width * ob.height
                guard otherArea > 0, otherArea < entryArea else { continue }
                let intersects = ob.x < (b.x + b.width + 4)
                    && (ob.x + ob.width + 4) > b.x
                    && ob.y < (b.y + b.height + 4)
                    && (ob.y + ob.height + 4) > b.y
                if intersects, !CFEqual(other.handle, entry.handle) {
                    competitors.append(other.handle)
                }
            }
            return (entry, competitors, frame.pid)
        }
    }

    private func lookupHandle(ref rawRef: String, observationID: UInt64?) -> LiveAXHandleEntry? {
        lookupHandleWithPID(ref: rawRef, observationID: observationID)?.entry
    }

    // MARK: - Authoritative Primary-Display On-Screen Window & Target App Resolution

    struct OnScreenWindowRecord: Sendable {
        let pid: pid_t
        let ownerName: String
        let title: String
        let bounds: CGRect
        let layer: Int
        let isOnPrimary: Bool
    }

    private struct WindowListCacheSnapshot {
        let displayID: CGDirectDisplayID
        let quartzFrame: CGRect
        let sampledAt: ContinuousClock.Instant
        let records: [OnScreenWindowRecord]
    }

    private static let windowListCacheLock = NSLock()
    nonisolated(unsafe) private static var cachedWindowList: WindowListCacheSnapshot?

    static func invalidateWindowListCache() {
        windowListCacheLock.withLock {
            cachedWindowList = nil
        }
    }

    /// Single source of truth for real on-screen workspace windows across displays:
    /// - Coalesces bursts of intra-step queries within a 22ms monotonic micro-window (invalidated immediately on window/app/menu mutations).
    /// - Automatically filters out macOS Stage Manager (`WindowManager` / 台前调度) left-strip thumbnail previews
    ///   and 1x1 background helper windows.
    /// - Requires substantial Primary-Display area (`>= 200x140` or `>= 55%` of window area) so a 1-2pt monitor-edge overhang
    ///   from a Secondary Display is NEVER misclassified as `[主屏]`.
    static func onScreenWorkspaceWindows(geometry: CaptureGeometry) -> [OnScreenWindowRecord] {
        let now = ContinuousClock.now
        if let hit = windowListCacheLock.withLock({ () -> [OnScreenWindowRecord]? in
            guard let cached = cachedWindowList,
                cached.displayID == geometry.displayID,
                cached.quartzFrame == geometry.quartzFrame,
                cached.sampledAt.duration(to: now) <= .milliseconds(22)
            else { return nil }
            return cached.records
        }) {
            return hit
        }

        let ownPID = getpid()
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        // Pass 1: Collect Stage Manager (`WindowManager`) thumbnail slot rectangles on screen
        var stageManagerSlots: [CGRect] = []
        for entry in entries {
            guard (entry[kCGWindowOwnerName as String] as? String) == "WindowManager",
                (entry[kCGWindowLayer as String] as? Int) == 0,
                let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict),
                rect.width >= 40, rect.width <= 260,
                rect.height >= 40, rect.height <= 260
            else { continue }
            stageManagerSlots.append(rect)
        }

        // Pass 2: Extract genuine visible application windows in strict WindowServer Z-order (front-to-back)
        var records: [OnScreenWindowRecord] = []
        records.reserveCapacity(16)

        for entry in entries {
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                pid != ownPID,
                let layer = entry[kCGWindowLayer as String] as? Int,
                layer >= 0 && layer <= 20,
                let owner = entry[kCGWindowOwnerName as String] as? String,
                !isSystemOverlayProcess(owner),
                (entry[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.1,
                let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict),
                rect.width >= 90, rect.height >= 64
            else { continue }

            // Exclude shelved Stage Manager sidebar preview thumbnails paired with `WindowManager`
            let isStageManagerThumbnail = rect.width <= 240 && rect.height <= 240 && stageManagerSlots.contains { slot in
                abs(slot.minX - rect.minX) <= 8 && abs(slot.minY - rect.minY) <= 8
                    && abs(slot.width - rect.width) <= 16 && abs(slot.height - rect.height) <= 16
            }
            if isStageManagerThumbnail {
                continue
            }

            let inter = rect.intersection(geometry.quartzFrame)
            let winArea = max(1.0, rect.width * rect.height)
            let interArea = inter.isNull ? 0.0 : (inter.width * inter.height)
            let onPrimary = !inter.isNull && (
                (inter.width >= 200 && inter.height >= 140)
                    || (interArea / winArea >= 0.55 && inter.width >= 90 && inter.height >= 64)
            )
            let rawTitle = (entry[kCGWindowName as String] as? String) ?? ""
            records.append(
                OnScreenWindowRecord(
                    pid: pid,
                    ownerName: owner,
                    title: rawTitle,
                    bounds: rect,
                    layer: layer,
                    isOnPrimary: onPrimary
                )
            )
        }
        windowListCacheLock.withLock {
            cachedWindowList = WindowListCacheSnapshot(
                displayID: geometry.displayID,
                quartzFrame: geometry.quartzFrame,
                sampledAt: now,
                records: records
            )
        }
        return records
    }

    static func onScreenPrimaryWindows(geometry: CaptureGeometry) -> [OnScreenWindowRecord] {
        onScreenWorkspaceWindows(geometry: geometry).filter(\.isOnPrimary)
    }

    static func topmostOnScreenPrimaryWindow(ofPID targetPID: pid_t, geometry: CaptureGeometry) -> OnScreenWindowRecord? {
        let candidates = onScreenWorkspaceWindows(geometry: geometry).filter { $0.isOnPrimary && $0.pid == targetPID }
        guard let idx = SceneGraphGeometry.selectPrimaryWorkspaceWindowIndex(
            bounds: candidates.map(\.bounds),
            layers: candidates.map(\.layer),
            minWorkspaceHeight: 160
        ) else {
            return nil
        }
        return candidates[idx]
    }

    func appHasOnScreenPrimaryWindow(pid: pid_t, geometry: CaptureGeometry) -> Bool {
        guard pid != getpid() else { return false }
        return Self.onScreenPrimaryWindows(geometry: geometry).contains { $0.pid == pid }
    }

    func resolveTargetApp(geometry: CaptureGeometry) -> NSRunningApplication? {
        let ownPID = getpid()
        let primaryWins = Self.onScreenPrimaryWindows(geometry: geometry)

        // Accept `NSWorkspace.shared.frontmostApplication` ONLY if it actually owns a visible window on the Primary Display!
        // Never hijack observation/hotkeys onto a Secondary-Monitor app (e.g. IDE/chat window clicked on Monitor 2/3).
        if let front = NSWorkspace.shared.frontmostApplication,
            front.processIdentifier != ownPID,
            primaryWins.contains(where: { $0.pid == front.processIdentifier })
        {
            recordExternalFrontApp(pid: front.processIdentifier)
            return front
        }

        if let topPrimary = primaryWins.first(where: { $0.layer == 0 }) ?? primaryWins.first,
            let app = NSRunningApplication(processIdentifier: topPrimary.pid)
        {
            recordExternalFrontApp(pid: topPrimary.pid)
            return app
        }

        let fallbackPID = lock.withLock { lastExternalPID }
        if let pid = fallbackPID, pid != ownPID, let app = NSRunningApplication(processIdentifier: pid) {
            return app
        }
        return nil
    }

    func resolveExternalApp(at quartzPoint: CGPoint, geometry: CaptureGeometry) -> NSRunningApplication? {
        if let pid = externalWindowOwnerPID(at: quartzPoint, geometry: geometry),
            pid != getpid(),
            let app = NSRunningApplication(processIdentifier: pid)
        {
            return app
        }
        return resolveTargetApp(geometry: geometry)
    }

    func externalWindowOwnerPID(at quartzPoint: CGPoint, geometry: CaptureGeometry? = nil) -> pid_t? {
        if let geometry {
            for win in Self.onScreenPrimaryWindows(geometry: geometry) where win.bounds.contains(quartzPoint) {
                return win.pid
            }
        }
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
                    rect.width >= 60, rect.height >= 40,
                    rect.contains(quartzPoint)
                else { continue }
                return pid
            }
        }
        let fallbackPID = lock.withLock { lastExternalPID }
        if let pid = fallbackPID, pid != ownPID {
            return pid
        }
        return nil
    }

    /// Filters out empty 0-child auxiliary AppKit/Chromium fullscreen toolbar host shells (`subrole == "AXUnknown"`, `children == 0`)
    /// and cyclic `AXApplication` / `AXMenuBar` self-references returned by backgrounded custom AppKit apps,
    /// so perception and focus ALWAYS lock onto a real window root.
    static func isSubstantiveAXWindow(_ win: AXUIElement) -> Bool {
        let role = copyString(win, kAXRoleAttribute) ?? ""
        if ["AXApplication", "AXMenuBar", "AXMenuBarItem"].contains(role) {
            return false
        }
        let subrole = copyString(win, kAXSubroleAttribute) ?? ""
        if subrole == kAXStandardWindowSubrole || ["AXDialog", "AXSystemDialog", "AXFloatingWindow"].contains(subrole) {
            return true
        }
        if ["AXSheet", "AXPopover"].contains(role) {
            return true
        }
        guard role == kAXWindowRole || !role.isEmpty else {
            return false
        }
        if let children = copyArray(win, kAXChildrenAttribute), !children.isEmpty {
            return true
        }
        return false
    }

    /// Raises and activates ONLY the target app's real on-screen Primary-Display `AXWindow` when switching apps,
    /// NEVER touching `kAXFocusedAttribute` on the window root (which would blur an active `<canvas>` or inline input!).
    func focusOnScreenPrimaryWindow(
        of targetApp: NSRunningApplication,
        at pointHint: CGPoint?,
        geometry: CaptureGeometry
    ) -> Bool {
        let pid = targetApp.processIdentifier
        guard AXIsProcessTrusted(), pid != getpid() else { return false }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.05)

        let rawWins = Self.copyArray(axApp, kAXWindowsAttribute) ?? []
        let substantiveWins = rawWins.filter(Self.isSubstantiveAXWindow)
        let allAXWins = substantiveWins.isEmpty ? rawWins : substantiveWins
        let anchorCG = Self.topmostOnScreenPrimaryWindow(ofPID: pid, geometry: geometry)

        let chosenWin: AXUIElement? = {
            if let pt = pointHint {
                if let hitWin = allAXWins.first(where: { w in
                    guard let r = Self.copyBounds(w) else { return false }
                    let inter = r.intersection(geometry.quartzFrame)
                    return !inter.isNull && inter.width >= 180 && inter.height >= 140 && inter.contains(pt)
                }) {
                    return hitWin
                }
            }
            if let anchor = anchorCG {
                if let best = allAXWins.max(by: { a, b in
                    let ra = Self.copyBounds(a) ?? .zero
                    let rb = Self.copyBounds(b) ?? .zero
                    return Self.rectMatchScore(ra, anchor.bounds) < Self.rectMatchScore(rb, anchor.bounds)
                }), let br = Self.copyBounds(best), Self.rectMatchScore(br, anchor.bounds) > 0.25 {
                    return best
                }
            }
            return allAXWins.first { w in
                guard let r = Self.copyBounds(w) else { return false }
                let inter = r.intersection(geometry.quartzFrame)
                return !inter.isNull && inter.width >= 200 && inter.height >= 160
            }
        }()

        guard let targetWin = chosenWin else {
            return false
        }
        _ = AXUIElementPerformAction(targetWin, kAXRaiseAction as CFString)
        _ = AXUIElementSetAttributeValue(targetWin, kAXMainAttribute as CFString, kCFBooleanTrue)
        let frontErr = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        return frontErr == .success
    }

    /// Reads the live macOS WindowServer `"AXFullScreen"` state of the active Primary-Display standard window.
    func currentPrimaryWindowFullScreen(geometry: CaptureGeometry) -> Bool? {
        guard AXIsProcessTrusted(),
            let targetApp = resolveTargetApp(geometry: geometry),
            targetApp.processIdentifier != getpid()
        else { return nil }
        let pid = targetApp.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.06)

        let rawWins = Self.copyArray(axApp, kAXWindowsAttribute) ?? []
        var candidates = rawWins.filter(Self.isSubstantiveAXWindow)
        if let fw = Self.copyElement(axApp, kAXFocusedWindowAttribute),
            Self.isSubstantiveAXWindow(fw),
            !candidates.contains(where: { CFEqual($0, fw) })
        {
            candidates.insert(fw, at: 0)
        }
        for win in candidates {
            if let r = Self.copyBounds(win) {
                let inter = r.intersection(geometry.quartzFrame)
                if inter.isNull || inter.width < 180 || inter.height < 140 {
                    continue
                }
            }
            if let fs = Self.copyValue(win, "AXFullScreen") as? Bool {
                return fs
            }
        }
        return nil
    }

    /// Sets (idempotently when `desired != nil`) or toggles (`desired == nil`) the macOS WindowServer `"AXFullScreen"` attribute
    /// on the active Primary-Display standard window—working uniformly across apps using `fn+F`, `⌃⌘F`, or `⇧⌘F` and preventing
    /// closed-loop verification retries from bouncing an already-exited window back into fullscreen.
    func setPrimaryWindowFullScreen(desired: Bool?, geometry: CaptureGeometry) -> String? {
        guard AXIsProcessTrusted(),
            let targetApp = resolveTargetApp(geometry: geometry),
            targetApp.processIdentifier != getpid()
        else { return nil }
        let pid = targetApp.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.10)

        let rawWins = Self.copyArray(axApp, kAXWindowsAttribute) ?? []
        var candidates = rawWins.filter(Self.isSubstantiveAXWindow)
        if let fw = Self.copyElement(axApp, kAXFocusedWindowAttribute),
            Self.isSubstantiveAXWindow(fw),
            !candidates.contains(where: { CFEqual($0, fw) })
        {
            candidates.insert(fw, at: 0)
        }

        for win in candidates {
            if let r = Self.copyBounds(win) {
                let inter = r.intersection(geometry.quartzFrame)
                if inter.isNull || inter.width < 180 || inter.height < 140 {
                    continue
                }
            }
            guard Self.isAttributeSettable(win, "AXFullScreen") else { continue }
            let currentFS = (Self.copyValue(win, "AXFullScreen") as? Bool) ?? false
            let targetFS = desired ?? !currentFS
            if currentFS == targetFS {
                return targetFS ? "当前主屏窗口已处于全屏状态" : "当前主屏窗口已退出全屏状态"
            }
            let newValue: CFBoolean = targetFS ? kCFBooleanTrue : kCFBooleanFalse
            if AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, newValue) == .success {
                return targetFS ? "已通过系统原生窗口属性进入全屏" : "已通过系统原生窗口属性退出全屏"
            }
        }
        return nil
    }

    func togglePrimaryWindowFullScreen(geometry: CaptureGeometry) -> String? {
        setPrimaryWindowFullScreen(desired: nil, geometry: geometry)
    }

    static func rectMatchScore(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let iArea = inter.width * inter.height
        let uArea = a.width * a.height + b.width * b.height - iArea
        return uArea > 0 ? (iArea / uArea) : 0
    }

    static func isSystemOverlayProcess(_ ownerName: String?) -> Bool {
        guard let name = ownerName else { return false }
        return ["WindowManager", "Window Server", "Dock", "Control Center", "Notification Center", "Wallpaper"].contains(name)
    }

    /// Captures a lightweight `<1.5ms` window/modal fingerprint before & between micro-batch steps
    /// so unexpected dialog popups or window switches automatically short-circuit stale trailing steps!
    func currentWindowTopology(geometry: CaptureGeometry) -> WindowTopologyFingerprint? {
        guard AXIsProcessTrusted(),
            let app = resolveTargetApp(geometry: geometry),
            app.processIdentifier != getpid()
        else { return nil }
        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.05)

        let wins = Self.copyArray(axApp, kAXWindowsAttribute) ?? []
        let focusedWin = Self.copyElement(axApp, kAXFocusedWindowAttribute) ?? wins.first
        let title = focusedWin.flatMap { Self.copyString($0, kAXTitleAttribute) } ?? ""
        var modals = 0
        for w in wins.prefix(8) {
            let r = Self.copyString(w, kAXRoleAttribute) ?? ""
            let sub = Self.copyString(w, kAXSubroleAttribute) ?? ""
            if ["AXSheet", "AXPopover"].contains(r) || ["AXDialog", "AXSystemDialog"].contains(sub) {
                modals += 1
            }
        }
        if let fw = focusedWin {
            modals += (Self.copyArray(fw, "AXSheets")?.count ?? 0)
            if let children = Self.copyArray(fw, kAXChildrenAttribute) {
                for ch in children.prefix(16) {
                    let cr = Self.copyString(ch, kAXRoleAttribute) ?? ""
                    let cs = Self.copyString(ch, kAXSubroleAttribute) ?? ""
                    if ["AXSheet", "AXPopover"].contains(cr) || ["AXDialog", "AXSystemDialog"].contains(cs) {
                        modals += 1
                    }
                }
            }
        }
        return WindowTopologyFingerprint(pid: pid, windowTitle: title, modalCount: modals)
    }

    // MARK: - Snapshot-Bound `#ref` Resolution & Coherence Verification

    func resolveCenter(
        forRef rawRef: String,
        observationID: UInt64?,
        geometry: CaptureGeometry
    ) -> (point: CGPoint, secure: Bool)? {
        guard AXIsProcessTrusted(),
            let context = lookupHandleContext(ref: rawRef, observationID: observationID)
        else { return nil }
        let entry = context.entry
        AXUIElementSetMessagingTimeout(entry.handle, 0.05)
        guard let rect = Self.copyBounds(entry.handle),
            rect.intersects(geometry.quartzFrame)
        else { return nil }

        let clipped = rect.intersection(geometry.quartzFrame)
        guard !clipped.isEmpty else { return nil }

        // Spatial & Semantic Coherence Verification:
        // If a virtualized list/DOM recycled this AXUIElement handle into a completely different screen region (>340 norm units away)
        // AND its live title/description no longer matches the snapshot label, reject the stale recycled handle!
        let liveNorm = geometry.toNormalized(clipped)
        if let liveNorm {
            let dx = abs(liveNorm.center.x - entry.snapshotBox.center.x)
            let dy = abs(liveNorm.center.y - entry.snapshotBox.center.y)
            if dx > 340 || dy > 340 {
                let liveTitle = Self.copyString(entry.handle, kAXTitleAttribute)
                    ?? Self.copyString(entry.handle, kAXDescriptionAttribute)
                    ?? ""
                let cleanLive = UIElementSnapshot.sanitizeText(liveTitle, maxLength: 80)
                if !entry.label.isEmpty && !cleanLive.isEmpty && cleanLive != entry.label {
                    return nil
                }
            }
        }

        let isSecure = entry.secure || Self.isSecureElement(entry.handle)

        // Exact Zero-Drift CSG Fast Path (~0.4ms):
        // Strictly limited to pure convex atomic value widgets (`editable` inputs or atomic toggles/sliders/menuItems)
        // with zero competing geometry. ALL links (`AXLink`), buttons, rows, cells, and custom containers ALWAYS execute
        // live `alwaysDecomposeText: true` + `AXUIElementCopyElementAtPosition` (`classifyHitOwnership`) self-verification (~1.2ms)!
        let isPureConvexAtomicRole = entry.editable
            || ["AXCheckBox", "AXRadioButton", "AXSlider", "AXSwitch", "AXDisclosureTriangle", "AXMenuItem"].contains(entry.rawRole)
        if isPureConvexAtomicRole,
            !entry.hasCompetingGeometry,
            context.siblingCompetitorHandles.isEmpty,
            let liveNorm,
            abs(liveNorm.x - entry.snapshotBox.x) <= 3,
            abs(liveNorm.y - entry.snapshotBox.y) <= 3,
            abs(liveNorm.width - entry.snapshotBox.width) <= 4,
            abs(liveNorm.height - entry.snapshotBox.height) <= 4
        {
            return (geometry.toQuartz(entry.snapshotActivationPoint), isSecure)
        }

        // 1. Live 2D CSG Surface Decomposition: `S(u) = (⋃ Primitives(u)) \ (⋃ Competitors(u))`
        //    Works uniformly across all roles, heights, font sizes, and UI engines (AppKit/SwiftUI/Chromium/WebKit/Electron).
        let surface = Self.extractCSGSubtreeSurface(
            root: entry.handle,
            rootRawRole: entry.rawRole,
            clippedBounds: clipped,
            alwaysDecomposeText: true
        )
        var liveCompetitors = surface.nestedCompetitors
        for compHandle in context.siblingCompetitorHandles.prefix(8) {
            AXUIElementSetMessagingTimeout(compHandle, 0.03)
            if let compRect = Self.copyBounds(compHandle)?.intersection(clipped),
                !compRect.isNull, !compRect.isEmpty
            {
                liveCompetitors.append(compRect)
            }
        }

        var candidates = SceneGraphGeometry.resolveCSGCandidates(
            outerBox: clipped,
            primitives: surface.primitives,
            competitors: liveCompetitors
        )
        for glyphPt in surface.glyphAnchors {
            if !liveCompetitors.contains(where: { $0.contains(glyphPt) }),
                !candidates.contains(where: { hypot($0.x - glyphPt.x, $0.y - glyphPt.y) <= 1.5 })
            {
                candidates.append(glyphPt)
            }
        }
        var anchor = candidates.first ?? CGPoint(x: clipped.midX, y: clipped.midY)

        // 2. Innermost Interactive Ownership Verification:
        //    Verify that the chosen interior point resolves to `entry.handle` as its innermost owning interactive control
        //    (neither escaping to an outer container/floating banner nor landing on a nested competing sub-control).
        if context.pid != getpid(), !candidates.isEmpty {
            let axApp = AXUIElementCreateApplication(context.pid)
            AXUIElementSetMessagingTimeout(axApp, 0.06)
            let targetArea = clipped.width * clipped.height
            var fallbackSelfHit: CGPoint?
            for candidate in candidates.prefix(10) {
                switch Self.classifyHitOwnership(
                    candidate,
                    app: axApp,
                    targetRoot: entry.handle,
                    targetArea: targetArea
                ) {
                case .matchedTargetDescendant:
                    return (candidate, isSecure)
                case .matchedTargetSelf:
                    if !surface.hasSubtreePrimitives {
                        return (candidate, isSecure)
                    }
                    if fallbackSelfHit == nil {
                        fallbackSelfHit = candidate
                    }
                case .unavailable:
                    return (anchor, isSecure)
                case .missedOrHitCompetitor:
                    continue
                }
            }
            if let selfHit = fallbackSelfHit {
                anchor = selfHit
            }
        }

        return (anchor, isSecure)
    }

    // MARK: - 2D CSG Subtree Primitive & Hit-Ownership Helpers

    struct CSGSubtreeSurface {
        let primitives: [CGRect]
        let nestedCompetitors: [CGRect]
        let hasSubtreePrimitives: Bool
        let glyphAnchors: [CGPoint]

        init(
            primitives: [CGRect],
            nestedCompetitors: [CGRect],
            hasSubtreePrimitives: Bool,
            glyphAnchors: [CGPoint] = []
        ) {
            self.primitives = primitives
            self.nestedCompetitors = nestedCompetitors
            self.hasSubtreePrimitives = hasSubtreePrimitives
            self.glyphAnchors = glyphAnchors
        }
    }

    private enum HitOwnershipResult {
        case matchedTargetDescendant
        case matchedTargetSelf
        case missedOrHitCompetitor
        case unavailable
    }

    private static let competingSubControlRoles: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton",
        "AXSwitch", "AXTextField", "AXSecureTextField", "AXSearchField", "AXTextArea",
        "AXComboBox", "AXSlider", "AXDisclosureTriangle", "AXMenuItem", "AXTab",
    ]

    private static let paintedLeafRoles: Set<String> = [
        "AXStaticText", "AXImage", "AXIcon", "AXColorWell", "AXLevelIndicator",
    ]

    /// Extracts positive painted visual primitives and nested competing interactive holes from an AX control's subtree.
    /// Uses standard macOS `kAXRangeForLine` + `kAXBoundsForRange` to split wrapped multi-line `AXStaticText` runs into convex line boxes.
    static func extractCSGSubtreeSurface(
        root: AXUIElement,
        rootRawRole: String,
        clippedBounds: CGRect,
        alwaysDecomposeText: Bool
    ) -> CSGSubtreeSurface {
        guard let topChildren = copyArray(root, kAXChildrenAttribute), !topChildren.isEmpty else {
            if rootRawRole == "AXLink" || rootRawRole == kAXStaticTextRole {
                let lines = decomposeWrappedLines(of: root, clippedTo: clippedBounds)
                let glyph = alwaysDecomposeText ? firstGlyphClusterAnchor(of: root, clippedTo: clippedBounds) : nil
                if lines.count > 1 || glyph != nil {
                    return CSGSubtreeSurface(
                        primitives: lines,
                        nestedCompetitors: [],
                        hasSubtreePrimitives: lines.count > 1,
                        glyphAnchors: glyph.map { [$0] } ?? []
                    )
                }
            }
            return CSGSubtreeSurface(primitives: [clippedBounds], nestedCompetitors: [], hasSubtreePrimitives: false)
        }

        var rawPrimitives: [(element: AXUIElement, role: String, rect: CGRect)] = []
        var nestedCompetitors: [CGRect] = []
        var queue: [(element: AXUIElement, depth: Int)] = topChildren.prefix(10).map { ($0, 1) }
        var idx = 0

        while idx < queue.count && idx < 20 {
            let current = queue[idx]
            idx += 1

            guard let cBounds = copyBounds(current.element)?.intersection(clippedBounds),
                !cBounds.isNull, !cBounds.isEmpty, cBounds.width >= 1, cBounds.height >= 1
            else { continue }

            let cRole = copyString(current.element, kAXRoleAttribute) ?? ""
            let isCompetingLink = (cRole == "AXLink" && rootRawRole != "AXLink")
            if competingSubControlRoles.contains(cRole) || isCompetingLink {
                nestedCompetitors.append(cBounds)
                continue
            }

            if paintedLeafRoles.contains(cRole) {
                rawPrimitives.append((current.element, cRole, cBounds))
                continue
            }

            if current.depth < 3, let grand = copyArray(current.element, kAXChildrenAttribute), !grand.isEmpty {
                let remaining = max(0, 20 - queue.count)
                for g in grand.prefix(min(8, remaining)) {
                    queue.append((g, current.depth + 1))
                }
            } else {
                rawPrimitives.append((current.element, cRole, cBounds))
            }
        }

        guard !rawPrimitives.isEmpty else {
            return CSGSubtreeSurface(primitives: [clippedBounds], nestedCompetitors: nestedCompetitors, hasSubtreePrimitives: false)
        }

        let shouldDecomposeText = alwaysDecomposeText || rawPrimitives.count == 1
        var finalPrimitives: [CGRect] = []
        var glyphAnchors: [CGPoint] = []
        finalPrimitives.reserveCapacity(rawPrimitives.count + 2)
        for item in rawPrimitives {
            if shouldDecomposeText && item.role == kAXStaticTextRole {
                finalPrimitives.append(contentsOf: decomposeWrappedLines(of: item.element, clippedTo: item.rect))
                if alwaysDecomposeText, glyphAnchors.count < 3,
                    let glyphPt = firstGlyphClusterAnchor(of: item.element, clippedTo: item.rect)
                {
                    glyphAnchors.append(glyphPt)
                }
            } else {
                finalPrimitives.append(item.rect)
            }
        }

        return CSGSubtreeSurface(
            primitives: finalPrimitives.isEmpty ? [clippedBounds] : finalPrimitives,
            nestedCompetitors: nestedCompetitors,
            hasSubtreePrimitives: true,
            glyphAnchors: glyphAnchors
        )
    }

    /// Queries the tight pixel ink bounding box of the leading 1–3 rendered glyphs (`kAXBoundsForRange`)
    /// so inline web/editor links whose CSS block box extends into empty margin always yield a true glyph-hit point.
    private static func firstGlyphClusterAnchor(
        of element: AXUIElement,
        clippedTo clipRect: CGRect
    ) -> CGPoint? {
        var range = CFRange(location: 0, length: 3)
        guard let rangeVal = AXValueCreate(.cfRange, &range) else { return nil }
        var boundsVal: CFTypeRef?
        var status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeVal,
            &boundsVal
        )
        if status != .success || boundsVal == nil {
            var singleRange = CFRange(location: 0, length: 1)
            guard let singleVal = AXValueCreate(.cfRange, &singleRange) else { return nil }
            status = AXUIElementCopyParameterizedAttributeValue(
                element,
                kAXBoundsForRangeParameterizedAttribute as CFString,
                singleVal,
                &boundsVal
            )
        }
        guard status == .success,
            let bVal = boundsVal,
            CFGetTypeID(bVal) == AXValueGetTypeID()
        else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(bVal as! AXValue, .cgRect, &rect),
            rect.width >= 1, rect.height >= 1
        else { return nil }
        let inter = rect.intersection(clipRect)
        guard !inter.isNull, !inter.isEmpty, inter.width >= 1, inter.height >= 1 else { return nil }
        return CGPoint(x: inter.midX, y: inter.midY)
    }

    private static func decomposeWrappedLines(
        of element: AXUIElement,
        clippedTo clipRect: CGRect
    ) -> [CGRect] {
        var line0Val: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXRangeForLineParameterizedAttribute as CFString,
            0 as CFNumber,
            &line0Val
        ) == .success,
            let rawLine0 = line0Val,
            CFGetTypeID(rawLine0) == AXValueGetTypeID()
        else {
            return [clipRect]
        }

        var line0Range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rawLine0 as! AXValue, .cfRange, &line0Range),
            line0Range.length > 0
        else {
            return [clipRect]
        }

        let totalLength: Int
        if let countNum = copyValue(element, kAXNumberOfCharactersAttribute) as? Int, countNum > 0 {
            totalLength = countNum
        } else if let text = copyString(element, kAXValueAttribute) ?? copyString(element, kAXTitleAttribute) {
            totalLength = (text as NSString).length
        } else {
            totalLength = line0Range.length
        }

        guard line0Range.location + line0Range.length < totalLength else {
            return [clipRect]
        }

        var lineRects: [CGRect] = []
        for lineIndex in 0..<4 {
            var rangeRef: CFTypeRef?
            let rangeStatus: AXError
            if lineIndex == 0 {
                rangeRef = rawLine0
                rangeStatus = .success
            } else {
                rangeStatus = AXUIElementCopyParameterizedAttributeValue(
                    element,
                    kAXRangeForLineParameterizedAttribute as CFString,
                    lineIndex as CFNumber,
                    &rangeRef
                )
            }
            guard rangeStatus == .success,
                let rRef = rangeRef,
                CFGetTypeID(rRef) == AXValueGetTypeID()
            else { break }

            var cfRange = CFRange(location: 0, length: 0)
            guard AXValueGetValue(rRef as! AXValue, .cfRange, &cfRange), cfRange.length > 0 else {
                break
            }

            var boundsVal: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(
                element,
                kAXBoundsForRangeParameterizedAttribute as CFString,
                rRef,
                &boundsVal
            ) == .success,
                let bVal = boundsVal,
                CFGetTypeID(bVal) == AXValueGetTypeID()
            else { continue }

            var rect = CGRect.zero
            if AXValueGetValue(bVal as! AXValue, .cgRect, &rect),
                rect.width >= 1, rect.height >= 1
            {
                let inter = rect.intersection(clipRect)
                if !inter.isNull, !inter.isEmpty, inter.width >= 1, inter.height >= 1 {
                    lineRects.append(inter)
                }
            }
            if cfRange.location + cfRange.length >= totalLength {
                break
            }
        }

        return lineRects.isEmpty ? [clipRect] : lineRects
    }

    private static func classifyHitOwnership(
        _ pt: CGPoint,
        app: AXUIElement,
        targetRoot: AXUIElement,
        targetArea: CGFloat
    ) -> HitOwnershipResult {
        var hit: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(app, Float(pt.x), Float(pt.y), &hit)
        guard err == .success, let leaf = hit else {
            return .unavailable
        }
        if CFEqual(leaf, targetRoot) {
            return .matchedTargetSelf
        }
        var current: AXUIElement? = leaf
        for _ in 0..<10 {
            guard let node = current else { break }
            if CFEqual(node, targetRoot) {
                return .matchedTargetDescendant
            }
            let role = copyString(node, kAXRoleAttribute) ?? ""
            if competingSubControlRoles.contains(role) || role == "AXLink" {
                if let nodeRect = copyBounds(node),
                    (nodeRect.width * nodeRect.height) < targetArea * 0.85
                {
                    return .missedOrHitCompetitor
                }
            }
            current = copyElement(node, kAXParentAttribute)
        }
        return .missedOrHitCompetitor
    }

    func performNativePressIfSupported(
        forRef rawRef: String,
        observationID: UInt64?,
        geometry: CaptureGeometry
    ) -> (pressed: Bool, center: CGPoint, secure: Bool)? {
        guard AXIsProcessTrusted(),
            let entry = lookupHandle(ref: rawRef, observationID: observationID)
        else { return nil }
        AXUIElementSetMessagingTimeout(entry.handle, 0.06)
        guard let rect = Self.copyBounds(entry.handle),
            rect.intersects(geometry.quartzFrame)
        else { return nil }
        let clipped = rect.intersection(geometry.quartzFrame)
        guard !clipped.isEmpty else { return nil }
        let center = CGPoint(x: clipped.midX, y: clipped.midY)

        if entry.secure || Self.isSecureElement(entry.handle) {
            return (false, center, true)
        }
        if entry.editable {
            _ = AXUIElementSetAttributeValue(entry.handle, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return (false, center, false)
        }
        let actions = Self.copyActions(entry.handle)
        if actions.contains(kAXPressAction),
            AXUIElementPerformAction(entry.handle, kAXPressAction as CFString) == .success
        {
            return (true, center, false)
        }
        return (false, center, false)
    }

    func focusEditableElementIfSupported(
        forRef rawRef: String,
        observationID: UInt64?,
        geometry: CaptureGeometry
    ) -> Bool {
        guard AXIsProcessTrusted(),
            let entry = lookupHandle(ref: rawRef, observationID: observationID),
            !entry.secure,
            entry.editable
        else { return false }
        AXUIElementSetMessagingTimeout(entry.handle, 0.06)
        guard let rect = Self.copyBounds(entry.handle), rect.intersects(geometry.quartzFrame) else {
            return false
        }
        return AXUIElementSetAttributeValue(entry.handle, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    // MARK: - Live Focus, Hit-Testing & Event-Driven Editable Focus Settle

    func inspectHit(at quartzPoint: CGPoint) -> (label: String, role: String, secure: Bool)? {
        guard AXIsProcessTrusted(),
            let targetPID = externalWindowOwnerPID(at: quartzPoint),
            targetPID != getpid()
        else { return nil }
        let targetApp = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(targetApp, 0.06)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(targetApp, Float(quartzPoint.x), Float(quartzPoint.y), &hit) == .success,
            let target = hit
        else { return nil }
        let role = Self.copyString(target, kAXRoleAttribute) ?? ""
        let secure = Self.isSecureElement(target)
        let label = Self.quickLabel(for: target, rawRole: role)
        return (label, role, secure)
    }

    /// Consolidated single-IPC live keyboard focus query:
    /// Replaces 4 separate `kAXFocusedUIElementAttribute` round-trips during `click` + `type` micro-batches with 1 atomic read!
    func inspectLiveFocus(
        targetRef rawRef: String? = nil,
        observationID: UInt64? = nil,
        geometry: CaptureGeometry
    ) -> LiveFocusSnapshot {
        guard AXIsProcessTrusted(),
            let targetApp = resolveTargetApp(geometry: geometry),
            targetApp.processIdentifier != getpid()
        else {
            return LiveFocusSnapshot(
                pid: nil,
                hasEditableFocus: false,
                isSingleLineEditable: false,
                editableBoxHeightNorm: 32,
                nonEditableFocusedRole: nil,
                matchesTargetHandle: false,
                isSecureFocus: false
            )
        }
        let pid = targetApp.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.045)
        guard let focused = Self.copyElement(axApp, kAXFocusedUIElementAttribute) else {
            return LiveFocusSnapshot(
                pid: pid,
                hasEditableFocus: false,
                isSingleLineEditable: false,
                editableBoxHeightNorm: 32,
                nonEditableFocusedRole: nil,
                matchesTargetHandle: false,
                isSecureFocus: false
            )
        }
        let targetEntry = rawRef.flatMap { lookupHandle(ref: $0, observationID: observationID) }
        let matchesHandle = targetEntry.map { CFEqual(focused, $0.handle) } ?? false
        let rawRole = Self.copyString(focused, kAXRoleAttribute) ?? ""
        let subrole = Self.copyString(focused, kAXSubroleAttribute) ?? ""
        if Self.isSecureRole(rawRole: rawRole, subrole: subrole) {
            return LiveFocusSnapshot(
                pid: pid,
                hasEditableFocus: false,
                isSingleLineEditable: true,
                editableBoxHeightNorm: 32,
                nonEditableFocusedRole: nil,
                matchesTargetHandle: matchesHandle,
                isSecureFocus: true
            )
        }
        if Self.supportsDirectTextEditing(focused, rawRole: rawRole, subrole: subrole) {
            let normH = Self.copyBounds(focused).flatMap { geometry.toNormalized($0)?.height } ?? 32
            let singleLineRole = ["AXTextField", "AXComboBox", "AXSearchField"].contains(rawRole) || subrole == "AXSearchField"
            return LiveFocusSnapshot(
                pid: pid,
                hasEditableFocus: true,
                isSingleLineEditable: singleLineRole && normH <= 64,
                editableBoxHeightNorm: normH,
                nonEditableFocusedRole: nil,
                matchesTargetHandle: matchesHandle,
                isSecureFocus: false
            )
        }
        let genericHostRoles: Set<String> = [
            "", "AXApplication", "AXWindow", "AXWebArea", "AXGroup", "AXGenericElement", "AXUnknown", "AXScrollArea",
        ]
        let nonEditableRole = genericHostRoles.contains(rawRole) ? nil : rawRole
        return LiveFocusSnapshot(
            pid: pid,
            hasEditableFocus: false,
            isSingleLineEditable: false,
            editableBoxHeightNorm: 32,
            nonEditableFocusedRole: nonEditableRole,
            matchesTargetHandle: matchesHandle,
            isSecureFocus: false
        )
    }

    /// Returns details of the currently focused editable control (`isSingleLine == true` for `AXTextField`/`AXSearchField`/`AXComboBox`
    /// or height `<= 64` normalized units; `false` for tall multi-line `AXTextArea` / rich code & document editors).
    func focusedEditableInputInfo(geometry: CaptureGeometry) -> (isSingleLine: Bool, boxHeightNorm: Int)? {
        let snap = inspectLiveFocus(geometry: geometry)
        guard snap.hasEditableFocus else { return nil }
        return (snap.isSingleLineEditable, snap.editableBoxHeightNorm)
    }

    func hasFocusedEditableInput(geometry: CaptureGeometry) -> Bool {
        inspectLiveFocus(geometry: geometry).hasEditableFocus
    }

    /// Event-driven intra-batch focus precondition waiter:
    /// When `step[i-1]` or `postClick` triggered an editable input, polls at `10ms` intervals up to `maxWaitMs`
    /// so we return in `0–12ms` as soon as the input claims keyboard focus instead of sleeping a fixed 75ms!
    func awaitEditableFocusSettle(geometry: CaptureGeometry, maxWaitMs: Int = 160) async -> Bool {
        if inspectLiveFocus(geometry: geometry).hasEditableFocus {
            return true
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(maxWaitMs))
        while !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            if inspectLiveFocus(geometry: geometry).hasEditableFocus {
                return true
            }
        }
        return inspectLiveFocus(geometry: geometry).hasEditableFocus
    }

    func focusedNonEditableContainerRole(geometry: CaptureGeometry) -> String? {
        inspectLiveFocus(geometry: geometry).nonEditableFocusedRole
    }

    /// Checks whether the target or currently focused single-line editable element still holds non-empty `AXValue` text
    /// (used to detect custom inputs where `⌘A` is unwired in `NSMenu` so menu-independent line selection can clear it).
    func editableElementStillHasNonEmptyText(
        forRef rawRef: String?,
        observationID: UInt64?,
        geometry: CaptureGeometry
    ) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        var candidate: AXUIElement?
        if let rawRef, let entry = lookupHandle(ref: rawRef, observationID: observationID), !entry.secure {
            candidate = entry.handle
        } else if let targetApp = resolveTargetApp(geometry: geometry), targetApp.processIdentifier != getpid() {
            let axApp = AXUIElementCreateApplication(targetApp.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.04)
            candidate = Self.copyElement(axApp, kAXFocusedUIElementAttribute)
        }
        guard let el = candidate, !Self.isSecureElement(el) else { return false }
        AXUIElementSetMessagingTimeout(el, 0.04)
        let text = (Self.copyString(el, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text.count <= 120
    }

    static func supportsDirectTextEditing(_ element: AXUIElement, rawRole: String, subrole: String) -> Bool {
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(rawRole) || subrole == "AXSearchField" {
            return true
        }
        if isAttributeSettable(element, kAXValueAttribute) || isAttributeSettable(element, kAXSelectedTextAttribute) {
            return true
        }
        if copyValue(element, kAXSelectedTextRangeAttribute) != nil {
            return true
        }
        return false
    }

    private static func isAttributeSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    // MARK: - Native `AXMenuBar` Indexing & Zero-Offset `invoke_menu` Execution

    /// Indexes enabled top-level application menu commands (e.g., `"文件 > 打开文件夹… (⌘O)"`, `"文件 > 新建文件…"`),
    /// cached for 5 seconds per `(pid, windowTitle)` and strictly bounded by a `30ms` wall-clock deadline
    /// so a busy browser/Electron renderer thread NEVER stalls critical-path perception!
    func indexMenuCommands(pid: pid_t, windowTitle: String?) -> [String] {
        if let cached = cachedMenuCommands(forPID: pid, windowTitle: windowTitle) {
            return cached
        }
        guard AXIsProcessTrusted(), pid != getpid() else { return [] }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(30))
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.025)
        guard let menuBar = Self.copyElement(axApp, kAXMenuBarAttribute),
            let topBarItems = Self.copyArray(menuBar, kAXChildrenAttribute)
        else {
            return staleMenuCommandsForSamePID(pid) ?? []
        }

        let skippedTopMenus: Set<String> = ["Apple", "苹果", "帮助", "Help"]
        var results: [String] = []
        results.reserveCapacity(42)

        for (menuIdx, barItem) in topBarItems.prefix(10).enumerated() {
            guard ContinuousClock.now < deadline else { break }
            guard let topTitle = Self.copyString(barItem, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
                !topTitle.isEmpty,
                !skippedTopMenus.contains(topTitle)
            else { continue }
            guard let subMenus = Self.copyArray(barItem, kAXChildrenAttribute),
                let menu = subMenus.first,
                let items = Self.copyArray(menu, kAXChildrenAttribute)
            else { continue }

            // Allocate a modest quota (4) to the app's own About/Services menu (index 0) so File/Edit/View/Window/Tab menus get rich coverage
            let menuQuota = (menuIdx == 0) ? 4 : 8
            var perMenuCount = 0
            for item in items.prefix(24) where results.count < 42 {
                guard ContinuousClock.now < deadline else { break }
                let enabled = (Self.copyValue(item, kAXEnabledAttribute) as? Bool) ?? true
                guard enabled,
                    let rawTitle = Self.copyString(item, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !rawTitle.isEmpty
                else { continue }
                let cleanTitle = UIElementSnapshot.sanitizeText(rawTitle, maxLength: 42)
                guard !cleanTitle.isEmpty else { continue }
                let lowerTitle = cleanTitle.lowercased()
                // Skip OS-injected secondary-display window migration & Services submenu boilerplate (enforces Primary-Display-Only scope and cuts prompt tokens)
                if cleanTitle == "服务" || lowerTitle == "services"
                    || cleanTitle.hasPrefix("移到“") || cleanTitle.hasPrefix("全部移到")
                    || lowerTitle.hasPrefix("move to ")
                {
                    continue
                }
                let isWindowStatePriority = cleanTitle.contains("全屏") || lowerTitle.contains("full screen")
                guard perMenuCount < menuQuota || isWindowStatePriority else { continue }
                let shortcutSuffix = Self.menuShortcutBadge(for: item)
                results.append("\(topTitle) > \(cleanTitle)\(shortcutSuffix)")
                perMenuCount += 1
            }
        }
        if results.isEmpty, let fallback = staleMenuCommandsForSamePID(pid) {
            return fallback
        }
        storeMenuCommands(results, forPID: pid, windowTitle: windowTitle)
        return results
    }

    /// Walks the active app's live `kAXMenuBarAttribute` hierarchy along `path` (e.g. `"文件 > 打开文件夹…"` or `"File > New File..."`)
    /// and invokes `kAXPressAction` directly on the target `AXMenuItem` with zero pixel error!
    func invokeMenuCommand(path rawPath: String, geometry: CaptureGeometry) throws -> String {
        guard AXIsProcessTrusted() else {
            throw PlumeError("未获得辅助功能权限，无法调用系统菜单命令。")
        }
        guard let targetApp = resolveTargetApp(geometry: geometry),
            targetApp.processIdentifier != getpid()
        else {
            throw PlumeError("未找到主屏目标应用，无法调用菜单命令。")
        }

        let segments = Self.parseMenuPathSegments(rawPath)
        guard segments.count >= 2 else {
            throw PlumeError("菜单路径格式应为「一级菜单 > 菜单项」（例如：文件 > 打开文件夹…），收到：\(rawPath)")
        }

        let axApp = AXUIElementCreateApplication(targetApp.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.12)
        guard let menuBar = Self.copyElement(axApp, kAXMenuBarAttribute),
            let topItems = Self.copyArray(menuBar, kAXChildrenAttribute)
        else {
            throw PlumeError("应用「\(targetApp.localizedName ?? "")」未暴露系统菜单栏。")
        }

        guard let topMatch = Self.matchMenuNode(named: segments[0], in: topItems) else {
            throw PlumeError("在菜单栏中未找到「\(segments[0])」菜单。")
        }

        var currentContainer = topMatch
        var matchedTitles: [String] = [Self.copyString(topMatch, kAXTitleAttribute) ?? segments[0]]

        for idx in 1..<segments.count {
            let seg = segments[idx]
            let isLeaf = (idx == segments.count - 1)
            guard let subMenus = Self.copyArray(currentContainer, kAXChildrenAttribute),
                let menuObj = subMenus.first,
                let menuChildren = Self.copyArray(menuObj, kAXChildrenAttribute),
                let matchedItem = Self.matchMenuNode(named: seg, in: menuChildren)
            else {
                throw PlumeError("在菜单「\(matchedTitles.joined(separator: " > "))」下未找到「\(seg)」。")
            }
            let title = Self.copyString(matchedItem, kAXTitleAttribute) ?? seg
            matchedTitles.append(title)

            if isLeaf {
                let enabled = (Self.copyValue(matchedItem, kAXEnabledAttribute) as? Bool) ?? true
                guard enabled else {
                    throw PlumeError("菜单项「\(matchedTitles.joined(separator: " > "))」当前处于禁用状态。")
                }
                guard AXUIElementPerformAction(matchedItem, kAXPressAction as CFString) == .success else {
                    throw PlumeError("触发菜单项「\(matchedTitles.joined(separator: " > "))」失败。")
                }
                return "菜单「\(matchedTitles.joined(separator: " > "))」已触发"
            } else {
                currentContainer = matchedItem
            }
        }
        throw PlumeError("菜单路径为空：\(rawPath)")
    }

    static func parseMenuPathSegments(_ rawPath: String) -> [String] {
        let normalized = rawPath
            .replacingOccurrences(of: "->", with: ">")
            .replacingOccurrences(of: "→", with: ">")
            .replacingOccurrences(of: "›", with: ">")
        let parts = normalized.contains(">")
            ? normalized.split(separator: ">").map(String.init)
            : normalized.split(separator: "/").map(String.init)
        return parts
            .map { part in
                var s = part.trimmingCharacters(in: .whitespacesAndNewlines)
                // Strip trailing shortcut annotations like "(⌘O)" if the model echoed them from `appMenus`
                if let parenRange = s.range(of: #"\s*\([⌘⇧⌥⌃A-Za-z0-9+]+\)\z"#, options: .regularExpression) {
                    s.removeSubrange(parenRange)
                }
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
    }

    private static func normalizeMenuTitleForMatch(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    private static func matchMenuNode(named target: String, in candidates: [AXUIElement]) -> AXUIElement? {
        let normTarget = normalizeMenuTitleForMatch(target)
        guard !normTarget.isEmpty else { return nil }
        var prefixFallback: AXUIElement?
        for item in candidates {
            guard let title = copyString(item, kAXTitleAttribute) else { continue }
            let normTitle = normalizeMenuTitleForMatch(title)
            guard !normTitle.isEmpty else { continue }
            if normTitle == normTarget {
                return item
            }
            if prefixFallback == nil && (normTitle.hasPrefix(normTarget) || normTarget.hasPrefix(normTitle)) {
                prefixFallback = item
            }
        }
        return prefixFallback
    }

    private static func menuShortcutBadge(for item: AXUIElement) -> String {
        guard let cmdChar = copyString(item, "AXMenuItemCmdChar")?.trimmingCharacters(in: .whitespacesAndNewlines),
            !cmdChar.isEmpty
        else { return "" }
        let modMask = (copyValue(item, "AXMenuItemCmdModifiers") as? Int) ?? 0
        // Carbon/AppKit AXMenuItemCmdModifiers bitmask:
        // 0 = Cmd, bit 0 (1) = Shift, bit 1 (2) = Option, bit 2 (4) = Control, bit 3 (8) = NoCommand, bit 4 (16) = Function (fn/Globe)
        var symbols = ""
        if (modMask & 16) != 0 { symbols += "fn" }
        if (modMask & 4) != 0 { symbols += "⌃" }
        if (modMask & 2) != 0 { symbols += "⌥" }
        if (modMask & 1) != 0 { symbols += "⇧" }
        if (modMask & 8) == 0 { symbols += "⌘" }
        return " (\(symbols)\(cmdChar.uppercased()))"
    }

    // MARK: - Low-Level Direct AX Attribute Readers

    private static func isSecureElement(_ el: AXUIElement) -> Bool {
        let role = copyString(el, kAXRoleAttribute) ?? ""
        let sub = copyString(el, kAXSubroleAttribute) ?? ""
        return isSecureRole(rawRole: role, subrole: sub)
    }

    private static func isSecureRole(rawRole: String, subrole: String) -> Bool {
        rawRole == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    private static func quickLabel(for element: AXUIElement, rawRole: String) -> String {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, "AXPlaceholderValue"] {
            if let s = copyString(element, key)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return UIElementSnapshot.sanitizeText(s, maxLength: 100)
            }
        }
        if rawRole == kAXStaticTextRole,
            let v = copyString(element, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !v.isEmpty
        {
            return UIElementSnapshot.sanitizeText(v, maxLength: 100)
        }
        return ""
    }

    private static func copyValue(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func copyString(_ element: AXUIElement, _ key: String) -> String? {
        copyValue(element, key) as? String
    }

    private static func copyElement(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        guard let v = copyValue(element, key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func copyArray(_ element: AXUIElement, _ key: String) -> [AXUIElement]? {
        copyValue(element, key) as? [AXUIElement]
    }

    private static func copyActions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    private static func copyBounds(_ element: AXUIElement) -> CGRect? {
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
