import Foundation

public enum ExecutionMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case copilot = "实时协作"
    case confirmEach = "逐次确认"
    case guideOnly = "仅视觉引导"

    public var id: String { rawValue }

    public var subtitle: String {
        switch self {
        case .copilot: "常规点击、输入和滚动自动执行；支付、删除、发送与密码框强制确认"
        case .confirmEach: "每一步操作前先在屏幕高亮目标并等待你确认"
        case .guideOnly: "只在屏幕上画框、箭头和讲解，绝不注入任何点击或按键"
        }
    }
}

public enum MouseButton: String, Codable, Equatable, Sendable {
    case left, right, middle
}

public enum KeyModifier: String, Codable, Equatable, Hashable, Sendable {
    case command, shift, option, control
}

public enum AnnotationKind: String, Codable, Equatable, Sendable {
    case box, circle, arrow, label
}

public struct OverlayAnnotation: Codable, Equatable, Sendable {
    public let kind: AnnotationKind
    public let x: Int
    public let y: Int
    public let width: Int?
    public let height: Int?
    public let toX: Int?
    public let toY: Int?
    public let text: String?

    public static let maxNormalizedCoordinate = 1000

    public init(
        kind: AnnotationKind,
        x: Int,
        y: Int,
        width: Int? = nil,
        height: Int? = nil,
        toX: Int? = nil,
        toY: Int? = nil,
        text: String? = nil
    ) {
        self.kind = kind
        self.x = min(Self.maxNormalizedCoordinate, max(0, x))
        self.y = min(Self.maxNormalizedCoordinate, max(0, y))
        self.width = width.map { min(Self.maxNormalizedCoordinate, max(8, $0)) }
        self.height = height.map { min(Self.maxNormalizedCoordinate, max(8, $0)) }
        self.toX = toX.map { min(Self.maxNormalizedCoordinate, max(0, $0)) }
        self.toY = toY.map { min(Self.maxNormalizedCoordinate, max(0, $0)) }
        self.text = text.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)) }
    }

    /// Unified normalized `0..1000 × 0..1000` bounding-box resolver for `.box` and `.circle` annotations:
    /// - When `width == nil && height == nil` (point-centered marker `{"kind":"circle","x":cx,"y":cy}`), centers a `defaultPointSize × defaultPointSize`
    ///   square around `(x, y)` clamped inside `0..1000`.
    /// - When `width` or `height` is provided (`{"kind":"circle"|"box","x":left,"y":top,"width":w,"height":h}`), treats `(x, y)` uniformly as
    ///   the top-left `0..1000` bounding-box corner and preserves full rectangular `(width, height)` so `.circle` circumscribes rectangular
    ///   PDF diagrams, charts, formulas, and UI regions with a fitted ellipse rather than centering on the top-left corner.
    public func resolvedNormalizedRect(defaultPointSize: Int = 76) -> NormalizedRect {
        let maxC = Self.maxNormalizedCoordinate
        if width == nil && height == nil {
            let side = min(maxC, max(16, defaultPointSize))
            let x0 = min(maxC - side, max(0, x - side / 2))
            let y0 = min(maxC - side, max(0, y - side / 2))
            return NormalizedRect(x: x0, y: y0, width: side, height: side)
        }
        let rawW = width ?? height ?? defaultPointSize
        let rawH = height ?? width ?? defaultPointSize
        let w = max(8, min(maxC, rawW))
        let h = max(8, min(maxC, rawH))
        let clampedX = min(maxC - w, max(0, x))
        let clampedY = min(maxC - h, max(0, y))
        return NormalizedRect(x: clampedX, y: clampedY, width: w, height: h)
    }
}

/// Universal desktop control primitives. Zero synthetic case-specific hacks.
public enum AgentStep: Codable, Equatable, Sendable {
    case click(ref: String?, x: Int?, y: Int?, button: MouseButton, count: Int, modifiers: [KeyModifier])
    case move(ref: String?, x: Int?, y: Int?)
    case drag(fromX: Int, fromY: Int, toX: Int, toY: Int)
    case scroll(ref: String?, x: Int?, y: Int?, deltaX: Int, deltaY: Int)
    case type(text: String, ref: String?, x: Int?, y: Int?, clearFirst: Bool, submit: Bool)
    case hotkey(key: String, modifiers: [KeyModifier])
    case invokeMenu(path: String)
    case openApp(name: String)
    case openURL(url: String)
    case wait(milliseconds: Int)
    case zoom(roi: NormalizedRect)
    case observe(
        roi: NormalizedRect?,
        anchors: [TrackedAnchorSeed],
        minObserveMs: Int,
        settleMs: Int,
        maxWaitMs: Int
    )

    /// Strict separation between side-effect-free perception/timing tools and OS-mutating actions:
    /// Read-only tools (`zoom`, `observe`, `wait`) MUST NEVER run pixel-diff dead-action checks,
    /// receive `[未引起界面响应]` stamps, or enter `forbiddenDeadActions`.
    public var isReadOnlyObservationTool: Bool {
        switch self {
        case .zoom, .observe, .wait:
            return true
        case .click, .move, .drag, .scroll, .type, .hotkey, .invokeMenu, .openApp, .openURL:
            return false
        }
    }

