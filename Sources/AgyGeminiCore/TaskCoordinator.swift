import CryptoKit
import Foundation

/// Serial coordinator managing Gemini.app tasks, live progress telemetry, and crash-safe state.
public final class TaskCoordinator: @unchecked Sendable {
    public struct Config: Sendable {
        public var stateDir: URL
        public var pollInterval: TimeInterval
        public var settleSeconds: TimeInterval
        public var taskTimeout: TimeInterval
        public var uncertainDispatchTimeout: TimeInterval
        public var maxDispatchRetries: Int

        public init(
            stateDir: URL = AppConstants.defaultStateDir(),
            pollInterval: TimeInterval = 1.5,
            settleSeconds: TimeInterval = 2.0,
            taskTimeout: TimeInterval = 900.0,
            uncertainDispatchTimeout: TimeInterval = 90.0,
            maxDispatchRetries: Int = 3
        ) {
            self.stateDir = stateDir
            self.pollInterval = pollInterval
            self.settleSeconds = settleSeconds
            self.taskTimeout = taskTimeout
            self.uncertainDispatchTimeout = uncertainDispatchTimeout
            self.maxDispatchRetries = maxDispatchRetries
        }
    }

    private struct EphemeralState {
        var baselineBlocks: [String] = []
        var sawDone: Bool = false
        var lastCandidate: String?
        var stableSince: Date?
    }

    private final class Waiter: @unchecked Sendable {
        let taskId: String
        let semaphore = DispatchSemaphore(value: 0)
        let onProgress: (@Sendable (String) -> Void)?
        private let lock = NSLock()
        private var finished = false

        init(taskId: String, onProgress: (@Sendable (String) -> Void)?) {
            self.taskId = taskId
            self.onProgress = onProgress
        }

        func signalDone() {
            lock.lock()
            let shouldSignal = !finished
            finished = true
            lock.unlock()
            if shouldSignal {
                semaphore.signal()
            }
        }
    }

    public let config: Config
    public let driver: any GeminiDriving
    public let logTailer: DiagnosticLogTailer

    private let workQueue = DispatchQueue(label: "local.agy-gemini.coordinator")
    private let stateLock = NSLock()
    private var tasks: [String: TaskRecord] = [:]
    private var ephemeral: [String: EphemeralState] = [:]
    private var waiters: [UUID: Waiter] = [:]
    private var lastError: String?
    private var timer: DispatchSourceTimer?
    private var eventListeners: [UUID: @Sendable (DaemonEvent) -> Void] = [:]

    private let tasksDir: URL
    private let idemDir: URL

    public init(
        config: Config = Config(),
        driver: any GeminiDriving = MacOSGeminiDriver(),
        logTailer: DiagnosticLogTailer = DiagnosticLogTailer()
    ) {
        self.config = config
        self.driver = driver
        self.logTailer = logTailer
        self.tasksDir = config.stateDir.appendingPathComponent("tasks", isDirectory: true)
        self.idemDir = config.stateDir.appendingPathComponent("idem", isDirectory: true)
        setupDirectories()
        loadPersistedTasks()
    }

    // MARK: - Lifecycle

    public func start() {
        logTailer.snapshot()
        logTailer.startWatching(queue: workQueue) { [weak self] in
            self?.tickLocked()
        }
        let t = DispatchSource.makeTimerSource(queue: workQueue)
        t.schedule(deadline: .now(), repeating: config.pollInterval)
        t.setEventHandler { [weak self] in
            self?.tickLocked()
        }
        stateLock.lock()
        timer = t
        stateLock.unlock()
        t.resume()
    }

    public func stop() {
        stateLock.lock()
        let activeTimer = timer
        timer = nil
        let activeWaiters = Array(waiters.values)
        waiters.removeAll()
        stateLock.unlock()
        activeTimer?.cancel()
        logTailer.stopWatching()
        for w in activeWaiters {
            w.signalDone()
        }
    }

