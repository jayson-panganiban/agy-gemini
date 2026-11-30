import AgyGeminiCore
import AppKit
import Darwin
import Foundation
import UserNotifications

/// Single-instance advisory lock guarding the daemon state directory.
final class ProcessLock {
    private let fd: Int32

    init?(lockURL: URL) {
        try? FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let opened = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard opened >= 0 else { return nil }
        if flock(opened, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(opened)
            return nil
        }
        fd = opened
    }

    deinit {
        flock(fd, LOCK_UN)
        Darwin.close(fd)
    }
}

final class NotificationManager: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private let onFocusChat: (String) -> Void
    private let lock = NSLock()
    private var _enabled = false

    private var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }

    init(onFocusChat: @escaping (String) -> Void) {
        self.onFocusChat = onFocusChat
        super.init()
        // UNUserNotificationCenter requires a bundled .app with CFBundleIdentifier
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            self?.enabled = granted
        }
    }

    func postNeedsAttention(taskId: String, chatTitle: String, reason: String) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = "Gemini Needs Confirmation"
        content.subtitle = chatTitle
        content.body = "Click to open Gemini.app and approve (\(reason))."
        content.sound = .default
        content.userInfo = ["chatTitle": chatTitle, "taskId": taskId]
        let req = UNNotificationRequest(identifier: "attn-\(taskId)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func postCompleted(task: TaskRecord) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = task.status == .completed ? "Gemini Task Completed" : "Gemini Task \(task.status.rawValue)"
        content.subtitle = task.chatTitle
        content.body = String((task.reply ?? task.error ?? "").prefix(140))
        content.userInfo = ["chatTitle": task.chatTitle, "taskId": task.taskId]
        let req = UNNotificationRequest(identifier: "done-\(task.taskId)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let chat = response.notification.request.content.userInfo["chatTitle"] as? String {
            onFocusChat(chat)
        }
        completionHandler()
    }
}

final class MenuBarAppDelegate: NSObject, NSApplicationDelegate {
    private let coordinator: TaskCoordinator
    private let ipcServer: UnixSocketServer
    private let axObserver = GeminiAXObserver()
    private var statusItem: NSStatusItem?
    private var notifier: NotificationManager?
    private var axRefreshTimer: Timer?
    private var observedPID: pid_t = 0

    init(coordinator: TaskCoordinator, ipcServer: UnixSocketServer) {
        self.coordinator = coordinator
        self.ipcServer = ipcServer
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        notifier = NotificationManager { [weak self] chatTitle in
            _ = self?.coordinator.focusChat(chatTitle)
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item

        coordinator.addEventListener { [weak self] event in
            DispatchQueue.main.async {
                self?.handleEvent(event)
            }
        }

        do {
            try ipcServer.start()
        } catch {
            fputs("[AgyGeminiDaemon] failed to start IPC socket: \(error)\n", stderr)
            NSApp.terminate(nil)
            return
        }

        coordinator.start()
        refreshAXObserver()
        axRefreshTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshAXObserver()
            self?.rebuildMenu(status: self?.coordinator.currentStatus())
        }
        rebuildMenu(status: coordinator.currentStatus())
    }

    func applicationWillTerminate(_ notification: Notification) {
        axRefreshTimer?.invalidate()
        axObserver.stop()
        coordinator.stop()
        ipcServer.stop()
    }

    private func refreshAXObserver() {
        let pid = coordinator.driver.geminiPID() ?? 0
        if pid != observedPID {
            observedPID = pid
            if pid > 0 {
                axObserver.start(pid: pid) { [weak self] in
                    self?.coordinator.scheduleTick()
                }
            } else {
                axObserver.stop()
            }
        }
    }

    private func handleEvent(_ event: DaemonEvent) {
        switch event {
        case .needsAttention(let tid, let chat, let reason):
            notifier?.postNeedsAttention(taskId: tid, chatTitle: chat, reason: reason)
            rebuildMenu(status: coordinator.currentStatus())
        case .completed(let task):
            notifier?.postCompleted(task: task)
            rebuildMenu(status: coordinator.currentStatus())
        case .progress, .statusChanged:
            rebuildMenu(status: coordinator.currentStatus())
        }
    }