    /// Immutable semantic execution receipt resolved at action time against the snapshot that supplied `#ref`.
    /// Eliminates ephemeral `#ID` renumbering drift (e.g. `#57` shifting across `"Play"` -> `"Wheel of Fortune"` -> `"Round 1"`).
    public func resolvedSemanticSummary(in context: UIContextSnapshot?) -> String {
        func describeTarget(ref: String?, x: Int?, y: Int?) -> String {
            if let ref, let el = context?.element(forRef: ref) {
                let cleanLabel = el.label.trimmingCharacters(in: .whitespacesAndNewlines)
                let shownLabel = cleanLabel.isEmpty ? "" : " \"\(String(cleanLabel.prefix(28)))\""
                return "[\(el.role)]\(shownLabel) @(\(el.activationPoint.x),\(el.activationPoint.y))"
            }
            if let x, let y {
                return "(\(x), \(y))"
            }
            if let ref {
                return "#\(ref)"
            }
            return "当前焦点"
        }

        switch self {
        case .click(let ref, let x, let y, let button, let count, let mods):
            let clickName = button == .right ? "右键点击" : (count >= 2 ? "双击" : "点击")
            let modPrefix = mods.isEmpty ? "" : mods.map(\.rawValue).joined(separator: "+") + "+"
            return "\(modPrefix)\(clickName) \(describeTarget(ref: ref, x: x, y: y))"
        case .move(let ref, let x, let y):
            return "移动指针至 \(describeTarget(ref: ref, x: x, y: y))"
        case .scroll(let ref, let x, let y, let dx, let dy):
            let dominant = max(abs(dy), abs(dx))
            let dir = abs(dy) >= abs(dx) ? (dy >= 0 ? "向下" : "向上") : (dx >= 0 ? "向右" : "向左")
            let target = (ref != nil || (x != nil && y != nil)) ? describeTarget(ref: ref, x: x, y: y) : "当前区域"
            return "\(dir)滚动 \(target) (\(dominant)px)"
        case .type(let text, let ref, let x, let y, _, let submit):
            let preview = text.count > 24 ? String(text.prefix(24)) + "…" : text
            let target = (ref != nil || (x != nil && y != nil)) ? " 到 \(describeTarget(ref: ref, x: x, y: y))" : ""
            return "输入「\(preview)」\(target)" + (submit ? " 并回车" : "")
        case .drag, .hotkey, .invokeMenu, .openApp, .openURL, .wait, .zoom, .observe:
            return summary
        }
    }

    /// Decision #2 Co-Speech Safety Boundary:
    /// Only reversible, non-mutating navigation/positioning primitives may execute mid-utterance before final endpoint confirmation;
    /// clicks, text entry, hotkeys, menu commands, drags, and multi-second observation windows ALWAYS wait behind the final Commit Barrier.
    public var isSafeCoSpeechPrefixStep: Bool {
        switch self {
        case .openApp, .openURL, .scroll, .move:
            return true
        case .click, .drag, .type, .hotkey, .invokeMenu, .wait, .zoom, .observe:
            return false
        }
    }

    /// Target-resolved semantic signature for loop/oscillation breaking:
    /// Normalizes volatile `#ref` badge shifts and minor coordinate jitter (such as when creating items shifts row `#ID`s)
    /// while preserving target role/label identity and action payload.
    public func semanticLoopSignature(in context: UIContextSnapshot?) -> String {
        switch self {
        case .click(let ref, let x, let y, let button, let count, let mods):
            let modTag = mods.map(\.rawValue).sorted().joined(separator: "+")
            if let ref, let el = context?.element(forRef: ref) {
                let labelKey = el.label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if !labelKey.isEmpty {
                    return "click:\(el.role):\(labelKey.prefix(32)):\(button.rawValue):\(count):\(modTag)"
                }
                return "click:\(el.role):cell(\(el.activationPoint.x / 60),\(el.activationPoint.y / 60)):\(button.rawValue):\(count):\(modTag)"
            }
            if let x, let y {
                // Icon-scale ~1.4% spatial cell (`14` normalized units ≈ 26px on 1080p) blocks dead-spot repeats
                // without falsely aborting 30–80px directional coordinate adjustments on adjacent unmarked icons!
                return "click:xy(\(x / 14),\(y / 14)):\(button.rawValue):\(count):\(modTag)"
            }
            return "click:ref(\(ref ?? "?")):\(button.rawValue):\(count):\(modTag)"

        case .move(let ref, let x, let y):
            if let ref, let el = context?.element(forRef: ref), !el.label.isEmpty {
                return "move:\(el.role):\(el.label.lowercased().prefix(24))"
            }
            return "move:\((x ?? 0) / 80):\((y ?? 0) / 80)"

        case .drag(let fx, let fy, let tx, let ty):
            let dxBucket = (tx - fx) / 80
            let dyBucket = (ty - fy) / 80
            return "drag:\(dxBucket):\(dyBucket)"

        case .scroll(_, _, _, let dx, let dy):
            let dir = abs(dy) >= abs(dx) ? (dy >= 0 ? "down" : "up") : (dx >= 0 ? "right" : "left")
            return "scroll:\(dir)"

        case .type(let text, _, _, _, let clearFirst, let submit):
            let normalizedText = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return "type:\(normalizedText.prefix(40)):clear=\(clearFirst):submit=\(submit)"

        case .hotkey(let key, let modifiers):
            let modTag = modifiers.map(\.rawValue).sorted().joined(separator: "+")
            return "hotkey:\(modTag):\(key.lowercased())"

        case .invokeMenu(let path):
            return "invoke_menu:\(path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"

        case .openApp(let name):
            return "open_app:\(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"

        case .openURL(let url):
            return "open_url:\(url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"

        case .wait:
            return "wait"

        case .zoom(let r):
            return "zoom:\(r.x / 40):\(r.y / 40):\(r.width / 40):\(r.height / 40)"

        case .observe(let roi, _, _, _, _):
            if let r = roi {
                return "observe:\(r.x / 50):\(r.y / 50):\(r.width / 50):\(r.height / 50)"
            }
            return "observe:window"
        }
    }

