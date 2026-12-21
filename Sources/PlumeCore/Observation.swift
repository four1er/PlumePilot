import CoreGraphics
import Foundation

/// Compact semantic snapshot of an interactive or focused accessibility control on screen.
public struct UIElementSnapshot: Codable, Equatable, Sendable {
    public let ref: String
    public let role: String
    public let label: String
    public let value: String?
    /// Outer visible bounding envelope used for 2D coverage, spatial NMS, and Set-of-Mark framing.
    public let box: NormalizedRect
    /// Canonical interior clickable point resolved via 2D Constructive Solid Geometry:
    /// `S(u) = (⋃ Primitives(u)) \ (⋃ Competitors(u))`. Defaults to `box.center` for atomic unobstructed controls.
    public let activationPoint: NormalizedPoint
    public let enabled: Bool
    public let focused: Bool
    public let secure: Bool
    public let pressable: Bool
    public let editable: Bool

    private enum CodingKeys: String, CodingKey {
        case ref, role, label, value, box, activationPoint, enabled, focused, secure, pressable, editable
    }

    public init(
        ref: String,
        role: String,
        label: String,
        value: String? = nil,
        box: NormalizedRect,
        activationPoint: NormalizedPoint? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        secure: Bool = false,
        pressable: Bool = false,
        editable: Bool = false
    ) {
        self.ref = Self.normalizeRef(ref)
        self.role = role
        self.label = Self.sanitizeText(label, maxLength: 72)
        if secure {
            self.value = nil
        } else if let v = value.map({ Self.sanitizeText($0, maxLength: 56) }), !v.isEmpty {
            self.value = v
        } else {
            self.value = nil
        }
        self.box = box
        self.activationPoint = activationPoint ?? box.center
        self.enabled = enabled
        self.focused = focused
        self.secure = secure
        self.pressable = pressable
        self.editable = editable
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let box = try container.decode(NormalizedRect.self, forKey: .box)
        self.init(
            ref: try container.decode(String.self, forKey: .ref),
            role: try container.decode(String.self, forKey: .role),
            label: try container.decode(String.self, forKey: .label),
            value: try container.decodeIfPresent(String.self, forKey: .value),
            box: box,
            activationPoint: try container.decodeIfPresent(NormalizedPoint.self, forKey: .activationPoint) ?? box.center,
            enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
            focused: try container.decodeIfPresent(Bool.self, forKey: .focused) ?? false,
            secure: try container.decodeIfPresent(Bool.self, forKey: .secure) ?? false,
            pressable: try container.decodeIfPresent(Bool.self, forKey: .pressable) ?? false,
            editable: try container.decodeIfPresent(Bool.self, forKey: .editable) ?? false
        )
    }

    /// Universal UI schema text normalizer:
    /// - Strips embedded URI action targets `(scheme:...)`, icon template tokens `$(...)`, and common HTML entities (`&mdash;`, `&nbsp;`, `&amp;`)
    /// - Strips Unicode Format (`Cf`), Control (`Cc`), and Private-Use (`Co`, icon-font glyphs) scalars
    /// - Enforces a uniform per-node semantic token budget across all toolkits.
    public static func sanitizeText(_ raw: String, maxLength: Int = 72) -> String {
        var working = raw
        if working.contains("&") {
            working = working
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&mdash;", with: "—")
                .replacingOccurrences(of: "&ndash;", with: "–")
                .replacingOccurrences(of: "&amp;", with: "&")
        }
        if working.contains("$(") {
            working = working.replacingOccurrences(
                of: #"\$\([A-Za-z0-9_~-]+\)"#,
                with: "",
                options: .regularExpression
            )
        }
        if working.contains("](") {
            working = working.replacingOccurrences(
                of: #"\[([^\]]*)\]\([A-Za-z][A-Za-z0-9+.-]*:[^)]*\)"#,
                with: "$1",
                options: .regularExpression
            )
        }

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(working.utf8.count, maxLength * 2))
        var lastWasSpace = true
        for sc in working.unicodeScalars {
            if sc == " " || sc == "\t" || sc == "\n" || sc == "\r" || sc.value == 0x00A0 {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            let cat = sc.properties.generalCategory
            if cat == .format || cat == .control || cat == .privateUse {
                continue
            }
            scalars.append(sc)
            lastWasSpace = false
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(maxLength))
    }

    public static func normalizeRef(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("@") || trimmed.hasPrefix("#") {
            trimmed = String(trimmed.dropFirst())
        }
        if trimmed.lowercased().hasPrefix("e"),
            trimmed.dropFirst().allSatisfy(\.isNumber),
            !trimmed.dropFirst().isEmpty
        {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }
}

/// Empirically measured 2D spatial Accessibility coverage of the active window interior.
/// Computed directly from spatial grid occupancy (zero magic app names or titlebar pixel constants)
/// and consumed uniformly by `VisionPerception`, `AXInspector`, and `DesktopActuator`.
public enum AXCoverage: String, Codable, Equatable, Sendable {
    /// Rich native/web AX tree covering the window workspace.
    case rich
    /// Window shell/chrome exists, but the main interior viewport is predominantly unpopulated (e.g. `<canvas>`, WebGL, custom DirectUI, games).
    case sparseInterior
    /// Zero usable AX controls discovered inside the window.
    case none
}

/// Combined live window and accessibility context aligned to a specific screen observation epoch.
public struct UIContextSnapshot: Codable, Equatable, Sendable {
    public let observationID: UInt64
    public let frontmostApp: String
    public let bundleID: String?
    public let pid: Int32
    public let windowTitle: String?
    public let windowBox: NormalizedRect?
    /// Bounding box of the topmost unoccluded active interaction surface (e.g. an open modal `AXSheet`/`AXDialog`/`AXPopover`,
    /// or `windowBox` when no modal overlay is active), used as the geometric denominator for 2D `AXCoverage`.
    public let activeSurfaceBox: NormalizedRect?
    public let isFullScreen: Bool
    public let axCoverage: AXCoverage
    public let focusedRef: String?
    public let focusedSecure: Bool
    public let runningApps: [String]
    public let installedApps: [String]
    public let openWindows: [String]
    public let menuCommands: [String]
    public let roleDescriptions: [String]
    public let elements: [UIElementSnapshot]

