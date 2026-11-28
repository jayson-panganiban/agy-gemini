import AgyGeminiCore
import Darwin
import Foundation

// MARK: - Minimal Test Harness (zero Xcode/XCTest dependency)

private var passed = 0
private var failed = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if !condition() {
        fputs("  FAIL [\(file):\(line)] \(message)\n", stderr)
        failed += 1
    }
}

private func runTest(_ name: String, _ body: () throws -> Void) {
    let before = failed
    do {
        try body()
    } catch {
        fputs("  FAIL [\(name)] threw error: \(error)\n", stderr)
        failed += 1
    }
    if failed == before {
        print("  ok   \(name)")
        passed += 1
    } else {
        print("  FAIL \(name)")
    }
}

// MARK: - Fake Driver

final class FakeGeminiDriver: GeminiDriving, @unchecked Sendable {
    private let lock = NSLock()
    var axTrusted = true
    var screenLocked = false
    var pid: pid_t? = 7777
    var hasWindow = true
    var openChatShouldFail = false
    var chats: [ChatInfo] = [ChatInfo(title: "Review Chat")]
    var activeTitle = "Review Chat"
    var snapshots: [String: ChatSnapshot] = [
        "Review Chat": ChatSnapshot(hasWindow: true, windowTitle: "Review Chat", isBusy: false, blocks: ["Prior turn"]),
    ]
    var nextSubmit: SubmitResult = .submitted
    var nextCreateError: DriverError? = nil
    var submitted: [(String, String)] = []
    var created: [(String, ChatMode, String?)] = []
    var bookmarkedFolders: Set<String> = []
    var attachedFolders: [String] = []
    var attachedFiles: [[String]] = []

    func isAccessibilityTrusted() -> Bool { lock.withLock { axTrusted } }
    func isScreenLocked() -> Bool { lock.withLock { screenLocked } }
    func geminiPID() -> pid_t? { lock.withLock { pid } }

    func listChats(pid: pid_t) -> ChatListSnapshot {
        lock.withLock {
            ChatListSnapshot(hasWindow: hasWindow, activeTitle: hasWindow ? activeTitle : nil, chats: chats)
        }
    }

    func openChat(pid: pid_t, title: String) -> Bool {
        lock.withLock {
            guard !openChatShouldFail, chats.contains(where: { $0.title == title }) else { return false }
            activeTitle = title
            return true
        }
    }

    func createConversation(pid: pid_t, title: String, mode: ChatMode, workspace: String?, timeout: TimeInterval) -> Result<String, DriverError> {
        lock.withLock {
            created.append((title, mode, workspace))
            if let err = nextCreateError {
                nextCreateError = nil
                return .failure(err)
            }
            chats.append(ChatInfo(title: title))
            activeTitle = title
            snapshots[title] = ChatSnapshot(hasWindow: true, windowTitle: title, isBusy: false, blocks: ["READY"])
            return .success(title)
        }
    }

    func listBookmarkedFolders(pid: pid_t) -> [String] {
        lock.withLock { Array(bookmarkedFolders).sorted() }
    }

    func attachWorkspace(pid: pid_t, path: String) -> Result<Void, DriverError> {
        lock.withLock {
            if bookmarkedFolders.contains(path) {
                attachedFolders.append(path)
                return .success(())
            }
            return .failure(.uiActionFailed("folder_not_authorized_in_gemini"))
        }
    }

    func attachFiles(pid: pid_t, paths: [String], timeout: TimeInterval) -> Result<Void, DriverError> {
        lock.withLock {
            attachedFiles.append(paths)
            return .success(())
        }
    }

    func snapshotChat(pid: pid_t) -> ChatSnapshot {
        lock.withLock {
            snapshots[activeTitle] ?? ChatSnapshot(hasWindow: hasWindow, windowTitle: hasWindow ? activeTitle : nil, isBusy: false)
        }
    }

    func submitPrompt(pid: pid_t, prompt: String) -> SubmitResult {
        lock.withLock {
            submitted.append((activeTitle, prompt))
            return nextSubmit
        }
    }

    func focusGemini(pid: pid_t, chatTitle: String?) -> Bool {
        lock.withLock {
            if let t = chatTitle { activeTitle = t }
            return true
        }
    }

    func dumpAccessibilityTree(pid: pid_t, maxDepth: Int) -> String {
        "AXStandardWindow title=\"\(activeTitle)\""
    }
}

