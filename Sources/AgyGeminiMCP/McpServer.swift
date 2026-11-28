import AgyGeminiCore
import Darwin
import Foundation

/// Pure Swift stdlib-only stdio JSON-RPC 2.0 MCP server (`2025-11-25` & `2025-06-18`).
final class McpStdioServer: @unchecked Sendable {
    static let supportedVersions: Set<String> = ["2025-11-25", "2025-06-18"]
    static let defaultVersion = "2025-06-18"
    static let maxLineBytes = 512 * 1024
    static let maxInFlight = 12

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        let isBlocking: Bool

        init(isBlocking: Bool) {
            self.isBlocking = isBlocking
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private let client: UnixSocketClient
    private let stateDir: URL
    private let inFD: Int32
    private let outFD: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "local.agy-gemini.mcp.workers", attributes: .concurrent)
    private let workerGroup = DispatchGroup()
    private let concurrencySem = DispatchSemaphore(value: maxInFlight)
    private var inFlight: [String: CancelFlag] = [:]
    private var shutdown = false

    init(socketURL: URL, stateDir: URL, inFD: Int32, outFD: Int32) {
        self.client = UnixSocketClient(socketURL: socketURL)
        self.stateDir = stateDir
        self.inFD = inFD
        self.outFD = outFD
    }

    // MARK: - Tool Schemas

    private static let readOnlyAnnotations: [String: Any] = [
        "readOnlyHint": true,
        "destructiveHint": false,
        "idempotentHint": true,
        "openWorldHint": false,
    ]