    /// Wake the coordinator immediately (e.g. from AXObserver or new submission).
    public func scheduleTick() {
        workQueue.async { [weak self] in
            self?.tickLocked()
        }
    }

    /// Synchronous single scan cycle (useful for deterministic unit tests).
    public func tickSync() {
        workQueue.sync {
            self.tickLocked()
        }
    }

    @discardableResult
    public func addEventListener(_ listener: @escaping @Sendable (DaemonEvent) -> Void) -> UUID {
        let id = UUID()
        stateLock.lock()
        eventListeners[id] = listener
        stateLock.unlock()
        return id
    }

    public func removeEventListener(_ id: UUID) {
        stateLock.lock()
        eventListeners.removeValue(forKey: id)
        stateLock.unlock()
    }

    // MARK: - API Operations

    public func currentStatus() -> DaemonStatus {
        let axTrusted = driver.isAccessibilityTrusted()
        let locked = driver.isScreenLocked()
        let running = driver.geminiPID() != nil
        stateLock.lock()
        let all = Array(tasks.values).sorted { $0.createdAt < $1.createdAt }
        let err = lastError
        stateLock.unlock()

        let active = all.filter { $0.status.isActive }.map(ActiveTaskSummary.init)
        let attention = all.filter { $0.status == .needsAttention }.map(ActiveTaskSummary.init)
        return DaemonStatus(
            ok: true,
            version: AppConstants.version,
            daemonPid: getpid(),
            axTrusted: axTrusted,
            screenLocked: locked,
            geminiRunning: running,
            activeTasks: active,
            needsAttention: attention,
            lastError: err
        )
    }

    public func listChats() -> Result<ChatListSnapshot, DriverError> {
        guard driver.isAccessibilityTrusted() else { return .failure(.accessibilityNotTrusted) }
        guard !driver.isScreenLocked() else { return .failure(.screenLocked) }
        guard let pid = driver.geminiPID() else { return .failure(.geminiNotRunning) }

        var snapshot = workQueue.sync {
            driver.listChats(pid: pid)
        }
        stateLock.lock()
        let activeByChat = Dictionary(
            tasks.values.filter { $0.status.isActive }.map { ($0.chatTitle, $0.taskId) },
            uniquingKeysWith: { first, _ in first }
        )
        stateLock.unlock()
        snapshot.chats = snapshot.chats.map { info in
            var copy = info
            copy.activeTaskId = activeByChat[info.title]
            return copy
        }
        return .success(snapshot)
    }

    public func readChatTranscript(chatTitle: String) -> Result<String, DriverError> {
        guard driver.isAccessibilityTrusted() else { return .failure(.accessibilityNotTrusted) }
        guard !driver.isScreenLocked() else { return .failure(.screenLocked) }
        guard let pid = driver.geminiPID() else { return .failure(.geminiNotRunning) }
        return workQueue.sync {
            guard driver.openChat(pid: pid, title: chatTitle) else {
                return .failure(.chatNotFound(chatTitle))
            }
            let snap = driver.snapshotChat(pid: pid)
            let cleaned = snap.blocks.filter { !TranscriptDiff.isChrome($0) }
            return .success(cleaned.joined(separator: "\n"))
        }
    }

    public func focusChat(_ chatTitle: String?) -> Bool {
        guard let pid = driver.geminiPID() else { return false }
        return workQueue.sync {
            driver.focusGemini(pid: pid, chatTitle: chatTitle)
        }
    }

    public func listFolders() -> Result<[String], DriverError> {
        guard driver.isAccessibilityTrusted() else { return .failure(.accessibilityNotTrusted) }
        guard !driver.isScreenLocked() else { return .failure(.screenLocked) }
        guard let pid = driver.geminiPID() else { return .failure(.geminiNotRunning) }
        return .success(workQueue.sync { driver.listBookmarkedFolders(pid: pid) })
    }

