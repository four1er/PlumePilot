import Foundation

/// Compact semantic snapshot of an interactive or focused accessibility control on screen.
public struct UIElementSnapshot: Codable, Equatable, Sendable {
    public let ref: String
    public let role: String
    public let label: String
    public let value: String?
    public let box: NormalizedRect
    public let enabled: Bool
    public let focused: Bool
    public let secure: Bool
    public let pressable: Bool
    public let editable: Bool

    public init(
        ref: String,
        role: String,
        label: String,
        value: String? = nil,
        box: NormalizedRect,
        enabled: Bool = true,
        focused: Bool = false,
        secure: Bool = false,
        pressable: Bool = false,
        editable: Bool = false
    ) {
        self.ref = Self.normalizeRef(ref)
        self.role = role
        self.label = Self.sanitizeText(label, maxLength: 120)
        if secure {
            self.value = nil
        } else if let v = value.map({ Self.sanitizeText($0, maxLength: 80) }), !v.isEmpty {
            self.value = v
        } else {
            self.value = nil
        }
        self.box = box
        self.enabled = enabled
        self.focused = focused
        self.secure = secure
        self.pressable = pressable
        self.editable = editable
    }

    /// Strips Unicode Format (`Cf`, e.g. zero-width watermarks `\u200B..\u206F`, `\uFEFF`) and Control (`Cc`) scalars,
    /// collapsing whitespace runs so UI labels and window titles stay clean and compact across all apps.
    public static func sanitizeText(_ raw: String, maxLength: Int = 120) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.utf8.count, maxLength * 2))
        var lastWasSpace = true
        for sc in raw.unicodeScalars {
            if sc == " " || sc == "\t" || sc == "\n" || sc == "\r" {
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

/// Combined live window and accessibility context aligned to a specific screen observation epoch.
public struct UIContextSnapshot: Codable, Equatable, Sendable {
    public let observationID: UInt64
    public let frontmostApp: String
    public let bundleID: String?
    public let pid: Int32
    public let windowTitle: String?
    public let windowBox: NormalizedRect?
    public let focusedRef: String?
    public let focusedSecure: Bool
    public let runningApps: [String]
    public let openWindows: [String]
    public let elements: [UIElementSnapshot]

    public init(
        observationID: UInt64,
        frontmostApp: String,
        bundleID: String? = nil,
        pid: Int32,
        windowTitle: String? = nil,
        windowBox: NormalizedRect? = nil,
        focusedRef: String? = nil,
        focusedSecure: Bool = false,
        runningApps: [String] = [],
        openWindows: [String] = [],
        elements: [UIElementSnapshot] = []
    ) {
        self.observationID = observationID
        self.frontmostApp = frontmostApp
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle.map { UIElementSnapshot.sanitizeText($0, maxLength: 140) }
        self.windowBox = windowBox
        self.focusedRef = focusedRef.map(UIElementSnapshot.normalizeRef)
        self.focusedSecure = focusedSecure
        self.runningApps = runningApps
        self.openWindows = openWindows
        self.elements = elements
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
        header += " coordSpace=0..1000x0..1000"
        if focusedSecure {
            header += " focused=SECURE_PASSWORD_FIELD"
        } else if let focusedRef {
            header += " focused=#\(focusedRef)"
        }
        lines.append(header)
        if !runningApps.isEmpty {
            lines.append("runningApps=[\(runningApps.prefix(16).joined(separator: ", "))]")
        }
        if !openWindows.isEmpty {
            lines.append("openWindows=[\(openWindows.prefix(12).joined(separator: " | "))]")
        }

        for el in elements.prefix(maxElements) {
            var flags: [String] = []
            if el.focused { flags.append("focused") }
            if el.secure { flags.append("secure") }
            if el.editable { flags.append("editable") }
            if !el.enabled { flags.append("disabled") }
            let flagText = flags.isEmpty ? "" : " {\(flags.joined(separator: ","))}"
            let valText = el.value.map { " val=\"\($0)\"" } ?? ""
            let labelText = el.label.isEmpty ? "" : " \"\(el.label)\""
            lines.append(
                "#\(el.ref) [\(el.role)]\(labelText)\(valText) center=(\(el.box.center.x),\(el.box.center.y))\(flagText)"
            )
        }
        if elements.count > maxElements {
            lines.append("... (\(elements.count - maxElements) more controls omitted; use 0..1000 normalized (x,y) if needed)")
        }
        return lines.joined(separator: "\n")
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

    public struct DiffMetrics: Equatable, Sendable {
        public let meanDelta: Double
        public let activeCellRatio: Double
        public let peakDelta: Int

        /// Detects both full-screen transitions (scroll/window switch) and localized popups/menus,
        /// while ignoring 1-2 cell blinking carets or menu-bar clock seconds.
        public var isMaterialChange: Bool {
            meanDelta >= 2.2 || activeCellRatio >= 0.018 || (peakDelta >= 38 && activeCellRatio >= 0.005)
        }

        /// Sensitive localized post-action feedback check: detects even a single small button, play/pause icon,
        /// checkbox, or list-row selection changing state while rejecting dead 0-effect clicks.
        public var hasAnyLocalizedFeedback: Bool {
            isMaterialChange || peakDelta >= 14 || meanDelta >= 0.45 || activeCellRatio >= 0.003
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