    public init(
        observationID: UInt64,
        frontmostApp: String,
        bundleID: String? = nil,
        pid: Int32,
        windowTitle: String? = nil,
        windowBox: NormalizedRect? = nil,
        activeSurfaceBox: NormalizedRect? = nil,
        isFullScreen: Bool = false,
        axCoverage: AXCoverage? = nil,
        focusedRef: String? = nil,
        focusedSecure: Bool = false,
        runningApps: [String] = [],
        installedApps: [String] = [],
        openWindows: [String] = [],
        menuCommands: [String] = [],
        roleDescriptions: [String] = [],
        elements: [UIElementSnapshot] = []
    ) {
        self.observationID = observationID
        self.frontmostApp = frontmostApp
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle.map { UIElementSnapshot.sanitizeText($0, maxLength: 100) }
        self.windowBox = windowBox
        self.activeSurfaceBox = activeSurfaceBox ?? windowBox
        self.isFullScreen = isFullScreen
        self.axCoverage = axCoverage ?? SceneGraphGeometry.computeAXCoverage(
            controlBoxes: elements.map(\.box),
            windowBox: activeSurfaceBox ?? windowBox
        )
        self.focusedRef = focusedRef.map(UIElementSnapshot.normalizeRef)
        self.focusedSecure = focusedSecure
        self.runningApps = runningApps
        self.installedApps = installedApps
        self.openWindows = openWindows
        self.menuCommands = menuCommands
        self.roleDescriptions = roleDescriptions
        self.elements = elements
    }

    /// Returns a copy of this snapshot with `elements` replaced while preserving every metadata field (`activeSurfaceBox`, `installedApps`, `axCoverage`, etc.).
    public func replacingElements(_ newElements: [UIElementSnapshot]) -> UIContextSnapshot {
        UIContextSnapshot(
            observationID: observationID,
            frontmostApp: frontmostApp,
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            windowBox: windowBox,
            activeSurfaceBox: activeSurfaceBox,
            isFullScreen: isFullScreen,
            axCoverage: axCoverage,
            focusedRef: focusedRef,
            focusedSecure: focusedSecure,
            runningApps: runningApps,
            installedApps: installedApps,
            openWindows: openWindows,
            menuCommands: menuCommands,
            roleDescriptions: roleDescriptions,
            elements: newElements
        )
    }

    public func element(forRef rawRef: String) -> UIElementSnapshot? {
        let normalized = UIElementSnapshot.normalizeRef(rawRef)
        guard !normalized.isEmpty else { return nil }
        return elements.first { $0.ref.caseInsensitiveCompare(normalized) == .orderedSame }
    }

