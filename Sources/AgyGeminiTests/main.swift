import AgyGeminiCore
import Darwin
import Foundation

// MARK: - Minimal Test Harness (zero Xcode/XCTest dependency)

private final class TestHarnessState: @unchecked Sendable {
    private let lock = NSLock()
    private var _passed = 0
    private var _failed = 0
    private var _skipped = 0

    var failed: Int { lock.withLock { _failed } }
    func recordPass() { lock.withLock { _passed += 1 } }
    func recordFail() { lock.withLock { _failed += 1 } }
    func recordSkip() { lock.withLock { _skipped += 1 } }
    func counts() -> (passed: Int, failed: Int, skipped: Int) {
        lock.withLock { (_passed, _failed, _skipped) }
    }
}

private let harness = TestHarnessState()

private let testFilter: String? = {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: "--filter"), idx + 1 < args.count {
        return args[idx + 1].lowercased()
    }
    return nil
}()

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if !condition() {
        fputs("  FAIL [\(file):\(line)] \(message)\n", stderr)
        harness.recordFail()
    }
}

private func runTest(_ name: String, _ body: () throws -> Void) {
    if let filter = testFilter, !name.lowercased().contains(filter) {
        harness.recordSkip()
        return
    }
    let before = harness.failed
    do {
        try body()
    } catch {
        fputs("  FAIL [\(name)] threw error: \(error)\n", stderr)
        harness.recordFail()
    }
    if harness.failed == before {
        print("  ok   \(name)")
        harness.recordPass()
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
    var directNewChatEnabled = false
    var preparedNewChats: [(ChatMode, String?)] = []
    var renamedChats: [(String, String)] = []
    var openChatSwitches: [String] = []

    var prefersDirectNewChat: Bool { lock.withLock { directNewChatEnabled } }

    func prepareNewConversation(pid: pid_t, mode: ChatMode, workspace: String?) -> Result<Void, DriverError> {
        lock.withLock {
            preparedNewChats.append((mode, workspace))
            if let err = nextCreateError {
                nextCreateError = nil
                return .failure(err)
            }
            activeTitle = "New chat"
            snapshots["New chat"] = ChatSnapshot(hasWindow: true, windowTitle: "New chat", isBusy: false, blocks: [])
            return .success(())
        }
    }

    func renameConversation(pid: pid_t, from currentTitle: String, to newTitle: String) -> String? {
        lock.withLock {
            renamedChats.append((currentTitle, newTitle))
            if let snap = snapshots.removeValue(forKey: currentTitle) {
                var updated = snap
                updated.windowTitle = newTitle
                snapshots[newTitle] = updated
            }
            if let idx = chats.firstIndex(where: { $0.title == currentTitle }) {
                chats[idx].title = newTitle
            } else if !chats.contains(where: { $0.title == newTitle }) {
                chats.append(ChatInfo(title: newTitle))
            }
            activeTitle = newTitle
            return newTitle
        }
    }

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
            if activeTitle != title {
                openChatSwitches.append(title)
            }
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
    return dir.standardizedFileURL.resolvingSymlinksInPath()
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

runTest("agy-gemini context-mcp default discovery supports GEMINI.md and falls back to AGENTS.md") {
    let dir = makeTempDir("ag_ctx_rules_fallback")
    defer { try? FileManager.default.removeItem(at: dir) }

    let geminiDir = dir.appendingPathComponent(".gemini", isDirectory: true)
    try FileManager.default.createDirectory(at: geminiDir, withIntermediateDirectories: true)
    let agentsFile = geminiDir.appendingPathComponent("AGENTS.md")
    let geminiFile = geminiDir.appendingPathComponent("GEMINI.md")

    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
    let bin = exeDir.appendingPathComponent("agy-gemini")

    func callGetAgentsMd() throws -> (text: String, isError: Bool) {
        let p = Process()
        p.executableURL = bin
        p.arguments = ["context-mcp"]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = dir.path
        env.removeValue(forKey: "GEMINI_AGENTS_PATH")
        env["GEMINI_SKILLS_DIRS"] = dir.path
        env.removeValue(forKey: "GEMINI_SKILLS_CONFIG")
        p.environment = env
        let inP = Pipe(), outP = Pipe(), errP = Pipe()
        p.standardInput = inP; p.standardOutput = outP; p.standardError = errP
        try p.run()
        let req: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "get_agents_md", "arguments": [String: Any]()]]
        var d = try JSONSerialization.data(withJSONObject: req)
        d.append(0x0A)
        inP.fileHandleForWriting.write(d)
        try? inP.fileHandleForWriting.close()
        let out = outP.fileHandleForReading.readDataToEndOfFile()
        _ = errP.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let obj = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any]
        let res = obj?["result"] as? [String: Any]
        let text = ((res?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
        return (text, (res?["isError"] as? Bool) == true)
    }

    // 1. Neither file present -> error mentioning both filenames
    let missingRes = try callGetAgentsMd()
    check(missingRes.isError && missingRes.text.contains("GEMINI.md") && missingRes.text.contains("AGENTS.md"),
          "Expected error mentioning GEMINI.md and AGENTS.md when neither exists, got: \(missingRes)")

    // 2. Only AGENTS.md present -> fallback loads AGENTS.md
    try "Agents fallback rules\n".write(to: agentsFile, atomically: true, encoding: .utf8)
    let fallbackRes = try callGetAgentsMd()
    check(!fallbackRes.isError && fallbackRes.text == "Agents fallback rules\n",
          "Expected AGENTS.md fallback content, got: \(fallbackRes)")

    // 3. Both GEMINI.md and AGENTS.md present -> GEMINI.md takes precedence
    try "Gemini primary rules\n".write(to: geminiFile, atomically: true, encoding: .utf8)
    let primaryRes = try callGetAgentsMd()
    check(!primaryRes.isError && primaryRes.text == "Gemini primary rules\n",
          "Expected GEMINI.md to take precedence over AGENTS.md, got: \(primaryRes)")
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

runTest("TaskCoordinator isolates shared log events when multiple chats run concurrently") {
    let dir = makeTempDir("ag_multi_log")
    let logDir = dir.appendingPathComponent("logs", isDirectory: true)
    try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.chats = [ChatInfo(title: "Chat A"), ChatInfo(title: "Chat B")]
    driver.snapshots["Chat A"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat A", isBusy: false, blocks: ["Base A"])
    driver.snapshots["Chat B"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat B", isBusy: false, blocks: ["Base B"])

    let tailer = DiagnosticLogTailer(logDirectory: logDir)
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, backgroundPollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: tailer
    )

    let tA = try coord.submitTask(chatTitle: "Chat A", prompt: "Prompt A").get()
    let tB = try coord.submitTask(chatTitle: "Chat B", prompt: "Prompt B").get()
    coord.tickSync()
    check(coord.getTask(tA.taskId)?.status == .running && coord.getTask(tB.taskId)?.status == .running, "Expected both chats running")

    // Shared log emits turnDone while Chat B has partial text and no Copy button yet
    let logFile = logDir.appendingPathComponent("diagnostic20261129-000001.log")
    try "20261129 [AppFlow] agentModeTask: succeeded\n".write(to: logFile, atomically: true, encoding: .utf8)
    driver.snapshots["Chat A"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat A", isBusy: false, hasCopyButton: true, blocks: ["Base A", "Prompt A", "Done A"])
    driver.snapshots["Chat B"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat B", isBusy: false, hasCopyButton: false, blocks: ["Base B", "Prompt B", "Partial B"])

    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()

    check(coord.getTask(tA.taskId)?.status == .completed, "Chat A should complete via hasCopyButton")
    check(coord.getTask(tB.taskId)?.status == .running, "Chat B must not prematurely complete from Chat A's shared log event")

    // Once Chat B finishes and shows Copy button, it settles and completes cleanly
    driver.snapshots["Chat B"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat B", isBusy: false, hasCopyButton: true, blocks: ["Base B", "Prompt B", "Final B"])
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()
    check(coord.getTask(tB.taskId)?.status == .completed && coord.getTask(tB.taskId)?.reply == "Final B", "Chat B should complete with Final B")
}

runTest("TaskCoordinator preserves baselineBlocks across daemon restart recovery") {
    let dir = makeTempDir("ag_restart")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.snapshots["Review Chat"] = ChatSnapshot(hasWindow: true, windowTitle: "Review Chat", isBusy: false, blocks: ["Old Q", "Old A"])

    let coord1 = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )
    let t = try coord1.submitTask(chatTitle: "Review Chat", prompt: "New Q").get()
    coord1.tickSync()
    check(coord1.getTask(t.taskId)?.status == .running, "Expected running before restart")
    check(coord1.getTask(t.taskId)?.baselineBlocks == ["Old Q", "Old A"], "Expected baselineBlocks persisted on task")

    // Simulate daemon restart with a fresh TaskCoordinator reading the same stateDir
    let coord2 = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )
    driver.snapshots["Review Chat"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Review Chat",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Old Q", "Old A", "New Q", "Fresh answer only"]
    )
    coord2.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord2.tickSync()
    let recovered = coord2.getTask(t.taskId)
    check(recovered?.status == .completed, "Expected recovered task to complete")
    check(recovered?.reply == "Fresh answer only", "Expected baseline stripped after restart, got: '\(recovered?.reply ?? "")'")
}

runTest("TranscriptDiff handles multi-byte UTF-8 clipping and multi-line prompt echoes") {
    let multiLinePrompt = "Line 1\nLine 2"
    let reply = TranscriptDiff.extractReply(
        baselineBlocks: ["Intro"],
        currentBlocks: ["Intro", "Line 1", "Line 2", "Clean output"],
        sentPrompt: multiLinePrompt
    )
    check(reply == "Clean output", "Expected multi-line prompt stripped, got: '\(reply)'")

    let emojis = String(repeating: "🚀", count: 120)
    let clipped = TranscriptDiff.clipUTF8(emojis, maxBytes: 350)
    check(clipped.contains("[Note: Reply clipped"), "Expected clipping notice")
    check(!clipped.contains("\u{FFFD}"), "Must not split multi-byte UTF-8 character")
}

runTest("CLI --help and --version flags exit 0") {
    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
    let bin = exeDir.appendingPathComponent("agy-gemini")
    for flag in ["--help", "--version"] {
        let p = Process()
        p.executableURL = bin
        p.arguments = [flag]
        let outP = Pipe()
        p.standardOutput = outP
        try p.run()
        let out = String(decoding: outP.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        check(p.terminationStatus == 0 && !out.isEmpty, "Expected \(flag) to exit 0 with output, got rc=\(p.terminationStatus)")
    }
}

runTest("TaskCoordinator direct new-chat fast path skips dummy READY turn and renames post-turn") {
    let dir = makeTempDir("ag_direct_new")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.directNewChatEnabled = true
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05, fastSettleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    let t = try coord.submitTask(chatTitle: "Perf Audit", prompt: "Analyze bottlenecks", mode: .chat).get()
    coord.tickSync()
    check(coord.getTask(t.taskId)?.status == .running, "Expected running after direct submit")
    check(driver.created.isEmpty, "Direct path must NOT call legacy createConversation")
    check(driver.preparedNewChats.count == 1 && driver.preparedNewChats[0].0 == .chat, "Expected prepareNewConversation(.chat)")
    check(driver.submitted.count == 1 && driver.submitted[0].1 == "Analyze bottlenecks", "Expected real prompt submitted directly")

    // Gemini assigns an auto-title and finishes the turn
    driver.activeTitle = "Auto Performance Summary"
    driver.snapshots["Auto Performance Summary"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Auto Performance Summary",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Analyze bottlenecks", "Here are the bottlenecks."]
    )
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()

    let done = coord.getTask(t.taskId)
    check(done?.status == .completed, "Expected completed, got \(String(describing: done?.status))")
    check(done?.reply == "Here are the bottlenecks.", "Unexpected reply: \(String(describing: done?.reply))")
    check(done?.chatTitle == "Perf Audit", "Expected post-turn rename to 'Perf Audit', got '\(done?.chatTitle ?? "")'")
    check(driver.renamedChats.count == 1 && driver.renamedChats[0] == ("Auto Performance Summary", "Perf Audit"), "Expected renameConversation called once")
}

runTest("TaskCoordinator uses fastSettleSeconds when diagnostic log confirms turnDone") {
    let dir = makeTempDir("ag_fast_settle")
    let logDir = dir.appendingPathComponent("logs", isDirectory: true)
    try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 5.0, settleSeconds: 2.0, fastSettleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: logDir)
    )
    let t = try coord.submitTask(chatTitle: "Review Chat", prompt: "Quick check").get()
    coord.tickSync()

    let logFile = logDir.appendingPathComponent("diagnostic20261130-000001.log")
    try "20261130 [AppFlow] agentModeTask: succeeded\n".write(to: logFile, atomically: true, encoding: .utf8)
    driver.snapshots["Review Chat"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Review Chat",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Prior turn", "Quick check", "Fast reply"]
    )
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.08)
    coord.tickSync()

    let done = coord.getTask(t.taskId)
    check(done?.status == .completed && done?.reply == "Fast reply", "Expected completion via fastSettleSeconds (0.05s) without waiting 2.0s")
}

