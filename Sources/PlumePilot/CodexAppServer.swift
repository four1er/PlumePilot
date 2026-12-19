import Foundation
import PlumeCore

/// Persistent warm JSON-RPC 2.0 client driving `codex app-server` over stdio.
/// Eliminates the multi-second cold start of per-step `codex exec`, streams assistant deltas live,
/// maintains an ephemeral conversation thread across turns, and cancels turns via `turn/interrupt` in milliseconds.
actor CodexAppServerClient {
    static var executableURL: URL? {
        let candidates = [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
        ]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: hit)
        }
        return nil
    }

    private struct ActiveTurn {
        var turnID: String?
        var accumulatedDelta = ""
        var completedItemText: String?
        let onDelta: (@Sendable (String) -> Void)?
        let continuation: CheckedContinuation<String, any Error>
    }

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var readerTask: Task<Void, Never>?
    private var nextRPCID: Int = 1
    private var pendingRPCs: [Int: CheckedContinuation<[String: Any], any Error>] = [:]
    private var activeTurn: ActiveTurn?

    private var currentThreadID: String?
    private var configuredModel: String?
    private var configuredInstructions: String?

    var hasActiveThread: Bool {
        process?.isRunning == true && currentThreadID != nil
    }

    func warmup(model: String, systemInstruction: String) async {
        do {
            try await ensureDaemonRunning()
            _ = try await ensureThread(model: model, systemInstruction: systemInstruction)
            Stage.record(.warmupReady)
        } catch {
            // Warmup is opportunistic; actual errors surface on turn execution.
        }
    }

    func resetThread() {
        currentThreadID = nil
        configuredModel = nil
        configuredInstructions = nil
    }

    func shutdown() {
        let turn = activeTurn
        activeTurn = nil
        turn?.continuation.resume(throwing: CancellationError())

        let waiters = pendingRPCs.values
        pendingRPCs.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: CancellationError())
        }

        readerTask?.cancel()
        readerTask = nil
        try? stdinHandle?.close()
        stdinHandle = nil

        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        resetThread()
    }

    func complete(
        _ request: PlannerRequest,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        guard activeTurn == nil else {
            throw PlumeError("上一轮 Codex 推理正在收尾，请稍候。")
        }
        try await ensureDaemonRunning()
        // If attaching new screen images, start a fresh lightweight ephemeral thread (~45ms on the warm daemon)
        // so previous turns' full-screen Base64 images do not accumulate in KV context and blow up latency!
        if request.currentFrameJPEG != nil {
            resetThread()
        }
        let threadID = try await ensureThread(
            model: request.model,
            systemInstruction: request.systemInstruction
        )

        var inputs: [[String: Any]] = []
        if let refJPEG = request.referenceFrameJPEG {
            inputs.append([
                "type": "image",
                "url": "data:image/jpeg;base64," + refJPEG.base64EncodedString(),
            ])
        }
        if let curJPEG = request.currentFrameJPEG {
            inputs.append([
                "type": "image",
                "url": "data:image/jpeg;base64," + curJPEG.base64EncodedString(),
            ])
        }
        inputs.append([
            "type": "text",
            "text": request.turnPrompt,
        ])

        guard let schemaData = request.jsonSchema.data(using: .utf8),
            let schemaObj = try JSONSerialization.jsonObject(with: schemaData) as? [String: Any]
        else {
            throw PlumeError("内部动作 Schema 无效。")
        }

        let wireEffort = request.effort == .none ? "low" : request.effort.rawValue
        let params: [String: Any] = [
            "threadId": threadID,
            "model": request.model,
            "effort": wireEffort,
            "summary": "none",
            "serviceTier": "fast",
            "approvalPolicy": "never",
            "outputSchema": schemaObj,
            "input": inputs,
        ]

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, any Error>) in
                self.activeTurn = ActiveTurn(
                    turnID: nil,
                    accumulatedDelta: "",
                    completedItemText: nil,
                    onDelta: onPartialText,
                    continuation: cont
                )
                Task {
                    do {
                        let resp = try await self.sendRequest(method: "turn/start", params: params)
                        if let turnObj = resp["turn"] as? [String: Any],
                            let tid = turnObj["id"] as? String
                        {
                            self.recordStartedTurnID(tid)
                        }
                    } catch {
                        self.failActiveTurn(error)
                    }
                }
            }
        } onCancel: {
            Task { await self.interruptActiveTurn() }
        }
    }

    // MARK: - Mid-Turn Non-Destructive Interruption

    func interruptActiveTurn() {
        guard let turn = activeTurn else { return }
        if let threadID = currentThreadID, let turnID = turn.turnID {
            let rpcID = nextRPCID
            nextRPCID += 1
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": rpcID,
                "method": "turn/interrupt",
                "params": [
                    "threadId": threadID,
                    "turnId": turnID,
                ],
            ]
            try? writeJSONLine(payload)
        }
        activeTurn = nil
        Stage.record(.modelTurnInterrupted)
        turn.continuation.resume(throwing: CancellationError())
    }

    // MARK: - Daemon & Thread Lifecycle

    private func ensureDaemonRunning() async throws {
        if let proc = process, proc.isRunning, stdinHandle != nil {
            return
        }
        shutdown()
        guard let executable = Self.executableURL else {
            throw PlumeError("未检测到 Codex CLI，请先安装并使用 `codex login` 登录，或在设置中改用 API Key 供应商。")
        }

        Stage.record(.warmupStarted)
        let proc = Process()
        proc.executableURL = executable
        var args = [
            "app-server",
            "-c", "mcp_servers={}",
            "-c", "notify=[]",
            "-c", "plugins={}",
        ]
        for disabled in [
            "shell_tool", "view_image", "unified_exec", "apps", "plugins",
            "computer_use", "browser_use", "multi_agent", "hooks", "memories", "image_generation",
        ] {
            args += ["--disable", disabled]
        }
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "CODEX_HOME", "SSL_CERT_FILE"].contains($0.key)
        }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        try proc.run()
        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting

        let stdoutHandle = outPipe.fileHandleForReading
        self.readerTask = Task.detached(priority: .userInitiated) { [weak self] in
            var buffer = Data()
            while !Task.isCancelled {
                let chunk = stdoutHandle.availableData
                if chunk.isEmpty {
                    break
                }
                buffer.append(chunk)
                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = Data(buffer[..<newlineIndex])
                    buffer.removeSubrange(...newlineIndex)
                    guard !lineData.isEmpty else { continue }
                    await self?.handleIncomingLine(lineData)
                }
            }
            await self?.handleDaemonEOF()
        }

        _ = try await sendRequest(
            method: "initialize",
            params: [
                "clientInfo": [
                    "name": "PlumePilot",
                    "version": "0.6.0",
                ]
            ]
        )
        try writeJSONLine([
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": [:] as [String: Any],
        ])
    }

    private func ensureThread(model: String, systemInstruction: String) async throws -> String {
        if let existing = currentThreadID,
            configuredModel == model,
            configuredInstructions == systemInstruction
        {
            return existing
        }

        let resp = try await sendRequest(
            method: "thread/start",
            params: [
                "ephemeral": true,
                "cwd": "/tmp",
                "model": model,
                "approvalPolicy": "never",
                "sandbox": "read-only",
                "baseInstructions": systemInstruction,
            ]
        )
        guard let threadObj = resp["thread"] as? [String: Any],
            let tid = threadObj["id"] as? String,
            !tid.isEmpty
        else {
            throw PlumeError("无法建立 Codex 持久会话线程，请检查 `codex login` 状态。")
        }
        currentThreadID = tid
        configuredModel = model
        configuredInstructions = systemInstruction
        return tid
    }

    // MARK: - JSON-RPC Framing

    private func sendRequest(method: String, params: [String: Any]) async throws -> [String: Any] {
        let id = nextRPCID
        nextRPCID += 1
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ]
        // Serialize before entering continuation so `payload` never crosses concurrency boundaries.
        let serializedLine = try Self.encodeJSONLine(payload)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], any Error>) in
            pendingRPCs[id] = cont
            do {
                try writeRawData(serializedLine)
            } catch {
                pendingRPCs.removeValue(forKey: id)
                cont.resume(throwing: error)
            }
        }
    }

    private static func encodeJSONLine(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        return data
    }

    private func writeJSONLine(_ object: [String: Any]) throws {
        try writeRawData(try Self.encodeJSONLine(object))
    }

    private func writeRawData(_ data: Data) throws {
        guard let handle = stdinHandle, process?.isRunning == true else {
            throw PlumeError("Codex 守护连接已断开。")
        }
        try handle.write(contentsOf: data)
    }

    private func recordStartedTurnID(_ turnID: String) {
        activeTurn?.turnID = turnID
    }

    private func failActiveTurn(_ error: any Error) {
        guard let turn = activeTurn else { return }
        activeTurn = nil
        turn.continuation.resume(throwing: error)
    }

    private func handleDaemonEOF() {
        let err = PlumeError("Codex 后台服务已退出，请检查账户登录或网络连接。")
        let waiters = pendingRPCs.values
        pendingRPCs.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: err)
        }
        failActiveTurn(err)
        process = nil
        stdinHandle = nil
        resetThread()
    }

    private func handleIncomingLine(_ lineData: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
            return
        }

        // 1. Direct RPC response
        if let id = json["id"] as? Int, json["method"] == nil {
            guard let waiter = pendingRPCs.removeValue(forKey: id) else { return }
            if let errObj = json["error"] as? [String: Any] {
                let msg = (errObj["message"] as? String) ?? "Codex RPC 请求失败。"
                waiter.resume(throwing: PlumeError(msg))
            } else {
                let result = (json["result"] as? [String: Any]) ?? [:]
                waiter.resume(returning: result)
            }
            return
        }

        // 2. Server-initiated request (reject any unexpected tool/approval call safely)
        if let id = json["id"], json["method"] is String {
            try? writeJSONLine([
                "jsonrpc": "2.0",
                "id": id,
                "error": [
                    "code": -32601,
                    "message": "Tools and external approvals are disabled in PlumePilot planner mode.",
                ],
            ])
            return
        }

        // 3. Server notifications
        guard let method = json["method"] as? String,
            let params = json["params"] as? [String: Any]
        else { return }

        switch method {
        case "turn/started":
            if let turnObj = params["turn"] as? [String: Any],
                let tid = turnObj["id"] as? String,
                activeTurn?.turnID == nil
            {
                activeTurn?.turnID = tid
            }

        case "item/agentMessage/delta":
            guard activeTurn != nil,
                let delta = params["delta"] as? String,
                !delta.isEmpty
            else { return }
            if let expectedTurn = activeTurn?.turnID,
                let incomingTurn = params["turnId"] as? String,
                expectedTurn != incomingTurn
            {
                return
            }
            activeTurn?.accumulatedDelta += delta
            if let textSoFar = activeTurn?.accumulatedDelta {
                Stage.record(.modelDeltaReceived)
                activeTurn?.onDelta?(textSoFar)
            }

        case "item/completed":
            guard activeTurn != nil,
                let item = params["item"] as? [String: Any],
                let itemType = item["type"] as? String,
                itemType == "agentMessage" || itemType == "agent_message",
                let text = item["text"] as? String
            else { return }
            if let expectedTurn = activeTurn?.turnID,
                let incomingTurn = params["turnId"] as? String,
                expectedTurn != incomingTurn
            {
                return
            }
            activeTurn?.completedItemText = text

        case "turn/completed":
            guard let turn = activeTurn,
                let turnObj = params["turn"] as? [String: Any]
            else { return }
            if let expectedTurn = turn.turnID,
                let incomingTurn = turnObj["id"] as? String,
                expectedTurn != incomingTurn
            {
                return
            }
            activeTurn = nil
            let status = (turnObj["status"] as? String) ?? "completed"
            if status == "interrupted" {
                turn.continuation.resume(throwing: CancellationError())
                return
            }
            if status == "failed" {
                let errMsg = ((turnObj["error"] as? [String: Any])?["message"] as? String)
                    ?? "Codex 模型推理失败，请检查模型名称与账户额度。"
                turn.continuation.resume(throwing: PlumeError(errMsg))
                return
            }
            let output = (turn.completedItemText ?? turn.accumulatedDelta)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !output.isEmpty else {
                turn.continuation.resume(throwing: PlumeError("模型返回为空。"))
                return
            }
            turn.continuation.resume(returning: output)

        default:
            break
        }
    }
}