private func makeTempDir(_ prefix: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - Unit & Integration Tests

print("Running AgyGemini test suite...")

runTest("TranscriptDiff strips baseline, prompt echo, and UI chrome") {
    let baseline = ["Earlier question", "Earlier answer"]
    let current = [
        "Earlier question",
        "Earlier answer",
        "Check payment reminder template",
        "Gemini said",
        "Show thinking",
        "Found 2 spacing issues in header.",
        "Copy",
    ]
    let reply = TranscriptDiff.extractReply(
        baselineBlocks: baseline,
        currentBlocks: current,
        sentPrompt: "Check payment reminder template"
    )
    check(reply == "Found 2 spacing issues in header.", "Expected clean reply, got: '\(reply)'")
}

runTest("Sidebar label parser handles pinned, badges, and On this Mac") {
    let a = MacOSGeminiDriver.parseSidebarLabel("\"Release Audit\", Needs attention, Pinned")
    check(a.title == "Release Audit", "Title mismatch: \(a.title)")
    check(a.pinned == true, "Expected pinned")
    check(a.badge == .needsAttention, "Expected needsAttention badge")

    let b = MacOSGeminiDriver.parseSidebarLabel("Daily Notes, On this Mac, In progress")
    check(b.title == "Daily Notes", "Title mismatch: \(b.title)")
    check(b.badge == .inProgress, "Expected inProgress badge")
}

runTest("MacOSGeminiDriver identifies merged response AXButtons without matching standalone action buttons") {
    check(
        MacOSGeminiDriver.isMergedResponseButton(
            identifier: "copy-button-copy-button",
            description: "Here is the summary.",
            title: ""
        ),
        "Expected copy-button-copy-button to match"
    )
    check(
        MacOSGeminiDriver.isMergedResponseButton(
            identifier: "code-widget-download-button-code-widget-download-button-code-widget-copy-button-code-widget-copy-button",
            description: "README.md is concise.\n```json\n{}\n```",
            title: ""
        ),
        "Expected merged code-widget response button to match"
    )
    check(
        MacOSGeminiDriver.isMergedResponseButton(
            identifier: "code-widget-download-button-code-widget-copy-button",
            description: "Full response text with code snippet",
            title: "Copy"
        ),
        "Merged code-widget button with generic title 'Copy' and full description should match"
    )
    check(
        !MacOSGeminiDriver.isMergedResponseButton(
            identifier: "copy-button",
            description: "Copy response",
            title: ""
        ),
        "Standalone copy-button must not match"
    )
    check(
        !MacOSGeminiDriver.isMergedResponseButton(
            identifier: "code-widget-copy-button",
            description: "Copy code",
            title: ""
        ),
        "Standalone code-widget copy button must not match"
    )
    check(
        !MacOSGeminiDriver.isMergedResponseButton(
            identifier: "code-widget-copy-button",
            description: "Copy JSON",
            title: ""
        ),
        "Standalone code-widget copy button with custom label must not match"
    )
    check(
        !MacOSGeminiDriver.isMergedResponseButton(
            identifier: "code-widget-download-button",
            description: "Download",
            title: ""
        ),
        "Standalone code-widget download button must not match"
    )
    check(
        !MacOSGeminiDriver.isMergedResponseButton(
            identifier: "tab_stop_model_selector",
            description: "Pro, Choose model",
            title: ""
        ),
        "Model selector button must not match"
    )
}

runTest("DiagnosticLogTailer parses real Gemini.app markers across rotations") {
    let logDir = makeTempDir("ag_logs")
    defer { try? FileManager.default.removeItem(at: logDir) }

    let log1 = logDir.appendingPathComponent("diagnostic20261128-000001.log")
    try "20261128 [AppFlow] old line\n".write(to: log1, atomically: true, encoding: .utf8)

    let tailer = DiagnosticLogTailer(logDirectory: logDir)
    tailer.snapshot()
    check(tailer.pollEvents().isEmpty, "Snapshot should ignore pre-existing lines")

    let fh = try FileHandle(forWritingTo: log1)
    try fh.seekToEnd()
    try fh.write(contentsOf: Data(("""
    20261128 [AppFlow] agentModeTask: started
    20261128 [AppFlow] agentModeTask: planReceived
    20261128 [ClientTools] Executing function call (1/1): example_tool
    20261128 [AppFlow] agentModeTask: succeeded
    """ + "\n").utf8))
    try fh.close()

    let events = tailer.pollEvents()
    check(events == [.turnStarted, .planReceived, .toolExecuting("example_tool"), .turnDone], "Unexpected events: \(events)")
}

runTest("TaskCoordinator handles needs_attention, log progress, and AX diff completion") {
    let dir = makeTempDir("ag_coord")
    let logDir = dir.appendingPathComponent("logs", isDirectory: true)
    try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let tailer = DiagnosticLogTailer(logDirectory: logDir)
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05, uncertainDispatchTimeout: 0.1),
        driver: driver,
        logTailer: tailer
    )

    final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [DaemonEvent] = []
        func append(_ ev: DaemonEvent) { lock.withLock { items.append(ev) } }
        func contains(_ pred: (DaemonEvent) -> Bool) -> Bool { lock.withLock { items.contains(where: pred) } }
    }
    let receivedEvents = EventBox()
    coord.addEventListener { ev in
        receivedEvents.append(ev)
    }

    // Submit with idempotency key (verify replay)
    let r1 = try coord.submitTask(chatTitle: "Review Chat", prompt: "Audit CSS", idempotencyKey: "k1").get()
    let r2 = try coord.submitTask(chatTitle: "Review Chat", prompt: "Audit CSS", idempotencyKey: "k1").get()
    check(r1.taskId == r2.taskId && r2.idempotentReplay == true, "Idempotent replay failed")

    coord.tickSync()
    check(coord.getTask(r1.taskId)?.status == .running, "Expected running after dispatch")
    check(driver.submitted.count == 1, "Expected 1 submission")

    // Confirmation card triggers needs_attention event immediately
    driver.snapshots["Review Chat"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Review Chat",
        isBusy: false,
        confirmationCard: "ActionCardRemyConfirmationCard",
        blocks: ["Prior turn", "Audit CSS"]
    )
    coord.tickSync()
    check(coord.getTask(r1.taskId)?.status == .needsAttention, "Expected needsAttention")
    let sawAttn = receivedEvents.contains { if case .needsAttention = $0 { return true }; return false }
    check(sawAttn, "Expected needsAttention event broadcast")

    // User approves -> reply settles after log done
    let logFile = logDir.appendingPathComponent("diagnostic20261128-010000.log")
    try "agentModeTask: succeeded\n".write(to: logFile, atomically: true, encoding: .utf8)
    driver.snapshots["Review Chat"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Review Chat",
        isBusy: false,
        confirmationCard: nil,
        hasCopyButton: true,
        blocks: ["Prior turn", "Audit CSS", "Gemini said", "CSS looks clean.", "Copy"]
    )
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()

    let finalTask = coord.getTask(r1.taskId)
    check(finalTask?.status == .completed, "Expected completed, got \(String(describing: finalTask?.status))")
    check(finalTask?.reply == "CSS looks clean.", "Unexpected reply: \(String(describing: finalTask?.reply))")
}

runTest("TaskCoordinator retries pre-submit errors and never double-sends uncertain press") {
    let dir = makeTempDir("ag_retry")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05, uncertainDispatchTimeout: 0.1, maxDispatchRetries: 2),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    driver.nextSubmit = .preSubmitFailure("composer_not_found")
    let t1 = try coord.submitTask(chatTitle: "Review Chat", prompt: "First").get()
    coord.tickSync()
    check(coord.getTask(t1.taskId)?.status == .queued, "First pre-submit failure should requeue")
    coord.tickSync()
    check(coord.getTask(t1.taskId)?.status == .failed, "Second pre-submit failure should fail")

    driver.submitted.removeAll()
    driver.nextSubmit = .uncertainAfterPress
    let t2 = try coord.submitTask(chatTitle: "Review Chat", prompt: "Never duplicate").get()
    coord.tickSync()
    check(coord.getTask(t2.taskId)?.status == .dispatching, "Uncertain press must remain dispatching")
    coord.tickSync()
    check(driver.submitted.count == 1, "Must NEVER auto-repress after uncertain submit")

    Thread.sleep(forTimeInterval: 0.12)
    coord.tickSync()
    check(coord.getTask(t2.taskId)?.status == .uncertain, "Should become uncertain after timeout")
    check(driver.submitted.count == 1, "Still must only have 1 submit")
}