runTest("TaskCoordinator avoids switching chats during multi-chat polling and restores prior focus") {
    let dir = makeTempDir("ag_focus_stability")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.chats = [
        ChatInfo(title: "Main Chat"),
        ChatInfo(title: "Chat A"),
        ChatInfo(title: "Chat B"),
    ]
    driver.activeTitle = "Main Chat"
    driver.snapshots["Main Chat"] = ChatSnapshot(hasWindow: true, windowTitle: "Main Chat", isBusy: false, blocks: ["User reading"])
    driver.snapshots["Chat A"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat A", isBusy: false, blocks: ["Base A"])
    driver.snapshots["Chat B"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat B", isBusy: false, blocks: ["Base B"])

    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, backgroundPollInterval: 5.0, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    let tA = try coord.submitTask(chatTitle: "Chat A", prompt: "Prompt A").get()
    let tB = try coord.submitTask(chatTitle: "Chat B", prompt: "Prompt B").get()
    coord.tickSync()

    check(coord.getTask(tA.taskId)?.status == .running && coord.getTask(tB.taskId)?.status == .running, "Expected both tasks running")
    check(driver.activeTitle == "Main Chat", "Expected focus restored to 'Main Chat' after dispatch, got '\(driver.activeTitle)'")

    // Both chats show .inProgress in sidebar -> polling must not switch chats at all
    driver.openChatSwitches.removeAll()
    driver.chats = [
        ChatInfo(title: "Main Chat"),
        ChatInfo(title: "Chat A", badge: .inProgress),
        ChatInfo(title: "Chat B", badge: .inProgress),
    ]
    coord.tickSync()
    coord.tickSync()
    coord.tickSync()
    check(driver.openChatSwitches.isEmpty, "Expected zero chat switches while badges are .inProgress, got \(driver.openChatSwitches)")
    check(driver.activeTitle == "Main Chat", "Expected focus to remain on 'Main Chat'")

    // Chat B enters .needsAttention via sidebar badge -> still zero chat switches
    driver.chats = [
        ChatInfo(title: "Main Chat"),
        ChatInfo(title: "Chat A", badge: .inProgress),
        ChatInfo(title: "Chat B", badge: .needsAttention),
    ]
    coord.tickSync()
    check(coord.getTask(tB.taskId)?.status == .needsAttention, "Expected Chat B needsAttention from sidebar badge")
    check(driver.openChatSwitches.isEmpty, "Expected zero chat switches for sidebar needsAttention, got \(driver.openChatSwitches)")
    check(driver.activeTitle == "Main Chat", "Expected focus to remain on 'Main Chat'")

    // Chat A becomes .ready -> peeks, settles, completes, and restores focus to 'Main Chat'
    driver.chats = [
        ChatInfo(title: "Main Chat"),
        ChatInfo(title: "Chat A", badge: .ready),
        ChatInfo(title: "Chat B", badge: .needsAttention),
    ]
    driver.snapshots["Chat A"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Chat A",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Base A", "Prompt A", "Done A"]
    )
    coord.tickSync()
    check(driver.activeTitle == "Main Chat", "Expected focus restored to 'Main Chat' after settle peek")
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()
    check(coord.getTask(tA.taskId)?.status == .completed && coord.getTask(tA.taskId)?.reply == "Done A", "Expected Chat A completed")
    check(driver.activeTitle == "Main Chat", "Expected focus restored to 'Main Chat' after completion")

    // readChatTranscript also restores prior active chat
    let readRes = coord.readChatTranscript(chatTitle: "Chat A")
    check((try? readRes.get().contains("Done A")) == true, "Expected transcript content")
    check(driver.activeTitle == "Main Chat", "Expected focus restored to 'Main Chat' after readChatTranscript")
}

runTest("TaskCoordinator throttles badge-less background chat peeks until turnDone") {
    let dir = makeTempDir("ag_bg_throttle")
    let logDir = dir.appendingPathComponent("logs", isDirectory: true)
    try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.chats = [ChatInfo(title: "Main Chat"), ChatInfo(title: "Chat A"), ChatInfo(title: "Chat B")]
    driver.activeTitle = "Main Chat"
    driver.snapshots["Main Chat"] = ChatSnapshot(hasWindow: true, windowTitle: "Main Chat", isBusy: false, blocks: ["Home"])
    driver.snapshots["Chat A"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat A", isBusy: false, blocks: ["Base A"])
    driver.snapshots["Chat B"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat B", isBusy: false, blocks: ["Base B"])

    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, backgroundPollInterval: 5.0, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: logDir)
    )

    let tA = try coord.submitTask(chatTitle: "Chat A", prompt: "Q A", mode: .chat).get()
    let tB = try coord.submitTask(chatTitle: "Chat B", prompt: "Q B", mode: .chat).get()
    coord.tickSync()
    check(driver.activeTitle == "Main Chat", "Expected focus restored after dispatch")

    driver.openChatSwitches.removeAll()
    coord.tickSync()
    coord.tickSync()
    check(driver.openChatSwitches.isEmpty, "Expected zero background switches before turnDone/backgroundPollInterval, got \(driver.openChatSwitches)")

    // Normal Chat mode logs removeStreamingConversation() when Chat A finishes
    let logFile = logDir.appendingPathComponent("diagnostic20261130-000002.log")
    try "20261130 [AppFlow] removeStreamingConversation()\n".write(to: logFile, atomically: true, encoding: .utf8)
    driver.snapshots["Chat A"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat A", isBusy: false, hasCopyButton: true, blocks: ["Base A", "Q A", "Reply A"])
    driver.snapshots["Chat B"] = ChatSnapshot(hasWindow: true, windowTitle: "Chat B", isBusy: true, hasCopyButton: false, blocks: ["Base B", "Q B"])

    coord.tickSync()
    check(driver.activeTitle == "Main Chat", "Expected focus restored after turnDone peek")
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()
    check(coord.getTask(tA.taskId)?.status == .completed && coord.getTask(tA.taskId)?.reply == "Reply A", "Expected Chat A completed")
    check(coord.getTask(tB.taskId)?.status == .running, "Expected Chat B still running")
    check(driver.activeTitle == "Main Chat", "Expected focus restored to 'Main Chat'")
}

runTest("TaskCoordinator serializes concurrent direct new-chat creation until auto-title appears") {
    let dir = makeTempDir("ag_concurrent_new")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.directNewChatEnabled = true
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, backgroundPollInterval: 5.0, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    let t1 = try coord.submitTask(chatTitle: "Audit 1", prompt: "First audit", mode: .chat).get()
    let t2 = try coord.submitTask(chatTitle: "Audit 2", prompt: "Second audit", mode: .chat).get()

    // Tick 1: only Audit 1 opens 'New chat'; Audit 2 waits so it does not clobber Audit 1's window
    coord.tickSync()
    check(coord.getTask(t1.taskId)?.status == .running, "Expected Audit 1 running")
    check(coord.getTask(t2.taskId)?.status == .queued, "Expected Audit 2 queued while Audit 1 awaits auto-title")
    check(driver.preparedNewChats.count == 1, "Expected only 1 prepareNewConversation call so far")
    check(driver.activeTitle == "New chat", "Expected window to remain on 'New chat' until auto-title arrives")

    // Gemini assigns an auto-title to Audit 1
    driver.activeTitle = "Auto Audit 1"
    driver.chats.append(ChatInfo(title: "Auto Audit 1", badge: .inProgress))
    driver.snapshots["Auto Audit 1"] = ChatSnapshot(hasWindow: true, windowTitle: "Auto Audit 1", isBusy: true, blocks: ["First audit"])

    // Tick 2: Audit 1 records its auto-title and Audit 2 now dispatches cleanly in parallel
    coord.tickSync()
    check(coord.getTask(t1.taskId)?.chatTitle == "Auto Audit 1", "Expected Audit 1 to adopt auto-title")
    check(coord.getTask(t2.taskId)?.status == .running, "Expected Audit 2 now running in parallel")
    check(driver.preparedNewChats.count == 2, "Expected 2 prepareNewConversation calls total")
}

runTest("TaskCoordinator direct new chat does not hijack or rename an existing chat") {
    let dir = makeTempDir("ag_no_hijack")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.directNewChatEnabled = true
    driver.chats = [ChatInfo(title: "Work Notes")]
    driver.activeTitle = "Work Notes"
    driver.snapshots["Work Notes"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Work Notes",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Existing Q", "Existing A"]
    )

    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, backgroundPollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    let tNew = try coord.submitTask(chatTitle: "Perf Audit", prompt: "Analyze bottlenecks", mode: .chat).get()
    let tExisting = try coord.submitTask(chatTitle: "Work Notes", prompt: "Summarize notes", mode: .chat).get()

    // Tick 1: Perf Audit opens 'New chat'; Work Notes must stay queued until Perf Audit gets its auto-title.
    coord.tickSync()
    check(coord.getTask(tNew.taskId)?.status == .running, "Expected Perf Audit running")
    check(coord.getTask(tExisting.taskId)?.status == .queued, "Expected Work Notes deferred while Perf Audit awaits auto-title")
    check(driver.activeTitle == "New chat", "Expected window to stay on 'New chat', got '\(driver.activeTitle)'")

    // Simulate user clicking 'Work Notes' while Perf Audit is still unnamed -> must NOT hijack or rename Work Notes.
    driver.activeTitle = "Work Notes"
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()
    check(coord.getTask(tNew.taskId)?.status == .running, "Perf Audit must not complete using Work Notes transcript")
    check(coord.getTask(tNew.taskId)?.chatTitle == "Perf Audit", "Perf Audit must not adopt pre-existing 'Work Notes' title")
    check(driver.renamedChats.isEmpty, "Must never rename pre-existing 'Work Notes'")

    // Once Gemini assigns the real auto-title to Perf Audit, Perf Audit adopts it and Work Notes dispatches cleanly.
    driver.activeTitle = "Auto Bottlenecks"
    driver.chats.append(ChatInfo(title: "Auto Bottlenecks"))
    driver.snapshots["Auto Bottlenecks"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Auto Bottlenecks",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Analyze bottlenecks", "Bottleneck report"]
    )
    coord.tickSync()
    check(coord.getTask(tExisting.taskId)?.status == .running, "Expected Work Notes dispatched once Perf Audit adopted auto-title")

    // Now Work Notes receives its own reply after dispatch.
    driver.snapshots["Work Notes"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Work Notes",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Existing Q", "Existing A", "Summarize notes", "Summary done"]
    )
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()

    let doneNew = coord.getTask(tNew.taskId)
    let doneExisting = coord.getTask(tExisting.taskId)
    check(doneNew?.status == .completed && doneNew?.reply == "Bottleneck report" && doneNew?.chatTitle == "Perf Audit",
          "Expected Perf Audit completed with its own reply and title, got \(String(describing: doneNew))")
    check(doneExisting?.status == .completed && doneExisting?.reply == "Summary done" && doneExisting?.chatTitle == "Work Notes",
          "Expected Work Notes completed with its own reply and title, got \(String(describing: doneExisting))")
    check(driver.renamedChats.count == 1 && driver.renamedChats[0] == ("Auto Bottlenecks", "Perf Audit"),
          "Expected only Auto Bottlenecks renamed to Perf Audit, got \(driver.renamedChats)")
}