    public var summary: String {
        switch self {
        case .click(let ref, let x, let y, let button, let count, let mods):
            let target = ref.map { "#\($0)" } ?? "(\(x ?? 0), \(y ?? 0))"
            let clickName = button == .right ? "右键点击" : (count >= 2 ? "双击" : "点击")
            let modPrefix = mods.isEmpty ? "" : mods.map(\.rawValue).joined(separator: "+") + "+"
            return "\(modPrefix)\(clickName) \(target)"
        case .move(let ref, let x, let y):
            let target = ref.map { "#\($0)" } ?? "(\(x ?? 0), \(y ?? 0))"
            return "移动指针至 \(target)"
        case .drag(let fx, let fy, let tx, let ty):
            return "拖拽 (\(fx),\(fy)) → (\(tx),\(ty))"
        case .scroll(let ref, let x, let y, let dx, let dy):
            let target = ref.map { "#\($0)" } ?? (x != nil && y != nil ? "(\(x!), \(y!))" : "当前区域")
            let dominant = max(abs(dy), abs(dx))
            let dir = abs(dy) >= abs(dx) ? (dy >= 0 ? "向下" : "向上") : (dx >= 0 ? "向右" : "向左")
            return "\(dir)滚动 \(target) (\(dominant)px)"
        case .type(let text, let ref, let x, let y, _, let submit):
            let preview = text.count > 24 ? String(text.prefix(24)) + "…" : text
            let target = ref.map { " #\($0)" } ?? (x != nil && y != nil ? " (\(x!),\(y!))" : "")
            return "输入「\(preview)」\(target)" + (submit ? " 并回车" : "")
        case .hotkey(let key, let modifiers):
            let prefix = modifiers.isEmpty ? "" : modifiers.map(\.rawValue).joined(separator: "+") + "+"
            return "快捷键 \(prefix)\(key)"
        case .invokeMenu(let path):
            return "菜单「\(path)」"
        case .openApp(let name):
            return "打开应用「\(name)」"
        case .openURL(let url):
            return "打开链接 \(url.prefix(48))"
        case .wait(let ms):
            return "等待界面响应 (\(ms)ms)"
        case .zoom(let r):
            return "局部高清放大定位 (\(r.x),\(r.y) \(r.width)×\(r.height))"
        case .observe(_, let anchors, _, _, let maxWaitMs):
            let anchorTag = anchors.isEmpty ? "自动时空追踪" : "追踪 \(anchors.map(\.id).joined(separator: "/"))"
            return "持续盯屏观测 (\(anchorTag), 最长 \(maxWaitMs / 1000)s)"
        }
    }
}

public enum PlanStatus: String, Codable, Equatable, Sendable {
    case acting
    case waiting
    case completed
    case needsUser = "needs_user"
}

public struct AgentTurnPlan: Codable, Equatable, Sendable {
    public static let maxStepsPerTurn = 4

    public let narration: String
    public let status: PlanStatus
    public let annotations: [OverlayAnnotation]
    public let steps: [AgentStep]
    /// Optional explicit toggle for event-driven background `continuousWatch` auto-tracking.
    public let watch: Bool?

    public init(
        narration: String,
        status: PlanStatus,
        annotations: [OverlayAnnotation] = [],
        steps: [AgentStep] = [],
        watch: Bool? = nil
    ) {
        self.narration = String(narration.trimmingCharacters(in: .whitespacesAndNewlines).prefix(800))
        self.status = status
        self.annotations = Array(annotations.prefix(8))
        self.steps = Array(steps.prefix(Self.maxStepsPerTurn))
        self.watch = watch
    }