runTest("UnixSocketIPC + Subprocess Swift MCP server end-to-end (tools, progress, cancellation, resources)") {
    let dir = makeTempDir("ag_e2e")
    let logDir = dir.appendingPathComponent("logs", isDirectory: true)
    try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: logDir)
    )
    let sockURL = dir.appendingPathComponent("daemon.sock")
    let server = UnixSocketServer(socketURL: sockURL, coordinator: coord)
    try server.start()
    defer {
        coord.stop()
        server.stop()
    }

    // Locate sibling `agy-gemini` binary built next to this test runner
    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
    let mcpBin = exeDir.appendingPathComponent("agy-gemini")
    check(FileManager.default.isExecutableFile(atPath: mcpBin.path), "agy-gemini binary missing at \(mcpBin.path)")

    let proc = Process()
    proc.executableURL = mcpBin
    proc.arguments = ["--root", dir.path, "mcp"]
    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()

    let framesLock = NSLock()
    var frames: [[String: Any]] = []
    let frameSem = DispatchSemaphore(value: 0)
    var badLines: [String] = []

    let readerThread = Thread {
        var buf = Data()
        let fh = outPipe.fileHandleForReading
        while true {
            let d = fh.availableData
            if d.isEmpty { break }
            buf.append(d)
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = Data(buf[..<nl])
                buf.removeSubrange(...nl)
                if let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                    framesLock.withLock { frames.append(obj) }
                    frameSem.signal()
                } else {
                    framesLock.withLock { badLines.append(String(decoding: line, as: UTF8.self)) }
                }
            }
        }
    }
    readerThread.start()

    func send(_ obj: [String: Any]) {
        var data = try! JSONSerialization.data(withJSONObject: obj)
        data.append(0x0A)
        inPipe.fileHandleForWriting.write(data)
    }

    func recv(timeout: TimeInterval = 3.0) -> [String: Any]? {
        guard frameSem.wait(timeout: .now() + timeout) == .success else { return nil }
        return framesLock.withLock { frames.removeFirst() }
    }

    // 1. Initialize with id: 0 and 2025-11-25
    send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": ["protocolVersion": "2025-11-25"]])
    let initResp = recv()
    check((initResp?["id"] as? Int) == 0, "Expected falsy id 0 preserved")
    check(((initResp?["result"] as? [String: Any])?["protocolVersion"] as? String) == "2025-11-25", "Expected 2025-11-25")

    // 2. Boolean id rejected with -32600
    send(["jsonrpc": "2.0", "id": true, "method": "ping"])
    let badId = recv()
    check(((badId?["error"] as? [String: Any])?["code"] as? Int) == -32600, "Expected -32600 for boolean id")

    // 3. tools/list returns 6 chat/task tools
    send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
    let toolsResp = recv()
    let toolNames = (((toolsResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
    check(toolNames == ["gemini_status", "gemini_chats", "gemini_folders", "gemini_chat", "gemini_task", "gemini_wait"], "Unexpected tools: \(toolNames)")

    // 4. Unexpected argument rejected with -32602
    send(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "gemini_status", "arguments": ["bogus": 1]]])
    let badArg = recv()
    check(((badArg?["error"] as? [String: Any])?["code"] as? Int) == -32602, "Expected -32602 for unknown arg")

    // 5. gemini_status + resources/read over Unix socket
    send(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "gemini_status", "arguments": [String: Any]()]])
    let statusResp = recv()
    let statusText = ((((statusResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(statusText.contains("\"axTrusted\":true"), "Expected axTrusted:true in status, got: \(statusText)")

    send(["jsonrpc": "2.0", "id": 4, "method": "resources/read", "params": ["uri": "gemini://chat/Review%20Chat"]])
    let resResp = recv()
    let resText = ((((resResp?["result"] as? [String: Any])?["contents"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(resText == "Prior turn", "Expected transcript 'Prior turn', got: '\(resText)'")

    // 6. gemini_task (non-blocking), then blocking gemini_wait does NOT block ping, and notifications/cancelled cancels cleanly
    send([
        "jsonrpc": "2.0", "id": 5, "method": "tools/call",
        "params": ["name": "gemini_task", "arguments": ["chat": "New Topic", "prompt": "Analyze this"]],
    ])
    let runResp = recv()
    let runText = ((((runResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? "{}"
    let runObj = (try? JSONSerialization.jsonObject(with: Data(runText.utf8))) as? [String: Any]
    let tid = runObj?["taskId"] as? String ?? ""
    check(!tid.isEmpty, "Expected taskId from gemini_task")

    send([
        "jsonrpc": "2.0", "id": 6, "method": "tools/call",
        "params": ["name": "gemini_wait", "arguments": ["task_id": tid, "wait_seconds": 30]],
    ])
    Thread.sleep(forTimeInterval: 0.05)
    send(["jsonrpc": "2.0", "id": 7, "method": "ping"])
    let pingResp = recv()
    check((pingResp?["id"] as? Int) == 7, "ping must not be blocked by gemini_wait")

    send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 6]])
    Thread.sleep(forTimeInterval: 0.1)

    // 7. Fast call right before EOF must drain cleanly before exit
    send(["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": ["name": "gemini_status", "arguments": [String: Any]()]])
    try? inPipe.fileHandleForWriting.close()

    let eofResp = recv()
    check((eofResp?["id"] as? Int) == 8, "Fast call before EOF must not be dropped")

    proc.waitUntilExit()
    let stderrStr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    check(proc.terminationStatus == 0, "Expected clean exit 0, got \(proc.terminationStatus)")
    check(stderrStr.isEmpty, "Expected clean stderr, got: \(stderrStr)")
    check(badLines.isEmpty, "Expected zero corrupt stdout frames, got: \(badLines)")
}

runTest("TaskCoordinator attaches bookmarked workspace and fails loudly on unauthorized workspace") {
    let dir = makeTempDir("ag_ws")
    let allowedWS = dir.appendingPathComponent("allowed_repo", isDirectory: true)
    let blockedWS = dir.appendingPathComponent("blocked_repo", isDirectory: true)
    try FileManager.default.createDirectory(at: allowedWS, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: blockedWS, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.bookmarkedFolders.insert(allowedWS.standardizedFileURL.path)
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    // 1. Unauthorized folder fails loudly without submitting prompt
    let tBlocked = try coord.submitTask(chatTitle: "Review Chat", prompt: "Inspect", workspace: blockedWS.path).get()
    coord.tickSync()
    let blockedState = coord.getTask(tBlocked.taskId)
    check(blockedState?.status == .failed, "Expected failed for unauthorized workspace, got \(String(describing: blockedState?.status))")
    check(blockedState?.error == "folder_not_authorized_in_gemini", "Expected folder_not_authorized_in_gemini error")
    check(driver.submitted.isEmpty, "Must not submit prompt when workspace attach fails")

    // 2. Bookmarked folder attaches cleanly and submits prompt
    let tAllowed = try coord.submitTask(chatTitle: "Review Chat", prompt: "Inspect allowed", workspace: allowedWS.path).get()
    coord.tickSync()
    check(coord.getTask(tAllowed.taskId)?.status == .running, "Expected running for authorized workspace")
    check(driver.attachedFolders == [allowedWS.standardizedFileURL.path], "Expected workspace attached")
    check(driver.submitted.count == 1, "Expected prompt submitted after attach")
}

runTest("TaskCoordinator creates normal Chat mode conversations when mode == .chat") {
    let dir = makeTempDir("ag_chat_mode")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    let t = try coord.submitTask(chatTitle: "Quick Brainstorm", prompt: "Compare A vs B", mode: .chat).get()
    check(t.mode == .chat, "Expected mode == .chat")
    coord.tickSync()
    check(coord.getTask(t.taskId)?.status == .running, "Expected running after creating chat")
    check(driver.created.count == 1 && driver.created[0].0 == "Quick Brainstorm" && driver.created[0].1 == .chat, "Expected createConversation called with mode == .chat")
}

runTest("TaskCoordinator validates and attaches local files before prompt submission") {
    let dir = makeTempDir("ag_files")
    let sample = dir.appendingPathComponent("diagram.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sample)
    let missing = dir.appendingPathComponent("missing.png")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    // Missing file fails loudly at submission time
    let badRes = coord.submitTask(chatTitle: "Review Chat", prompt: "Inspect", mode: .chat, files: [missing.path])
    if case .failure(let err) = badRes {
        check(err.code == "file_not_found", "Expected file_not_found, got \(err.code)")
    } else {
        check(false, "Expected missing file submission to fail")
    }

    // Valid file attaches cleanly before submitting prompt
    let good = try coord.submitTask(chatTitle: "Review Chat", prompt: "Inspect image", mode: .chat, files: [sample.path]).get()
    coord.tickSync()
    check(coord.getTask(good.taskId)?.status == .running, "Expected running after attaching file")
    check(driver.attachedFiles == [[sample.standardizedFileURL.path]], "Expected file attached before submit")
    check(driver.submitted.count == 1, "Expected prompt submitted after file attach")
}

runTest("agy-gemini context-mcp full lifecycle, frontmatter, confinement, and live reload") {
    let dir = makeTempDir("ag_ctx_mcp")
    defer { try? FileManager.default.removeItem(at: dir) }

    let agentsPath = dir.appendingPathComponent("AGENTS.md")
    try "# Global Rules\nRule v1\n".write(to: agentsPath, atomically: true, encoding: .utf8)

    let outsideSecret = dir.appendingPathComponent("secret.txt")
    try "top secret".write(to: outsideSecret, atomically: true, encoding: .utf8)

    let root1 = dir.appendingPathComponent("skills1", isDirectory: true)
    let root2 = dir.appendingPathComponent("skills2", isDirectory: true)
    let alpha1 = root1.appendingPathComponent("alpha", isDirectory: true)
    try FileManager.default.createDirectory(at: alpha1.appendingPathComponent("references", isDirectory: true), withIntermediateDirectories: true)
    try "---\nname: \"Alpha: V1\"\ndescription: 'First ''alpha'' skill.'\n---\nAlpha v1 body\n".write(
        to: alpha1.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8
    )
    try "Extra ref content\n".write(
        to: alpha1.appendingPathComponent("references/extra.md"), atomically: true, encoding: .utf8
    )
    try "ignored".write(to: alpha1.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)

    let beta = root1.appendingPathComponent("beta", isDirectory: true)
    try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
    try """
    ---
    name: Beta
    requirements:
      - name: nested-should-not-override
    description: >-
      Multi-line beta
      description.
    disable-model-invocation: true
    ---
    Beta body
    """.write(to: beta.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

    // Symlinked skill in root2 overriding alpha + escaping symlink inside it
    let dotAlpha = dir.appendingPathComponent("dotfiles_alpha", isDirectory: true)
    try FileManager.default.createDirectory(at: dotAlpha, withIntermediateDirectories: true)
    try "---\nname: Alpha Override\ndescription: Overridden from root2.\n---\nAlpha override body\n".write(
        to: dotAlpha.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8
    )
    try "Override notes\n".write(to: dotAlpha.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: dotAlpha.appendingPathComponent("escape.txt"), withDestinationURL: outsideSecret)
    try FileManager.default.createDirectory(at: root2, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: root2.appendingPathComponent("alpha"), withDestinationURL: dotAlpha)

    // Skill with >50 supporting files
    let many = root2.appendingPathComponent("many-files", isDirectory: true)
    try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
    try "---\nname: Many\ndescription: Lots of refs.\n---\nMany body\n".write(
        to: many.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8
    )
    for i in 0..<55 {
        try "file \(i)".write(to: many.appendingPathComponent(String(format: "file_%02d.md", i)), atomically: true, encoding: .utf8)
    }

    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
    let bin = exeDir.appendingPathComponent("agy-gemini")

    func spawnContextMcp(_ envOverrides: [String: String]) throws -> (Process, Pipe, Pipe, Pipe) {
        let p = Process()
        p.executableURL = bin
        p.arguments = ["context-mcp"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "GEMINI_AGENTS_PATH")
        env.removeValue(forKey: "GEMINI_SKILLS_DIRS")
        env.removeValue(forKey: "GEMINI_SKILLS_CONFIG")
        for (k, v) in envOverrides { env[k] = v }
        p.environment = env
        let inP = Pipe(), outP = Pipe(), errP = Pipe()
        p.standardInput = inP
        p.standardOutput = outP
        p.standardError = errP
        try p.run()
        return (p, inP, outP, errP)
    }

    let (proc, inPipe, outPipe, errPipe) = try spawnContextMcp([
        "GEMINI_AGENTS_PATH": agentsPath.path,
        "GEMINI_SKILLS_DIRS": "\(root1.path):\(root2.path)",
    ])

    let framesLock = NSLock()
    var frames: [[String: Any]] = []
    let frameSem = DispatchSemaphore(value: 0)
    let reader = Thread {
        var buf = Data()
        let fh = outPipe.fileHandleForReading
        while true {
            let d = fh.availableData
            if d.isEmpty { break }
            buf.append(d)
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = Data(buf[..<nl])
                buf.removeSubrange(...nl)
                if let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                    framesLock.withLock { frames.append(obj) }
                    frameSem.signal()
                }
            }
        }
    }
    reader.start()

    func send(_ obj: [String: Any]) {
        var data = try! JSONSerialization.data(withJSONObject: obj)
        data.append(0x0A)
        inPipe.fileHandleForWriting.write(data)
    }
    func recv() -> [String: Any]? {
        guard frameSem.wait(timeout: .now() + 3.0) == .success else { return nil }
        return framesLock.withLock { frames.removeFirst() }
    }

    // 1. Initialize with id: 0
    send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
    let initResp = recv()
    check((initResp?["id"] as? Int) == 0, "Expected id 0")
    check(((initResp?["result"] as? [String: Any])?["protocolVersion"] as? String) == "2025-06-18", "Expected 2025-06-18")

    // 2. Notification produces zero output; ping succeeds
    send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    send(["jsonrpc": "2.0", "id": 1, "method": "ping"])
    let pingResp = recv()
    check((pingResp?["id"] as? Int) == 1, "Expected ping id 1")

    // 3. tools/list
    send(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
    let toolsResp = recv()
    let toolList = ((toolsResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
    check(Set(toolList.compactMap { $0["name"] as? String }) == ["get_agents_md", "list_skills", "read_skill"], "Unexpected context tools")

    // 4. get_agents_md + live reload
    send(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "get_agents_md", "arguments": [String: Any]()]])
    let ag1 = ((((recv()?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(ag1.contains("Rule v1"), "Expected Rule v1")

    try "# Global Rules\nRule v2\n".write(to: agentsPath, atomically: true, encoding: .utf8)
    send(["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "get_agents_md"]])
    let ag2 = ((((recv()?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(ag2.contains("Rule v2"), "Expected live-reloaded Rule v2")

    // 5. list_skills override, frontmatter, and query filter
    send(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "list_skills", "arguments": [String: Any]()]])
    let listText = ((((recv()?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? "[]"
    let listItems = (try? JSONSerialization.jsonObject(with: Data(listText.utf8))) as? [[String: Any]] ?? []
    let bySlug = Dictionary(uniqueKeysWithValues: listItems.compactMap { item -> (String, [String: Any])? in
        guard let slug = item["slug"] as? String else { return nil }
        return (slug, item)
    })
    check(Set(bySlug.keys) == ["alpha", "beta", "many-files"], "Unexpected slugs: \(bySlug.keys)")
    check((bySlug["alpha"]?["title"] as? String) == "Alpha Override", "Expected root2 override")
    check((bySlug["beta"]?["title"] as? String) == "Beta", "Nested YAML must not override top-level name")
    check((bySlug["beta"]?["description"] as? String) == "Multi-line beta description.", "Expected folded block scalar")
    check((bySlug["beta"]?["disable_model_invocation"] as? Bool) == true, "Expected disable_model_invocation true")
    check((bySlug["beta"]?["has_supporting_files"] as? Bool) == false, "Expected beta has_supporting_files false")
    check((bySlug["alpha"]?["has_supporting_files"] as? Bool) == true, "Expected alpha has_supporting_files true")

    send(["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "list_skills", "arguments": ["query": "multi-line"]]])
    let filtText = ((((recv()?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? "[]"
    let filtItems = (try? JSONSerialization.jsonObject(with: Data(filtText.utf8))) as? [[String: Any]] ?? []
    check(filtItems.compactMap { $0["slug"] as? String } == ["beta"], "Expected filtered [beta]")

    // 6. read_skill: SKILL.md, supporting file, truncation, traversal, escaping symlink, absolute path
    send(["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "read_skill", "arguments": ["name": "alpha"]]])
    let alphaText = ((((recv()?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(alphaText.contains("Alpha override body") && alphaText.contains("- notes.md") && !alphaText.contains("escape.txt"), "Unexpected alpha read_skill: \(alphaText)")

    send(["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": ["name": "read_skill", "arguments": ["name": "alpha", "path": "notes.md"]]])
    let notesText = ((((recv()?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(notesText == "Override notes\n", "Unexpected notes.md content")

    send(["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": ["name": "read_skill", "arguments": ["name": "many-files"]]])
    let manyText = ((((recv()?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(manyText.contains("- ... and 5 more"), "Expected >50 supporting files truncation")

    for (reqId, badPath) in [(10, "../AGENTS.md"), (11, outsideSecret.path), (12, "escape.txt"), (13, "missing.md")] {
        send(["jsonrpc": "2.0", "id": reqId, "method": "tools/call", "params": ["name": "read_skill", "arguments": ["name": "alpha", "path": badPath]]])
        let res = recv()?["result"] as? [String: Any]
        check((res?["isError"] as? Bool) == true, "Expected isError for path '\(badPath)'")
    }

    // 7. resources & prompts
    send(["jsonrpc": "2.0", "id": 14, "method": "resources/list"])
    let resList = ((recv()?["result"] as? [String: Any])?["resources"] as? [[String: Any]]) ?? []
    check(Set(resList.compactMap { $0["uri"] as? String }) == ["agents://global", "skill://alpha", "skill://beta", "skill://many-files"], "Unexpected resource URIs")

    send(["jsonrpc": "2.0", "id": 15, "method": "resources/read", "params": ["uri": "skill://alpha/notes.md"]])
    let resSubText = ((((recv()?["result"] as? [String: Any])?["contents"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(resSubText == "Override notes\n", "Unexpected resource read text")

    send(["jsonrpc": "2.0", "id": 16, "method": "prompts/get", "params": ["name": "load_skill", "arguments": ["name": "beta"]]])
    let promptText = (((((recv()?["result"] as? [String: Any])?["messages"] as? [[String: Any]])?.first)?["content"] as? [String: Any])?["text"] as? String) ?? ""
    check(promptText.contains("Beta body"), "Expected Beta body in prompt")

    // 8. Malformed JSON & unknown method
    inPipe.fileHandleForWriting.write(Data("{not valid json\n".utf8))
    check(((recv()?["error"] as? [String: Any])?["code"] as? Int) == -32700, "Expected -32700 parse error")
    send(["jsonrpc": "2.0", "id": 17, "method": "no/such/method"])
    check(((recv()?["error"] as? [String: Any])?["code"] as? Int) == -32601, "Expected -32601 unknown method")

    try? inPipe.fileHandleForWriting.close()
    proc.waitUntilExit()
    let stderrStr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    check(proc.terminationStatus == 0, "Expected exit 0, got \(proc.terminationStatus)")
    check(stderrStr.isEmpty, "Expected empty stderr, got: \(stderrStr)")

    // 9. Corrupt skills.json fails loudly with -32603
    let badCfg = dir.appendingPathComponent("skills.json")
    try "{corrupt json".write(to: badCfg, atomically: true, encoding: .utf8)
    let (p2, in2, out2, _) = try spawnContextMcp(["GEMINI_SKILLS_CONFIG": badCfg.path])
    in2.fileHandleForWriting.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_skills\",\"arguments\":{}}}\n".utf8))
    try? in2.fileHandleForWriting.close()
    let out2Data = out2.fileHandleForReading.readDataToEndOfFile()
    p2.waitUntilExit()
    let out2Obj = (try? JSONSerialization.jsonObject(with: out2Data)) as? [String: Any]
    check(((out2Obj?["error"] as? [String: Any])?["code"] as? Int) == -32603, "Expected -32603 for corrupt skills.json")

    // 10. Single-skill directory excludes sibling skills
    let pluginSkills = dir.appendingPathComponent("plugin-skills", isDirectory: true)
    let wanted = pluginSkills.appendingPathComponent("sdk-guide", isDirectory: true)
    let unwanted = pluginSkills.appendingPathComponent("cli-only", isDirectory: true)
    try FileManager.default.createDirectory(at: wanted, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: unwanted, withIntermediateDirectories: true)
    try "---\nname: sdk-guide\ndescription: Standalone.\n---\nSDK body\n".write(to: wanted.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    try "---\nname: cli-only\ndescription: CLI.\n---\nCLI body\n".write(to: unwanted.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    let (p3, in3, out3, err3) = try spawnContextMcp(["GEMINI_SKILLS_DIRS": wanted.path])
    in3.fileHandleForWriting.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_skills\",\"arguments\":{}}}\n".utf8))
    try? in3.fileHandleForWriting.close()
    let out3Data = out3.fileHandleForReading.readDataToEndOfFile()
    let err3Str = String(decoding: err3.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p3.waitUntilExit()
    let out3Obj = (try? JSONSerialization.jsonObject(with: out3Data)) as? [String: Any]
    let out3Text = ((((out3Obj?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? "[]"
    let out3Items = (try? JSONSerialization.jsonObject(with: Data(out3Text.utf8))) as? [[String: Any]] ?? []
    check(out3Items.compactMap { $0["slug"] as? String } == ["sdk-guide"], "Expected only [sdk-guide], got \(out3Items)")
    check(err3Str.isEmpty, "Expected empty stderr for single-skill dir, got: \(err3Str)")
}

runTest("agy-gemini context-mcp hardening: arg validation, dotfiles, URI guards, size cap, config, UTF-8 isolation") {
    let dir = makeTempDir("ag_ctx_hard")
    defer { try? FileManager.default.removeItem(at: dir) }

    let agentsPath = dir.appendingPathComponent("AGENTS.md")
    try "# Rules\n".write(to: agentsPath, atomically: true, encoding: .utf8)

    let root = dir.appendingPathComponent("skills", isDirectory: true)
    let alpha = root.appendingPathComponent("alpha", isDirectory: true)
    try FileManager.default.createDirectory(at: alpha, withIntermediateDirectories: true)
    try "---\nname: Alpha\ndescription: A.\n---\nAlpha body\n".write(
        to: alpha.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8
    )
    try "Override notes\n".write(to: alpha.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    try "TOP_SECRET".write(to: alpha.appendingPathComponent(".secret"), atomically: true, encoding: .utf8)
    try Data(repeating: 0x41, count: 2 * 1024 * 1024 + 16).write(to: alpha.appendingPathComponent("huge.txt"))

    // Sibling with invalid UTF-8 SKILL.md should warn and be skipped, not fail discovery
    let broken = root.appendingPathComponent("broken-utf8", isDirectory: true)
    try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
    try Data([0xFF, 0xFE, 0x00]).write(to: broken.appendingPathComponent("SKILL.md"))

    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
    let bin = exeDir.appendingPathComponent("agy-gemini")

    func runBatch(_ envOverrides: [String: String], requests: [[String: Any]]) throws -> ([[String: Any]], String, Int32) {
        let p = Process()
        p.executableURL = bin
        p.arguments = ["context-mcp"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "GEMINI_AGENTS_PATH")
        env.removeValue(forKey: "GEMINI_SKILLS_DIRS")
        env.removeValue(forKey: "GEMINI_SKILLS_CONFIG")
        for (k, v) in envOverrides { env[k] = v }
        p.environment = env
        let inP = Pipe(), outP = Pipe(), errP = Pipe()
        p.standardInput = inP
        p.standardOutput = outP
        p.standardError = errP
        try p.run()
        for req in requests {
            var data = try JSONSerialization.data(withJSONObject: req)
            data.append(0x0A)
            inP.fileHandleForWriting.write(data)
        }
        try? inP.fileHandleForWriting.close()
        let outData = outP.fileHandleForReading.readDataToEndOfFile()
        let errData = errP.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let lines = String(decoding: outData, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        return (lines, String(decoding: errData, as: UTF8.self), p.terminationStatus)
    }

    // 1. Unknown tool & prompt args rejected with -32602; dotfiles, oversized files, URI edge cases, UTF-8 isolation
    let (resps, errStr, rc) = try runBatch(
        ["GEMINI_AGENTS_PATH": agentsPath.path, "GEMINI_SKILLS_DIRS": root.path],
        requests: [
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "get_agents_md", "arguments": ["extra": 1]]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "list_skills", "arguments": ["q": "alpha"]]],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "read_skill", "arguments": ["name": "alpha", "file": "notes.md"]]],
            ["jsonrpc": "2.0", "id": 4, "method": "prompts/get", "params": ["name": "load_skill", "arguments": ["name": "alpha", "extra": true]]],
            ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "read_skill", "arguments": ["name": "alpha", "path": ".secret"]]],
            ["jsonrpc": "2.0", "id": 6, "method": "resources/read", "params": ["uri": "skill://alpha/.secret"]],
            ["jsonrpc": "2.0", "id": 7, "method": "resources/read", "params": ["uri": "skill://alpha/../AGENTS.md"]],
            ["jsonrpc": "2.0", "id": 8, "method": "resources/read", "params": ["uri": "skill://alpha/%ZZ"]],
            ["jsonrpc": "2.0", "id": 9, "method": "resources/read", "params": ["uri": "skill://alpha/notes.md?v=1#top"]],
            ["jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": ["name": "read_skill", "arguments": ["name": "alpha", "path": "huge.txt"]]],
            ["jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": ["name": "list_skills", "arguments": [String: Any]()]],
        ]
    )
    check(rc == 0, "Expected exit 0, got \(rc)")
    let byId = Dictionary(uniqueKeysWithValues: resps.compactMap { r -> (Int, [String: Any])? in
        guard let id = r["id"] as? Int else { return nil }
        return (id, r)
    })
    for id in [1, 2, 3, 4] {
        check(((byId[id]?["error"] as? [String: Any])?["code"] as? Int) == -32602, "Expected -32602 for unknown arg id \(id)")
    }
    check(((byId[5]?["result"] as? [String: Any])?["isError"] as? Bool) == true, "Expected isError for dotfile read_skill")
    for id in [6, 7, 8] {
        check(((byId[id]?["error"] as? [String: Any])?["code"] as? Int) == -32602, "Expected -32602 for resource read id \(id)")
    }
    let queryText = ((((byId[9]?["result"] as? [String: Any])?["contents"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
    check(queryText == "Override notes\n", "Expected query/fragment-stripped notes.md content, got '\(queryText)'")
    let hugeRes = byId[10]?["result"] as? [String: Any]
    let hugeText = ((hugeRes?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
    check((hugeRes?["isError"] as? Bool) == true && hugeText.contains("maximum size"), "Expected size cap error, got: \(hugeText)")
    let listText = ((((byId[11]?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? "[]"
    let listItems = (try? JSONSerialization.jsonObject(with: Data(listText.utf8))) as? [[String: Any]] ?? []
    check(listItems.compactMap { $0["slug"] as? String } == ["alpha"], "Expected alpha despite broken sibling, got \(listItems)")
    check(errStr.contains("broken-utf8"), "Expected stderr warning for broken-utf8, got: \(errStr)")

    // 2. Valid GEMINI_SKILLS_CONFIG loads configured roots; explicit missing GEMINI_SKILLS_CONFIG fails loudly with -32603
    let validCfg = dir.appendingPathComponent("valid-skills.json")
    try JSONSerialization.data(withJSONObject: ["entries": [["path": root.path]]]).write(to: validCfg)
    let (cfgResps, _, _) = try runBatch(
        ["GEMINI_SKILLS_CONFIG": validCfg.path],
        requests: [["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "list_skills", "arguments": [String: Any]()]]]
    )
    let cfgText = ((((cfgResps.first?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? "[]"
    let cfgItems = (try? JSONSerialization.jsonObject(with: Data(cfgText.utf8))) as? [[String: Any]] ?? []
    check(cfgItems.compactMap { $0["slug"] as? String } == ["alpha"], "Expected alpha from valid GEMINI_SKILLS_CONFIG")

    let missingCfg = dir.appendingPathComponent("does-not-exist.json")
    let (missResps, _, _) = try runBatch(
        ["GEMINI_SKILLS_CONFIG": missingCfg.path],
        requests: [["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "list_skills", "arguments": [String: Any]()]]]
    )
    let missErr = missResps.first?["error"] as? [String: Any]
    check((missErr?["code"] as? Int) == -32603 && ((missErr?["message"] as? String)?.contains("Skills config not found") == true),
          "Expected -32603 'Skills config not found' for missing explicit config, got: \(String(describing: missErr))")
}

runTest("TaskCoordinator fails loudly when window is unavailable or openChat fails, but waits when busy") {
    let dir = makeTempDir("ag_open_fail")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05, maxDispatchRetries: 2),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    // 1. Window unavailable fails with window_not_found after maxDispatchRetries
    driver.hasWindow = false
    driver.openChatShouldFail = true
    let tNoWin = try coord.submitTask(chatTitle: "Review Chat", prompt: "Check").get()
    coord.tickSync()
    let s1 = coord.getTask(tNoWin.taskId)
    check(s1?.status == .queued && s1?.attempts == 1 && s1?.error == "window_not_found",
          "Expected queued/attempt=1/window_not_found, got: \(String(describing: s1))")
    coord.tickSync()
    let s2 = coord.getTask(tNoWin.taskId)
    check(s2?.status == .failed && s2?.attempts == 2 && s2?.error == "window_not_found",
          "Expected failed/attempt=2/window_not_found, got: \(String(describing: s2))")

    // 2. Window available but openChat fails -> chat_open_failed after maxDispatchRetries
    driver.hasWindow = true
    driver.openChatShouldFail = true
    let tOpenFail = try coord.submitTask(chatTitle: "Review Chat", prompt: "Check 2").get()
    coord.tickSync()
    coord.tickSync()
    let sOpen = coord.getTask(tOpenFail.taskId)
    check(sOpen?.status == .failed && sOpen?.attempts == 2 && sOpen?.error == "chat_open_failed",
          "Expected failed/attempt=2/chat_open_failed, got: \(String(describing: sOpen))")

    // 3. Busy chat waits without consuming dispatch retries
    driver.hasWindow = true
    driver.openChatShouldFail = false
    driver.snapshots["Review Chat"] = ChatSnapshot(hasWindow: true, windowTitle: "Review Chat", isBusy: true, blocks: ["Prior turn"])
    let tBusy = try coord.submitTask(chatTitle: "Review Chat", prompt: "Wait for idle").get()
    coord.tickSync()
    coord.tickSync()
    coord.tickSync()
    let sBusy = coord.getTask(tBusy.taskId)
    check(sBusy?.status == .queued && sBusy?.attempts == 0,
          "Expected busy chat to stay queued with attempts=0, got: \(String(describing: sBusy))")
}

runTest("TaskCoordinator emits needsAttention on createConversation folder_permission_required and skips redundant attachWorkspace") {
    let dir = makeTempDir("ag_create_ws")
    let ws = dir.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [DaemonEvent] = []
        func append(_ ev: DaemonEvent) { lock.withLock { items.append(ev) } }
        func contains(_ pred: (DaemonEvent) -> Bool) -> Bool { lock.withLock { items.contains(where: pred) } }
    }
    let received = EventBox()
    coord.addEventListener { received.append($0) }

    // 1. createConversation failing with folder_permission_required emits needsAttention and sets progressMessage
    let permErr = DriverError.uiActionFailed("folder_permission_required: Allow Gemini to access files in repo?")
    driver.nextCreateError = permErr
    let tPerm = try coord.submitTask(chatTitle: "Brand New Task", prompt: "Audit", mode: .task, workspace: ws.path).get()
    coord.tickSync()
    let permState = coord.getTask(tPerm.taskId)
    check(permState?.status == .failed, "Expected failed on folder_permission_required")
    check(permState?.error == permErr.code, "Expected folder_permission_required error code")
    check(permState?.progressMessage == permErr.message, "Expected progressMessage to preserve err.message")
    let sawPermAttn = received.contains {
        if case .needsAttention(let tid, let chat, let reason) = $0 {
            return tid == tPerm.taskId && chat == "Brand New Task" && reason == permErr.code
        }
        return false
    }
    check(sawPermAttn, "Expected needsAttention event for createConversation folder_permission_required")

    // 2. createConversation succeeding with workspace skips redundant attachWorkspace call
    let tOk = try coord.submitTask(chatTitle: "Fresh Repo Task", prompt: "Inspect", mode: .task, workspace: ws.path).get()
    coord.tickSync()
    check(coord.getTask(tOk.taskId)?.status == .running, "Expected running after createConversation")
    check(driver.attachedFolders.isEmpty, "Expected attachWorkspace skipped when createConversation already attached workspace")
    check(driver.submitted.count == 1, "Expected prompt submitted")
}

runTest("Security hardening: SKILL.md symlink escape, symlinked oversized AGENTS.md, CLI flag and label validation") {
    let dir = makeTempDir("ag_sec_hard")
    defer { try? FileManager.default.removeItem(at: dir) }

    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
    let bin = exeDir.appendingPathComponent("agy-gemini")

    // 1. Escaping SKILL.md symlink is skipped during discovery (cannot leak outside secret)
    let secret = dir.appendingPathComponent("secret.md")
    try "---\nname: Leaked\ndescription: Secret.\n---\nTOP_SECRET\n".write(to: secret, atomically: true, encoding: .utf8)
    let skillsRoot = dir.appendingPathComponent("skills", isDirectory: true)
    let escapedSkill = skillsRoot.appendingPathComponent("escaped", isDirectory: true)
    try FileManager.default.createDirectory(at: escapedSkill, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: escapedSkill.appendingPathComponent("SKILL.md"), withDestinationURL: secret)

    // 2. Symlinked oversized AGENTS.md is rejected by maxFileBytes check
    let hugeAgentsTarget = dir.appendingPathComponent("huge_agents.md")
    try Data(repeating: 0x41, count: 2 * 1024 * 1024 + 16).write(to: hugeAgentsTarget)
    let agentsLink = dir.appendingPathComponent("AGENTS.md")
    try FileManager.default.createSymbolicLink(at: agentsLink, withDestinationURL: hugeAgentsTarget)

    func runContextBatch(_ reqs: [[String: Any]]) throws -> ([[String: Any]], String) {
        let p = Process()
        p.executableURL = bin
        p.arguments = ["context-mcp"]
        var env = ProcessInfo.processInfo.environment
        env["GEMINI_AGENTS_PATH"] = agentsLink.path
        env["GEMINI_SKILLS_DIRS"] = skillsRoot.path
        env.removeValue(forKey: "GEMINI_SKILLS_CONFIG")
        p.environment = env
        let inP = Pipe(), outP = Pipe(), errP = Pipe()
        p.standardInput = inP; p.standardOutput = outP; p.standardError = errP
        try p.run()
        for r in reqs {
            var d = try JSONSerialization.data(withJSONObject: r)
            d.append(0x0A)
            inP.fileHandleForWriting.write(d)
        }
        try? inP.fileHandleForWriting.close()
        let out = outP.fileHandleForReading.readDataToEndOfFile()
        let err = errP.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let objs = String(decoding: out, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        return (objs, String(decoding: err, as: UTF8.self))
    }

    let (resps, errLog) = try runContextBatch([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "list_skills", "arguments": [String: Any]()]],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "get_agents_md", "arguments": [String: Any]()]],
    ])
    let byId = Dictionary(uniqueKeysWithValues: resps.compactMap { r -> (Int, [String: Any])? in
        guard let id = r["id"] as? Int else { return nil }
        return (id, r)
    })
    let listText = ((((byId[1]?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? "[]"
    check(listText == "[]", "Expected escaped SKILL.md symlink to be skipped, got: \(listText)")
    check(errLog.contains("escapes skill directory"), "Expected stderr warning for escaping SKILL.md, got: \(errLog)")
    let agentsRes = byId[2]?["result"] as? [String: Any]
    let agentsText = ((agentsRes?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
    check((agentsRes?["isError"] as? Bool) == true && agentsText.contains("maximum size"),
          "Expected symlinked oversized AGENTS.md to fail size cap, got: \(agentsText)")

    // 3. Unknown CLI flag exits 2; invalid AGY_GEMINI_LABEL exits 2
    func runCLI(_ args: [String], envOverrides: [String: String] = [:]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = bin
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        for (k, v) in envOverrides { env[k] = v }
        p.environment = env
        let outP = Pipe(), errP = Pipe()
        p.standardOutput = outP; p.standardError = errP
        try p.run()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: errP.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    let (rcFlag, errFlag) = try runCLI(["chat", "--chat", "A", "--message", "Hi", "--bogus"])
    check(rcFlag == 2 && errFlag.contains("Unknown option"), "Expected unknown flag to exit 2, got rc=\(rcFlag) err=\(errFlag)")

    let (rcLabel, errLabel) = try runCLI(["service", "status"], envOverrides: ["AGY_GEMINI_LABEL": "../evil"])
    check(rcLabel == 2 && errLabel.contains("invalid_label"), "Expected invalid label to exit 2, got rc=\(rcLabel) err=\(errLabel)")
}

print("\nSummary: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