runTest("TaskCoordinator reconciles direct new chat after uncertainAfterPress") {
    let dir = makeTempDir("ag_direct_uncertain")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.directNewChatEnabled = true
    driver.nextSubmit = .uncertainAfterPress

    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05, uncertainDispatchTimeout: 5.0),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    let t = try coord.submitTask(chatTitle: "Uncertain New", prompt: "Verify recovery", mode: .chat).get()
    coord.tickSync()
    check(coord.getTask(t.taskId)?.status == .dispatching, "Expected dispatching after uncertainAfterPress")

    // Prompt appears on the open 'New chat' window (before rename, 'Uncertain New' does not exist in sidebar).
    driver.openChatSwitches.removeAll()
    driver.snapshots["New chat"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "New chat",
        isBusy: true,
        blocks: ["Verify recovery"]
    )
    coord.tickSync()
    check(coord.getTask(t.taskId)?.status == .running, "Expected direct new chat reconciled to .running")
    check(driver.openChatSwitches.isEmpty, "Reconciling direct new chat must not call openChat on non-existent desired title")

    // Auto-title and reply arrive -> completes and renames to 'Uncertain New'.
    driver.activeTitle = "Auto Recovery"
    driver.chats.append(ChatInfo(title: "Auto Recovery"))
    driver.snapshots["Auto Recovery"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Auto Recovery",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Verify recovery", "Recovered reply"]
    )
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()

    let done = coord.getTask(t.taskId)
    check(done?.status == .completed && done?.reply == "Recovered reply" && done?.chatTitle == "Uncertain New",
          "Expected reconciled direct new chat to complete and rename, got \(String(describing: done))")
}

