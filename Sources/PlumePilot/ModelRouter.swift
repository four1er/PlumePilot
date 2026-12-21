import Foundation
import PlumeCore
import Security

enum KeychainSecrets {
    private static func baseQuery(_ provider: ProviderKind) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.plumepilot.vision",
            kSecAttrAccount as String: provider.rawValue,
        ]
    }

    static func save(_ key: String, for provider: ProviderKind) throws {
        guard provider.requiresAPIKey else { return }
        var spec = baseQuery(provider)
        let payload = [kSecValueData as String: Data(key.utf8)]
        let status: OSStatus
        if key.isEmpty {
            status = SecItemDelete(spec as CFDictionary)
        } else {
            let updated = SecItemUpdate(spec as CFDictionary, payload as CFDictionary)
            if updated == errSecItemNotFound {
                spec.merge(payload) { _, new in new }
                spec[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                status = SecItemAdd(spec as CFDictionary, nil)
            } else {
                status = updated
            }
        }
        guard status == errSecSuccess || (key.isEmpty && status == errSecItemNotFound) else {
            throw PlumeError("系统钥匙串写入失败（状态码 \(status)）。")
        }
    }

    static func read(_ provider: ProviderKind) throws -> String {
        var spec = baseQuery(provider)
        spec[kSecReturnData as String] = true
        var item: CFTypeRef?
        if SecItemCopyMatching(spec as CFDictionary, &item) == errSecSuccess,
            let data = item as? Data,
            let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !key.isEmpty
        {
            return key
        }
        if let envKey = readFromEnvironmentOrDotEnv(for: provider) {
            return envKey
        }
        throw PlumeError("请先在「设置」中填入 \(provider.rawValue) 的 API Key，或写入 ~/.env (\(provider.envKeyName ?? "API_KEY"))。")
    }

    static func hasKey(_ provider: ProviderKind) -> Bool {
        (try? read(provider)) != nil
    }

    private static func readFromEnvironmentOrDotEnv(for provider: ProviderKind) -> String? {
        guard let varName = provider.envKeyName else { return nil }
        if let direct = ProcessInfo.processInfo.environment[varName]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !direct.isEmpty
        {
            return direct
        }
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".env"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".env"),
        ]
        for fileURL in candidates {
            guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
            for rawLine in contents.split(whereSeparator: \.isNewline) {
                var line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                if line.hasPrefix("export ") {
                    line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                }
                guard line.hasPrefix(varName + "=") else { continue }
                var val = String(line.dropFirst(varName.count + 1)).trimmingCharacters(in: .whitespaces)
                if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")),
                    val.count >= 2
                {
                    val = String(val.dropFirst().dropLast())
                }
                if !val.isEmpty {
                    return val
                }
            }
        }
        return nil
    }
}

protocol PlannerService: Sendable {
    func hasStatefulContext(for provider: ProviderKind) async -> Bool
    func warmup(provider: ProviderKind, model: String, systemInstruction: String) async
    func complete(
        _ request: PlannerRequest,
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> String
    func resetConversation() async
    func disconnect() async
}

private final class DisallowRedirectsDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Unified multi-provider model router:
/// - `.codex`: Warm `CodexAppServerClient` JSON-RPC daemon with incremental thread context & `turn/interrupt`
/// - `.openAI`: Persistent `wss://api.openai.com/v1/responses` WebSocket with `previous_response_id` & Strict JSON Schema
/// - `.anthropic`, `.gemini`, `.openAICompatible`, `.ollama`: Clean HTTPS / local HTTP clients with structured JSON output
actor ModelRouter: PlannerService {
    private let urlSession: URLSession
    private let codexServer = CodexAppServerClient()

    private var openAISocket: URLSessionWebSocketTask?
    private var openAIPreviousResponseID: String?
    private var openAISocketInFlight = false

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 35
        config.timeoutIntervalForResource = 50
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        self.urlSession = URLSession(configuration: config, delegate: DisallowRedirectsDelegate(), delegateQueue: nil)
    }

    func hasStatefulContext(for provider: ProviderKind) async -> Bool {
        switch provider {
        case .codex:
            return false
        case .openAI:
            return openAIPreviousResponseID != nil && openAISocket != nil
        default:
            return false
        }
    }

    func warmup(provider: ProviderKind, model: String, systemInstruction: String) async {
        switch provider {
        case .deepSeek:
            await prewarmHTTPSConnection(for: .deepSeek, baseURL: ProviderKind.deepSeek.defaultBaseURL)
        case .codex:
            await codexServer.warmup(model: model, systemInstruction: systemInstruction)
        case .openAI:
            try? ensureOpenAISocketConnected()
        default:
            break
        }
    }