    /// Compact representation included in model context to give exact #id Set-of-Mark anchors + 0..1000 normalized centers.
    public func compactSummary(maxElements: Int = 130) -> String {
        var lines: [String] = []
        var header = "app=\(frontmostApp)"
        if let bundleID { header += " (\(bundleID))" }
        if let windowTitle, !windowTitle.isEmpty { header += " window=\"\(windowTitle)\"" }
        if isFullScreen { header += " fullscreen=true" }
        header += " coordSpace=0..1000x0..1000"
        if focusedSecure {
            header += " focused=SECURE_PASSWORD_FIELD"
        } else if let focusedRef {
            header += " focused=#\(focusedRef)"
        }
        lines.append(header)
        if !runningApps.isEmpty {
            lines.append("runningApps=[\(runningApps.prefix(18).joined(separator: ", "))]")
        }
        let nonRunningInstalled = installedApps.filter { app in
            !runningApps.contains(where: { $0.caseInsensitiveCompare(app) == .orderedSame })
        }
        if !nonRunningInstalled.isEmpty {
            lines.append("installedApps=[\(nonRunningInstalled.prefix(32).joined(separator: ", "))]")
        }
        if !openWindows.isEmpty {
            lines.append("openWindows=[\(openWindows.prefix(12).joined(separator: " | "))]")
        }
        if !menuCommands.isEmpty {
            lines.append("appMenus=[\(menuCommands.prefix(42).joined(separator: " | "))]")
        }

        for el in elements.prefix(maxElements) {
            var flags: [String] = []
            if el.focused { flags.append("focused") }
            if el.secure { flags.append("secure") }
            if el.editable { flags.append("editable") }
            if !el.enabled { flags.append("disabled") }
            let flagText = flags.isEmpty ? "" : " {\(flags.joined(separator: ","))}"
            let valText = (el.value != nil && el.value != el.label) ? " val=\"\(el.value!)\"" : ""
            let labelText = el.label.isEmpty ? "" : " \"\(el.label)\""
            lines.append(
                "#\(el.ref) [\(el.role)]\(labelText)\(valText) @(\(el.activationPoint.x),\(el.activationPoint.y))\(flagText)"
            )
        }
        if elements.count > maxElements {
            lines.append("... (\(elements.count - maxElements) more controls omitted; use 0..1000 normalized (x,y) if needed)")
        }
        return lines.joined(separator: "\n")
    }
    /// Dynamic live OS scene vocabulary (`<= maxTerms` concise entity/role/app/menu identifiers, zero hardcoded word lists):
    /// Extracts active & running app names (plus structural non-parenthetical ASCII brand tokens like `"Chrome"` from `"Google Chrome"`),
    /// OS-localized AX role descriptions (`kAXRoleDescriptionAttribute`), native control labels, and live application menu command names.
    public func extractSceneVocabulary(maxTerms: Int = 64) -> [String] {
        let disallowedPunctuation = CharacterSet(charactersIn: "，。！？、：；•…/\\|<>()（）【】[]\"'“”‘’*#@%$^&+=~`")
        var seen = Set<String>()
        var terms: [String] = []
        terms.reserveCapacity(maxTerms)

        func addIdentifier(_ raw: String?) {
            guard terms.count < maxTerms, let raw else { return }
            let clean = UIElementSnapshot.sanitizeText(raw, maxLength: 32)
            guard clean.count >= 2, clean.count <= 28 else { return }
            guard clean.rangeOfCharacter(from: disallowedPunctuation) == nil else { return }
            let hasLexicalChar = clean.unicodeScalars.contains {
                CharacterSet.letters.contains($0) || (0x4E00...0x9FFF).contains($0.value)
            }
            guard hasLexicalChar else { return }
            let key = clean.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            terms.append(clean)
        }

        func addAppAndBrandTokens(_ rawAppName: String) {
            // Strip trailing parenthetical qualifiers structurally (e.g. "T3 Code (Beta)" -> "T3 Code")
            let base = rawAppName.components(separatedBy: "(").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rawAppName
            addIdentifier(base)
            var currentASCII = ""
            func flushASCII() {
                if currentASCII.count >= 3 && currentASCII.count <= 15,
                    currentASCII.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
                {
                    addIdentifier(currentASCII)
                }
                currentASCII.removeAll(keepingCapacity: true)
            }
            for scalar in base.unicodeScalars {
                let isASCIILetterOrDigit = (scalar.value >= 0x30 && scalar.value <= 0x39)
                    || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                    || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                if isASCIILetterOrDigit {
                    currentASCII.unicodeScalars.append(scalar)
                } else {
                    flushASCII()
                }
            }
            flushASCII()
        }

        // 1. Active frontmost app + OS-localized AX role descriptions present in the live window
        addAppAndBrandTokens(frontmostApp)
        for roleDesc in roleDescriptions.prefix(8) {
            addIdentifier(roleDesc)
        }

        // 2. Concise structured native controls (`tab`, `treeitem`, `menuitem`, `button` <= 14 chars), excluding Vision `text` OCR
        let highSignalRoles: Set<String> = ["tab", "treeitem", "menuitem", "radiobutton", "button"]
        for el in elements where terms.count < maxTerms {
            guard highSignalRoles.contains(el.role.lowercased()) else { continue }
            let baseLabel = el.label.components(separatedBy: " - ").first?.trimmingCharacters(in: .whitespaces) ?? el.label
            if baseLabel.count >= 2 && baseLabel.count <= 14 {
                addIdentifier(baseLabel)
            }
        }

        // 3. Running & installed desktop applications & their ASCII brand tokens
        for app in runningApps.prefix(18) where terms.count < maxTerms {
            addAppAndBrandTokens(app)
        }
        for app in installedApps.prefix(28) where terms.count < maxTerms {
            addAppAndBrandTokens(app)
        }

        // 4. Live application menu bar leaf commands (automatically localized to the active app & OS locale)
        for cmd in menuCommands where terms.count < maxTerms {
            if let arrow = cmd.range(of: ">") {
                var leaf = String(cmd[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
                if let paren = leaf.range(of: " (") {
                    leaf = String(leaf[..<paren.lowerBound])
                }
                if let bracket = leaf.range(of: " [") {
                    leaf = String(leaf[..<bracket.lowerBound])
                }
                leaf = leaf.replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
                addIdentifier(leaf)
            }
        }

        // 5. Concise on-screen page entities (`windowTitle` tokens + short `link`/`heading` acronyms & labels <= 16 chars)
        //    so Apple on-device SpeechAnalyzer biases directly to active page terms (e.g. "AAAI", "OpenReview")!
        if let title = windowTitle, !title.isEmpty {
            let segments = title.components(separatedBy: CharacterSet(charactersIn: "|—–-·•:"))
            for seg in segments.prefix(3) where terms.count < maxTerms {
                let trimmed = seg.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 2 && trimmed.count <= 18 {
                    addIdentifier(trimmed)
                }
            }
        }
        let linkRoles: Set<String> = ["link", "heading"]
        var addedPageEntities = 0
        for el in elements where terms.count < maxTerms && addedPageEntities < 14 {
            guard linkRoles.contains(el.role.lowercased()) else { continue }
            let clean = el.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.count >= 2 && clean.count <= 14 && !clean.allSatisfy(\.isNumber) {
                let beforeCount = terms.count
                addIdentifier(clean)
                if terms.count > beforeCount {
                    addedPageEntities += 1
                }
            }
        }
        return terms
    }
}

/// Pure 2D spatial & semantic scene-graph operators shared across `AXInspector` and `VisionPerception` (zero app names or magic pixel offsets).
public enum SceneGraphGeometry {
    /// Measures active window AX coverage using an `8x6` normalized 2D occupancy grid over the window interior.
    public static func computeAXCoverage(
        controlBoxes: [NormalizedRect],
        windowBox: NormalizedRect?
    ) -> AXCoverage {
        let wb: NormalizedRect
        if let candidate = windowBox, candidate.width >= 80, candidate.height >= 80 {
            wb = candidate
        } else {
            wb = NormalizedRect(x: 0, y: 28, width: 1000, height: 944)
        }

        // Inset proportionally (3% left/right, 6% top frame, 2% bottom frame) to isolate interior workspace from outer window border
        let padX = max(8, wb.width * 3 / 100)
        let padTop = max(12, wb.height * 6 / 100)
        let padBottom = max(6, wb.height * 2 / 100)
        let ix = wb.x + padX
        let iy = wb.y + padTop
        let iw = max(20, wb.width - padX * 2)
        let ih = max(20, wb.height - padTop - padBottom)

        var interiorCount = 0
        var occupiedCells = Set<Int>()
        var occupiedBodyCells = Set<Int>()
        let cornerMaxX = wb.x + min(90, wb.width * 14 / 100)
        let cornerMaxY = wb.y + min(44, wb.height * 7 / 100)
        var minNonCornerX = Int.max
        var minNonCornerY = Int.max

        // Core 6×4 main-canvas viewport (`col in 2..7`, `row in 1..4` — central 75% width × 67% height):
        // Separates genuine distributed UIs/editors from perimeter-only custom shells (top header + left sidebar + bottom playback/status bar
        // surrounding an unpopulated DirectUI / `<canvas>` / Metal main content pane).
        let mainCanvasMinX = ix + (iw * 2) / 8
        let mainCanvasMaxX = ix + iw
        let mainCanvasMinY = iy + ih / 6
        let mainCanvasMaxY = iy + (ih * 5) / 6
        var hasMainCanvasControl = false
        var interiorYIntervals: [(minY: Int, maxY: Int)] = []
        interiorYIntervals.reserveCapacity(controlBoxes.count)
        let centralMinX = ix + (iw * 20) / 100
        let centralMaxX = ix + (iw * 80) / 100
        let bodyBandMinY = iy + (ih * 15) / 100
        let bodyBandMaxY = iy + (ih * 85) / 100
        var hasRightRailBodyControl = false
        var centralYIntervals: [(minY: Int, maxY: Int)] = []
        centralYIntervals.reserveCapacity(controlBoxes.count)

        for box in controlBoxes {
            let c = box.center
            if !(c.x < cornerMaxX && c.y < cornerMaxY),
                c.x >= wb.x, c.x <= wb.x + wb.width,
                c.y >= wb.y, c.y <= wb.y + wb.height
            {
                minNonCornerX = min(minNonCornerX, box.x)
                minNonCornerY = min(minNonCornerY, box.y)
            }
            if !hasMainCanvasControl,
                min(box.x + box.width, mainCanvasMaxX) > max(box.x, mainCanvasMinX),
                min(box.y + box.height, mainCanvasMaxY) > max(box.y, mainCanvasMinY)
            {
                hasMainCanvasControl = true
            }
            guard c.x >= ix, c.x <= ix + iw, c.y >= iy, c.y <= iy + ih else { continue }
            interiorCount += 1
            let clampedMinY = max(iy, box.y)
            let clampedMaxY = min(iy + ih, box.y + box.height)
            if clampedMaxY >= clampedMinY {
                interiorYIntervals.append((clampedMinY, clampedMaxY))
                let overlapsCentralX = min(box.x + box.width, centralMaxX) > max(box.x, centralMinX)
                if overlapsCentralX {
                    centralYIntervals.append((clampedMinY, clampedMaxY))
                } else if c.x >= centralMaxX && c.y >= bodyBandMinY && c.y <= bodyBandMaxY {
                    hasRightRailBodyControl = true
                }
            }
            let col = min(7, max(0, (c.x - ix) * 8 / iw))
            let row = min(5, max(0, (c.y - iy) * 6 / ih))
            let cellID = row * 8 + col
            occupiedCells.insert(cellID)
            if row >= 1 {
                occupiedBodyCells.insert(cellID)
            }
        }

        if interiorCount == 0 {
            return .none
        }

        let areaRatio = Double(wb.width * wb.height) / 1_000_000.0
        let minControls = areaRatio < 0.16 ? 3 : 8
        let minCells = areaRatio < 0.16 ? 2 : 4

        if interiorCount < minControls || occupiedCells.count < minCells {
            return .sparseInterior
        }
        // Sizable window whose AX nodes cluster strictly in the top 1/6 header strip while the main 5/6 viewport body is unpopulated
        if wb.height >= 240 && occupiedBodyCells.count < 2 {
            return .sparseInterior
        }
        // Sizable hybrid window where:
        // (a) an embedded sub-pane exposes AX nodes while leaving the outer shell's top header (>14% height) or left sidebar (>15% width) devoid of AX,
        // (b) perimeter chrome exposes AX nodes while the central 6×4 main canvas is empty, OR
        // (c) header + footer controls graze the edges while a massive middle band (>45% interior height) has zero AX nodes
        //     (e.g. deeply nested/truncated SPA content or unindexed PDF/canvas viewport)!
        if areaRatio >= 0.22 && wb.width >= 360 && wb.height >= 280 {
            let unpopulatedTopBand = minNonCornerY == Int.max || (minNonCornerY - wb.y) > (wb.height * 14 / 100)
            let unpopulatedLeftBand = minNonCornerX == Int.max || (minNonCornerX - wb.x) > (wb.width * 15 / 100)
            func largestVerticalGap(in intervals: [(minY: Int, maxY: Int)]) -> Int {
                guard !intervals.isEmpty else { return ih }
                let sortedY = intervals.sorted { $0.minY < $1.minY }
                var maxGap = 0
                var coveredEnd = iy
                for iv in sortedY {
                    if iv.minY > coveredEnd {
                        maxGap = max(maxGap, iv.minY - coveredEnd)
                    }
                    if iv.maxY > coveredEnd {
                        coveredEnd = iv.maxY
                    }
                }
                if (iy + ih) > coveredEnd {
                    maxGap = max(maxGap, (iy + ih) - coveredEnd)
                }
                return maxGap
            }
            let maxVerticalGap = largestVerticalGap(in: interiorYIntervals)
            let maxCentralVerticalGap = largestVerticalGap(in: centralYIntervals)
            let framedEmptyCanvasHole = hasRightRailBodyControl && (maxCentralVerticalGap * 100) > (ih * 45)
            let hugeUnindexedMiddleBand = (maxVerticalGap * 100) > (ih * 45) || framedEmptyCanvasHole
            if unpopulatedTopBand || unpopulatedLeftBand || !hasMainCanvasControl || hugeUnindexedMiddleBand {
                return .sparseInterior
            }
        }
        return .rich
    }

    /// Semantic specificity rank of a UI node role (concrete interactive controls > row/treeitem > cell > text > generic wrapper group).
    public static func semanticSpecificityRank(role: String, editable: Bool = false, focused: Bool = false) -> Int {
        let r = role.lowercased()
        let base: Int
        if editable || ["textfield", "textarea", "searchfield", "combobox", "password", "securetextfield"].contains(r) {
            base = 60
        } else if ["menuitem", "tab"].contains(r) {
            base = 52
        } else if ["button", "link", "checkbox", "radiobutton", "popupbutton", "menubutton", "slider", "disclosuretriangle"].contains(r) {
            base = 45
        } else if ["treeitem", "row"].contains(r) {
            base = 35
        } else if r == "cell" {
            base = 25
        } else if ["statictext", "text"].contains(r) {
            base = 15
        } else if ["group", "genericelement", "unknown"].contains(r) {
            base = 5
        } else {
            base = 30
        }
        return focused ? (base + 4) : base
    }

    /// Universal Spatial-Semantic Dominance Non-Maximum Suppression across overlapping parent/child/duplicate UI nodes.
    /// Keeps distinct adjacent controls intact while collapsing wrapper `[group]`s, redundant `[cell]`s inside `[treeitem]`/`[row]`, and exact duplicates.
    public static func deduplicateBySpatialDominance<T>(
        _ items: [T],
        box: (T) -> NormalizedRect,
        role: (T) -> String,
        label: (T) -> String,
        editable: (T) -> Bool,
        focused: (T) -> Bool
    ) -> [T] {
        guard items.count > 1 else { return items }
        var kept: [T] = []
        kept.reserveCapacity(items.count)

        for candidate in items {
            let cBox = box(candidate)
            let cCenter = cBox.center
            let cRank = semanticSpecificityRank(role: role(candidate), editable: editable(candidate), focused: focused(candidate))
            let cLabel = label(candidate).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if let existingIdx = kept.firstIndex(where: { existing in
                let eBox = box(existing)
                let eCenter = eBox.center
                let closeCenter = abs(eCenter.x - cCenter.x) <= 6 && abs(eCenter.y - cCenter.y) <= 6
                let overlap = iou(eBox, cBox)
                let eRank = semanticSpecificityRank(role: role(existing), editable: editable(existing), focused: focused(existing))

                // 0. Plain static/OCR text (`rank == 15`) rendered inside a single-line editable input (`rank == 60`, `height <= 64`),
                //    such as left-aligned typed value or placeholder text inside a wider search/text field:
                if min(cRank, eRank) == 15 && max(cRank, eRank) == 60 {
                    let editBox = (eRank == 60) ? eBox : cBox
                    let textBox = (eRank == 60) ? cBox : eBox
                    if editBox.height <= 64 {
                        let ix = max(0, min(editBox.x + editBox.width, textBox.x + textBox.width) - max(editBox.x, textBox.x))
                        let iy = max(0, min(editBox.y + editBox.height, textBox.y + textBox.height) - max(editBox.y, textBox.y))
                        let interArea = Double(ix * iy)
                        let textArea = Double(max(1, textBox.width * textBox.height))
                        if interArea / textArea >= 0.85 {
                            return true
                        }
                    }
                }

                guard closeCenter || overlap >= 0.48 else { return false }

                let eLabel = label(existing).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let labelsCompatible = eLabel.isEmpty || cLabel.isEmpty || eLabel == cLabel || eLabel.contains(cLabel) || cLabel.contains(eLabel)

                // 1. Generic wrapper or plain text node overlapping a concrete control
                if min(cRank, eRank) <= 15 && (closeCenter || (overlap >= 0.55 && labelsCompatible)) {
                    return true
                }
                // 2. Structural table/outline `cell` overlapping its `treeitem` / `row` / action control
                if min(cRank, eRank) == 25 && max(cRank, eRank) >= 35 && (closeCenter || overlap >= 0.48) && labelsCompatible {
                    return true
                }
                // 3. Exact duplicate control emitted by nested accessibility wrappers
                if (closeCenter || overlap >= 0.74) && !cLabel.isEmpty && cLabel == eLabel {
                    return true
                }
                return false
            }) {
                let existing = kept[existingIdx]
                let eBox = box(existing)
                let eRank = semanticSpecificityRank(role: role(existing), editable: editable(existing), focused: focused(existing))
                let eLabel = label(existing).trimmingCharacters(in: .whitespacesAndNewlines)

                let candidateWins: Bool
                if cRank != eRank {
                    candidateWins = cRank > eRank
                } else if focused(candidate) != focused(existing) {
                    candidateWins = focused(candidate)
                } else if cLabel.isEmpty != eLabel.isEmpty {
                    candidateWins = !cLabel.isEmpty
                } else {
                    let cArea = max(1, cBox.width * cBox.height)
                    let eArea = max(1, eBox.width * eBox.height)
                    candidateWins = cArea < eArea
                }

                if candidateWins {
                    kept[existingIdx] = candidate
                }
                continue
            }
            kept.append(candidate)
        }
        return kept
    }

    /// Assigns spatial salience tier (`0` highest .. `3` peripheral bottom status strip) so primary workspace controls & tabs are never evicted.
    public static func spatialSalienceTier(
        box: NormalizedRect,
        role: String,
        editable: Bool,
        focused: Bool,
        isOverlayOrMenu: Bool,
        windowBox: NormalizedRect?
    ) -> Int {
        if focused || isOverlayOrMenu {
            return 0
        }
        let r = role.lowercased()
        if editable || ["tab", "menuitem", "searchfield", "textfield"].contains(r) {
            return 1
        }
        let wb = windowBox ?? NormalizedRect(x: 0, y: 24, width: 1000, height: 976)
        if wb.height >= 260 && box.center.y >= (wb.y + wb.height - 28) && box.height <= 30 {
            return 3
        }
        return 2
    }

    public static func iou(_ a: NormalizedRect, _ b: NormalizedRect) -> Double {
        let ix = max(0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
        let iy = max(0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
        let inter = Double(ix * iy)
        guard inter > 0 else { return 0 }
        let union = Double(a.width * a.height + b.width * b.height) - inter
        return union > 0 ? inter / union : 0
    }

    // MARK: - Window-Hierarchy Anchor Selection, Child-Popup Union & Speculative ROI Coverage

    /// Scale-invariant 2D predicate identifying a subordinate attached child overlay (autocomplete dropdown, popover, floating strip)
    /// sitting in front of a larger same-PID workspace window, without misclassifying independent standard workspace windows.
    public static func isSubordinateChildOverlay(front: CGRect, host: CGRect) -> Bool {
        guard !front.isNull, !front.isEmpty, !host.isNull, !host.isEmpty,
            front.width > 0, front.height > 0, host.width > 0, host.height > 0
        else { return false }
        let frontArea = front.width * front.height
        let hostArea = host.width * host.height
        guard hostArea >= frontArea * 2.6 else { return false }
        let compactAlongOneAxis = (front.width <= host.width * 0.36) || (front.height <= host.height * 0.32)
        guard compactAlongOneAxis else { return false }
        let expandedHost = host.insetBy(dx: -host.width * 0.04, dy: -host.height * 0.04)
        let inter = front.intersection(expandedHost)
        let interArea = inter.isNull ? 0 : (inter.width * inter.height)
        return interArea >= frontArea * 0.60
    }

    /// Selects the primary workspace window index from Z-ordered (front-to-back) same-PID on-screen windows:
    /// - Prefers substantive `layer == 0` windows (`height >= minWorkspaceHeight`),
    /// - Never lets a narrow/short attached child dropdown or floating strip hijack the anchor away from its host workspace window.
    public static func selectPrimaryWorkspaceWindowIndex(
        bounds: [CGRect],
        layers: [Int],
        minWorkspaceHeight: CGFloat = 160
    ) -> Int? {
        guard !bounds.isEmpty, bounds.count == layers.count else { return bounds.indices.first }
        let substantiveLayer0 = bounds.indices.filter {
            layers[$0] == 0 && bounds[$0].height >= minWorkspaceHeight
        }
        if let firstIdx = substantiveLayer0.first {
            var chosen = firstIdx
            for candidateIdx in substantiveLayer0.dropFirst() {
                if isSubordinateChildOverlay(front: bounds[chosen], host: bounds[candidateIdx]) {
                    chosen = candidateIdx
                }
            }
            return chosen
        }
        if let tallIdx = bounds.indices.first(where: { bounds[$0].height >= minWorkspaceHeight }) {
            return tallIdx
        }
        if let layer0Idx = bounds.indices.first(where: { layers[$0] == 0 }) {
            return layer0Idx
        }
        return 0
    }

    public static func selectPrimaryWorkspaceWindowIndex(
        normalizedBounds: [NormalizedRect],
        layers: [Int],
        minWorkspaceHeight: Int = 148
    ) -> Int? {
        let cgBounds = normalizedBounds.map {
            CGRect(x: CGFloat($0.x), y: CGFloat($0.y), width: CGFloat($0.width), height: CGFloat($0.height))
        }
        return selectPrimaryWorkspaceWindowIndex(
            bounds: cgBounds,
            layers: layers,
            minWorkspaceHeight: CGFloat(minWorkspaceHeight)
        )
    }

    /// Unions `primaryBox` with higher-Z same-PID child/popup overlay boxes (such as autocomplete dropdown `NSWindow`s)
    /// that overlap or attach adjacent to `primaryBox`, keeping both parent controls and protruding popup items inside `windowBox`.
    public static func composeWorkspaceWindowBox(
        primaryBox: NormalizedRect?,
        samePIDOverlayBoxes: [NormalizedRect]
    ) -> NormalizedRect? {
        guard var unionBox = primaryBox else {
            return samePIDOverlayBoxes.first
        }
        guard !samePIDOverlayBoxes.isEmpty else { return unionBox }
        let attachEnvelope = NormalizedRect(
            x: max(0, unionBox.x - 40),
            y: max(0, unionBox.y - 40),
            width: min(1000, unionBox.width + 80),
            height: min(1000, unionBox.height + 80)
        )
        for overlay in samePIDOverlayBoxes where overlay.width >= 40 && overlay.height >= 24 {
            let ix = max(0, min(attachEnvelope.x + attachEnvelope.width, overlay.x + overlay.width) - max(attachEnvelope.x, overlay.x))
            let iy = max(0, min(attachEnvelope.y + attachEnvelope.height, overlay.y + overlay.height) - max(attachEnvelope.y, overlay.y))
            guard ix > 0 && iy > 0 else { continue }
            let minX = max(0, min(unionBox.x, overlay.x))
            let minY = max(0, min(unionBox.y, overlay.y))
            let maxX = min(1000, max(unionBox.x + unionBox.width, overlay.x + overlay.width))
            let maxY = min(1000, max(unionBox.y + unionBox.height, overlay.y + overlay.height))
            unionBox = NormalizedRect(
                x: minX,
                y: minY,
                width: max(1, maxX - minX),
                height: max(1, maxY - minY)
            )
        }
        return unionBox
    }

    /// Canonical `0..1000` normalized region scanned by `VisionPerception.detect` for a given `windowBox` hint.
    public static func effectiveVisionROI(for windowBox: NormalizedRect?) -> NormalizedRect {
        let raw: NormalizedRect
        if let wb = windowBox, wb.width >= 60, wb.height >= 60 {
            raw = wb
        } else {
            raw = NormalizedRect(x: 0, y: 34, width: 1000, height: 936)
        }
        let minX = min(960, max(0, raw.x))
        let minY = min(960, max(0, raw.y))
        let width = min(1000 - minX, max(40, raw.width))
        let height = min(1000 - minY, max(40, raw.height))
        return NormalizedRect(x: minX, y: minY, width: width, height: height)
    }

    /// Verifies that a concurrent speculative Vision OCR pass scanned at least `94%` of the resolved `actualWindowBox`.
    /// Prevents stale narrow popup ROIs (e.g. after a dropdown closes or window resizes/switches) from cropping out the main window.
    public static func doesSpeculativeROICoverWindow(
        hintROI: NormalizedRect?,
        actualWindowBox: NormalizedRect?
    ) -> Bool {
        let scanned = effectiveVisionROI(for: hintROI)
        let required = effectiveVisionROI(for: actualWindowBox)
        let ix = max(0, min(scanned.x + scanned.width, required.x + required.width) - max(scanned.x, required.x))
        let iy = max(0, min(scanned.y + scanned.height, required.y + required.height) - max(scanned.y, required.y))
        let interArea = Double(ix * iy)
        let requiredArea = Double(max(1, required.width * required.height))
        return (interArea / requiredArea) >= 0.94
    }

    // MARK: - 2D Constructive Solid Geometry (CSG) Clickable Surface Solver

    /// Scale-invariant homogeneous degree-3 clearance score (`w * h * min(w, h)`):
    /// Jointly rewards unobstructed target area and 2D inscribed boundary clearance while naturally crushing thin slivers,
    /// with zero hardcoded pixel thresholds (`score(λR) = λ³ score(R)` across all font sizes, zoom levels, and DPI scales).
    public static func csgClearanceScore(_ rect: CGRect) -> CGFloat {
        guard !rect.isNull, !rect.isEmpty, rect.width > 0, rect.height > 0 else { return 0 }
        return rect.width * rect.height * min(rect.width, rect.height)
    }

    /// Computes ranked interior clickable candidate points on a UI node's true painted surface:
    /// `S(u) = (⋃ Primitives(u)) \ (⋃ Competitors(u))`
    /// - `outerBox`: The node's clipped outer AABB envelope `B(u)`.
    /// - `primitives`: Painted leaf boxes inside `u`'s subtree (or `[outerBox]` for atomic controls with no geometric children).
    /// - `competitors`: Smaller independent interactive controls overlapping `B(u)` (nested sub-buttons or notched sibling controls).
    public static func resolveCSGCandidates(
        outerBox: CGRect,
        primitives: [CGRect],
        competitors: [CGRect]
    ) -> [CGPoint] {
        guard !outerBox.isNull, !outerBox.isEmpty, outerBox.width > 0, outerBox.height > 0 else {
            return []
        }

        let outerArea = outerBox.width * outerBox.height
        let centroid = CGPoint(x: outerBox.midX, y: outerBox.midY)

        var validPrimitives: [CGRect] = []
        validPrimitives.reserveCapacity(max(1, primitives.count))
        for p in primitives {
            let clipped = p.intersection(outerBox)
            if !clipped.isNull, !clipped.isEmpty, clipped.width > 0.5, clipped.height > 0.5 {
                validPrimitives.append(clipped)
            }
        }
        if validPrimitives.isEmpty {
            validPrimitives = [outerBox]
        }

        var validHoles: [CGRect] = []
        validHoles.reserveCapacity(competitors.count)
        for comp in competitors {
            guard !comp.isNull, !comp.isEmpty, comp.width > 0, comp.height > 0 else { continue }
            let compArea = comp.width * comp.height
            guard compArea < outerArea * 0.96 else { continue }
            // Proportional micro-margin keeps click anchors away from the shared border of an adjacent competing button
            let pad = min(1.5, min(comp.width, comp.height) * 0.08)
            let expanded = comp.insetBy(dx: -pad, dy: -pad).intersection(outerBox)
            if !expanded.isNull, !expanded.isEmpty, expanded.width > 0.5, expanded.height > 0.5 {
                validHoles.append(expanded)
            }
        }

        var candidates: [CGPoint] = []
        let centroidInPositive = validPrimitives.contains { $0.contains(centroid) }
        let centroidInHole = validHoles.contains { $0.contains(centroid) }

        var freeRects: [CGRect] = []
        for prim in validPrimitives {
            let subtracted = subtractHoles(from: prim, holes: validHoles)
            freeRects.append(contentsOf: subtracted)
        }

        // Strict Single-Truth 2D Clearance Ranking:
        // Maximum-clearance unobstructed free sub-rectangles (`w * h * min(w, h)`) ALWAYS lead `candidates`
        // so `outerBox`'s raw geometric midpoint can never hijack a compound multi-line link or hole-notched tab!
        let rankedFree = pruneDominatedRects(freeRects)
            .sorted { csgClearanceScore($0) > csgClearanceScore($1) }

        func appendUniqueCandidate(_ pt: CGPoint) {
            guard !validHoles.contains(where: { $0.contains(pt) }),
                !candidates.contains(where: { hypot($0.x - pt.x, $0.y - pt.y) <= 1.5 })
            else { return }
            candidates.append(pt)
        }

        for rect in rankedFree {
            appendUniqueCandidate(CGPoint(x: rect.midX, y: rect.midY))
        }
        // Secondary horizontal interior anchors (`26%` left-aligned glyph core & `74%` right core) on top free rectangles
        // so left-aligned inline links inside wider heading/container boxes always provide a verified glyph-hit fallback!
        for rect in rankedFree.prefix(3) where rect.width >= 16 {
            appendUniqueCandidate(CGPoint(x: rect.minX + rect.width * 0.26, y: rect.midY))
            appendUniqueCandidate(CGPoint(x: rect.minX + rect.width * 0.74, y: rect.midY))
        }

        if centroidInPositive && !centroidInHole {
            appendUniqueCandidate(centroid)
        }

        if candidates.isEmpty {
            // Degenerate fallback when holes cover ~100% of primitives: fall back to largest unsubtracted primitive center
            for prim in validPrimitives.sorted(by: { csgClearanceScore($0) > csgClearanceScore($1) }) {
                let pt = CGPoint(x: prim.midX, y: prim.midY)
                if !candidates.contains(where: { hypot($0.x - pt.x, $0.y - pt.y) <= 1.5 }) {
                    candidates.append(pt)
                }
            }
        }
        if candidates.isEmpty {
            candidates.append(centroid)
        }
        return candidates
    }

    public static func resolveCSGActivationPoint(
        outerBox: CGRect,
        primitives: [CGRect],
        competitors: [CGRect]
    ) -> CGPoint {
        resolveCSGCandidates(
            outerBox: outerBox,
            primitives: primitives,
            competitors: competitors
        ).first ?? CGPoint(x: outerBox.midX, y: outerBox.midY)
    }

    public static func resolveCSGActivationPoint(
        outerBox: NormalizedRect,
        primitives: [NormalizedRect],
        competitors: [NormalizedRect]
    ) -> NormalizedPoint {
        let outer = CGRect(
            x: CGFloat(outerBox.x),
            y: CGFloat(outerBox.y),
            width: CGFloat(max(1, outerBox.width)),
            height: CGFloat(max(1, outerBox.height))
        )
        let primRects = primitives.map {
            CGRect(x: CGFloat($0.x), y: CGFloat($0.y), width: CGFloat($0.width), height: CGFloat($0.height))
        }
        let compRects = competitors.map {
            CGRect(x: CGFloat($0.x), y: CGFloat($0.y), width: CGFloat($0.width), height: CGFloat($0.height))
        }
        let pt = resolveCSGActivationPoint(outerBox: outer, primitives: primRects, competitors: compRects)
        return NormalizedPoint(x: Int(pt.x.rounded()), y: Int(pt.y.rounded()))
    }

    private static func subtractHoles(from primitive: CGRect, holes: [CGRect]) -> [CGRect] {
        guard !holes.isEmpty else { return [primitive] }
        var fragments: [CGRect] = [primitive]
        for hole in holes {
            var next: [CGRect] = []
            next.reserveCapacity(fragments.count * 2)
            for frag in fragments {
                let inter = frag.intersection(hole)
                if inter.isNull || inter.isEmpty || inter.width <= 0.25 || inter.height <= 0.25 {
                    next.append(frag)
                    continue
                }
                if inter.minX - frag.minX >= 1.0 {
                    next.append(CGRect(x: frag.minX, y: frag.minY, width: inter.minX - frag.minX, height: frag.height))
                }
                if frag.maxX - inter.maxX >= 1.0 {
                    next.append(CGRect(x: inter.maxX, y: frag.minY, width: frag.maxX - inter.maxX, height: frag.height))
                }
                if inter.minY - frag.minY >= 1.0 {
                    next.append(CGRect(x: frag.minX, y: frag.minY, width: frag.width, height: inter.minY - frag.minY))
                }
                if frag.maxY - inter.maxY >= 1.0 {
                    next.append(CGRect(x: frag.minX, y: inter.maxY, width: frag.width, height: frag.maxY - inter.maxY))
                }
            }
            fragments = Array(
                pruneDominatedRects(next)
                    .sorted { csgClearanceScore($0) > csgClearanceScore($1) }
                    .prefix(16)
            )
            if fragments.isEmpty { break }
        }
        return fragments
    }

    private static func pruneDominatedRects(_ rects: [CGRect]) -> [CGRect] {
        guard rects.count > 1 else { return rects }
        var kept: [CGRect] = []
        kept.reserveCapacity(rects.count)
        for i in rects.indices {
            let candidate = rects[i]
            var dominated = false
            for j in rects.indices where i != j {
                let other = rects[j]
                if other.insetBy(dx: -0.25, dy: -0.25).contains(candidate) {
                    if csgClearanceScore(other) > csgClearanceScore(candidate) || j < i {
                        dominated = true
                        break
                    }
                }
            }
            if !dominated {
                kept.append(candidate)
            }
        }
        return kept
    }
}

/// Fast 32x18 luminance fingerprint used to gate redundant frames without full-image JPEG encoding.
public struct LumaSignature: Equatable, Sendable {
    public static let columns = 32
    public static let rows = 18
    public static let count = columns * rows

    public let samples: [UInt8]

    public init?(samples: [UInt8]) {
        guard samples.count == Self.count else { return nil }
        self.samples = samples
    }

    public enum FeedbackRegime: Equatable, Sendable {
        /// Zero pixel response across the entire display (dead click or ignored shortcut).
        case none
        /// Minor localized highlight/hover/caret change (`<1.8%` area), without a structural view, modal, scroll, or content transition.
        case microHighlightOnly
        /// Genuine structural UI transition (new content, modal/menu popup, scroll movement, window/tab switch).
        case materialTransition
    }

    public struct DiffMetrics: Equatable, Sendable {
        public let meanDelta: Double
        public let activeCellRatio: Double
        public let peakDelta: Int

        /// Detects full-screen transitions, localized popups/menus, AND thin multi-cell SPA text list hydration
        /// (`>= 3` active cells = `0.5%` area with `peakDelta >= 16`), while ignoring 1–2 cell blinking carets or clock seconds!
        public var isMaterialChange: Bool {
            meanDelta >= 2.2 || activeCellRatio >= 0.018 || (peakDelta >= 16 && activeCellRatio >= 0.005)
        }

        /// Sensitive localized post-action feedback check: detects even a single small button, play/pause icon,
        /// checkbox, or list-row selection changing state while rejecting dead 0-effect clicks.
        public var hasAnyLocalizedFeedback: Bool {
            isMaterialChange || peakDelta >= 14 || meanDelta >= 0.45 || activeCellRatio >= 0.003
        }

        /// 3-Regime physical feedback classification separating mere row-selection highlights from genuine state transitions.
        public var regime: FeedbackRegime {
            if isMaterialChange {
                return .materialTransition
            }
            if hasAnyLocalizedFeedback {
                return .microHighlightOnly
            }
            return .none
        }
    }

    public func diff(from previous: LumaSignature) -> DiffMetrics {
        guard samples.count == previous.samples.count, !samples.isEmpty else {
            return DiffMetrics(meanDelta: 255, activeCellRatio: 1, peakDelta: 255)
        }
        var sum = 0
        var active = 0
        var peak = 0
        for i in 0..<samples.count {
            let d = abs(Int(samples[i]) - Int(previous.samples[i]))
            sum += d
            if d >= 12 { active += 1 }
            if d > peak { peak = d }
        }
        let n = Double(samples.count)
        return DiffMetrics(
            meanDelta: Double(sum) / n,
            activeCellRatio: Double(active) / n,
            peakDelta: peak
        )
    }
}

/// Before/after semantic scene-graph delta (`UIContextSnapshot` diff) used as causal action-effect evidence
/// alongside `LumaSignature.diff`, especially on web/canvas apps where transient pixels lag behind state changes.
public struct UIElementDelta: Equatable, Sendable {
    public let windowChanged: Bool
    public let oldWindowTitle: String?
    public let newWindowTitle: String?
    public let removedLabels: [String]
    public let addedLabels: [String]

    public var hasStructuralChange: Bool {
        windowChanged || !removedLabels.isEmpty || !addedLabels.isEmpty
    }

    public var compactSummary: String {
        var parts: [String] = []
        if windowChanged {
            let oldT = oldWindowTitle.map { "\"\($0.prefix(36))\"" } ?? "无"
            let newT = newWindowTitle.map { "\"\($0.prefix(36))\"" } ?? "无"
            parts.append("窗口 \(oldT) → \(newT)")
        }
        if !removedLabels.isEmpty {
            let listed = removedLabels.prefix(6).map { "\"\($0)\"" }.joined(separator: ", ")
            parts.append("消失=[\(listed)]")
        }
        if !addedLabels.isEmpty {
            let listed = addedLabels.prefix(6).map { "\"\($0)\"" }.joined(separator: ", ")
            parts.append("新增=[\(listed)]")
        }
        return parts.isEmpty ? "UI标签无增减" : "UI变化: " + parts.joined(separator: " | ")
    }
}

extension SceneGraphGeometry {
    /// Computes meaningful before/after UI label transitions (ignoring pure window chrome and 1-char OCR noise).
    public static func computeElementDelta(
        before: UIContextSnapshot?,
        after: UIContextSnapshot?
    ) -> UIElementDelta {
        guard let before, let after else {
            return UIElementDelta(
                windowChanged: false,
                oldWindowTitle: before?.windowTitle,
                newWindowTitle: after?.windowTitle,
                removedLabels: [],
                addedLabels: []
            )
        }
        let appChanged = before.frontmostApp != after.frontmostApp
        let titleChanged = (before.windowTitle ?? "") != (after.windowTitle ?? "")
        let fsChanged = before.isFullScreen != after.isFullScreen
        let windowChanged = appChanged || titleChanged || fsChanged

        func extractLabels(from snap: UIContextSnapshot) -> (ordered: [String], lowered: Set<String>) {
            var seen = Set<String>()
            var ordered: [String] = []
            for el in snap.elements where el.role != "window" {
                let clean = UIElementSnapshot.sanitizeText(el.label, maxLength: 28)
                guard clean.count >= 2 else { continue }
                let key = clean.lowercased()
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                ordered.append(clean)
            }
            return (ordered, seen)
        }

        let b = extractLabels(from: before)
        let a = extractLabels(from: after)
        let removed = b.ordered.filter { !a.lowered.contains($0.lowercased()) }
        let added = a.ordered.filter { !b.lowered.contains($0.lowercased()) }

        return UIElementDelta(
            windowChanged: windowChanged,
            oldWindowTitle: before.windowTitle ?? before.frontmostApp,
            newWindowTitle: after.windowTitle ?? after.frontmostApp,
            removedLabels: Array(removed.prefix(8)),
            addedLabels: Array(added.prefix(8))
        )
    }
}
