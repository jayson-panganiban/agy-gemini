import CryptoKit
import Foundation

/// Serial coordinator managing Gemini.app tasks, live progress telemetry, and crash-safe state.
public final class TaskCoordinator: @unchecked Sendable {
    public struct Config: Sendable {
        public var stateDir: URL
        public var pollInterval: TimeInterval
        public var backgroundPollInterval: TimeInterval
        public var settleSeconds: TimeInterval
        public var fastSettleSeconds: TimeInterval
        public var tickDebounceInterval: TimeInterval
        public var autoTitleWaitTimeout: TimeInterval
        public var taskTimeout: TimeInterval
        public var uncertainDispatchTimeout: TimeInterval
        public var maxDispatchRetries: Int

        public init(
            stateDir: URL = AppConstants.defaultStateDir(),
            pollInterval: TimeInterval = 1.5,
            backgroundPollInterval: TimeInterval? = nil,
            settleSeconds: TimeInterval = 2.0,
            fastSettleSeconds: TimeInterval = 0.5,
            tickDebounceInterval: TimeInterval = 0.2,
            autoTitleWaitTimeout: TimeInterval = 5.0,
            taskTimeout: TimeInterval = 900.0,
            uncertainDispatchTimeout: TimeInterval = 90.0,
            maxDispatchRetries: Int = 3
        ) {
            self.stateDir = stateDir
            self.pollInterval = pollInterval
            self.backgroundPollInterval = backgroundPollInterval ?? (pollInterval * 4.0)
            self.settleSeconds = settleSeconds
            self.fastSettleSeconds = fastSettleSeconds
            self.tickDebounceInterval = tickDebounceInterval
            self.autoTitleWaitTimeout = autoTitleWaitTimeout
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
        var sawInProgressBadge: Bool = false
        var lastCheckedBadge: ChatBadge?
        var lastBackgroundCheckAt: Date?
        var awaitingAutoTitle: Bool = false
        var preExistingTitles: Set<String> = []
        var autoTitleWaitSince: Date?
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
    private var nextSequence: UInt64 = 0
    private var taskSequence: [String: UInt64] = [:]
    private var ephemeral: [String: EphemeralState] = [:]
    private var waiters: [UUID: Waiter] = [:]
    private var lastError: String?
    private var timer: DispatchSourceTimer?
    private var pendingDebouncedTick: DispatchWorkItem?
    private var pendingSettleTick: DispatchWorkItem?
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
        let debounced = pendingDebouncedTick
        pendingDebouncedTick = nil
        let settle = pendingSettleTick
        pendingSettleTick = nil
        let activeWaiters = Array(waiters.values)
        waiters.removeAll()
        stateLock.unlock()
        activeTimer?.cancel()
        debounced?.cancel()
        settle?.cancel()
        logTailer.stopWatching()
        for w in activeWaiters {
            w.signalDone()
        }
    }

    /// Wake the coordinator (debounced by default so AXObserver layout bursts don't flood AX IPC).
    public func scheduleTick(immediate: Bool = false) {
        if immediate || config.tickDebounceInterval <= 0 {
            stateLock.lock()
            guard timer != nil else {
                stateLock.unlock()
                return
            }
            let prev = pendingDebouncedTick
            pendingDebouncedTick = nil
            stateLock.unlock()
            prev?.cancel()
            workQueue.async { [weak self] in
                guard let self else { return }
                let active = self.stateLock.withLock { self.timer != nil }
                guard active else { return }
                self.tickLocked()
            }
            return
        }

        stateLock.lock()
        guard timer != nil else {
            stateLock.unlock()
            return
        }
        if pendingDebouncedTick != nil {
            stateLock.unlock()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.pendingDebouncedTick = nil
            let active = (self.timer != nil)
            self.stateLock.unlock()
            guard active else { return }
            self.tickLocked()
        }
        pendingDebouncedTick = item
        stateLock.unlock()
        workQueue.asyncAfter(deadline: .now() + config.tickDebounceInterval, execute: item)
    }