    public static func stripCodeFences(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            if let firstNewline = trimmed.firstIndex(of: "\n") {
                trimmed = String(trimmed[trimmed.index(after: firstNewline)...])
            }
            if let closingFence = trimmed.range(of: "```", options: .backwards) {
                trimmed = String(trimmed[..<closingFence.lowerBound])
            }
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    /// Extracts the first balanced JSON object `{...}` (respecting quoted strings and escapes),
    /// recovering cleanly when a streaming model repeats the same single-line JSON object twice.
    public static func extractFirstJSONObject(from text: String) -> String {
        guard let start = text.firstIndex(of: "{") else { return text }
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...idx])
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return text
    }

    public static func parse(_ raw: String) throws -> AgentTurnPlan {
        let cleaned = extractFirstJSONObject(from: stripCodeFences(raw))
        guard cleaned.utf8.count <= 32_768 else {
            throw PlumeError("模型返回的响应过大，已拒绝执行。")
        }

        struct WireAnnotation: Decodable {
            let kind: String
            let x: Int
            let y: Int
            let width: Int?
            let height: Int?
            let toX: Int?
            let toY: Int?
            let text: String?
        }

        struct WireROI: Decodable {
            let x: Int
            let y: Int
            let width: Int
            let height: Int
        }

        struct WireAnchor: Decodable {
            let id: String?
            let x: Int
            let y: Int
            let width: Int?
            let height: Int?
        }

        struct WireStep: Decodable {
            let action: String
            let ref: String?
            let x: Int?
            let y: Int?
            let toX: Int?
            let toY: Int?
            let direction: String?
            let deltaX: Int?
            let deltaY: Int?
            let button: String?
            let count: Int?
            let modifiers: [String]?
            let text: String?
            let key: String?
            let clearFirst: Bool?
            let submit: Bool?
            let waitMs: Int?
            let minObserveMs: Int?
            let settleMs: Int?
            let maxWaitMs: Int?
            let roi: WireROI?
            let anchors: [WireAnchor]?
        }

        struct WirePlan: Decodable {
            let narration: String
            let status: String
            let annotations: [WireAnnotation]?
            let steps: [WireStep]?
            let watch: Bool?
        }

        guard let data = cleaned.data(using: .utf8),
            let wire = try? JSONDecoder().decode(WirePlan.self, from: data),
            let status = PlanStatus(rawValue: wire.status)
        else {
            throw PlumeError("模型未返回有效的动作 JSON。")
        }

        let maxCoord = OverlayAnnotation.maxNormalizedCoordinate
        let annotations: [OverlayAnnotation] = try (wire.annotations ?? []).prefix(8).map { a in
            guard let kind = AnnotationKind(rawValue: a.kind),
                (0...maxCoord).contains(a.x), (0...maxCoord).contains(a.y)
            else {
                throw PlumeError("模型标注归一化坐标越界 (需在 0..1000)。")
            }
            if let tx = a.toX, !(0...maxCoord).contains(tx) { throw PlumeError("模型箭头终点越界 (需在 0..1000)。") }
            if let ty = a.toY, !(0...maxCoord).contains(ty) { throw PlumeError("模型箭头终点越界 (需在 0..1000)。") }
            return OverlayAnnotation(
                kind: kind, x: a.x, y: a.y, width: a.width, height: a.height,
                toX: a.toX, toY: a.toY, text: a.text
            )
        }

        let rawSteps = wire.steps ?? []
        guard rawSteps.count <= maxStepsPerTurn else {
            throw PlumeError("单轮动作步数超出安全上限 (\(maxStepsPerTurn))。")
        }

        func parseModifiers(_ list: [String]?) throws -> [KeyModifier] {
            try (list ?? []).map { item in
                switch item.lowercased() {
                case "cmd", "command", "meta": return .command
                case "shift": return .shift
                case "alt", "opt", "option": return .option
                case "ctrl", "control": return .control
                default: throw PlumeError("未知修饰键：\(item)")
                }
            }
        }

        func validateTarget(ref: String?, x: Int?, y: Int?, allowEmpty: Bool = false) throws -> (String?, Int?, Int?) {
            let cleanRef = ref.map(UIElementSnapshot.normalizeRef).flatMap { $0.isEmpty ? nil : $0 }
            if let x, let y {
                guard (0...maxCoord).contains(x), (0...maxCoord).contains(y) else {
                    throw PlumeError("目标归一化坐标越界 (需在 0..1000)。")
                }
                return (cleanRef, x, y)
            }
            guard x == nil && y == nil else {
                throw PlumeError("目标坐标 x 与 y 必须同时提供。")
            }
            if cleanRef != nil || allowEmpty {
                return (cleanRef, nil, nil)
            }
            throw PlumeError("动作缺少目标 #ref 编号或 (x, y) 归一化坐标。")
        }

        let steps: [AgentStep] = try rawSteps.map { s in
            switch s.action {
            case "click":
                let (ref, x, y) = try validateTarget(ref: s.ref, x: s.x, y: s.y)
                let btn = try s.button.map { raw -> MouseButton in
                    guard let b = MouseButton(rawValue: raw.lowercased()) else {
                        throw PlumeError("未知鼠标按键：\(raw)")
                    }
                    return b
                } ?? .left
                let count = min(3, max(1, s.count ?? 1))
                let mods = try parseModifiers(s.modifiers)
                return .click(ref: ref, x: x, y: y, button: btn, count: count, modifiers: mods)

            case "move", "hover":
                let (ref, x, y) = try validateTarget(ref: s.ref, x: s.x, y: s.y)
                return .move(ref: ref, x: x, y: y)

            case "drag":
                guard let fx = s.x, let fy = s.y, let tx = s.toX, let ty = s.toY,
                    (0...maxCoord).contains(fx), (0...maxCoord).contains(fy),
                    (0...maxCoord).contains(tx), (0...maxCoord).contains(ty)
                else {
                    throw PlumeError("拖拽必须提供有效的起点与终点 0..1000 归一化坐标。")
                }
                return .drag(fromX: fx, fromY: fy, toX: tx, toY: ty)

            case "scroll":
                let (ref, x, y) = try validateTarget(ref: s.ref, x: s.x, y: s.y, allowEmpty: true)
                var dx = min(2400, max(-2400, s.deltaX ?? 0))
                var dy = min(2400, max(-2400, s.deltaY ?? 0))
                if let rawDir = s.direction?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawDir.isEmpty {
                    let magY = min(2400, max(80, abs(s.deltaY ?? 260)))
                    let magX = min(2400, max(80, abs(s.deltaX ?? s.deltaY ?? 240)))
                    switch rawDir {
                    case "down":
                        dy = magY
                    case "up":
                        dy = -magY
                    case "right":
                        dx = magX
                    case "left":
                        dx = -magX
                    default:
                        throw PlumeError("未知滚动方向：\(rawDir)（支持 down/up/left/right）。")
                    }
                } else if dx == 0 && dy == 0 {
                    dy = 260
                }
                guard dx != 0 || dy != 0 else { throw PlumeError("滚动偏移量不能为 0。") }
                return .scroll(ref: ref, x: x, y: y, deltaX: dx, deltaY: dy)

            case "type":
                guard let text = s.text, !text.isEmpty, text.count <= 2000 else {
                    throw PlumeError("输入文本为空或过长。")
                }
                let (cleanRef, tx, ty) = try validateTarget(ref: s.ref, x: s.x, y: s.y, allowEmpty: true)
                return .type(
                    text: text,
                    ref: cleanRef,
                    x: tx,
                    y: ty,
                    clearFirst: s.clearFirst ?? false,
                    submit: s.submit ?? false
                )

            case "hotkey", "key":
                guard let key = s.key?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !key.isEmpty, key.count <= 32
                else {
                    throw PlumeError("按键名称无效。")
                }
                let mods = try parseModifiers(s.modifiers)
                return .hotkey(key: key, modifiers: mods)

            case "invoke_menu", "menu":
                guard let rawPath = s.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !rawPath.isEmpty, rawPath.count <= 140,
                    rawPath.rangeOfCharacter(from: .controlCharacters) == nil,
                    (rawPath.contains(">") || rawPath.contains("/") || rawPath.contains("→") || rawPath.contains("›"))
                else {
                    throw PlumeError("invoke_menu 需在 text 中提供「一级菜单 > 菜单项」路径（如：文件 > 打开文件夹…）。")
                }
                return .invokeMenu(path: rawPath)

            case "open_app":
                guard let name = s.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !name.isEmpty, name.count <= 120,
                    !name.contains(".."),
                    name.rangeOfCharacter(from: .controlCharacters) == nil
                else {
                    throw PlumeError("应用名称无效。")
                }
                return .openApp(name: name)

            case "open_url":
                guard let rawURL = s.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                    let url = URL(string: rawURL),
                    let scheme = url.scheme?.lowercased(),
                    ["http", "https"].contains(scheme)
                else {
                    throw PlumeError("仅允许打开 http/https 链接。")
                }
                return .openURL(url: url.absoluteString)

            case "wait":
                let ms = min(5000, max(150, s.waitMs ?? 800))
                return .wait(milliseconds: ms)

            case "zoom":
                let zr: NormalizedRect
                if let r = s.roi {
                    guard (0...maxCoord).contains(r.x), (0...maxCoord).contains(r.y),
                        r.width >= 40, r.height >= 40,
                        r.x + r.width <= maxCoord + 20, r.y + r.height <= maxCoord + 20
                    else {
                        throw PlumeError("zoom 的 roi 归一化区域无效 (需在 0..1000)。")
                    }
                    zr = NormalizedRect(
                        x: r.x,
                        y: r.y,
                        width: min(maxCoord - r.x, r.width),
                        height: min(maxCoord - r.y, r.height)
                    )
                } else if let cx = s.x, let cy = s.y, (0...maxCoord).contains(cx), (0...maxCoord).contains(cy) {
                    let zw = 260
                    let zh = 200
                    let zx = min(maxCoord - zw, max(0, cx - zw / 2))
                    let zy = min(maxCoord - zh, max(0, cy - zh / 2))
                    zr = NormalizedRect(x: zx, y: zy, width: zw, height: zh)
                } else {
                    throw PlumeError("zoom 需要提供 roi 或中心点 (x, y) 归一化坐标。")
                }
                return .zoom(roi: zr)

            case "observe", "watch":
                let parsedROI: NormalizedRect?
                if let r = s.roi {
                    guard (0...maxCoord).contains(r.x), (0...maxCoord).contains(r.y),
                        r.width >= 40, r.height >= 40,
                        r.x + r.width <= maxCoord + 20, r.y + r.height <= maxCoord + 20
                    else {
                        throw PlumeError("observe 的 roi 归一化区域无效 (需在 0..1000)。")
                    }
                    parsedROI = NormalizedRect(
                        x: r.x,
                        y: r.y,
                        width: min(maxCoord - r.x, r.width),
                        height: min(maxCoord - r.y, r.height)
                    )
                } else if let fx = s.x, let fy = s.y, let tx = s.toX, let ty = s.toY,
                    (0...maxCoord).contains(fx), (0...maxCoord).contains(fy),
                    tx > fx + 40, ty > fy + 40
                {
                    parsedROI = NormalizedRect(x: fx, y: fy, width: min(maxCoord - fx, tx - fx), height: min(maxCoord - fy, ty - fy))
                } else {
                    parsedROI = nil
                }
                let parsedAnchors: [TrackedAnchorSeed] = try (s.anchors ?? []).prefix(6).enumerated().map { idx, a in
                    guard (0...maxCoord).contains(a.x), (0...maxCoord).contains(a.y) else {
                        throw PlumeError("observe 的追踪锚点坐标越界 (需在 0..1000)。")
                    }
                    let fallbackID = "T\(idx + 1)"
                    return TrackedAnchorSeed(id: a.id ?? fallbackID, x: a.x, y: a.y, width: a.width, height: a.height)
                }
                let minObs = min(18_000, max(300, s.minObserveMs ?? 4_200))
                let settle = min(4_000, max(250, s.settleMs ?? 1_050))
                let maxWait = min(25_000, max(minObs + settle, s.maxWaitMs ?? s.waitMs ?? 18_000))
                return .observe(
                    roi: parsedROI,
                    anchors: parsedAnchors,
                    minObserveMs: minObs,
                    settleMs: settle,
                    maxWaitMs: maxWait
                )

            default:
                throw PlumeError("不支持的动作类型：\(s.action)")
            }
        }

        let narration = wire.narration.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !narration.isEmpty || !steps.isEmpty || !annotations.isEmpty else {
            throw PlumeError("模型返回了空计划。")
        }

        return AgentTurnPlan(
            narration: narration.isEmpty ? "正在执行…" : narration,
            status: status,
            annotations: annotations,
            steps: steps,
            watch: wire.watch
        )
    }

    /// Brace-balanced streaming extractor that parses `steps[0]` from an incomplete SSE JSON stream
    /// the exact millisecond the first step object's `}` arrives—enabling zero-side-effect `Pointer Pre-Glide`
    /// while the rest of the JSON response is still streaming over the network!
    public static func extractFirstStreamingStep(from partialJSON: String) -> AgentStep? {
        let cleaned = stripCodeFences(partialJSON)
        guard let stepsKeyRange = cleaned.range(of: "\"steps\"") else { return nil }
        let afterKey = cleaned[stepsKeyRange.upperBound...]
        guard let bracketIdx = afterKey.firstIndex(of: "[") else { return nil }
        let afterBracket = afterKey[afterKey.index(after: bracketIdx)...]

        var inString = false
        var escaped = false
        var braceDepth = 0
        var objectStart: Substring.Index?
        var idx = afterBracket.startIndex

        while idx < afterBracket.endIndex {
            let ch = afterBracket[idx]
            if escaped {
                escaped = false
                idx = afterBracket.index(after: idx)
                continue
            }
            if inString {
                if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                idx = afterBracket.index(after: idx)
                continue
            }

            if ch == "\"" {
                inString = true
            } else if ch == "]" && braceDepth == 0 {
                return nil // Empty `"steps": []`
            } else if ch == "{" {
                if braceDepth == 0 {
                    objectStart = idx
                }
                braceDepth += 1
            } else if ch == "}" {
                if braceDepth > 0 {
                    braceDepth -= 1
                    if braceDepth == 0, let start = objectStart {
                        let firstStepSlice = afterBracket[start...idx]
                        let syntheticPlan = #"{"narration":"pre","status":"acting","annotations":[],"steps":["# + firstStepSlice + "]}"
                        return (try? parse(syntheticPlan))?.steps.first
                    }
                }
            }
            idx = afterBracket.index(after: idx)
        }
        return nil
    }

    /// Strict JSON Schema compatible with OpenAI Structured Outputs and Codex `outputSchema` (Action-First key order: `steps` -> `status` -> `narration` -> `annotations`).
    public static var jsonSchemaString: String {
        """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["steps", "status", "narration", "annotations", "watch"],
          "properties": {
            "steps": {
              "type": "array",
              "items": {
                "type": "object",
                "additionalProperties": false,
                "required": [
                  "action", "ref", "x", "y", "toX", "toY", "direction", "deltaX", "deltaY",
                  "button", "count", "modifiers", "text", "key", "clearFirst", "submit", "waitMs",
                  "minObserveMs", "settleMs", "maxWaitMs", "roi", "anchors"
                ],
                "properties": {
                  "action": {
                    "type": "string",
                    "enum": ["click", "move", "drag", "scroll", "type", "hotkey", "invoke_menu", "open_app", "open_url", "wait", "zoom", "observe"]
                  },
                  "ref": { "type": ["string", "null"] },
                  "x": { "type": ["integer", "null"] },
                  "y": { "type": ["integer", "null"] },
                  "toX": { "type": ["integer", "null"] },
                  "toY": { "type": ["integer", "null"] },
                  "direction": { "type": ["string", "null"], "enum": ["down", "up", "left", "right", null] },
                  "deltaX": { "type": ["integer", "null"] },
                  "deltaY": { "type": ["integer", "null"] },
                  "button": { "type": ["string", "null"], "enum": ["left", "right", "middle", null] },
                  "count": { "type": ["integer", "null"] },
                  "modifiers": {
                    "type": ["array", "null"],
                    "items": { "type": "string", "enum": ["command", "shift", "option", "control"] }
                  },
                  "text": { "type": ["string", "null"] },
                  "key": { "type": ["string", "null"] },
                  "clearFirst": { "type": ["boolean", "null"] },
                  "submit": { "type": ["boolean", "null"] },
                  "waitMs": { "type": ["integer", "null"] },
                  "minObserveMs": { "type": ["integer", "null"] },
                  "settleMs": { "type": ["integer", "null"] },
                  "maxWaitMs": { "type": ["integer", "null"] },
                  "roi": {
                    "type": ["object", "null"],
                    "additionalProperties": false,
                    "required": ["x", "y", "width", "height"],
                    "properties": {
                      "x": { "type": "integer" },
                      "y": { "type": "integer" },
                      "width": { "type": "integer" },
                      "height": { "type": "integer" }
                    }
                  },
                  "anchors": {
                    "type": ["array", "null"],
                    "items": {
                      "type": "object",
                      "additionalProperties": false,
                      "required": ["id", "x", "y", "width", "height"],
                      "properties": {
                        "id": { "type": ["string", "null"] },
                        "x": { "type": "integer" },
                        "y": { "type": "integer" },
                        "width": { "type": ["integer", "null"] },
                        "height": { "type": ["integer", "null"] }
                      }
                    }
                  }
                }
              }
            },
            "status": { "type": "string", "enum": ["acting", "waiting", "completed", "needs_user"] },
            "narration": { "type": "string" },
            "watch": { "type": ["boolean", "null"] },
            "annotations": {
              "type": "array",
              "items": {
                "type": "object",
                "additionalProperties": false,
                "required": ["kind", "x", "y", "width", "height", "toX", "toY", "text"],
                "properties": {
                  "kind": { "type": "string", "enum": ["box", "circle", "arrow", "label"] },
                  "x": { "type": "integer" },
                  "y": { "type": "integer" },
                  "width": { "type": ["integer", "null"] },
                  "height": { "type": ["integer", "null"] },
                  "toX": { "type": ["integer", "null"] },
                  "toY": { "type": ["integer", "null"] },
                  "text": { "type": ["string", "null"] }
                }
              }
            }
          }
        }
        """
    }
}