    public func dumpAX() -> Result<String, DriverError> {
        guard driver.isAccessibilityTrusted() else { return .failure(.accessibilityNotTrusted) }
        guard let pid = driver.geminiPID() else { return .failure(.geminiNotRunning) }
        return .success(workQueue.sync { driver.dumpAccessibilityTree(pid: pid, maxDepth: 8) })
    }

    public func submitTask(
        chatTitle: String,
        prompt: String,
        mode: ChatMode = .task,
        workspace: String? = nil,
        files: [String]? = nil,
        createIfMissing: Bool = true,
        idempotencyKey: String? = nil
    ) -> Result<TaskRecord, DriverError> {
        let trimmedChat = chatTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChat.isEmpty else { return .failure(.uiActionFailed("empty_chat_title")) }
        guard !trimmedPrompt.isEmpty else { return .failure(.uiActionFailed("empty_prompt")) }

        var resolvedWorkspace: String?
        if let ws = workspace?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty {
            let expanded = (ws as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(.workspaceNotFound(url.path))
            }
            resolvedWorkspace = url.path
        }

        var resolvedFiles: [String]?
        if let rawFiles = files, !rawFiles.isEmpty {
            var checked: [String] = []
            for raw in rawFiles {
                let expanded = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
                let url = URL(fileURLWithPath: expanded).standardizedFileURL
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                    return .failure(.fileNotFound(url.path))
                }
                checked.append(url.path)
            }
            resolvedFiles = checked
        }