runTest("TaskCoordinator direct new chat waits for auto-title on fast reply and prevents duplicate chats") {
    let dir = makeTempDir("ag_fast_reply_dup")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.directNewChatEnabled = true
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(
            stateDir: dir,
            pollInterval: 0.05,
            backgroundPollInterval: 0.05,
            settleSeconds: 0.05,
            autoTitleWaitTimeout: 1.0
        ),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    let t1 = try coord.submitTask(chatTitle: "Perf Audit", prompt: "First turn", mode: .chat).get()
    coord.tickSync()

    // Fast reply finishes while window is STILL 'New chat' -> must wait for auto-title instead of completing unrenamed.
    driver.snapshots["New chat"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "New chat",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["First turn", "Fast answer"]
    )
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()
    check(coord.getTask(t1.taskId)?.status == .running, "Expected fast reply on 'New chat' to wait for auto-title before completing")

    // Auto-title arrives while still busy; submit a second task for the SAME desiredChatTitle 'Perf Audit'.
    driver.activeTitle = "Auto Summary"
    driver.chats.append(ChatInfo(title: "Auto Summary"))
    driver.snapshots["Auto Summary"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Auto Summary",
        isBusy: true,
        blocks: ["First turn"]
    )
    coord.tickSync()
    check(coord.getTask(t1.taskId)?.chatTitle == "Auto Summary", "Expected t1 to adopt auto-title")

    let t2 = try coord.submitTask(chatTitle: "Perf Audit", prompt: "Follow-up turn", mode: .chat).get()
    coord.tickSync()
    check(coord.getTask(t2.taskId)?.status == .queued, "Second task for same desiredChatTitle must stay queued while t1 is running")
    check(driver.preparedNewChats.count == 1, "Must not create duplicate new chat for same desiredChatTitle")

    // t1 finishes and renames 'Auto Summary' -> 'Perf Audit'; t2 then dispatches into the existing 'Perf Audit'.
    driver.snapshots["Auto Summary"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Auto Summary",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["First turn", "Fast answer"]
    )
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()

    check(coord.getTask(t1.taskId)?.status == .completed && coord.getTask(t1.taskId)?.chatTitle == "Perf Audit",
          "Expected t1 completed and renamed to Perf Audit")
    check(coord.getTask(t2.taskId)?.status == .running, "Expected t2 to dispatch into renamed Perf Audit")
    check(driver.preparedNewChats.count == 1, "t2 must reuse renamed Perf Audit without another prepareNewConversation")
}