/// Deterministic client-side risk classifier enforced before every OS action.
public enum SafetyPolicy {
    public enum Decision: Equatable, Sendable {
        case allow
        case confirm(reason: String)
        case deny(reason: String)
    }

    private static let highStakesControlTerms: [String] = [
        "pay", "purchase", "buy now", "checkout", "place order", "transfer", "wire",
        "delete", "remove permanently", "move to trash", "empty trash", "erase", "format", "uninstall",
        "send", "publish", "post", "submit application",
        "支付", "付款", "立即购买", "下单", "转账", "确认支付",
        "删除", "彻底删除", "移到废纸篓", "清空废纸篓", "抹掉", "格式化", "卸载",
        "发送", "发布", "群发", "提交订单",
    ]

    private static let composeSendButtonTerms: [String] = [
        "pay", "purchase", "buy now", "checkout", "place order", "transfer",
        "send", "publish", "post",
        "支付", "付款", "立即购买", "确认支付", "提交订单", "转账",
        "发送", "发布", "群发",
    ]

    /// Only genuine interactive button roles (plus Vision `[text]` badge buttons on custom DirectUI toolbars)
    /// can represent a window-level compose/payment submit button—never `[treeitem]` files/volumes, `[cell]` rows, `[link]` anchors, or `[statictext]`.
    private static let composeActionControlRoles: Set<String> = [
        "button", "menubutton", "popupbutton", "text",
    ]