    func resetConversation() async {
        openAIPreviousResponseID = nil
        await codexServer.resetThread()
    }

    func disconnect() async {
        openAIPreviousResponseID = nil
        openAISocket?.cancel(with: .goingAway, reason: nil)
        openAISocket = nil
        await codexServer.shutdown()
    }

    func complete(
        _ request: PlannerRequest,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        switch request.provider {
        case .deepSeek:
            // Concurrent HTTP/2 multiplexed SSE stream: allows Speculative Preflight and immediate cancellation handoff with 0ms lock wait!
            return try await completeDeepSeek(request, onPartialText: onPartialText)
        case .codex:
            return try await codexServer.complete(request, onPartialText: onPartialText)
        case .openAI:
            guard !openAISocketInFlight else {
                throw PlumeError("上一轮 OpenAI WebSocket 请求尚未结束，请稍候。")
            }
            openAISocketInFlight = true
            defer { openAISocketInFlight = false }
            return try await completeOpenAIWebSocket(request, onPartialText: onPartialText)
        case .anthropic:
            return try await completeAnthropic(request)
        case .gemini:
            return try await completeGemini(request)
        case .openAICompatible:
            return try await completeOpenAICompatible(request, onPartialText: onPartialText)
        case .ollama:
            return try await completeOllama(request)
        }
    }

    // MARK: - OpenAI Responses WebSocket (Persistent + `previous_response_id` + Strict JSON Schema)

    private func ensureOpenAISocketConnected() throws {
        guard openAISocket == nil else { return }
        let apiKey = try KeychainSecrets.read(.openAI)
        var req = URLRequest(url: URL(string: "wss://api.openai.com/v1/responses")!)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let ws = urlSession.webSocketTask(with: req)
        ws.resume()
        openAISocket = ws
        Stage.record(.warmupReady)
    }

    private func dropOpenAISocket() {
        openAISocket?.cancel(with: .goingAway, reason: nil)
        openAISocket = nil
        openAIPreviousResponseID = nil
    }

    private func completeOpenAIWebSocket(
        _ query: PlannerRequest,
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> String {
        try ensureOpenAISocketConnected()
        guard let ws = openAISocket else { throw CancellationError() }

        guard let schemaData = query.jsonSchema.data(using: .utf8),
            let schemaObj = try JSONSerialization.jsonObject(with: schemaData) as? [String: Any]
        else {
            throw PlumeError("动作 JSON Schema 解析失败。")
        }

        var content: [[String: Any]] = [["type": "input_text", "text": query.turnPrompt]]
        if let refImg = query.referenceFrameJPEG {
            content.append([
                "type": "input_image",
                "image_url": "data:image/jpeg;base64," + refImg.base64EncodedString(),
            ])
        }
        if let preEncodedURL = query.currentFrameDataURL {
            content.append([
                "type": "input_image",
                "image_url": preEncodedURL,
            ])
        } else if let curImg = query.currentFrameJPEG {
            content.append([
                "type": "input_image",
                "image_url": "data:image/jpeg;base64," + curImg.base64EncodedString(),
            ])
        }

        let wireEffort = query.effort == .none ? "low" : query.effort.rawValue
        var payload: [String: Any] = [
            "type": "response.create",
            "model": query.model,
            "store": true,
            "instructions": query.systemInstruction,
            "reasoning": ["effort": wireEffort],
            "input": [["role": "user", "content": content]],
            "text": [
                "format": [
                    "type": "json_schema",
                    "name": "skydive_turn_plan",
                    "strict": true,
                    "schema": schemaObj,
                ]
            ],
        ]
        if query.isIncrementalTurn, let prevID = openAIPreviousResponseID {
            payload["previous_response_id"] = prevID
        }

        let jsonBytes = try JSONSerialization.data(withJSONObject: payload)
        let messageString = String(decoding: jsonBytes, as: UTF8.self)

        do {
            let (replyText, newResponseID) = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await ws.send(.string(messageString))
                var streamed = ""
                while true {
                    try Task.checkCancellation()
                    let packet: Data
                    switch try await ws.receive() {
                    case .data(let d): packet = d
                    case .string(let s): packet = Data(s.utf8)
                    @unknown default: throw PlumeError("未知的 WebSocket 消息帧。")
                    }
                    guard let event = try JSONSerialization.jsonObject(with: packet) as? [String: Any],
                        let type = event["type"] as? String
                    else { continue }

                    switch type {
                    case "response.output_text.delta":
                        if let delta = event["delta"] as? String, !delta.isEmpty {
                            streamed += delta
                            Stage.record(.modelDeltaReceived)
                            onPartialText?(streamed)
                        }
                    case "response.completed":
                        let responseObj = (event["response"] as? [String: Any]) ?? event
                        let respID = responseObj["id"] as? String
                        let full = Self.extractOpenAIOutputText(from: responseObj) ?? streamed
                        guard !full.isEmpty else {
                            throw PlumeError("OpenAI 返回内容为空。")
                        }
                        return (full, respID)
                    case "response.failed", "response.incomplete", "error", "response.cancelled":
                        let errMsg = ((event["error"] as? [String: Any])?["message"] as? String)
                            ?? "OpenAI Responses 请求未完成，请检查模型名称与额度。"
                        throw PlumeError(errMsg)
                    default:
                        continue
                    }
                }
            } onCancel: {
                ws.cancel(with: .goingAway, reason: nil)
            }
            if let newResponseID {
                openAIPreviousResponseID = newResponseID
            }
            return replyText
        } catch {
            dropOpenAISocket()
            throw error
        }
    }

