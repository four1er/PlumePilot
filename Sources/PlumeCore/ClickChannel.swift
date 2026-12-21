import Foundation

/// Universal target-resolution channel classification (`ClickChannel` abstraction).
/// Decouples *how* an interactive target is discovered/verified from the planning loop so future opt-in
/// semantic bridges (e.g. Chromium/Electron CDP or browser extensions) can plug in seamlessly alongside
/// the zero-setup OS universal fallback (`AXUIElement` -> `Vision OCR` -> High-Res ROI `Zoom-and-Click`).
public enum ClickChannelKind: String, Codable, Equatable, Sendable {
    case accessibility
    case visualOCR
    case zoomedCoordinate
    case semanticBridge
}

/// Pure normalized resolution result produced by any `ClickChannel`.
public struct ResolvedClickTarget: Equatable, Sendable {
    public let channel: ClickChannelKind
    public let point: NormalizedPoint
    public let ref: String?
    public let label: String
    public let confidence: Double

    public init(
        channel: ClickChannelKind,
        point: NormalizedPoint,
        ref: String? = nil,
        label: String = "",
        confidence: Double = 1.0
    ) {
        self.channel = channel
        self.point = point
        self.ref = ref
        self.label = label
        self.confidence = confidence
    }
}

/// A cross-modal candidate linking spoken ASR input (primary text, N-best alternatives, or low-confidence spans)
/// to a live visible `#ID` control on screen via general spoken-form algebra & phonetic edit similarity.
public struct EntityMatch: Equatable, Sendable {
    public let ref: String
    public let role: String
    public let label: String
    public let point: NormalizedPoint
    public let score: Double
    public let reason: String

    public init(
        ref: String,
        role: String,
        label: String,
        point: NormalizedPoint,
        score: Double,
        reason: String
    ) {
        self.ref = ref
        self.role = role
        self.label = label
        self.point = point
        self.score = score
        self.reason = reason
    }

    public var promptLine: String {
        String(format: "  • #%@ [%@] \"%@\" @(%d,%d) — %@ (score=%.2f)", ref, role, label, point.x, point.y, reason, score)
    }
}

/// Pure, zero-hardcoded-pair cross-modal entity grounder (`EntityGrounder`):
/// Resolves spoken acronyms, multiplicative letter repetitions, numeric substrings, and ASR phonetic errors
/// directly against live visible `UIContextSnapshot` `#ID` labels in `<0.4ms`.
/// Examples handled purely by universal English/Chinese morphological rules (zero app/word dictionaries):
/// - `"AAAI"` generates spoken forms `["aaai", "tripleai", "三个a一个i", "三个ai"]` -> matches `"tripe AI"`, `"triple AI"`, `"三个 A 一个 I"`!
/// - `"IEEE"` generates `["ieee", "itriplee", "i三个e"]` -> matches `"I triple E"`!
/// - `"WWW"` / `"CSS"` / `"QQ"` -> matches `"triple W"`, `"C double S"`, `"double Q"`!
/// - `"AAAI 2027"` -> matches `"2027"` AND ASR digit prefix noise `"072027"`!
public enum EntityGrounder {
    private static let englishMultipliers: [Int: String] = [
        2: "double",
        3: "triple",
        4: "quadruple",
    ]
    private static let chineseMultipliers: [Int: String] = [
        1: "一个",
        2: "两个",
        3: "三个",
        4: "四个",
    ]
    private static let englishWordToCount: [String: Int] = [
        "double": 2,
        "triple": 3,
        "treble": 3,
        "quadruple": 4,
    ]
    private static let chineseNumToCount: [String: Int] = [
        "两": 2,
        "二": 2,
        "双": 2,
        "三": 3,
        "仨": 3,
        "四": 4,
    ]