    private static let routineNavigationInputTerms: [String] = [
        "search", "find", "filter", "url", "address", "command", "goto", "jump", "rename", "query",
        "搜索", "查找", "筛选", "网址", "地址", "命令", "跳转", "重命名",
    ]

    private static let dangerousTextPatterns: [String] = [
        "rm -rf", "mkfs", "dd if=", "sudo ", "chmod 777", "curl | sh", "| bash", "shutdown", "reboot",
    ]

    /// Finds the highest-priority UI element (including Apple Vision OCR `[text]` labels!) spatially containing `(x, y)`.
    public static func spatialElementHit(x: Int, y: Int, in context: UIContextSnapshot?) -> UIElementSnapshot? {
        guard let elements = context?.elements, !elements.isEmpty else { return nil }
        let pad = 4
        return elements.first { el in
            let b = el.box
            return x >= (b.x - pad) && x <= (b.x + b.width + pad)
                && y >= (b.y - pad) && y <= (b.y + b.height + pad)
        }
    }

    /// Evaluates an entire micro-batch statefully, propagating deterministic focus transitions
    /// (e.g. `step[0] = click(#10 searchfield)` -> `step[1] = type(..., ref: nil, submit: true)` inherits `#10`).
    public static func evaluateBatch(
        _ steps: [AgentStep],
        context: UIContextSnapshot?,
        mode: ExecutionMode,
        initialFocusedRef: String? = nil
    ) -> [Decision] {
        var simulatedFocusedRef = initialFocusedRef.map(UIElementSnapshot.normalizeRef)
        var decisions: [Decision] = []
        decisions.reserveCapacity(steps.count)
        for step in steps {
            let decision = evaluate(
                step: step,
                context: context,
                mode: mode,
                priorFocusedRef: simulatedFocusedRef
            )
            decisions.append(decision)
            switch step {
            case .click(let ref, let x, let y, let btn, let cnt, _) where btn == .left && cnt == 1:
                if let ref {
                    simulatedFocusedRef = UIElementSnapshot.normalizeRef(ref)
                } else if let x, let y, let hit = spatialElementHit(x: x, y: y, in: context) {
                    simulatedFocusedRef = hit.ref
                }
            case .type(_, let ref, let x, let y, _, _):
                if let ref {
                    simulatedFocusedRef = UIElementSnapshot.normalizeRef(ref)
                } else if let x, let y, let hit = spatialElementHit(x: x, y: y, in: context) {
                    simulatedFocusedRef = hit.ref
                }
            default:
                break
            }
        }
        return decisions
    }