    private func scheduleSettleCheck(after delay: TimeInterval) {
        stateLock.lock()
        guard timer != nil else {
            stateLock.unlock()
            return
        }
        let prev = pendingSettleTick
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.pendingSettleTick = nil
            let active = (self.timer != nil)
            self.stateLock.unlock()
            guard active else { return }
            self.tickLocked()
        }
        pendingSettleTick = item
        stateLock.unlock()
        prev?.cancel()
        workQueue.asyncAfter(deadline: .now() + max(0.05, delay), execute: item)
    }

    private func compareTasksLocked(_ a: TaskRecord, _ b: TaskRecord) -> Bool {
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        let sa = taskSequence[a.taskId] ?? UInt64.max
        let sb = taskSequence[b.taskId] ?? UInt64.max
        if sa != sb { return sa < sb }
        return a.taskId < b.taskId
    }

    private func orderedTasksLocked() -> [TaskRecord] {
        tasks.values.sorted(by: compareTasksLocked)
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
        let all = orderedTasksLocked()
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
            let previousTitle = driver.activeChatTitle(pid: pid)
            guard driver.openChat(pid: pid, title: chatTitle) else {
                return .failure(.chatNotFound(chatTitle))
            }
            let snap = driver.snapshotChat(pid: pid)
            if let prev = previousTitle,
               !prev.isEmpty,
               !GeminiAXSelectors.newChatTitles.contains(prev),
               prev != chatTitle {
                _ = driver.openChat(pid: pid, title: prev)
            }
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
            let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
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
                let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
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
        nextSequence &+= 1
        taskSequence[record.taskId] = nextSequence
        persistTaskLocked(record)
        if let key = idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let idemFile = idemPath(chat: trimmedChat, key: key)
            writeAtomicJSON(["taskId": record.taskId, "chatTitle": trimmedChat], to: idemFile)
        }
        let isRunning = timer != nil
        stateLock.unlock()

        if isRunning {
            scheduleTick(immediate: true)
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
        return orderedTasksLocked()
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
        let sawLogTurnDone = logEvents.contains(.turnDone)
        applyLogEvents(logEvents)

        guard axTrusted, !locked, let pid else {
            return
        }

        let initialActiveTitle = driver.activeChatTitle(pid: pid)
        var didSwitchChat = false
        var renamedTitles: [String: String] = [:]

        reconcileDispatching(pid: pid, didSwitchChat: &didSwitchChat)
        pollRunningTasks(
            pid: pid,
            sawLogTurnDone: sawLogTurnDone,
            didSwitchChat: &didSwitchChat,
            renamedTitles: &renamedTitles
        )
        dispatchQueuedTasks(pid: pid, didSwitchChat: &didSwitchChat)

        if didSwitchChat,
           let initialActiveTitle,
           !initialActiveTitle.isEmpty,
           !GeminiAXSelectors.newChatTitles.contains(initialActiveTitle),
           !hasUnnamedDirectNewChat() {
            let restoreTitle = renamedTitles[initialActiveTitle] ?? initialActiveTitle
            if driver.activeChatTitle(pid: pid) != restoreTitle {
                _ = driver.openChat(pid: pid, title: restoreTitle)
            }
        }

        pruneOldTasks()
    }