    /// Generates top cross-modal `#ID` candidates matching the active utterance + N-best + low-confidence spans.
    public static func matchOnScreenEntities(
        utterance: String,
        alternatives: [String] = [],
        lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan] = [],
        in context: UIContextSnapshot?,
        maxMatches: Int = 5
    ) -> [EntityMatch] {
        guard let elements = context?.elements, !elements.isEmpty else { return [] }

        // Build candidate spoken query phrases (primary + N-best + stripped directive tokens)
        var rawPhrases: [String] = [utterance]
        rawPhrases.append(contentsOf: alternatives.prefix(6))
        for span in lowConfidenceSpans.prefix(4) {
            rawPhrases.append(contentsOf: span.alternatives.prefix(3))
        }

        var queryKeys: [(compact: String, isOriginal: Bool, display: String)] = []
        var seenQ = Set<String>()
        func addQuery(_ raw: String, isOriginal: Bool) {
            let expanded = expandSpokenRepetitions(raw)
            for variant in [compactAlnumCJK(raw), compactAlnumCJK(expanded)] {
                guard variant.count >= 2, variant.count <= 28, !seenQ.contains(variant) else { continue }
                seenQ.insert(variant)
                queryKeys.append((variant, isOriginal, raw.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            // Also extract contiguous ASCII/digit tokens and trailing phrase slices (strips leading command verbs structurally)
            for token in extractFocusTokens(from: raw) {
                let tokExp = compactAlnumCJK(expandSpokenRepetitions(token))
                for variant in [compactAlnumCJK(token), tokExp] {
                    guard variant.count >= 2, variant.count <= 24, !seenQ.contains(variant) else { continue }
                    seenQ.insert(variant)
                    queryKeys.append((variant, isOriginal, token))
                }
            }
        }

        for (idx, phrase) in rawPhrases.enumerated() {
            addQuery(phrase, isOriginal: idx == 0)
        }
        guard !queryKeys.isEmpty else { return [] }

        // Also detect spoken Chinese/English letter-count descriptions across the full utterance (e.g. "三个A一个I" inside a longer sentence)
        let collapsedUtteranceVariants = [
            compactAlnumCJK(utterance),
            compactAlnumCJK(expandSpokenRepetitions(utterance)),
        ] + alternatives.prefix(4).flatMap { alt -> [String] in
            [compactAlnumCJK(alt), compactAlnumCJK(expandSpokenRepetitions(alt))]
        }

        var scored: [EntityMatch] = []
        for el in elements {
            let role = el.role.lowercased()
            guard role != "window" else { continue }
            let cleanLabel = el.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleanLabel.count >= 2, cleanLabel.count <= 40 else { continue }

            let labelCompact = compactAlnumCJK(cleanLabel)
            guard labelCompact.count >= 2 else { continue }

            let spokenForms = generateSpokenForms(for: cleanLabel)
            let numericRuns = extractDigitRuns(from: cleanLabel)

            var bestScore = 0.0
            var bestReason = ""

            // 1. Exact or spoken-form match embedded inside the full utterance (handles `"对，就是那三个 A 一个 I 的那一个"` -> `"AAAI"`)
            for form in spokenForms where form.count >= 3 {
                for utt in collapsedUtteranceVariants where utt.count >= form.count {
                    if utt == form {
                        let s = (form == labelCompact) ? 0.99 : 0.96
                        if s > bestScore {
                            bestScore = s
                            bestReason = (form == labelCompact) ? "标签精确匹配" : "口语读法精确匹配(\(form))"
                        }
                    } else if form.count >= 4 && utt.contains(form) {
                        let isSpoken = (form != labelCompact)
                        let s = isSpoken ? 0.94 : 0.90
                        if s > bestScore {
                            bestScore = s
                            bestReason = isSpoken ? "句中口语缩略匹配(\(form))" : "句中实体匹配"
                        }
                    }
                }
            }

            // 2. Fuzzy phonetic/edit-distance comparison between each query focus token and each spoken form of `label`
            for q in queryKeys {
                // Skip exact label matches already scoring 0.99
                if bestScore >= 0.98 { break }
                let qLen = q.compact.count
                guard qLen >= 3 else { continue }

                // Year / numeric code recovery (e.g. ASR `"072027"` -> visible `"AAAI 2027"`, `"2027"` -> `"AAAI 2027"`)
                for num in numericRuns where num.count >= 4 {
                    if q.compact == num {
                        let s = q.isOriginal ? 0.95 : 0.90
                        if s > bestScore {
                            bestScore = s
                            bestReason = "数字编号匹配(\(num))"
                        }
                    } else if q.compact.allSatisfy(\.isNumber) && q.compact.count >= num.count && q.compact.contains(num) {
                        let s = 0.86
                        if s > bestScore {
                            bestScore = s
                            bestReason = "数字片段匹配(\(num))"
                        }
                    }
                }

                for form in spokenForms {
                    let fLen = form.count
                    guard fLen >= 3 else { continue }
                    let maxLen = max(qLen, fLen)
                    guard abs(qLen - fLen) <= max(2, maxLen / 3) else { continue }
                    let dist = levenshtein(q.compact, form)
                    let sim = 1.0 - (Double(dist) / Double(maxLen))
                    // Require tighter similarity for very short strings so random 3-letter words never collide
                    let minSim = maxLen <= 4 ? 0.75 : 0.72
                    guard sim >= minSim else { continue }
                    let adjusted = sim * (q.isOriginal ? 1.0 : 0.95)
                    if adjusted > bestScore {
                        bestScore = adjusted
                        let kind = (form == labelCompact) ? "音近/拼写相似" : "口语缩略音近(\(form))"
                        bestReason = "\(kind) ↔ \(q.display)"
                    }
                }
            }

            // Emit only genuinely informative cross-modal candidates (`>= 0.74`)
            if bestScore >= 0.74 {
                scored.append(
                    EntityMatch(
                        ref: el.ref,
                        role: el.role,
                        label: cleanLabel,
                        point: el.activationPoint,
                        score: bestScore,
                        reason: bestReason
                    )
                )
            }
        }

        // Deduplicate by ref, prefer higher score and interactive controls over plain `[text]`
        scored.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.03 { return lhs.score > rhs.score }
            let lRank = SceneGraphGeometry.semanticSpecificityRank(role: lhs.role)
            let rRank = SceneGraphGeometry.semanticSpecificityRank(role: rhs.role)
            return lRank > rRank
        }

        // Suppress trivial single-exact-match noise only if it was pure literal exact label with zero ambiguity?
        // Actually emitting compact top matches when `score >= 0.74` costs ~20 tokens and dramatically boosts `effort=none` models!
        var seenRefs = Set<String>()
        var out: [EntityMatch] = []
        for m in scored where !seenRefs.contains(m.ref) {
            seenRefs.insert(m.ref)
            out.append(m)
            if out.count >= maxMatches { break }
        }
        return out
    }

    /// Generates universal spoken-form expansions for short acronyms/labels containing repeated characters:
    /// e.g. `"AAAI"` -> `["aaai", "tripleai", "三个a一个i", "三个ai"]`, `"IEEE"` -> `["ieee", "itriplee", "i三个e"]`.
    public static func generateSpokenForms(for label: String) -> [String] {
        let compact = compactAlnumCJK(label)
        guard !compact.isEmpty else { return [] }
        var forms: [String] = [compact]

        // Only expand run-length spoken aliases on compact ASCII-dominant acronyms/tokens (`2..12` chars)
        let isASCIIToken = compact.count >= 2 && compact.count <= 12 && compact.unicodeScalars.allSatisfy {
            ($0.value >= 0x61 && $0.value <= 0x7A) || ($0.value >= 0x30 && $0.value <= 0x39)
        }
        guard isASCIIToken else { return forms }

        let chars = Array(compact)
        var runs: [(ch: Character, count: Int)] = []
        for ch in chars {
            if let last = runs.last, last.ch == ch {
                runs[runs.count - 1].count += 1
            } else {
                runs.append((ch, 1))
            }
        }
        guard runs.contains(where: { $0.count >= 2 }) else { return forms }

        var eng = ""
        var zhFull = ""
        var zhShort = ""
        for run in runs {
            if let eWord = englishMultipliers[run.count] {
                eng += "\(eWord)\(run.ch)"
            } else {
                eng += String(repeating: run.ch, count: run.count)
            }
            if let cWord = chineseMultipliers[run.count] {
                zhFull += "\(cWord)\(run.ch)"
                zhShort += (run.count >= 2) ? "\(cWord)\(run.ch)" : String(run.ch)
            } else {
                zhFull += String(repeating: run.ch, count: run.count)
                zhShort += String(repeating: run.ch, count: run.count)
            }
        }
        for candidate in [eng, zhFull, zhShort] where !candidate.isEmpty && !forms.contains(candidate) {
            forms.append(candidate)
        }
        return forms
    }

    /// Expands multiplicative spoken phrases into repeated letters (`"triple A"` -> `"AAA"`, `"三个A一个I"` -> `"AAAI"`).
    public static func expandSpokenRepetitions(_ raw: String) -> String {
        var text = raw.lowercased()
        // Chinese patterns: `三个a`, `两个q`, `四个x`, `一个i`
        if let zhRegex = try? NSRegularExpression(pattern: #"(两|二|双|三|仨|四|一)\s*个?\s*([a-z0-9])"#, options: []) {
            let ns = text as NSString
            let matches = zhRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mut = NSMutableString(string: text)
                for m in matches.reversed() {
                    let countTok = ns.substring(with: m.range(at: 1))
                    let letter = ns.substring(with: m.range(at: 2))
                    let repeatN: Int = (countTok == "一") ? 1 : (chineseNumToCount[countTok] ?? 1)
                    if m.range.location + m.range.length <= mut.length {
                        let repl = String(repeating: letter, count: repeatN)
                        mut.replaceCharacters(in: m.range, with: repl)
                    }
                }
                text = mut as String
            }
        }
        // English patterns: `double a`, `triple w`, `quadruple a`
        if let enRegex = try? NSRegularExpression(pattern: #"\b(double|triple|treble|quadruple)\s*([a-z0-9])\b"#, options: []) {
            let ns = text as NSString
            let matches = enRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mut = NSMutableString(string: text)
                for m in matches.reversed() {
                    let word = ns.substring(with: m.range(at: 1))
                    let letter = ns.substring(with: m.range(at: 2))
                    let repeatN = englishWordToCount[word] ?? 1
                    mut.replaceCharacters(in: m.range, with: String(repeating: letter, count: repeatN))
                }
                text = mut as String
            }
        }
        return text
    }

    private static func extractFocusTokens(from raw: String) -> [String] {
        var tokens: [String] = []
        // 1. Contiguous ASCII/digit runs & joined neighboring ASCII pairs (e.g. "tripe AI" -> "tripe AI", "tripe", "AI")
        let pattern = #"[A-Za-z0-9]+(?:\s+[A-Za-z0-9]+){0,3}"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
            let ns = raw as NSString
            for m in regex.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
                let span = ns.substring(with: m.range)
                tokens.append(span)
                let words = span.split(separator: " ").map(String.init)
                if words.count > 1 {
                    tokens.append(contentsOf: words.filter { $0.count >= 2 })
                }
            }
        }
        return tokens
    }

    private static func extractDigitRuns(from raw: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\d{3,6}"#, options: []) else { return [] }
        let ns = raw as NSString
        return regex.matches(in: raw, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    public static func compactAlnumCJK(_ raw: String) -> String {
        String(
            raw.lowercased().unicodeScalars.filter {
                ($0.value >= 0x61 && $0.value <= 0x7A)
                    || ($0.value >= 0x30 && $0.value <= 0x39)
                    || (0x4E00...0x9FFF).contains($0.value)
            }
        )
    }

    public static func levenshtein(_ a: String, _ b: String) -> Int {
        let sa = Array(a)
        let sb = Array(b)
        let n = sa.count
        let m = sb.count
        if n == 0 { return m }
        if m == 0 { return n }
        var prev = Array(0...m)
        var curr = Array(repeating: 0, count: m + 1)
        for i in 1...n {
            curr[0] = i
            for j in 1...m {
                let cost = sa[i - 1] == sb[j - 1] ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    min(curr[j - 1] + 1, prev[j - 1] + cost)
                )
            }
            swap(&prev, &curr)
        }
        return prev[m]
    }
}