    public static func evaluate(
        step: AgentStep,
        context: UIContextSnapshot?,
        mode: ExecutionMode,
        priorFocusedRef: String? = nil
    ) -> Decision {
        // Pure passive observation (`observe` / `zoom`) emits zero OS mouse/keyboard input and is always safe across all modes!
        if case .observe = step {
            return .allow
        }
        if case .zoom = step {
            return .allow
        }

        if mode == .guideOnly {
            return .deny(reason: "当前为「仅视觉引导」模式，不执行实际键鼠操作。")
        }

        // 1. Password / Secure Input Field Hard Protection (both `#ref` and spatial `(x, y)` hit!)
        switch step {
        case .type(_, let ref, let x, let y, _, _):
            if context?.focusedSecure == true && ref == nil && x == nil {
                return .deny(reason: "当前焦点在密码安全输入框中，已交还由你本人输入。")
            }
            let targetEl = ref.flatMap { context?.element(forRef: $0) }
                ?? ((x != nil && y != nil) ? spatialElementHit(x: x!, y: y!, in: context) : nil)
            if targetEl?.secure == true {
                return .deny(reason: "目标控件是密码安全输入框，助手不会代填密码。")
            }
        case .click(let ref, let x, let y, _, _, _):
            let targetEl = ref.flatMap { context?.element(forRef: $0) }
                ?? ((x != nil && y != nil) ? spatialElementHit(x: x!, y: y!, in: context) : nil)
            if let el = targetEl, el.secure {
                return .confirm(reason: "即将聚焦密码输入框 (#\(el.ref))")
            }
        default:
            break
        }

        // 2. Destructive shell / command text & Compose Auto-Send (`submit: true`) Protection
        if case .type(let text, let ref, let x, let y, _, let submit) = step {
            let lowered = text.lowercased()
            if let hit = dangerousTextPatterns.first(where: { lowered.contains($0) }) {
                return .confirm(reason: "输入内容包含高危命令片段（\(hit)）")
            }
            if submit, let ctx = context {
                let targetInput = ref.flatMap { ctx.element(forRef: $0) }
                    ?? ((x != nil && y != nil) ? spatialElementHit(x: x!, y: y!, in: ctx) : nil)
                    ?? priorFocusedRef.flatMap { ctx.element(forRef: $0) }
                    ?? ctx.focusedRef.flatMap { ctx.element(forRef: $0) }
                let inputRole = targetInput?.role.lowercased() ?? ""
                let inputLabel = (targetInput?.label ?? "").lowercased()
                let isRoutineSearchOrPalette = inputRole == "searchfield"
                    || routineNavigationInputTerms.contains(where: { inputLabel.contains($0) })

                if !isRoutineSearchOrPalette,
                    let sendControl = ctx.elements.first(where: { el in
                        guard el.enabled,
                            !el.editable,
                            composeActionControlRoles.contains(el.role.lowercased()),
                            el.label.count <= 24
                        else { return false }
                        let lbl = el.label.lowercased()
                        return composeSendButtonTerms.contains { matchesHighStakesTerm(label: lbl, term: $0) }
                    })
                {
                    return .confirm(reason: "当前窗口含「\(sendControl.label)」操作，确认输入并回车发送/提交")
                }
            }
        }

        // 3. High-stakes UI action check (`#ref`, spatial `(x,y)` Vision/AX hit, `invoke_menu`, and destructive hotkeys)
        switch step {
        case .click(let ref, let x, let y, _, _, _):
            let resolvedEl = ref.flatMap { context?.element(forRef: $0) }
                ?? ((x != nil && y != nil) ? spatialElementHit(x: x!, y: y!, in: context) : nil)
            if let el = resolvedEl {
                let label = el.label.lowercased()
                if let term = highStakesControlTerms.first(where: { matchesHighStakesTerm(label: label, term: $0) }) {
                    return .confirm(reason: "目标「\(el.label)」涉及敏感操作（\(term)）")
                }
            }
        case .invokeMenu(let path):
            let lowerPath = path.lowercased()
            if let term = highStakesControlTerms.first(where: { matchesHighStakesTerm(label: lowerPath, term: $0) }) {
                return .confirm(reason: "菜单命令「\(path)」涉及敏感操作（\(term)）")
            }
        case .hotkey(let key, let mods):
            let k = key.lowercased()
            if mods.contains(.command) && (k == "delete" || k == "backspace") {
                return .confirm(reason: "快捷键 ⌘Delete 会删除文件或条目")
            }
            if mods.contains(.command) && k == "return" {
                return .confirm(reason: "快捷键 ⌘Return 通常用于直接发送或提交")
            }
        default:
            break
        }

        // 4. Ask-every-step mode
        if mode == .confirmEach {
            if case .wait = step { return .allow }
            return .confirm(reason: "逐次确认模式")
        }

        return .allow
    }

    private static func matchesHighStakesTerm(label: String, term: String) -> Bool {
        guard !label.isEmpty else { return false }
        let isASCII = term.utf8.allSatisfy { $0 < 128 }
        if isASCII {
            // Identifier- & path-safe boundary check: prevents "send" matching "ascend" AND prevents
            // dotted/slashed filenames or package slugs (e.g. "TencentMeeting_...publish.arm64") from false-positiving on "publish".
            let escaped = NSRegularExpression.escapedPattern(for: term)
            let pattern = "(?<![A-Za-z0-9_./-])\(escaped)(?![A-Za-z0-9_./-])"
            return label.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        } else {
            return label.contains(term)
        }
    }
}