runTest("TaskCoordinator recovers direct new chat awaitingAutoTitle across daemon restart") {
    let dir = makeTempDir("ag_direct_restart")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.directNewChatEnabled = true
    let coord1 = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )
    let t = try coord1.submitTask(chatTitle: "Restart Audit", prompt: "Check persistence", mode: .chat).get()
    coord1.tickSync()
    check(coord1.getTask(t.taskId)?.status == .running, "Expected running before restart")

    // Simulate daemon restart after Gemini already auto-titled the window.
    driver.activeTitle = "Auto Persistence"
    driver.chats.append(ChatInfo(title: "Auto Persistence"))
    driver.snapshots["Auto Persistence"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Auto Persistence",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Check persistence", "Persisted answer"]
    )
    let coord2 = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )
    coord2.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord2.tickSync()

    let recovered = coord2.getTask(t.taskId)
    check(recovered?.status == .completed && recovered?.reply == "Persisted answer" && recovered?.chatTitle == "Restart Audit",
          "Expected recovered direct new chat to adopt auto-title, complete, and rename, got \(String(describing: recovered))")
}

runTest("TaskCoordinator.stop prevents post-stop settle and debounced ticks") {
    let dir = makeTempDir("ag_stop_guard")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(
            stateDir: dir,
            pollInterval: 10.0,
            settleSeconds: 0.08,
            tickDebounceInterval: 0.05
        ),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )
    let t = try coord.submitTask(chatTitle: "Review Chat", prompt: "Hello").get()
    coord.start()
    Thread.sleep(forTimeInterval: 0.05)

    // Trigger settle window and a debounced tick, then immediately stop.
    driver.snapshots["Review Chat"] = ChatSnapshot(
        hasWindow: true,
        windowTitle: "Review Chat",
        isBusy: false,
        hasCopyButton: true,
        blocks: ["Prior turn", "Hello", "Reply"]
    )
    coord.tickSync()
    coord.scheduleTick()
    coord.stop()

    // Sleep past both debounce (0.05s) and settle (0.08s) windows; stopped coordinator must not complete the task.
    Thread.sleep(forTimeInterval: 0.16)
    check(coord.getTask(t.taskId)?.status == .running,
          "Stopped coordinator must not execute post-stop settle/debounced ticks, got \(String(describing: coord.getTask(t.taskId)?.status))")
}