    private static func extractOpenAIOutputText(from response: [String: Any]) -> String? {
        guard let outputs = response["output"] as? [[String: Any]] else { return nil }
        for item in outputs where item["type"] as? String == "message" {
            if let contents = item["content"] as? [[String: Any]] {
                for part in contents where part["type"] as? String == "output_text" {
                    if let text = part["text"] as? String, !text.isEmpty {
                        return text
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Anthropic Claude

    private func completeAnthropic(_ query: PlannerRequest) async throws -> String {
        let apiKey = try KeychainSecrets.read(.anthropic)
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        var blocks: [[String: Any]] = []
        for img in [query.referenceFrameJPEG, query.currentFrameJPEG].compactMap({ $0 }) {
            blocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": img.base64EncodedString(),
                ],
            ])
        }
        blocks.append([
            "type": "text",
            "text": query.turnPrompt + "\n\n" + PromptBuilder.compactJSONContract,
        ])

        var messages: [[String: Any]] = []
        for turn in query.historyTurns {
            var parts: [[String: Any]] = [["type": "text", "text": turn.userText]]
            if let histImg = turn.imageJPEG {
                parts.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": "image/jpeg",
                        "data": histImg.base64EncodedString(),
                    ],
                ])
            }
            messages.append(["role": "user", "content": parts])
            messages.append(["role": "assistant", "content": turn.assistantJSON])
        }
        messages.append(["role": "user", "content": blocks])

        let body: [String: Any] = [
            "model": query.model,
            "max_tokens": 1024,
            "system": query.systemInstruction,
            "messages": messages,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await urlSession.data(for: req)
        try Self.verifyHTTP200(resp, data: data, provider: "Anthropic")
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let content = root["content"] as? [[String: Any]],
            let text = content.first(where: { $0["type"] as? String == "text" })?["text"] as? String
        else {
            throw PlumeError("无法解析 Anthropic 返回内容。")
        }
        return text
    }

    // MARK: - Google Gemini

    private func completeGemini(_ query: PlannerRequest) async throws -> String {
        let apiKey = try KeychainSecrets.read(.gemini)
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(query.model):generateContent") else {
            throw PlumeError("Gemini 模型名称格式无效。")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        var parts: [[String: Any]] = [
            ["text": query.turnPrompt + "\n\n" + PromptBuilder.compactJSONContract]
        ]
        for img in [query.referenceFrameJPEG, query.currentFrameJPEG].compactMap({ $0 }) {
            parts.append([
                "inline_data": [
                    "mime_type": "image/jpeg",
                    "data": img.base64EncodedString(),
                ]
            ])
        }

        var contents: [[String: Any]] = []
        for turn in query.historyTurns {
            var hParts: [[String: Any]] = [["text": turn.userText]]
            if let histImg = turn.imageJPEG {
                hParts.append([
                    "inline_data": [
                        "mime_type": "image/jpeg",
                        "data": histImg.base64EncodedString(),
                    ]
                ])
            }
            contents.append(["role": "user", "parts": hParts])
            contents.append(["role": "model", "parts": [["text": turn.assistantJSON]]])
        }
        contents.append(["role": "user", "parts": parts])

        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": query.systemInstruction]]],
            "contents": contents,
            "generationConfig": [
                "responseMimeType": "application/json"
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await urlSession.data(for: req)
        try Self.verifyHTTP200(resp, data: data, provider: "Gemini")
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let first = (root["candidates"] as? [[String: Any]])?.first,
            let content = first["content"] as? [String: Any],
            let text = (content["parts"] as? [[String: Any]])?.last?["text"] as? String
        else {
            throw PlumeError("无法解析 Gemini 返回内容。")
        }
        return text
    }

    // MARK: - DeepSeek V4.1 Flash (`deepseek-flash`) Ultra-Low-Latency Multimodal SSE Client

    private func prewarmHTTPSConnection(for provider: ProviderKind, baseURL: String) async {
        guard let apiKey = try? KeychainSecrets.read(provider) else { return }
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: base + "/models") else { return }
        Stage.record(.warmupStarted)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 4.0
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        _ = try? await urlSession.data(for: req)
        Stage.record(.warmupReady)
    }