    private func rebuildMenu(status: DaemonStatus?) {
        guard let item = statusItem, let status else { return }

        let symbolName: String
        let tooltip: String
        if !status.axTrusted {
            symbolName = "lock.shield"
            tooltip = "AgyGemini: Accessibility permission required"
        } else if !status.needsAttention.isEmpty {
            symbolName = "exclamationmark.triangle.fill"
            tooltip = "AgyGemini: Confirmation needed in Gemini.app"
        } else if !status.activeTasks.isEmpty {
            symbolName = "bolt.circle.fill"
            tooltip = "AgyGemini: \(status.activeTasks.count) active task(s)"
        } else {
            symbolName = "sparkles"
            tooltip = "AgyGemini: Idle"
        }

        if let button = item.button {
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
            button.toolTip = tooltip
        }

        let menu = NSMenu()
        let headerTitle: String
        if !status.axTrusted {
            headerTitle = "Accessibility Permission Needed"
        } else if !status.geminiRunning {
            headerTitle = "Gemini.app Not Running"
        } else if !status.needsAttention.isEmpty {
            headerTitle = "Needs Attention (\(status.needsAttention.count))"
        } else if !status.activeTasks.isEmpty {
            headerTitle = "Running (\(status.activeTasks.count))"
        } else {
            headerTitle = "Ready (Idle)"
        }
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        if !status.needsAttention.isEmpty {
            for attn in status.needsAttention {
                let mi = NSMenuItem(
                    title: "⚠ Confirm: \(attn.chatTitle)",
                    action: #selector(focusMenuChat(_:)),
                    keyEquivalent: ""
                )
                mi.target = self
                mi.representedObject = attn.chatTitle
                menu.addItem(mi)
            }
            menu.addItem(.separator())
        }

        let running = status.activeTasks.filter { $0.status != .needsAttention }
        if !running.isEmpty {
            for task in running {
                let suffix = task.progressMessage.map { " — \($0)" } ?? ""
                let mi = NSMenuItem(
                    title: "● \(task.chatTitle)\(suffix)",
                    action: #selector(focusMenuChat(_:)),
                    keyEquivalent: ""
                )
                mi.target = self
                mi.representedObject = task.chatTitle
                menu.addItem(mi)
            }
            menu.addItem(.separator())
        }

        if !status.axTrusted {
            let accItem = NSMenuItem(
                title: "Open Accessibility / Device Control Settings…",
                action: #selector(openAccessibilitySettings),
                keyEquivalent: ""
            )
            accItem.target = self
            menu.addItem(accItem)
        }

        let quitItem = NSMenuItem(title: "Quit AgyGemini Daemon", action: #selector(quitDaemon), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
    }

    @objc private func focusMenuChat(_ sender: NSMenuItem) {
        if let title = sender.representedObject as? String {
            _ = coordinator.focusChat(title)
        }
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitDaemon() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entrypoint

umask(0o077)
var stateDir = AppConstants.defaultStateDir()
var headless = false

var argIdx = 1
let args = CommandLine.arguments
while argIdx < args.count {
    switch args[argIdx] {
    case "--root":
        if argIdx + 1 < args.count {
            stateDir = URL(fileURLWithPath: args[argIdx + 1]).standardizedFileURL
            argIdx += 2
        } else {
            fputs("Missing value for --root\n", stderr)
            exit(2)
        }
    case "--headless":
        headless = true
        argIdx += 1
    default:
        argIdx += 1
    }
}

guard let processLock = ProcessLock(lockURL: stateDir.appendingPathComponent(".daemon.lock")) else {
    fputs("[AgyGeminiDaemon] another instance already holds \(stateDir.path)/.daemon.lock\n", stderr)
    exit(1)
}
_ = processLock

let coordinator = TaskCoordinator(config: TaskCoordinator.Config(stateDir: stateDir))
let socketURL = AppConstants.defaultSocketURL(stateDir: stateDir)
let server = UnixSocketServer(socketURL: socketURL, coordinator: coordinator)

if headless {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    let shutdown: () -> Void = {
        coordinator.stop()
        server.stop()
        exit(0)
    }
    sigInt.setEventHandler(handler: shutdown)
    sigTerm.setEventHandler(handler: shutdown)
    sigInt.resume()
    sigTerm.resume()

    do {
        try server.start()
    } catch {
        fputs("[AgyGeminiDaemon] failed to start IPC socket: \(error)\n", stderr)
        exit(1)
    }
    coordinator.start()
    dispatchMain()
} else {
    let app = NSApplication.shared
    let delegate = MenuBarAppDelegate(coordinator: coordinator, ipcServer: server)
    app.delegate = delegate
    app.run()
}