runTest("TaskCoordinator follows Gemini two-stage title transition on direct new chats") {
    let dir = makeTempDir("ag_two_stage_title")
    defer { try? FileManager.default.removeItem(at: dir) }

    let driver = FakeGeminiDriver()
    driver.directNewChatEnabled = true
    let coord = TaskCoordinator(
        config: TaskCoordinator.Config(stateDir: dir, pollInterval: 0.05, settleSeconds: 0.05),
        driver: driver,
        logTailer: DiagnosticLogTailer(logDirectory: dir)
    )

    let prompt = "Read Package.swift in the attached workspace and list the executable target names in one sentence."
    let t = try coord.submitTask(chatTitle: "Smoke Test", prompt: prompt, mode: .task).get()
    coord.tickSync()
    check(coord.getTask(t.taskId)?.status == .running, "Expected running after direct submit")

    // Stage 1: Gemini sets temporary truncated-prompt title while still generating.
    let tempTitle = "Read Package.swift in the attached workspace and list the ex…"
    driver.activeTitle = tempTitle
    driver.chats.append(ChatInfo(title: tempTitle, badge: .inProgress))
    driver.snapshots[tempTitle] = ChatSnapshot(
        hasWindow: true,
        windowTitle: tempTitle,
        isBusy: true,
        blocks: [prompt]
    )
    coord.tickSync()
    check(coord.getTask(t.taskId)?.chatTitle == tempTitle, "Expected temporary truncated title adopted")

    // Stage 2: Gemini replaces temporary title with LLM-generated title and finishes the turn.
    let generatedTitle = "Executable Target Identification"
    driver.chats.removeAll { $0.title == tempTitle }
    driver.chats.append(ChatInfo(title: generatedTitle))
    driver.activeTitle = generatedTitle
    driver.snapshots.removeValue(forKey: tempTitle)
    driver.snapshots[generatedTitle] = ChatSnapshot(
        hasWindow: true,
        windowTitle: generatedTitle,
        isBusy: false,
        hasCopyButton: true,
        blocks: [prompt, "The executable targets are AgyGeminiDaemon, agy-gemini, and agy-gemini-tests."]
    )
    coord.tickSync()
    Thread.sleep(forTimeInterval: 0.07)
    coord.tickSync()

    let done = coord.getTask(t.taskId)
    check(done?.status == .completed, "Expected completed after two-stage title transition, got \(String(describing: done?.status))")
    check(done?.chatTitle == "Smoke Test", "Expected final rename to 'Smoke Test', got '\(done?.chatTitle ?? "")'")
    check(done?.reply == "The executable targets are AgyGeminiDaemon, agy-gemini, and agy-gemini-tests.",
          "Unexpected reply: '\(done?.reply ?? "")'")
    check(driver.renamedChats.count == 1 && driver.renamedChats[0] == (generatedTitle, "Smoke Test"),
          "Expected rename from generatedTitle to Smoke Test, got \(driver.renamedChats)")
}

runTest("GeminiAXObserver handles off-main-thread start, stop, and deallocation safely") {
    let group = DispatchGroup()
    for _ in 0..<25 {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let obs = GeminiAXObserver()
            obs.start(pid: getpid()) {}
            obs.stop()
            group.leave()
        }
    }
    group.wait()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    check(true, "Completed off-main-thread observer lifecycle without crash")
}

let totals = harness.counts()
let skipNote = totals.skipped > 0 ? ", \(totals.skipped) skipped" : ""
print("\nSummary: \(totals.passed) passed, \(totals.failed) failed\(skipNote)")
exit(totals.failed == 0 ? 0 : 1)