    private func completeDeepSeek(
        _ query: PlannerRequest,
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let apiKey = try KeychainSecrets.read(.deepSeek)
        let base = (query.baseURL.isEmpty ? ProviderKind.deepSeek.defaultBaseURL : query.baseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: base + "/chat/completions"),
            let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme)
        else {
            throw PlumeError("DeepSeek Base URL 无效。")
        }

        // Text-first prefix ordering (`[System] + [Invariant UI Scene Text] -> [Dynamic Image LAST]`):
        // Preserves ~2,000+ server KV-cache hit tokens (`prompt_cache_hit_tokens`) across turns even when screen pixels change!
        var userParts: [[String: Any]] = [
            ["type": "text", "text": query.turnPrompt]
        ]
        if let refImg = query.referenceFrameJPEG {
            userParts.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64," + refImg.base64EncodedString()],
            ])
        }
        if let preEncodedURL = query.currentFrameDataURL {
            userParts.append([
                "type": "image_url",
                "image_url": ["url": preEncodedURL],
            ])
        } else if let curImg = query.currentFrameJPEG {
            userParts.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64," + curImg.base64EncodedString()],
            ])
        }

        func makeRequest(includeThinkingControl: Bool, effortOverride: ReasoningEffort? = nil) throws -> URLRequest {
            let effectiveEffort = effortOverride ?? query.effort
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

            var messages: [[String: Any]] = [
                ["role": "system", "content": query.systemInstruction + "\n\n" + PromptBuilder.compactJSONContract]
            ]
            for turn in query.historyTurns {
                var hParts: [[String: Any]] = [["type": "text", "text": turn.userText]]
                if let histImg = turn.imageJPEG {
                    hParts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:image/jpeg;base64," + histImg.base64EncodedString()],
                    ])
                }
                messages.append(["role": "user", "content": hParts])
                messages.append(["role": "assistant", "content": turn.assistantJSON])
            }
            messages.append(["role": "user", "content": userParts])

            let maxTokens = (effectiveEffort == .none) ? 640 : 1800
            var body: [String: Any] = [
                "model": query.model,
                "stream": true,
                "temperature": 0.1,
                "max_tokens": maxTokens,
                "response_format": ["type": "json_object"],
                "messages": messages,
            ]
            if includeThinkingControl {
                // DeepSeek V4.1 Flash defaults to thinking=enabled unless explicitly disabled!
                // Never send both `thinking` and `reasoning_effort` simultaneously (causes 400 conflict).
                switch effectiveEffort {
                case .none:
                    body["thinking"] = ["type": "disabled"]
                case .low, .medium:
                    body["reasoning_effort"] = "low"
                case .high:
                    body["reasoning_effort"] = "high"
                }
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req
        }

        do {
            return try await streamChatCompletionsSSE(
                request: try makeRequest(includeThinkingControl: true),
                providerLabel: "DeepSeek",
                onPartialText: onPartialText
            )
        } catch is CancellationError {
            // Re-warm TLS/HTTP2 tunnel asynchronously after mid-stream cancellation (prevents proxy RST_STREAM cold-reconnect spike on next turn)
            Task { await self.prewarmHTTPSConnection(for: .deepSeek, baseURL: base) }
            throw CancellationError()
        } catch let err as PlumeError where query.effort != .none && err.message.contains("返回内容为空") {
            // DeepSeek V4.1 Flash with `reasoning_effort` + `response_format: json_object` occasionally emits whitespace-only `content`
            // (e.g. `Turn #2` `[+111708ms]`). Retry once cleanly with `thinking: disabled` (`.none`, ~400ms)!
            return try await streamChatCompletionsSSE(
                request: try makeRequest(includeThinkingControl: true, effortOverride: ReasoningEffort.none),
                providerLabel: "DeepSeek",
                onPartialText: onPartialText
            )
        } catch let err as PlumeError where err.message.contains("HTTP 400")
            && (err.message.contains("thinking") || err.message.contains("reasoning_effort"))
        {
            return try await streamChatCompletionsSSE(
                request: try makeRequest(includeThinkingControl: false),
                providerLabel: "DeepSeek",
                onPartialText: onPartialText
            )
        }
    }

    // MARK: - OpenAI-Compatible Chat Completions (OpenRouter / Qwen / vLLM / LM Studio) with SSE Streaming

    private func completeOpenAICompatible(
        _ query: PlannerRequest,
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let apiKey = try KeychainSecrets.read(.openAICompatible)
        let base = (query.baseURL.isEmpty ? ProviderKind.openAICompatible.defaultBaseURL : query.baseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: base + "/chat/completions"),
            let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme)
        else {
            throw PlumeError("OpenAI 兼容接口 Base URL 无效。")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        // Text-first prefix ordering (`[System] + [Invariant UI Scene Text] -> [Dynamic Image LAST]`):
        // Preserves ~2,000+ server KV-cache hit tokens (`prompt_cache_hit_tokens`) across turns even when screen pixels change!
        var userParts: [[String: Any]] = [
            ["type": "text", "text": query.turnPrompt]
        ]
        if let refImg = query.referenceFrameJPEG {
            userParts.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64," + refImg.base64EncodedString()],
            ])
        }
        if let preEncodedURL = query.currentFrameDataURL {
            userParts.append([
                "type": "image_url",
                "image_url": ["url": preEncodedURL],
            ])
        } else if let curImg = query.currentFrameJPEG {
            userParts.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64," + curImg.base64EncodedString()],
            ])
        }

        var compatMessages: [[String: Any]] = [
            ["role": "system", "content": query.systemInstruction + "\n\n" + PromptBuilder.compactJSONContract]
        ]
        for turn in query.historyTurns {
            var hParts: [[String: Any]] = [["type": "text", "text": turn.userText]]
            if let histImg = turn.imageJPEG {
                hParts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:image/jpeg;base64," + histImg.base64EncodedString()],
                ])
            }
            compatMessages.append(["role": "user", "content": hParts])
            compatMessages.append(["role": "assistant", "content": turn.assistantJSON])
        }
        compatMessages.append(["role": "user", "content": userParts])

        let maxTokens = (query.effort == .none) ? 640 : 1800
        let body: [String: Any] = [
            "model": query.model,
            "stream": true,
            "temperature": 0.1,
            "max_tokens": maxTokens,
            "response_format": ["type": "json_object"],
            "messages": compatMessages,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await streamChatCompletionsSSE(
            request: req,
            providerLabel: "OpenAI-Compatible",
            onPartialText: onPartialText
        )
    }

    private func streamChatCompletionsSSE(
        request: URLRequest,
        providerLabel: String,
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let (bytes, resp) = try await urlSession.bytes(for: request)
        guard let http = resp as? HTTPURLResponse else {
            throw PlumeError("\(providerLabel) 网络响应异常。")
        }
        if !(200..<300).contains(http.statusCode) {
            var errorBody = ""
            for try await line in bytes.lines {
                errorBody += line + "\n"
                if errorBody.utf8.count > 4096 { break }
            }
            var detail = errorBody.trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = detail.data(using: .utf8),
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let errObj = root["error"] as? [String: Any],
                let msg = errObj["message"] as? String
            {
                detail = msg
            }
            let suffix = detail.isEmpty ? "请检查模型名称、API Key 与网络。" : String(detail.prefix(240))
            throw PlumeError("\(providerLabel) 请求失败（HTTP \(http.statusCode)）：\(suffix)")
        }

        var accumulatedContent = ""
        var rawFallbackLines: [String] = []
        var sawSSEData = false
        var sawFirstReasoningToken = false
        var jsonDepth = 0
        var jsonSawOpen = false
        var jsonInString = false
        var jsonEscaped = false

        func updateJSONBalance(_ chunk: String) -> Bool {
            for ch in chunk {
                if jsonInString {
                    if jsonEscaped {
                        jsonEscaped = false
                    } else if ch == "\\" {
                        jsonEscaped = true
                    } else if ch == "\"" {
                        jsonInString = false
                    }
                } else {
                    if ch == "\"" {
                        jsonInString = true
                    } else if ch == "{" {
                        jsonSawOpen = true
                        jsonDepth += 1
                    } else if ch == "}" && jsonSawOpen {
                        jsonDepth -= 1
                        if jsonDepth == 0 {
                            return true
                        }
                    }
                }
            }
            return false
        }

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix(":") { continue }

            if trimmed.hasPrefix("data:") {
                sawSSEData = true
                let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let chunkData = payload.data(using: .utf8),
                    let chunk = try? JSONSerialization.jsonObject(with: chunkData) as? [String: Any],
                    let choice = (chunk["choices"] as? [[String: Any]])?.first
                else { continue }

                if let delta = choice["delta"] as? [String: Any] {
                    if let content = delta["content"] as? String, !content.isEmpty {
                        accumulatedContent += content
                        Stage.record(.modelDeltaReceived)
                        onPartialText?(accumulatedContent)
                        // Stop streaming immediately once the first complete top-level JSON plan closes,
                        // preventing multi-second hallucinated trailing turns (`user=== LIVE SCREEN...`) or duplicated JSON!
                        if updateJSONBalance(content) {
                            break
                        }
                    } else if let reasoning = delta["reasoning_content"] as? String,
                        !reasoning.isEmpty, !sawFirstReasoningToken
                    {
                        sawFirstReasoningToken = true
                        Stage.record(.modelDeltaReceived)
                    }
                } else if let msg = choice["message"] as? [String: Any],
                    let content = msg["content"] as? String, !content.isEmpty
                {
                    accumulatedContent += content
                    Stage.record(.modelDeltaReceived)
                    onPartialText?(accumulatedContent)
                    if updateJSONBalance(content) {
                        break
                    }
                }
            } else if !sawSSEData {
                rawFallbackLines.append(trimmed)
            }
        }

        if !accumulatedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return accumulatedContent
        }

        // Fallback if an OpenAI-compatible server ignored `stream: true` and returned a single JSON body
        let joined = rawFallbackLines.joined(separator: "\n")
        if let data = joined.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choice = (root["choices"] as? [[String: Any]])?.first,
            let message = choice["message"] as? [String: Any],
            let text = message["content"] as? String,
            !text.isEmpty
        {
            return text
        }

        throw PlumeError("\(providerLabel) 返回内容为空。")
    }

    // MARK: - Local Ollama

    private func completeOllama(_ query: PlannerRequest) async throws -> String {
        let base = (query.baseURL.isEmpty ? ProviderKind.ollama.defaultBaseURL : query.baseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: base + "/api/chat") else {
            throw PlumeError("Ollama 地址无效。")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var userMsg: [String: Any] = [
            "role": "user",
            "content": query.turnPrompt + "\n\nRequired JSON Schema:\n" + query.jsonSchema,
        ]
        let images = [query.referenceFrameJPEG, query.currentFrameJPEG].compactMap { $0?.base64EncodedString() }
        if !images.isEmpty {
            userMsg["images"] = images
        }

        var formatValue: Any = "json"
        if let schemaData = query.jsonSchema.data(using: .utf8),
            let schemaObj = try? JSONSerialization.jsonObject(with: schemaData)
        {
            formatValue = schemaObj
        }

        var ollamaMessages: [[String: Any]] = [
            ["role": "system", "content": query.systemInstruction]
        ]
        for turn in query.historyTurns {
            var hm: [String: Any] = ["role": "user", "content": turn.userText]
            if let histImg = turn.imageJPEG {
                hm["images"] = [histImg.base64EncodedString()]
            }
            ollamaMessages.append(hm)
            ollamaMessages.append(["role": "assistant", "content": turn.assistantJSON])
        }
        ollamaMessages.append(userMsg)

        let body: [String: Any] = [
            "model": query.model,
            "stream": false,
            "format": formatValue,
            "messages": ollamaMessages,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await urlSession.data(for: req)
        try Self.verifyHTTP200(resp, data: data, provider: "Ollama")
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let message = root["message"] as? [String: Any],
            let text = message["content"] as? String
        else {
            throw PlumeError("无法解析 Ollama 返回内容。")
        }
        return text
    }

    private static func verifyHTTP200(_ response: URLResponse, data: Data, provider: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw PlumeError("\(provider) 网络响应异常。")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlumeError("\(provider) 请求失败（HTTP \(http.statusCode)），请检查模型名称、API Key 与网络。")
        }
    }
}