    private func hasUnnamedDirectNewChat() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return tasks.values.contains { task in
            guard task.status == .dispatching || task.status == .running || task.status == .needsAttention,
                  task.desiredChatTitle != nil else {
                return false
            }
            return ephemeral[task.taskId]?.awaitingAutoTitle == true
        }
    }

    private func applyLogEvents(_ events: [GeminiLogEvent]) {
        guard !events.isEmpty else { return }
        var progressBroadcasts: [(String, String, String)] = []

        stateLock.lock()
        let runningIds = tasks.values.filter { $0.status == .running }.map(\.taskId)
        // Gemini.app emits a single shared diagnostic log without conversation IDs.
        // Only attribute log-level turnDone/progress when a single task is running
        // so concurrent chats cannot cross-contaminate completion state; multi-chat
        // tasks still complete cleanly via per-chat AX snapshot + settle window.
        if runningIds.count == 1, let tid = runningIds.first, var task = tasks[tid] {
            var eph = ephemeral[tid] ?? EphemeralState(baselineBlocks: task.baselineBlocks ?? [])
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

    private func reconcileDispatching(pid: pid_t, didSwitchChat: inout Bool) {
        stateLock.lock()
        let dispatching = orderedTasksLocked().filter { $0.status == .dispatching }
        stateLock.unlock()

        let now = Date()
        for task in dispatching {
            stateLock.lock()
            var eph = ephemeral[task.taskId] ?? EphemeralState(
                baselineBlocks: task.baselineBlocks ?? [],
                awaitingAutoTitle: task.desiredChatTitle != nil && task.chatTitle == task.desiredChatTitle
            )
            stateLock.unlock()

            let isDirectAwaiting = (task.desiredChatTitle != nil) && eph.awaitingAutoTitle
            if isDirectAwaiting {
                let snap = driver.snapshotChat(pid: pid)
                if snap.hasWindow {
                    let winTitle = snap.windowTitle ?? ""
                    let isNewTitle = GeminiAXSelectors.newChatTitles.contains(winTitle)
                    let isPlausibleTitle = isNewTitle || !eph.preExistingTitles.contains(winTitle)
                    if isPlausibleTitle,
                       TranscriptDiff.promptAppearedAfterBaseline(
                           baselineBlocks: eph.baselineBlocks,
                           currentBlocks: snap.blocks,
                           sentPrompt: task.prompt
                       ) {
                        var adoptedTitle: String?
                        if !winTitle.isEmpty && !isNewTitle {
                            eph.awaitingAutoTitle = false
                            adoptedTitle = winTitle
                        }
                        stateLock.lock()
                        ephemeral[task.taskId] = eph
                        stateLock.unlock()
                        updateTask(task.taskId) { t in
                            guard t.status == .dispatching else { return }
                            if let adoptedTitle { t.chatTitle = adoptedTitle }
                            t.status = .running
                            t.progressMessage = "Confirmed prompt in Gemini.app"
                        }
                        continue
                    }
                }
            } else {
                let wasOpen = (driver.activeChatTitle(pid: pid) == task.chatTitle)
                if driver.openChat(pid: pid, title: task.chatTitle) {
                    if !wasOpen { didSwitchChat = true }
                    let snap = driver.snapshotChat(pid: pid)
                    if TranscriptDiff.promptAppearedAfterBaseline(
                        baselineBlocks: eph.baselineBlocks,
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

    private func pollRunningTasks(
        pid: pid_t,
        sawLogTurnDone: Bool,
        didSwitchChat: inout Bool,
        renamedTitles: inout [String: String]
    ) {
        stateLock.lock()
        let activeOrdered = orderedTasksLocked().filter { $0.status == .running || $0.status == .needsAttention }
        let awaitingIds = Set(activeOrdered.compactMap { task -> String? in
            guard task.desiredChatTitle != nil else { return nil }
            return ephemeral[task.taskId]?.awaitingAutoTitle == true ? task.taskId : nil
        })
        stateLock.unlock()
        guard !activeOrdered.isEmpty else { return }

        var currentWindowTitle = driver.activeChatTitle(pid: pid)
        let badgesByTitle = driver.sidebarBadges(pid: pid)
        let now = Date()
        var nextSettleDelay: TimeInterval?
        var hasUnnamedDirect = hasUnnamedDirectNewChat()

        // Inspect any task awaiting auto-title first, then whichever task is already open,
        // preserving deterministic FIFO order on ties.
        let active = activeOrdered.sorted { a, b in
            let aAwait = awaitingIds.contains(a.taskId)
            let bAwait = awaitingIds.contains(b.taskId)
            if aAwait != bAwait { return aAwait }
            let aOpen = (currentWindowTitle == a.chatTitle)
            let bOpen = (currentWindowTitle == b.chatTitle)
            if aOpen != bOpen { return aOpen }
            return false
        }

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

            stateLock.lock()
            var eph = ephemeral[tid] ?? EphemeralState(baselineBlocks: task.baselineBlocks ?? [])
            stateLock.unlock()

            let isAwaitingAutoTitle = (task.desiredChatTitle != nil) && (
                eph.awaitingAutoTitle
                    || (task.chatTitle == task.desiredChatTitle && GeminiAXSelectors.newChatTitles.contains(currentWindowTitle ?? ""))
            )
            // Gemini.app uses a two-stage title for new chats: first a truncated-prompt title,
            // then an LLM-generated auto-title. If our previously adopted title disappeared from
            // the sidebar and the active window holds a brand-new title, follow the rename.
            let isRelocatingAutoTitle: Bool = {
                guard !isAwaitingAutoTitle,
                      task.desiredChatTitle != nil,
                      currentWindowTitle != task.chatTitle,
                      badgesByTitle.index(forKey: task.chatTitle) == nil,
                      let cur = currentWindowTitle,
                      !cur.isEmpty,
                      !GeminiAXSelectors.newChatTitles.contains(cur),
                      !eph.preExistingTitles.contains(cur) else {
                    return false
                }
                return true
            }()
            let isCurrentlyOpen = isAwaitingAutoTitle || isRelocatingAutoTitle || (currentWindowTitle == task.chatTitle)
            let requiredSettle = eph.sawDone ? min(config.settleSeconds, config.fastSettleSeconds) : config.settleSeconds

            if !isCurrentlyOpen {
                if hasUnnamedDirect {
                    // Do not switch Gemini.app away from an unnamed 'New chat' window while it awaits its auto-title.
                    continue
                }
                let bgBadge = badgesByTitle[task.chatTitle] ?? nil
                if bgBadge == .inProgress {
                    eph.sawInProgressBadge = true
                    eph.lastCheckedBadge = .inProgress
                    eph.stableSince = nil
                    eph.lastBackgroundCheckAt = now
                    stateLock.lock()
                    ephemeral[tid] = eph
                    stateLock.unlock()
                    if task.status == .needsAttention {
                        updateTask(tid) { t in
                            guard t.status == .needsAttention else { return }
                            t.status = .running
                            t.attentionReason = nil
                            t.progressMessage = "Resumed after user confirmation"
                        }
                    }
                    continue
                }
                if bgBadge == .needsAttention {
                    eph.lastCheckedBadge = .needsAttention
                    eph.stableSince = nil
                    stateLock.lock()
                    ephemeral[tid] = eph
                    stateLock.unlock()
                    transitionToNeedsAttention(tid: tid, reason: "sidebar_needs_attention")
                    continue
                }

                let readyCooldown = min(config.backgroundPollInterval, max(config.pollInterval, 1.5))
                let badgeTransitionedToReady = (bgBadge == .ready && eph.lastCheckedBadge != .ready)
                let readyRecheckDue = (bgBadge == .ready && now.timeIntervalSince(eph.lastBackgroundCheckAt ?? .distantPast) >= readyCooldown)
                let inProgressCleared = (bgBadge == nil && eph.sawInProgressBadge)
                let attentionCleared = (bgBadge == nil && task.status == .needsAttention)
                var settleElapsed = false
                if let since = eph.stableSince {
                    let elapsed = now.timeIntervalSince(since)
                    if elapsed >= requiredSettle {
                        settleElapsed = true
                    } else {
                        let rem = requiredSettle - elapsed
                        nextSettleDelay = nextSettleDelay.map { min($0, rem) } ?? rem
                    }
                }
                let fallbackOrigin = eph.lastBackgroundCheckAt ?? parseISO(startedISO) ?? .distantPast
                let fallbackDue = (bgBadge == nil && now.timeIntervalSince(fallbackOrigin) >= config.backgroundPollInterval)

                let shouldPeek = badgeTransitionedToReady
                    || readyRecheckDue
                    || inProgressCleared
                    || attentionCleared
                    || settleElapsed
                    || sawLogTurnDone
                    || fallbackDue
                if !shouldPeek {
                    continue
                }

                eph.lastBackgroundCheckAt = now
                eph.lastCheckedBadge = bgBadge
                if bgBadge == nil {
                    eph.sawInProgressBadge = false
                }
                stateLock.lock()
                ephemeral[tid] = eph
                stateLock.unlock()

                guard driver.openChat(pid: pid, title: task.chatTitle) else { continue }
                didSwitchChat = true
                currentWindowTitle = task.chatTitle
            }

            let snap = driver.snapshotChat(pid: pid)
            if isAwaitingAutoTitle || isRelocatingAutoTitle {
                guard snap.hasWindow else { continue }
                let winTitle = snap.windowTitle ?? ""
                if !winTitle.isEmpty,
                   !GeminiAXSelectors.newChatTitles.contains(winTitle) {
                    if eph.preExistingTitles.contains(winTitle) {
                        // Never hijack an unrelated pre-existing chat if the window switched away from 'New chat'.
                        continue
                    }
                    if (eph.preExistingTitles.isEmpty || isRelocatingAutoTitle) && !TranscriptDiff.promptAppearedAfterBaseline(
                        baselineBlocks: eph.baselineBlocks,
                        currentBlocks: snap.blocks,
                        sentPrompt: task.prompt
                    ) {
                        continue
                    }
                    eph.awaitingAutoTitle = false
                    eph.autoTitleWaitSince = nil
                    stateLock.lock()
                    ephemeral[tid] = eph
                    stateLock.unlock()
                    hasUnnamedDirect = hasUnnamedDirectNewChat()
                    currentWindowTitle = winTitle
                    if winTitle != task.chatTitle {
                        updateTask(tid) { t in
                            t.chatTitle = winTitle
                        }
                    }
                } else if isRelocatingAutoTitle {
                    continue
                }
            } else {
                guard snap.windowTitle == task.chatTitle else { continue }
            }

            let activeWindowTitle = snap.windowTitle ?? task.chatTitle
            let badge = badgesByTitle[activeWindowTitle] ?? badgesByTitle[task.chatTitle] ?? nil
            if badge == .inProgress {
                eph.sawInProgressBadge = true
            }
            eph.lastCheckedBadge = badge

            if let card = snap.confirmationCard {
                stateLock.lock()
                ephemeral[tid] = eph
                stateLock.unlock()
                transitionToNeedsAttention(tid: tid, reason: card)
                continue
            }
            if badge == .needsAttention {
                stateLock.lock()
                ephemeral[tid] = eph
                stateLock.unlock()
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
                eph.stableSince = nil
                eph.lastCandidate = nil
            }

            let candidate = TranscriptDiff.extractReply(
                baselineBlocks: eph.baselineBlocks,
                currentBlocks: snap.blocks,
                sentPrompt: task.prompt
            )

            var shouldComplete = false
            if !snap.isBusy && !candidate.isEmpty && (eph.sawDone || snap.hasCopyButton) {
                if eph.lastCandidate == candidate {
                    if let since = eph.stableSince {
                        let elapsed = now.timeIntervalSince(since)
                        if elapsed >= requiredSettle {
                            shouldComplete = true
                        } else {
                            let rem = requiredSettle - elapsed
                            nextSettleDelay = nextSettleDelay.map { min($0, rem) } ?? rem
                        }
                    } else {
                        eph.stableSince = now
                        nextSettleDelay = nextSettleDelay.map { min($0, requiredSettle) } ?? requiredSettle
                    }
                } else {
                    eph.lastCandidate = candidate
                    eph.stableSince = now
                    nextSettleDelay = nextSettleDelay.map { min($0, requiredSettle) } ?? requiredSettle
                }
            } else {
                eph.stableSince = nil
            }

            stateLock.lock()
            ephemeral[tid] = eph
            stateLock.unlock()

            if shouldComplete {
                var finalTitle: String?
                if let desired = task.desiredChatTitle {
                    let currentTitle = snap.windowTitle ?? task.chatTitle
                    if GeminiAXSelectors.newChatTitles.contains(currentTitle) {
                        let waitOrigin = eph.autoTitleWaitSince ?? now
                        if eph.autoTitleWaitSince == nil {
                            eph.autoTitleWaitSince = waitOrigin
                        }
                        let waited = now.timeIntervalSince(waitOrigin)
                        if waited < config.autoTitleWaitTimeout {
                            let rem = min(config.pollInterval, config.autoTitleWaitTimeout - waited)
                            nextSettleDelay = nextSettleDelay.map { min($0, rem) } ?? rem
                            stateLock.lock()
                            ephemeral[tid] = eph
                            stateLock.unlock()
                            continue
                        }
                        if !currentTitle.isEmpty {
                            finalTitle = currentTitle
                        }
                    } else if currentTitle != desired {
                        finalTitle = driver.renameConversation(pid: pid, from: currentTitle, to: desired) ?? currentTitle
                        if let finalTitle, finalTitle != currentTitle {
                            renamedTitles[currentTitle] = finalTitle
                            currentWindowTitle = finalTitle
                        }
                    } else {
                        finalTitle = desired
                    }
                }
                let completed = updateTask(tid) { t in
                    guard t.status == .running || t.status == .needsAttention else { return }
                    if let finalTitle { t.chatTitle = finalTitle }
                    t.desiredChatTitle = nil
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

        if let delay = nextSettleDelay {
            scheduleSettleCheck(after: delay)
        }
    }

    private func dispatchQueuedTasks(pid: pid_t, didSwitchChat: inout Bool) {
        stateLock.lock()
        let all = orderedTasksLocked()
        var busyChats = Set<String>()
        for t in all where t.status == .dispatching || t.status == .running || t.status == .needsAttention {
            busyChats.insert(t.chatTitle)
            if let desired = t.desiredChatTitle {
                busyChats.insert(desired)
            }
        }
        let queued = all.filter { $0.status == .queued }
        stateLock.unlock()
        guard !queued.isEmpty else { return }

        let chatList = driver.listChats(pid: pid)
        let existingChats = Set(chatList.chats.map(\.title))
        var hasPendingUnnamedDirectNewChat = hasUnnamedDirectNewChat()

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
            if hasPendingUnnamedDirectNewChat {
                // Do not switch Gemini.app away from an unnamed 'New chat' window while it awaits its auto-title.
                break
            }
            let tid = task.taskId
            var targetChat = task.chatTitle
            if busyChats.contains(targetChat) { continue }

            // Create chat on demand if it doesn't exist yet
            var workspaceAttached = false
            var isDirectNewChat = false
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
                if driver.prefersDirectNewChat {
                    // Wait until any in-flight direct new chat receives its auto-title so two
                    // concurrent new chats never clobber each other's 'New chat' window.
                    if hasPendingUnnamedDirectNewChat { continue }
                    // Fast path: open a fresh New Chat composer, set mode + workspace, and
                    // submit the user's real prompt directly (skipping the dummy READY turn).
                    switch driver.prepareNewConversation(pid: pid, mode: task.mode, workspace: task.workspace) {
                    case .success:
                        isDirectNewChat = true
                        didSwitchChat = true
                        workspaceAttached = (task.mode == .task && task.workspace != nil)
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
                } else {
                    switch driver.createConversation(
                        pid: pid,
                        title: targetChat,
                        mode: task.mode,
                        workspace: task.workspace,
                        timeout: 35.0
                    ) {
                    case .success(let actualTitle):
                        targetChat = actualTitle
                        didSwitchChat = true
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
            }

            if !isDirectNewChat {
                let wasOpen = (driver.activeChatTitle(pid: pid) == targetChat)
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
                if !wasOpen { didSwitchChat = true }
            }
            let preSnap = driver.snapshotChat(pid: pid)
            if !preSnap.hasWindow {
                failOrRetryPreDispatch(tid: tid, reason: "window_not_found", message: DriverError.windowNotFound.message)
                continue
            }
            if preSnap.isBusy || preSnap.confirmationCard != nil {
                continue
            }
            if !isDirectNewChat && preSnap.windowTitle != targetChat {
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

            // Persist status=.dispatching and baselineBlocks BEFORE pressing Send
            // so daemon crashes/restarts never double-send or lose reply diff context.
            updateTask(tid) { t in
                guard t.status == .queued else { return }
                t.status = .dispatching
                t.attempts += 1
                t.dispatchedAt = AppConstants.nowISO()
                t.baselineBlocks = preSnap.blocks
                if isDirectNewChat {
                    t.desiredChatTitle = targetChat
                }
            }
            stateLock.lock()
            ephemeral[tid] = EphemeralState(
                baselineBlocks: preSnap.blocks,
                lastBackgroundCheckAt: Date(),
                awaitingAutoTitle: isDirectNewChat,
                preExistingTitles: isDirectNewChat ? existingChats : []
            )
            stateLock.unlock()

            // Only snapshot the shared log tailer when no other chat is actively running
            // so we never discard unread log events belonging to an in-flight sibling task.
            if busyChats.isEmpty {
                logTailer.snapshot()
            }
            let submitRes = driver.submitPrompt(pid: pid, prompt: task.prompt)
            switch submitRes {
            case .submitted:
                updateTask(tid) { t in
                    guard t.status == .dispatching else { return }
                    t.status = .running
                    t.progressMessage = "Submitted to Gemini.app"
                }
                busyChats.insert(targetChat)
                if isDirectNewChat { hasPendingUnnamedDirectNewChat = true }
            case .preSubmitFailure(let reason):
                stateLock.lock()
                ephemeral[tid]?.awaitingAutoTitle = false
                stateLock.unlock()
                let updated = updateTask(tid) { t in
                    guard t.status == .dispatching else { return }
                    t.desiredChatTitle = nil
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
                if isDirectNewChat { hasPendingUnnamedDirectNewChat = true }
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
        var loaded: [TaskRecord] = []
        for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasPrefix(".") {
            guard let data = try? Data(contentsOf: file),
                  let rec = try? decoder.decode(TaskRecord.self, from: data) else {
                continue
            }
            loaded.append(rec)
        }
        loaded.sort { a, b in
            if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
            return a.taskId < b.taskId
        }
        for rec in loaded {
            tasks[rec.taskId] = rec
            nextSequence &+= 1
            taskSequence[rec.taskId] = nextSequence
            if rec.status.isActive {
                let awaiting = (rec.desiredChatTitle != nil && rec.chatTitle == rec.desiredChatTitle)
                if rec.baselineBlocks != nil || awaiting {
                    ephemeral[rec.taskId] = EphemeralState(
                        baselineBlocks: rec.baselineBlocks ?? [],
                        awaitingAutoTitle: awaiting
                    )
                }
            }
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
        let terminal = orderedTasksLocked().filter { $0.status.isTerminal }
        guard terminal.count > AppConstants.maxRetainedTasks else {
            stateLock.unlock()
            return
        }
        let toRemove = terminal.prefix(terminal.count - AppConstants.maxRetainedTasks)
        var removedIds = Set<String>()
        for rec in toRemove {
            tasks.removeValue(forKey: rec.taskId)
            taskSequence.removeValue(forKey: rec.taskId)
            removedIds.insert(rec.taskId)
            try? FileManager.default.removeItem(at: tasksDir.appendingPathComponent("\(rec.taskId).json"))
        }
        let survivingIds = Set(tasks.keys)
        stateLock.unlock()

        guard !removedIds.isEmpty,
              let idemFiles = try? FileManager.default.contentsOfDirectory(at: idemDir, includingPropertiesForKeys: nil) else {
            return
        }
        let decoder = JSONDecoder()
        for file in idemFiles where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let obj = try? decoder.decode([String: String].self, from: data),
                  let refId = obj["taskId"] else {
                continue
            }
            if removedIds.contains(refId) || !survivingIds.contains(refId) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func parseISO(_ iso: String) -> Date? {
        AppConstants.parseISO(iso)
    }
}