        stateLock.lock()
        if let key = idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let idemFile = idemPath(chat: trimmedChat, key: key)
            if let data = try? Data(contentsOf: idemFile),
               let obj = try? JSONDecoder().decode([String: String].self, from: data),
               let existingId = obj["taskId"],
               var existing = tasks[existingId] {
                stateLock.unlock()
                existing.idempotentReplay = true
                return .success(existing)
            }
        }

        let record = TaskRecord(
            taskId: AppConstants.makeTaskID(),
            chatTitle: trimmedChat,
            mode: mode,
            workspace: resolvedWorkspace,
            files: resolvedFiles,
            createIfMissing: createIfMissing,
            prompt: prompt,
            status: .queued
        )
        tasks[record.taskId] = record
        persistTaskLocked(record)
        if let key = idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let idemFile = idemPath(chat: trimmedChat, key: key)
            writeAtomicJSON(["taskId": record.taskId, "chatTitle": trimmedChat], to: idemFile)
        }
        let isRunning = timer != nil
        stateLock.unlock()

        if isRunning {
            scheduleTick()
        }
        return .success(record)
    }

    public func getTask(_ taskId: String) -> TaskRecord? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return tasks[taskId]
    }

    public func listAllTasks() -> [TaskRecord] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return tasks.values.sorted { $0.createdAt < $1.createdAt }
    }

    /// Block caller until `taskId` finishes, enters `needs_attention`, or `timeoutSeconds` elapses.
    /// Streams live `progressMessage` updates through `onProgress`.
    public func waitForTask(
        _ taskId: String,
        timeoutSeconds: Double,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) -> TaskRecord? {
        guard let initial = getTask(taskId) else { return nil }
        if initial.status.isTerminal || initial.status == .needsAttention {
            return initial
        }

        let waiterId = UUID()
        let waiter = Waiter(taskId: taskId, onProgress: onProgress)
        stateLock.lock()
        // Re-check under lock to eliminate missed wakeup
        if let cur = tasks[taskId], cur.status.isTerminal || cur.status == .needsAttention {
            stateLock.unlock()
            return cur
        }
        waiters[waiterId] = waiter
        stateLock.unlock()

        defer {
            stateLock.lock()
            waiters.removeValue(forKey: waiterId)
            stateLock.unlock()
        }

        let timeout = DispatchTime.now() + max(0.05, timeoutSeconds)
        _ = waiter.semaphore.wait(timeout: timeout)
        return getTask(taskId)
    }

    // MARK: - Core Tick (Runs Exclusively on workQueue)

    private func tickLocked() {
        let axTrusted = driver.isAccessibilityTrusted()
        let locked = driver.isScreenLocked()
        let pid = driver.geminiPID()

        let logEvents = logTailer.pollEvents()
        applyLogEvents(logEvents)

        guard axTrusted, !locked, let pid else {
            return
        }

        reconcileDispatching(pid: pid)
        pollRunningTasks(pid: pid)
        dispatchQueuedTasks(pid: pid)
        pruneOldTasks()
    }

    private func applyLogEvents(_ events: [GeminiLogEvent]) {
        guard !events.isEmpty else { return }
        var progressBroadcasts: [(String, String, String)] = []

        stateLock.lock()
        let runningIds = tasks.values.filter { $0.status == .running }.map(\.taskId)
        for tid in runningIds {
            guard var task = tasks[tid] else { continue }
            var eph = ephemeral[tid] ?? EphemeralState()
            var newMsg: String?
            for ev in events {
                switch ev {
                case .turnStarted:
                    newMsg = "Gemini started processing"
                case .planReceived:
                    newMsg = "Gemini received task plan"
                case .toolExecuting(let tool):
                    newMsg = "Executing tool: \(tool)"
                case .streaming:
                    newMsg = "Streaming response"
                case .turnDone:
                    eph.sawDone = true
                    newMsg = "Turn finished; capturing reply"
                }
            }
            ephemeral[tid] = eph
            if let newMsg, newMsg != task.progressMessage {
                task.progressMessage = newMsg
                task.updatedAt = AppConstants.nowISO()
                tasks[tid] = task
                persistTaskLocked(task)
                progressBroadcasts.append((tid, task.chatTitle, newMsg))
            }
        }
        let currentWaiters = Array(waiters.values)
        stateLock.unlock()

        for (tid, chat, msg) in progressBroadcasts {
            emit(.progress(taskId: tid, chatTitle: chat, message: msg))
            for w in currentWaiters where w.taskId == tid {
                w.onProgress?(msg)
            }
        }
    }

    private func reconcileDispatching(pid: pid_t) {
        stateLock.lock()
        let dispatching = tasks.values.filter { $0.status == .dispatching }
        stateLock.unlock()

        let now = Date()
        for task in dispatching {
            stateLock.lock()
            let baseline = ephemeral[task.taskId]?.baselineBlocks ?? []
            stateLock.unlock()

            if driver.openChat(pid: pid, title: task.chatTitle) {
                let snap = driver.snapshotChat(pid: pid)
                if TranscriptDiff.promptAppearedAfterBaseline(
                    baselineBlocks: baseline,
                    currentBlocks: snap.blocks,
                    sentPrompt: task.prompt
                ) {
                    updateTask(task.taskId) { t in
                        guard t.status == .dispatching else { return }
                        t.status = .running
                        t.progressMessage = "Confirmed prompt in Gemini.app"
                    }
                    continue
                }
            }

            if let dispISO = task.dispatchedAt,
               let dispDate = parseISO(dispISO),
               now.timeIntervalSince(dispDate) >= config.uncertainDispatchTimeout {
                let updated = updateTask(task.taskId) { t in
                    guard t.status == .dispatching else { return }
                    t.status = .uncertain
                    t.error = "dispatch_unconfirmed_timeout"
                    t.completedAt = AppConstants.nowISO()
                }
                if let updated {
                    notifyTerminal(updated)
                }
            }
        }
    }

    private func pollRunningTasks(pid: pid_t) {
        stateLock.lock()
        let active = tasks.values.filter { $0.status == .running || $0.status == .needsAttention }
        stateLock.unlock()
        guard !active.isEmpty else { return }

        let chatList = driver.listChats(pid: pid)
        let badgesByTitle = Dictionary(chatList.chats.map { ($0.title, $0.badge) }, uniquingKeysWith: { a, _ in a })
        let now = Date()

        for task in active {
            let tid = task.taskId
            let startedISO = task.dispatchedAt ?? task.createdAt
            if let started = parseISO(startedISO), now.timeIntervalSince(started) > config.taskTimeout {
                let timed = updateTask(tid) { t in
                    guard t.status == .running || t.status == .needsAttention else { return }
                    t.status = .timedOut
                    t.error = "task_timeout"
                    t.completedAt = AppConstants.nowISO()
                }
                if let timed { notifyTerminal(timed) }
                continue
            }

            let badge = badgesByTitle[task.chatTitle] ?? nil
            guard driver.openChat(pid: pid, title: task.chatTitle) else { continue }
            let snap = driver.snapshotChat(pid: pid)
            guard snap.windowTitle == task.chatTitle else { continue }

            if let card = snap.confirmationCard {
                transitionToNeedsAttention(tid: tid, reason: card)
                continue
            }
            if badge == .needsAttention {
                transitionToNeedsAttention(tid: tid, reason: "sidebar_needs_attention")
                continue
            }

            if task.status == .needsAttention {
                // Badge cleared AND confirmed window title AND no confirmation card
                updateTask(tid) { t in
                    guard t.status == .needsAttention else { return }
                    t.status = .running
                    t.attentionReason = nil
                    t.progressMessage = "Resumed after user confirmation"
                }
                stateLock.lock()
                ephemeral[tid]?.stableSince = nil
                ephemeral[tid]?.lastCandidate = nil
                stateLock.unlock()
            }

            stateLock.lock()
            var eph = ephemeral[tid] ?? EphemeralState()
            stateLock.unlock()

            let candidate = TranscriptDiff.extractReply(
                baselineBlocks: eph.baselineBlocks,
                currentBlocks: snap.blocks,
                sentPrompt: task.prompt
            )

            var shouldComplete = false
            if !snap.isBusy && !candidate.isEmpty && (eph.sawDone || snap.hasCopyButton) {
                if eph.lastCandidate == candidate {
                    if let since = eph.stableSince {
                        if now.timeIntervalSince(since) >= config.settleSeconds {
                            shouldComplete = true
                        }
                    } else {
                        eph.stableSince = now
                    }
                } else {
                    eph.lastCandidate = candidate
                    eph.stableSince = now
                }
            } else {
                eph.stableSince = nil
            }

            stateLock.lock()
            ephemeral[tid] = eph
            stateLock.unlock()

            if shouldComplete {
                let completed = updateTask(tid) { t in
                    guard t.status == .running || t.status == .needsAttention else { return }
                    t.status = .completed
                    t.reply = candidate
                    t.attentionReason = nil
                    t.progressMessage = "Completed"
                    t.completedAt = AppConstants.nowISO()
                }
                if let completed {
                    notifyTerminal(completed)
                }
            }
        }
    }

    private func dispatchQueuedTasks(pid: pid_t) {
        stateLock.lock()
        let all = Array(tasks.values).sorted { $0.createdAt < $1.createdAt }
        var busyChats = Set(all.filter { $0.status == .dispatching || $0.status == .running || $0.status == .needsAttention }.map(\.chatTitle))
        let queued = all.filter { $0.status == .queued }
        stateLock.unlock()
        guard !queued.isEmpty else { return }

        let chatList = driver.listChats(pid: pid)
        let existingChats = Set(chatList.chats.map(\.title))

        func failOrRetryPreDispatch(tid: String, reason: String, message: String) {
            let updated = updateTask(tid) { t in
                guard t.status == .queued else { return }
                t.attempts += 1
                t.error = reason
                t.progressMessage = message
                if t.attempts >= config.maxDispatchRetries {
                    t.status = .failed
                    t.completedAt = AppConstants.nowISO()
                }
            }
            if let updated, updated.status == .failed {
                notifyTerminal(updated)
            }
        }

        for task in queued {
            let tid = task.taskId
            var targetChat = task.chatTitle
            if busyChats.contains(targetChat) { continue }

            // Create chat on demand if it doesn't exist yet
            var workspaceAttached = false
            if !existingChats.contains(targetChat) {
                guard task.createIfMissing else {
                    let failed = updateTask(tid) { t in
                        t.status = .failed
                        t.error = "chat_not_found"
                        t.completedAt = AppConstants.nowISO()
                    }
                    if let failed { notifyTerminal(failed) }
                    continue
                }
                switch driver.createConversation(
                    pid: pid,
                    title: targetChat,
                    mode: task.mode,
                    workspace: task.workspace,
                    timeout: 35.0
                ) {
                case .success(let actualTitle):
                    targetChat = actualTitle
                    workspaceAttached = (task.mode == .task && task.workspace != nil)
                    updateTask(tid) { t in
                        t.chatTitle = actualTitle
                    }
                case .failure(let err):
                    if err.code.hasPrefix("folder_permission_required") {
                        emit(.needsAttention(taskId: tid, chatTitle: targetChat, reason: err.code))
                    }
                    let failed = updateTask(tid) { t in
                        t.status = .failed
                        t.error = err.code
                        t.progressMessage = err.message
                        t.completedAt = AppConstants.nowISO()
                    }
                    if let failed { notifyTerminal(failed) }
                    continue
                }
            }

            guard driver.openChat(pid: pid, title: targetChat) else {
                if !chatList.hasWindow {
                    failOrRetryPreDispatch(tid: tid, reason: "window_not_found", message: DriverError.windowNotFound.message)
                } else {
                    failOrRetryPreDispatch(
                        tid: tid,
                        reason: "chat_open_failed",
                        message: "Failed to open Gemini.app conversation '\(targetChat)'."
                    )
                }
                continue
            }
            let preSnap = driver.snapshotChat(pid: pid)
            if !preSnap.hasWindow {
                failOrRetryPreDispatch(tid: tid, reason: "window_not_found", message: DriverError.windowNotFound.message)
                continue
            }
            if preSnap.isBusy || preSnap.confirmationCard != nil {
                continue
            }
            if preSnap.windowTitle != targetChat {
                failOrRetryPreDispatch(
                    tid: tid,
                    reason: "chat_open_failed",
                    message: "Gemini.app window title did not match '\(targetChat)'."
                )
                continue
            }

            // Attach requested workspace folder before submitting (skip if createConversation already attached it)
            if !workspaceAttached, let ws = task.workspace {
                if case .failure(let err) = driver.attachWorkspace(pid: pid, path: ws) {
                    if err.code.hasPrefix("folder_permission_required") {
                        emit(.needsAttention(taskId: tid, chatTitle: targetChat, reason: err.code))
                    }
                    let failed = updateTask(tid) { t in
                        t.status = .failed
                        t.error = err.code
                        t.progressMessage = err.message
                        t.completedAt = AppConstants.nowISO()
                    }
                    if let failed { notifyTerminal(failed) }
                    continue
                }
            }

            // Attach requested files via LaunchServices before submitting
            if let files = task.files, !files.isEmpty {
                if case .failure(let err) = driver.attachFiles(pid: pid, paths: files, timeout: 15.0) {
                    let failed = updateTask(tid) { t in
                        t.status = .failed
                        t.error = err.code
                        t.progressMessage = err.message
                        t.completedAt = AppConstants.nowISO()
                    }
                    if let failed { notifyTerminal(failed) }
                    continue
                }
            }

            // Persist status=.dispatching BEFORE pressing Send so crashes never double-send
            updateTask(tid) { t in
                guard t.status == .queued else { return }
                t.status = .dispatching
                t.attempts += 1
                t.dispatchedAt = AppConstants.nowISO()
            }
            stateLock.lock()
            ephemeral[tid] = EphemeralState(baselineBlocks: preSnap.blocks)
            stateLock.unlock()

            logTailer.snapshot()
            let submitRes = driver.submitPrompt(pid: pid, prompt: task.prompt)
            switch submitRes {
            case .submitted:
                updateTask(tid) { t in
                    guard t.status == .dispatching else { return }
                    t.status = .running
                    t.progressMessage = "Submitted to Gemini.app"
                }
                busyChats.insert(targetChat)
            case .preSubmitFailure(let reason):
                let updated = updateTask(tid) { t in
                    guard t.status == .dispatching else { return }
                    if t.attempts >= config.maxDispatchRetries {
                        t.status = .failed
                        t.error = reason
                        t.completedAt = AppConstants.nowISO()
                    } else {
                        t.status = .queued
                        t.error = reason
                    }
                }
                if let updated, updated.status == .failed {
                    notifyTerminal(updated)
                }
            case .uncertainAfterPress:
                // Stay in .dispatching with zero auto-repress
                busyChats.insert(targetChat)
            }
        }
    }

    // MARK: - Transitions & Notifications

    private func transitionToNeedsAttention(tid: String, reason: String) {
        var didTransition = false
        var chatTitle = ""
        updateTask(tid) { t in
            guard t.status != .needsAttention else { return }
            t.status = .needsAttention
            t.attentionReason = reason
            t.progressMessage = "Waiting for user confirmation in Gemini.app (\(reason))"
            didTransition = true
            chatTitle = t.chatTitle
        }
        guard didTransition else { return }
        emit(.needsAttention(taskId: tid, chatTitle: chatTitle, reason: reason))
        emit(.statusChanged(currentStatus()))
        signalWaiters(for: tid)
    }

    private func notifyTerminal(_ task: TaskRecord) {
        stateLock.lock()
        ephemeral.removeValue(forKey: task.taskId)
        stateLock.unlock()
        emit(.completed(task: task))
        emit(.statusChanged(currentStatus()))
        signalWaiters(for: task.taskId)
    }

    @discardableResult
    private func updateTask(_ taskId: String, mutate: (inout TaskRecord) -> Void) -> TaskRecord? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard var t = tasks[taskId] else { return nil }
        mutate(&t)
        t.updatedAt = AppConstants.nowISO()
        tasks[taskId] = t
        persistTaskLocked(t)
        return t
    }

    private func signalWaiters(for taskId: String) {
        stateLock.lock()
        let matching = waiters.values.filter { $0.taskId == taskId }
        stateLock.unlock()
        for w in matching {
            w.signalDone()
        }
    }

    private func emit(_ event: DaemonEvent) {
        stateLock.lock()
        let listeners = Array(eventListeners.values)
        stateLock.unlock()
        for listener in listeners {
            listener(event)
        }
    }

    // MARK: - Persistence

    private func setupDirectories() {
        let fm = FileManager.default
        for dir in [config.stateDir, tasksDir, idemDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    private func loadPersistedTasks() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: tasksDir, includingPropertiesForKeys: nil) else {
            return
        }
        let decoder = JSONDecoder()
        for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasPrefix(".") {
            guard let data = try? Data(contentsOf: file),
                  let rec = try? decoder.decode(TaskRecord.self, from: data) else {
                continue
            }
            tasks[rec.taskId] = rec
        }
    }

    private func persistTaskLocked(_ task: TaskRecord) {
        let dest = tasksDir.appendingPathComponent("\(task.taskId).json")
        writeAtomicJSON(task, to: dest)
    }

    private func writeAtomicJSON<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    private func idemPath(chat: String, key: String) -> URL {
        let digest = SHA256.hash(data: Data("\(chat)|\(key)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return idemDir.appendingPathComponent("\(hex).json")
    }

    private func pruneOldTasks() {
        stateLock.lock()
        let terminal = tasks.values.filter { $0.status.isTerminal }.sorted { $0.createdAt < $1.createdAt }
        guard terminal.count > AppConstants.maxRetainedTasks else {
            stateLock.unlock()
            return
        }
        let toRemove = terminal.prefix(terminal.count - AppConstants.maxRetainedTasks)
        for rec in toRemove {
            tasks.removeValue(forKey: rec.taskId)
            try? FileManager.default.removeItem(at: tasksDir.appendingPathComponent("\(rec.taskId).json"))
        }
        stateLock.unlock()
    }

    private func parseISO(_ iso: String) -> Date? {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    }
}
