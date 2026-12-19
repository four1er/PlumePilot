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
}

/// Universal desktop control primitives. Zero synthetic case-specific hacks.
public enum AgentStep: Codable, Equatable, Sendable {
    case click(ref: String?, x: Int?, y: Int?, button: MouseButton, count: Int, modifiers: [KeyModifier])
    case move(ref: String?, x: Int?, y: Int?)
    case drag(fromX: Int, fromY: Int, toX: Int, toY: Int)
    case scroll(ref: String?, x: Int?, y: Int?, deltaX: Int, deltaY: Int)
    case type(text: String, ref: String?, x: Int?, y: Int?, clearFirst: Bool, submit: Bool)
    case hotkey(key: String, modifiers: [KeyModifier])
    case openApp(name: String)
    case openURL(url: String)
    case wait(milliseconds: Int)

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
        case .openApp(let name):
            return "打开应用「\(name)」"
        case .openURL(let url):
            return "打开链接 \(url.prefix(48))"
        case .wait(let ms):
            return "等待界面响应 (\(ms)ms)"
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

    public init(
        narration: String,
        status: PlanStatus,
        annotations: [OverlayAnnotation] = [],
        steps: [AgentStep] = []
    ) {
        self.narration = String(narration.trimmingCharacters(in: .whitespacesAndNewlines).prefix(800))
        self.status = status
        self.annotations = Array(annotations.prefix(8))
        self.steps = Array(steps.prefix(Self.maxStepsPerTurn))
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

    public static func parse(_ raw: String) throws -> AgentTurnPlan {
        let cleaned = stripCodeFences(raw)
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
        }

        struct WirePlan: Decodable {
            let narration: String
            let status: String
            let annotations: [WireAnnotation]?
            let steps: [WireStep]?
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
            steps: steps
        )
    }

    /// Strict JSON Schema compatible with OpenAI Structured Outputs and Codex `outputSchema`.
    public static var jsonSchemaString: String {
        """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["narration", "status", "annotations", "steps"],
          "properties": {
            "narration": { "type": "string" },
            "status": { "type": "string", "enum": ["acting", "waiting", "completed", "needs_user"] },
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
            },
            "steps": {
              "type": "array",
              "items": {
                "type": "object",
                "additionalProperties": false,
                "required": [
                  "action", "ref", "x", "y", "toX", "toY", "direction", "deltaX", "deltaY",
                  "button", "count", "modifiers", "text", "key", "clearFirst", "submit", "waitMs"
                ],
                "properties": {
                  "action": {
                    "type": "string",
                    "enum": ["click", "move", "drag", "scroll", "type", "hotkey", "open_app", "open_url", "wait"]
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
                  "waitMs": { "type": ["integer", "null"] }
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
        "delete", "remove permanently", "empty trash", "erase", "format", "uninstall",
        "send", "publish", "post", "submit application",
        "支付", "付款", "立即购买", "下单", "转账", "确认支付",
        "删除", "彻底删除", "清空废纸篓", "抹掉", "格式化", "卸载",
        "发送", "发布", "群发", "提交订单",
    ]

    private static let dangerousTextPatterns: [String] = [
        "rm -rf", "mkfs", "dd if=", "sudo ", "chmod 777", "curl | sh", "| bash", "shutdown", "reboot",
    ]

    public static func evaluate(
        step: AgentStep,
        context: UIContextSnapshot?,
        mode: ExecutionMode
    ) -> Decision {
        if mode == .guideOnly {
            return .deny(reason: "当前为「仅视觉引导」模式，不执行实际键鼠操作。")
        }

        // 1. Password / Secure Input Field Hard Protection
        switch step {
        case .type(_, let ref, _, _, _, _):
            if context?.focusedSecure == true && ref == nil {
                return .deny(reason: "当前焦点在密码安全输入框中，已交还由你本人输入。")
            }
            if let ref, let el = context?.element(forRef: ref), el.secure {
                return .deny(reason: "目标控件是密码安全输入框，助手不会代填密码。")
            }
        case .click(let ref, _, _, _, _, _):
            if let ref, let el = context?.element(forRef: ref), el.secure {
                return .confirm(reason: "即将聚焦密码输入框 (#\(el.ref))")
            }
        default:
            break
        }

        // 2. Destructive shell / command text check
        if case .type(let text, _, _, _, _, _) = step {
            let lowered = text.lowercased()
            if let hit = dangerousTextPatterns.first(where: { lowered.contains($0) }) {
                return .confirm(reason: "输入内容包含高危命令片段（\(hit)）")
            }
        }

        // 3. High-stakes UI action check (Send / Delete / Pay / Format / Cmd+Backspace)
        switch step {
        case .click(let ref, _, _, _, _, _):
            if let ref, let el = context?.element(forRef: ref) {
                let label = el.label.lowercased()
                if let term = highStakesControlTerms.first(where: { matchesHighStakesTerm(label: label, term: $0) }) {
                    return .confirm(reason: "目标「\(el.label)」涉及敏感操作（\(term)）")
                }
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
            // Word-boundary check so "send" doesn't false-positive on "ascend"
            let escaped = NSRegularExpression.escapedPattern(for: term)
            return label.range(of: "\\b\(escaped)\\b", options: [.regularExpression, .caseInsensitive]) != nil
        } else {
            return label.contains(term)
        }
    }
}
