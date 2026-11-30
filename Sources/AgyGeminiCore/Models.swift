import Foundation

public enum AppConstants {
    public static let version = "1.0.0"
    public static let serverName = "agy-gemini"
    public static let geminiBundleID = "com.google.GeminiMacOS"
    public static let defaultLabel = "local.agy-gemini.daemon"
    public static let maxReplyBytes = 2 * 1024 * 1024
    public static let maxRetainedTasks = 500

    public static func defaultStateDir() -> URL {
        if let raw = ProcessInfo.processInfo.environment["AGY_GEMINI_ROOT"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/agy-gemini", isDirectory: true)
    }

    public static func defaultSocketURL(stateDir: URL? = nil) -> URL {
        (stateDir ?? defaultStateDir()).appendingPathComponent("daemon.sock")
    }

    public static func defaultGeminiLogsDir() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Logs", isDirectory: true)
    }

    public static func nowISO() -> String {
        Date().formatted(
            .iso8601
                .year().month().day()
                .dateSeparator(.dash)
                .dateTimeSeparator(.standard)
                .time(includingFractionalSeconds: true)
                .timeSeparator(.colon)
                .timeZone(separator: .omitted)
        )
    }

    public static func parseISO(_ iso: String) -> Date? {
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(iso) {
            return d
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(iso)
    }

    public static func makeTaskID() -> String {
        let stamp = Date().formatted(
            .iso8601
                .year().month().day()
                .dateSeparator(.omitted)
                .dateTimeSeparator(.standard)
                .time(includingFractionalSeconds: false)
                .timeSeparator(.omitted)
                .timeZone(separator: .omitted)
        )
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        return "task_\(stamp)_\(suffix)"
    }
}

public enum ChatMode: String, Codable, Sendable {
    case task
    case chat
}

public enum TaskStatus: String, Codable, Sendable {
    case queued
    case dispatching
    case running
    case needsAttention = "needs_attention"
    case completed
    case failed
    case timedOut = "timed_out"
    case uncertain

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .timedOut, .uncertain:
            return true
        case .queued, .dispatching, .running, .needsAttention:
            return false
        }
    }

    public var isActive: Bool { !isTerminal }
}

public enum ChatBadge: String, Codable, Sendable {
    case inProgress = "in_progress"
    case needsAttention = "needs_attention"
    case ready
}

public struct ChatInfo: Codable, Sendable, Equatable {
    public var title: String
    public var pinned: Bool
    public var badge: ChatBadge?
    public var activeTaskId: String?

    public init(title: String, pinned: Bool = false, badge: ChatBadge? = nil, activeTaskId: String? = nil) {
        self.title = title
        self.pinned = pinned
        self.badge = badge
        self.activeTaskId = activeTaskId
    }
}

public struct ChatListSnapshot: Codable, Sendable, Equatable {
    public var hasWindow: Bool
    public var activeTitle: String?
    public var chats: [ChatInfo]

    public init(hasWindow: Bool, activeTitle: String?, chats: [ChatInfo]) {
        self.hasWindow = hasWindow
        self.activeTitle = activeTitle
        self.chats = chats
    }
}

public struct ChatSnapshot: Codable, Sendable, Equatable {
    public var hasWindow: Bool
    public var windowTitle: String?
    public var isBusy: Bool
    public var confirmationCard: String?
    public var hasCopyButton: Bool
    public var blocks: [String]

    public init(
        hasWindow: Bool,
        windowTitle: String?,
        isBusy: Bool,
        confirmationCard: String? = nil,
        hasCopyButton: Bool = false,
        blocks: [String] = []
    ) {
        self.hasWindow = hasWindow
        self.windowTitle = windowTitle
        self.isBusy = isBusy
        self.confirmationCard = confirmationCard
        self.hasCopyButton = hasCopyButton
        self.blocks = blocks
    }
}

public struct TaskRecord: Codable, Sendable, Equatable {
    public var taskId: String
    public var chatTitle: String
    public var mode: ChatMode
    public var workspace: String?
    public var files: [String]?
    public var createIfMissing: Bool
    public var prompt: String
    public var status: TaskStatus
    public var attempts: Int
    public var createdAt: String
    public var updatedAt: String
    public var dispatchedAt: String?
    public var completedAt: String?
    public var reply: String?
    public var attentionReason: String?
    public var progressMessage: String?
    public var error: String?
    public var idempotentReplay: Bool?
    public var baselineBlocks: [String]?
    public var desiredChatTitle: String?