    private static let tools: [[String: Any]] = [
        [
            "name": "gemini_status",
            "description": "Check AgyGemini daemon liveness, Accessibility trust, screen lock, Gemini.app status, active tasks, and confirmation alerts.",
            "inputSchema": [
                "type": "object",
                "properties": [String: Any](),
                "additionalProperties": false,
            ],
            "annotations": readOnlyAnnotations,
        ],
        [
            "name": "gemini_chats",
            "description": "List existing Gemini.app sidebar conversations with pinned/badge/active-task metadata.",
            "inputSchema": [
                "type": "object",
                "properties": [String: Any](),
                "additionalProperties": false,
            ],
            "annotations": readOnlyAnnotations,
        ],
        [
            "name": "gemini_folders",
            "description": "List folders currently bookmarked/authorized in Gemini.app's Attach/Folders menu that can be silently attached via gemini_task(workspace=...).",
            "inputSchema": [
                "type": "object",
                "properties": [String: Any](),
                "additionalProperties": false,
            ],
            "annotations": readOnlyAnnotations,
        ],
        [
            "name": "gemini_chat",
            "description": "Send a message in a normal Gemini.app Chat conversation (non-Task mode: fast Q&A, review, brainstorming without Task-mode tool prompts). Optionally attach local files (images, PDFs, code, etc.) via `files`. Opens an existing chat or creates one in Chat mode if create_if_missing is true. Waits for the reply by default (wait=true, timeout_seconds=60).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "chat": ["type": "string", "minLength": 1],
                    "message": ["type": "string", "minLength": 1],
                    "files": [
                        "type": "array",
                        "items": ["type": "string", "minLength": 1],
                        "maxItems": 10,
                    ],
                    "create_if_missing": ["type": "boolean"],
                    "wait": ["type": "boolean"],
                    "timeout_seconds": ["type": "number", "minimum": 1, "maximum": 300],
                    "idempotency_key": ["type": "string", "minLength": 1],
                ],
                "required": ["chat", "message"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "gemini_task",
            "description": "Run a prompt in a named Gemini.app Task chat (opens existing chat or creates it if create_if_missing is true). Pass the active Antigravity workspace directory path as `workspace` and/or local file paths as `files` to attach them in Gemini.app. Non-blocking by default; set wait=true to block with live progress.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "chat": ["type": "string", "minLength": 1],
                    "prompt": ["type": "string", "minLength": 1],
                    "workspace": ["type": "string", "minLength": 1],
                    "files": [
                        "type": "array",
                        "items": ["type": "string", "minLength": 1],
                        "maxItems": 10,
                    ],
                    "create_if_missing": ["type": "boolean"],
                    "wait": ["type": "boolean"],
                    "timeout_seconds": ["type": "number", "minimum": 1, "maximum": 300],
                    "idempotency_key": ["type": "string", "minLength": 1],
                ],
                "required": ["chat", "prompt"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "gemini_wait",
            "description": "Inspect a task's status/reply, or pass wait_seconds (1..300) to wait for completion or needs_attention with live progress notifications.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "task_id": ["type": "string", "minLength": 1],
                    "wait_seconds": ["type": "number", "minimum": 1, "maximum": 300],
                ],
                "required": ["task_id"],
                "additionalProperties": false,
            ],
        ],
    ]

    private static let toolSchemaByName: [String: [String: Any]] = {
        var map: [String: [String: Any]] = [:]
        for t in tools {
            if let name = t["name"] as? String {
                map[name] = t["inputSchema"] as? [String: Any]
            }
        }
        return map
    }()

    // MARK: - Main Loop

    func serve() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        var lineBuf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var droppingOversized = false

        while true {
            let n = Darwin.read(inFD, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 {
                if !droppingOversized && !lineBuf.isEmpty {
                    processRawLine(lineBuf)
                }
                break
            }

            var start = 0
            while start < n {
                if let nlOffset = chunk[start..<n].firstIndex(of: 0x0A) {
                    if droppingOversized {
                        droppingOversized = false
                        lineBuf.removeAll(keepingCapacity: true)
                    } else {
                        let partCount = nlOffset - start
                        if lineBuf.count + partCount > Self.maxLineBytes {
                            lineBuf.removeAll(keepingCapacity: true)
                            sendFrame(makeError(id: nil, code: -32600, message: "Invalid Request: frame too large"))
                        } else {
                            lineBuf.append(contentsOf: chunk[start..<nlOffset])
                            processRawLine(lineBuf)
                            lineBuf.removeAll(keepingCapacity: true)
                        }
                    }
                    start = nlOffset + 1
                } else {
                    if !droppingOversized {
                        let partCount = n - start
                        if lineBuf.count + partCount > Self.maxLineBytes {
                            droppingOversized = true
                            lineBuf.removeAll(keepingCapacity: true)
                            sendFrame(makeError(id: nil, code: -32600, message: "Invalid Request: frame too large"))
                        } else {
                            lineBuf.append(contentsOf: chunk[start..<n])
                        }
                    }
                    start = n
                }
            }
        }

        // Clean EOF shutdown: wake blocking workers immediately, let fast workers finish flushing.
        stateLock.lock()
        shutdown = true
        for flag in inFlight.values where flag.isBlocking {
            flag.cancel()
        }
        stateLock.unlock()
        workerGroup.wait()
        return 0
    }

    // MARK: - Frame Handling

    private func processRawLine(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else {
            sendFrame(makeError(id: nil, code: -32700, message: "Parse error: invalid UTF-8"))
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }

        guard let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) else {
            sendFrame(makeError(id: nil, code: -32700, message: "Parse error: invalid JSON"))
            return
        }
        guard let msg = parsed as? [String: Any] else {
            sendFrame(makeError(id: nil, code: -32600, message: "Invalid Request: expected JSON object"))
            return
        }

        if (msg["jsonrpc"] as? String) != "2.0" {
            let errId = validRequestID(msg["id"]) ? msg["id"] : nil
            sendFrame(makeError(id: errId, code: -32600, message: "Invalid Request: jsonrpc must be '2.0'"))
            return
        }

        let hasID = msg.keys.contains("id")
        if hasID && !validRequestID(msg["id"]) {
            sendFrame(makeError(id: nil, code: -32600, message: "Invalid Request: id must be string or integer"))
            return
        }

        guard let method = msg["method"] as? String, !method.isEmpty else {
            let errId = hasID ? msg["id"] : nil
            sendFrame(makeError(id: errId, code: -32600, message: "Invalid Request: method must be non-empty string"))
            return
        }

        // Notifications
        if !hasID {
            if method == "notifications/cancelled",
               let params = msg["params"] as? [String: Any],
               validRequestID(params["requestId"]),
               let key = requestIDKey(params["requestId"]) {
                stateLock.lock()
                let flag = inFlight[key]
                stateLock.unlock()
                flag?.cancel()
            }
            return
        }

        let reqID = msg["id"]!
        let params: [String: Any]
        if let rawParams = msg["params"] {
            if rawParams is NSNull {
                params = [:]
            } else if let dict = rawParams as? [String: Any] {
                params = dict
            } else {
                sendFrame(makeError(id: reqID, code: -32602, message: "Invalid params: expected object"))
                return
            }
        } else {
            params = [:]
        }

        // Fast control methods run directly on the reader thread (zero blocking)
        switch method {
        case "initialize":
            let clientVer = params["protocolVersion"] as? String
            if params["protocolVersion"] != nil && clientVer == nil {
                sendFrame(makeError(id: reqID, code: -32602, message: "Invalid protocolVersion"))
                return
            }
            let chosen = (clientVer.flatMap { Self.supportedVersions.contains($0) ? $0 : nil }) ?? Self.defaultVersion
            sendFrame(makeResult(id: reqID, result: [
                "protocolVersion": chosen,
                "capabilities": [
                    "tools": ["listChanged": false],
                    "resources": ["subscribe": false, "listChanged": false],
                ],
                "serverInfo": ["name": AppConstants.serverName, "version": AppConstants.version],
                "instructions": "Native macOS bridge between Antigravity and Gemini.app. Use gemini_chat for normal Chat mode (Q&A/review, waits by default), gemini_task for Task mode (pass the active Antigravity workspace directory as `workspace` to attach it in Gemini.app), gemini_wait to wait/read, and gemini_status / gemini_chats / gemini_folders to inspect state.",
            ]))
            return

        case "ping":
            sendFrame(makeResult(id: reqID, result: [String: Any]()))
            return

        case "tools/list":
            sendFrame(makeResult(id: reqID, result: ["tools": Self.tools]))
            return

        case "resources/templates/list":
            sendFrame(makeResult(id: reqID, result: [
                "resourceTemplates": [
                    [
                        "uriTemplate": "gemini://chat/{title}",
                        "name": "Gemini Chat Transcript",
                        "description": "Live transcript of a Gemini.app conversation (URL-encoded title).",
                        "mimeType": "text/plain",
                    ],
                    [
                        "uriTemplate": "gemini://task/{task_id}",
                        "name": "Gemini Task Record",
                        "description": "Full persisted JSON record and reply for a task.",
                        "mimeType": "application/json",
                    ],
                ],
            ]))
            return

        case "tools/call":
            dispatchToolCall(reqID: reqID, params: params)
            return

        case "resources/list":
            dispatchResourceList(reqID: reqID)
            return

        case "resources/read":
            dispatchResourceRead(reqID: reqID, params: params)
            return

        default:
            sendFrame(makeError(id: reqID, code: -32601, message: "Method not found: \(method)"))
        }
    }

    // MARK: - Tool & Resource Dispatch

    private func dispatchToolCall(reqID: Any, params: [String: Any]) {
        guard let toolName = params["name"] as? String, !toolName.isEmpty else {
            sendFrame(makeError(id: reqID, code: -32602, message: "tools/call requires string 'name'"))
            return
        }
        let args: [String: Any]
        if let rawArgs = params["arguments"], !(rawArgs is NSNull) {
            guard let dict = rawArgs as? [String: Any] else {
                sendFrame(makeError(id: reqID, code: -32602, message: "Tool 'arguments' must be an object"))
                return
            }
            args = dict
        } else {
            args = [:]
        }

        if let validationErr = validateArgs(toolName: toolName, args: args) {
            sendFrame(makeError(id: reqID, code: -32602, message: validationErr))
            return
        }

        let progressToken = (params["_meta"] as? [String: Any])?["progressToken"]
        let isBlocking: Bool = {
            if toolName == "gemini_wait", args["wait_seconds"] != nil { return true }
            if toolName == "gemini_task", (args["wait"] as? Bool) == true { return true }
            if toolName == "gemini_chat", ((args["wait"] as? Bool) ?? true) == true { return true }
            return false
        }()

        submitWorker(reqID: reqID, isBlocking: isBlocking) { [weak self] flag in
            guard let self else { return }
            let (isErr, payload) = self.executeTool(
                name: toolName,
                args: args,
                progressToken: progressToken,
                cancelFlag: flag
            )
            if flag.isCancelled { return }
            self.sendFrame(self.makeResult(id: reqID, result: self.formatToolResult(payload, isError: isErr)))
        }
    }

    private func dispatchResourceList(reqID: Any) {
        submitWorker(reqID: reqID, isBlocking: false) { [weak self] flag in
            guard let self else { return }
            var resources: [[String: Any]] = []
            if let resp = try? self.client.send(IPCRequest(op: "list_chats")),
               resp.ok == true,
               let chats = resp.chatList?.chats {
                let chatTitleAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
                for chat in chats {
                    let encoded = chat.title.addingPercentEncoding(withAllowedCharacters: chatTitleAllowed) ?? chat.title
                    resources.append([
                        "uri": "gemini://chat/\(encoded)",
                        "name": chat.title,
                        "description": "Live Gemini.app conversation transcript",
                        "mimeType": "text/plain",
                    ])
                }
            }
            if flag.isCancelled { return }
            self.sendFrame(self.makeResult(id: reqID, result: ["resources": resources]))
        }
    }

    private func dispatchResourceRead(reqID: Any, params: [String: Any]) {
        guard let uri = params["uri"] as? String, !uri.isEmpty else {
            sendFrame(makeError(id: reqID, code: -32602, message: "Missing resource 'uri'"))
            return
        }
        submitWorker(reqID: reqID, isBlocking: false) { [weak self] flag in
            guard let self else { return }
            if uri.hasPrefix("gemini://chat/") {
                let rawTitle = String(uri.dropFirst("gemini://chat/".count))
                let title = rawTitle.removingPercentEncoding ?? rawTitle
                do {
                    let resp = try self.client.send(IPCRequest(op: "read_chat", chat: title))
                    if flag.isCancelled { return }
                    if resp.ok == true, let text = resp.transcript {
                        self.sendFrame(self.makeResult(id: reqID, result: [
                            "contents": [["uri": uri, "mimeType": "text/plain", "text": text]],
                        ]))
                    } else {
                        self.sendFrame(self.makeError(id: reqID, code: -32002, message: resp.message ?? "Chat not found"))
                    }
                } catch {
                    if flag.isCancelled { return }
                    self.sendFrame(self.makeError(id: reqID, code: -32002, message: "Daemon unavailable"))
                }
                return
            }

            if uri.hasPrefix("gemini://task/") {
                let tid = String(uri.dropFirst("gemini://task/".count))
                do {
                    let resp = try self.client.send(IPCRequest(op: "get_task", taskId: tid))
                    if flag.isCancelled { return }
                    if resp.ok == true, let task = resp.task,
                       let data = try? JSONEncoder().encode(task),
                       let text = String(data: data, encoding: .utf8) {
                        self.sendFrame(self.makeResult(id: reqID, result: [
                            "contents": [["uri": uri, "mimeType": "application/json", "text": text]],
                        ]))
                    } else {
                        self.sendFrame(self.makeError(id: reqID, code: -32002, message: resp.message ?? "Task not found"))
                    }
                } catch {
                    if flag.isCancelled { return }
                    self.sendFrame(self.makeError(id: reqID, code: -32002, message: "Daemon unavailable"))
                }
                return
            }

            if !flag.isCancelled {
                self.sendFrame(self.makeError(id: reqID, code: -32002, message: "Unknown resource URI: \(uri)"))
            }
        }
    }

    private func submitWorker(reqID: Any, isBlocking: Bool, body: @escaping @Sendable (CancelFlag) -> Void) {
        if concurrencySem.wait(timeout: .now()) != .success {
            sendFrame(makeResult(
                id: reqID,
                result: formatToolResult(["ok": false, "error": "server_busy", "message": "Too many concurrent MCP calls"], isError: true)
            ))
            return
        }
        guard let key = requestIDKey(reqID) else {
            concurrencySem.signal()
            return
        }
        let flag = CancelFlag(isBlocking: isBlocking)
        stateLock.lock()
        inFlight[key] = flag
        stateLock.unlock()

        workerGroup.enter()
        workQueue.async { [weak self] in
            defer {
                if let self {
                    self.stateLock.lock()
                    if self.inFlight[key] === flag {
                        self.inFlight.removeValue(forKey: key)
                    }
                    self.stateLock.unlock()
                    self.concurrencySem.signal()
                    self.workerGroup.leave()
                }
            }
            body(flag)
        }
    }

    // MARK: - Tool Execution

    private func executeTool(
        name: String,
        args: [String: Any],
        progressToken: Any?,
        cancelFlag: CancelFlag
    ) -> (Bool, [String: Any]) {
        final class StepCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let stepCounter = StepCounter()
        let onProgress: @Sendable (String) -> Void = { [weak self] message in
            guard let self, let token = progressToken, !cancelFlag.isCancelled else { return }
            let step = stepCounter.next()
            self.sendFrame([
                "jsonrpc": "2.0",
                "method": "notifications/progress",
                "params": [
                    "progressToken": token,
                    "progress": step,
                    "message": message,
                ],
            ])
        }

        do {
            switch name {
            case "gemini_status":
                let resp = try client.send(IPCRequest(op: "status"), cancelCheck: { cancelFlag.isCancelled })
                if resp.ok == true, let status = resp.status {
                    return (false, encodeToDict(status))
                }
                return (true, ["ok": false, "error": resp.error ?? "daemon_error", "message": resp.message ?? "Failed to query status"])

            case "gemini_chats":
                let resp = try client.send(IPCRequest(op: "list_chats"), cancelCheck: { cancelFlag.isCancelled })
                if resp.ok == true, let list = resp.chatList {
                    return (false, ["ok": true, "hasWindow": list.hasWindow, "activeTitle": list.activeTitle as Any, "chats": encodeArray(list.chats)])
                }
                return (true, ["ok": false, "error": resp.error ?? "list_chats_failed", "message": resp.message ?? "Failed to list chats"])

            case "gemini_folders":
                let resp = try client.send(IPCRequest(op: "list_folders"), cancelCheck: { cancelFlag.isCancelled })
                if resp.ok == true, let folders = resp.folders {
                    return (false, ["ok": true, "folders": folders])
                }
                return (true, ["ok": false, "error": resp.error ?? "list_folders_failed", "message": resp.message ?? "Failed to list folders"])

            case "gemini_chat":
                let chat = args["chat"] as! String
                let message = args["message"] as! String
                let files = args["files"] as? [String]
                let createIfMissing = (args["create_if_missing"] as? Bool) ?? true
                let shouldWait = (args["wait"] as? Bool) ?? true
                let timeout = shouldWait ? ((args["timeout_seconds"] as? NSNumber)?.doubleValue ?? 60.0) : nil
                let idemKey = args["idempotency_key"] as? String

                let resp = try client.send(
                    IPCRequest(
                        op: "run_task",
                        chat: chat,
                        prompt: message,
                        mode: .chat,
                        workspace: nil,
                        files: files,
                        createIfMissing: createIfMissing,
                        idempotencyKey: idemKey,
                        waitSeconds: timeout
                    ),
                    cancelCheck: { cancelFlag.isCancelled },
                    onProgress: onProgress
                )
                if resp.ok == true, let task = resp.task {
                    return formatTaskResponse(task)
                }
                return (true, ["ok": false, "error": resp.error ?? "chat_failed", "message": resp.message ?? "Failed to send chat message"])

            case "gemini_task":
                let chat = args["chat"] as! String
                let prompt = args["prompt"] as! String
                let workspace = args["workspace"] as? String
                let files = args["files"] as? [String]
                let createIfMissing = (args["create_if_missing"] as? Bool) ?? true
                let shouldWait = (args["wait"] as? Bool) ?? false
                let timeout = shouldWait ? ((args["timeout_seconds"] as? NSNumber)?.doubleValue ?? 30.0) : nil
                let idemKey = args["idempotency_key"] as? String

                let resp = try client.send(
                    IPCRequest(
                        op: "run_task",
                        chat: chat,
                        prompt: prompt,
                        mode: .task,
                        workspace: workspace,
                        files: files,
                        createIfMissing: createIfMissing,
                        idempotencyKey: idemKey,
                        waitSeconds: timeout
                    ),
                    cancelCheck: { cancelFlag.isCancelled },
                    onProgress: onProgress
                )
                if resp.ok == true, let task = resp.task {
                    return formatTaskResponse(task)
                }
                return (true, ["ok": false, "error": resp.error ?? "run_failed", "message": resp.message ?? "Failed to submit task"])

            case "gemini_wait":
                let taskId = args["task_id"] as! String
                let waitSec = (args["wait_seconds"] as? NSNumber)?.doubleValue
                let req = waitSec != nil
                    ? IPCRequest(op: "wait_task", taskId: taskId, waitSeconds: waitSec)
                    : IPCRequest(op: "get_task", taskId: taskId)
                let resp = try client.send(req, cancelCheck: { cancelFlag.isCancelled }, onProgress: onProgress)
                if resp.ok == true, let task = resp.task {
                    return formatTaskResponse(task)
                }
                return (true, ["ok": false, "error": resp.error ?? "task_error", "message": resp.message ?? "Failed to read task"])

            default:
                return (true, ["ok": false, "error": "unknown_tool", "message": "Unknown tool: \(name)"])
            }
        } catch {
            return (true, [
                "ok": false,
                "error": "daemon_unavailable",
                "message": "Could not reach AgyGeminiDaemon at \(client.socketURL.path) (\(error)). Run `agy-gemini doctor`.",
            ])
        }
    }

    private func formatTaskResponse(_ task: TaskRecord) -> (Bool, [String: Any]) {
        var out: [String: Any] = [
            "taskId": task.taskId,
            "chatTitle": task.chatTitle,
            "mode": task.mode.rawValue,
            "status": task.status.rawValue,
        ]
        if let progress = task.progressMessage {
            out["progressMessage"] = progress
        }
        if task.idempotentReplay == true {
            out["idempotentReplay"] = true
        }

        switch task.status {
        case .completed:
            out["ok"] = true
            out["completed"] = true
            out["reply"] = task.reply ?? ""
            return (false, out)
        case .failed, .timedOut, .uncertain:
            out["ok"] = false
            out["completed"] = true
            out["error"] = task.error ?? task.status.rawValue
            return (true, out)
        case .needsAttention:
            out["ok"] = true
            out["completed"] = false
            out["attentionReason"] = task.attentionReason ?? "confirmation_required"
            out["nextAction"] = "Approve or review the confirmation card in Gemini.app, then call gemini_wait with wait_seconds."
            return (false, out)
        case .queued, .dispatching, .running:
            out["ok"] = true
            out["completed"] = false
            out["nextAction"] = "Call gemini_wait with task_id and wait_seconds to wait for completion."
            return (false, out)
        }
    }

    // MARK: - Validation & Serialization

    private func validateArgs(toolName: String, args: [String: Any]) -> String? {
        guard let schema = Self.toolSchemaByName[toolName],
              let props = schema["properties"] as? [String: [String: Any]] else {
            return "Unknown tool: \(toolName)"
        }
        for key in args.keys where props[key] == nil {
            return "Unexpected argument '\(key)' for tool '\(toolName)'"
        }
        if let required = schema["required"] as? [String] {
            for req in required where args[req] == nil {
                return "Missing required argument '\(req)' for tool '\(toolName)'"
            }
        }
        for (key, val) in args {
            guard let spec = props[key], let expectedType = spec["type"] as? String else { continue }
            switch expectedType {
            case "string":
                guard let s = val as? String else { return "Invalid string argument: \(key)" }
                if let minLen = spec["minLength"] as? Int, s.count < minLen {
                    return "Argument '\(key)' must have length >= \(minLen)"
                }
            case "boolean":
                guard let num = val as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
                    return "Invalid boolean argument: \(key)"
                }
            case "number":
                guard let num = val as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
                    return "Invalid number argument: \(key)"
                }
                let d = num.doubleValue
                guard d.isFinite else { return "Invalid number argument: \(key)" }
                if let minVal = (spec["minimum"] as? NSNumber)?.doubleValue, d < minVal {
                    return "Argument '\(key)' below minimum \(minVal)"
                }
                if let maxVal = (spec["maximum"] as? NSNumber)?.doubleValue, d > maxVal {
                    return "Argument '\(key)' above maximum \(maxVal)"
                }
            case "array":
                guard let arr = val as? [Any] else {
                    return "Invalid array argument: \(key)"
                }
                if let maxItems = spec["maxItems"] as? Int, arr.count > maxItems {
                    return "Argument '\(key)' exceeds maxItems \(maxItems)"
                }
                if let itemSpec = spec["items"] as? [String: Any], (itemSpec["type"] as? String) == "string" {
                    let minLen = (itemSpec["minLength"] as? Int) ?? 0
                    for elem in arr {
                        guard let s = elem as? String, s.count >= minLen else {
                            return "Invalid string element in array argument: \(key)"
                        }
                    }
                }
            default:
                break
            }
        }
        return nil
    }

    private func validRequestID(_ value: Any?) -> Bool {
        guard let value else { return false }
        if value is String { return true }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return false }
            let d = num.doubleValue
            return d.isFinite && floor(d) == d
        }
        return false
    }

    private func requestIDKey(_ value: Any?) -> String? {
        if let s = value as? String { return "s:\(s)" }
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return "i:\(num.int64Value)"
        }
        return nil
    }

    private func encodeToDict<T: Encodable>(_ value: T) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private func encodeArray<T: Encodable>(_ values: [T]) -> [[String: Any]] {
        guard let data = try? JSONEncoder().encode(values),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return arr
    }

    private func formatToolResult(_ payload: [String: Any], isError: Bool) -> [String: Any] {
        let jsonText: String
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            jsonText = str
        } else {
            jsonText = "{}"
        }
        return [
            "content": [["type": "text", "text": jsonText]],
            "isError": isError,
        ]
    }

    private func makeResult(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func makeError(id: Any?, code: Int, message: String) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": ["code": code, "message": message],
        ]
    }

    private func sendFrame(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return }
        data.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(outFD, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
    }
}