    public init(
        taskId: String,
        chatTitle: String,
        mode: ChatMode = .task,
        workspace: String? = nil,
        files: [String]? = nil,
        createIfMissing: Bool = true,
        prompt: String,
        status: TaskStatus = .queued,
        attempts: Int = 0,
        createdAt: String = AppConstants.nowISO(),
        updatedAt: String = AppConstants.nowISO()
    ) {
        self.taskId = taskId
        self.chatTitle = chatTitle
        self.mode = mode
        self.workspace = workspace
        self.files = files
        self.createIfMissing = createIfMissing
        self.prompt = prompt
        self.status = status
        self.attempts = attempts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct ActiveTaskSummary: Codable, Sendable, Equatable {
    public var taskId: String
    public var chatTitle: String
    public var status: TaskStatus
    public var progressMessage: String?
    public var attentionReason: String?

    public init(task: TaskRecord) {
        self.taskId = task.taskId
        self.chatTitle = task.chatTitle
        self.status = task.status
        self.progressMessage = task.progressMessage
        self.attentionReason = task.attentionReason
    }
}

public struct DaemonStatus: Codable, Sendable, Equatable {
    public var ok: Bool
    public var version: String
    public var daemonPid: Int32
    public var axTrusted: Bool
    public var screenLocked: Bool
    public var geminiRunning: Bool
    public var activeTasks: [ActiveTaskSummary]
    public var needsAttention: [ActiveTaskSummary]
    public var lastError: String?

    public init(
        ok: Bool = true,
        version: String = AppConstants.version,
        daemonPid: Int32 = getpid(),
        axTrusted: Bool,
        screenLocked: Bool,
        geminiRunning: Bool,
        activeTasks: [ActiveTaskSummary] = [],
        needsAttention: [ActiveTaskSummary] = [],
        lastError: String? = nil
    ) {
        self.ok = ok
        self.version = version
        self.daemonPid = daemonPid
        self.axTrusted = axTrusted
        self.screenLocked = screenLocked
        self.geminiRunning = geminiRunning
        self.activeTasks = activeTasks
        self.needsAttention = needsAttention
        self.lastError = lastError
    }
}

public enum DriverError: Error, Sendable, Equatable {
    case accessibilityNotTrusted
    case screenLocked
    case geminiNotRunning
    case windowNotFound
    case chatNotFound(String)
    case workspaceNotFound(String)
    case fileNotFound(String)
    case uiActionFailed(String)

    public var code: String {
        switch self {
        case .accessibilityNotTrusted: return "accessibility_not_trusted"
        case .screenLocked: return "screen_locked"
        case .geminiNotRunning: return "gemini_not_running"
        case .windowNotFound: return "window_not_found"
        case .chatNotFound: return "chat_not_found"
        case .workspaceNotFound: return "workspace_not_found"
        case .fileNotFound: return "file_not_found"
        case .uiActionFailed(let reason): return reason
        }
    }

    public var message: String {
        switch self {
        case .accessibilityNotTrusted:
            return "AgyGeminiDaemon lacks macOS Accessibility permission."
        case .screenLocked:
            return "macOS screen is locked; Accessibility interactions are paused."
        case .geminiNotRunning:
            return "Gemini.app is not running."
        case .windowNotFound:
            return "Gemini.app main window is not available."
        case .chatNotFound(let title):
            return "Gemini.app conversation '\(title)' was not found."
        case .workspaceNotFound(let path):
            return "Workspace folder does not exist: \(path)"
        case .fileNotFound(let path):
            return "Attachment file does not exist or is a directory: \(path)"
        case .uiActionFailed(let reason):
            return "Gemini.app UI action failed: \(reason)"
        }
    }
}

public enum SubmitResult: Sendable, Equatable {
    case submitted
    case preSubmitFailure(String)
    case uncertainAfterPress
}

public enum DaemonEvent: Sendable, Equatable {
    case statusChanged(DaemonStatus)
    case progress(taskId: String, chatTitle: String, message: String)
    case needsAttention(taskId: String, chatTitle: String, reason: String)
    case completed(task: TaskRecord)
}

// MARK: - Unix Socket IPC Protocol

public struct IPCRequest: Codable, Sendable {
    public var op: String
    public var chat: String?
    public var prompt: String?
    public var mode: ChatMode?
    public var workspace: String?
    public var files: [String]?
    public var createIfMissing: Bool?
    public var idempotencyKey: String?
    public var taskId: String?
    public var waitSeconds: Double?

    public init(
        op: String,
        chat: String? = nil,
        prompt: String? = nil,
        mode: ChatMode? = nil,
        workspace: String? = nil,
        files: [String]? = nil,
        createIfMissing: Bool? = nil,
        idempotencyKey: String? = nil,
        taskId: String? = nil,
        waitSeconds: Double? = nil
    ) {
        self.op = op
        self.chat = chat
        self.prompt = prompt
        self.mode = mode
        self.workspace = workspace
        self.files = files
        self.createIfMissing = createIfMissing
        self.idempotencyKey = idempotencyKey
        self.taskId = taskId
        self.waitSeconds = waitSeconds
    }
}

public struct IPCFrame: Codable, Sendable {
    public var type: String // "progress" | "response"
    public var ok: Bool?
    public var error: String?
    public var message: String?
    public var progressMessage: String?
    public var status: DaemonStatus?
    public var chatList: ChatListSnapshot?
    public var task: TaskRecord?
    public var transcript: String?
    public var axDump: String?
    public var folders: [String]?

    public static func progress(_ text: String) -> IPCFrame {
        IPCFrame(type: "progress", progressMessage: text)
    }

    public static func error(code: String, message: String) -> IPCFrame {
        IPCFrame(type: "response", ok: false, error: code, message: message)
    }
}
