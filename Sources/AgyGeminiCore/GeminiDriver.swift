import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public protocol GeminiDriving: Sendable {
    var prefersDirectNewChat: Bool { get }
    func isAccessibilityTrusted() -> Bool
    func isScreenLocked() -> Bool
    func geminiPID() -> pid_t?
    func listChats(pid: pid_t) -> ChatListSnapshot
    func activeChatTitle(pid: pid_t) -> String?
    func sidebarBadges(pid: pid_t) -> [String: ChatBadge?]
    func openChat(pid: pid_t, title: String) -> Bool
    func createConversation(pid: pid_t, title: String, mode: ChatMode, workspace: String?, timeout: TimeInterval) -> Result<String, DriverError>
    func prepareNewConversation(pid: pid_t, mode: ChatMode, workspace: String?) -> Result<Void, DriverError>
    func renameConversation(pid: pid_t, from currentTitle: String, to newTitle: String) -> String?
    func listBookmarkedFolders(pid: pid_t) -> [String]
    func attachWorkspace(pid: pid_t, path: String) -> Result<Void, DriverError>
    func attachFiles(pid: pid_t, paths: [String], timeout: TimeInterval) -> Result<Void, DriverError>
    func snapshotChat(pid: pid_t) -> ChatSnapshot
    func submitPrompt(pid: pid_t, prompt: String) -> SubmitResult
    func focusGemini(pid: pid_t, chatTitle: String?) -> Bool
    func dumpAccessibilityTree(pid: pid_t, maxDepth: Int) -> String
}

public extension GeminiDriving {
    var prefersDirectNewChat: Bool { false }

    func activeChatTitle(pid: pid_t) -> String? {
        listChats(pid: pid).activeTitle
    }

    func sidebarBadges(pid: pid_t) -> [String: ChatBadge?] {
        let list = listChats(pid: pid)
        return Dictionary(list.chats.map { ($0.title, $0.badge) }, uniquingKeysWith: { a, _ in a })
    }

    func prepareNewConversation(pid: pid_t, mode: ChatMode, workspace: String?) -> Result<Void, DriverError> {
        .failure(.uiActionFailed("direct_new_chat_unsupported"))
    }

    func renameConversation(pid: pid_t, from currentTitle: String, to newTitle: String) -> String? {
        nil
    }
}

/// Native Swift Accessibility driver for Google Gemini Desktop (`com.google.GeminiMacOS`).
public final class MacOSGeminiDriver: GeminiDriving, @unchecked Sendable {
    private static let sidebarStaticItems = GeminiAXSelectors.sidebarStaticItems
    private static let newChatTitles = GeminiAXSelectors.newChatTitles
    private static let confirmationCardTokens = GeminiAXSelectors.confirmationCardTokens
    private static let composerPlaceholders = GeminiAXSelectors.composerPlaceholders
    private static let ignoredSendButtonIDs = GeminiAXSelectors.ignoredSendButtonIDs

    public init() {}

    private func appElement(pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, GeminiAXSelectors.axMessagingTimeout)
        return app
    }

    // MARK: - Probes

    public func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool, locked {
            return true
        }
        if let onConsole = dict["kCGSSessionOnConsoleKey"] as? Bool, !onConsole {
            return true
        }
        return false
    }

    public func geminiPID() -> pid_t? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.geminiBundleID)
        return apps.first(where: { !$0.isTerminated })?.processIdentifier
    }

    // MARK: - AX Primitives

    private func copyAttr(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        return err == .success ? value : nil
    }

    private func stringAttr(_ element: AXUIElement, _ attr: String) -> String {
        guard let val = copyAttr(element, attr) else { return "" }
        return (val as? String) ?? ""
    }

    private func boolAttr(_ element: AXUIElement, _ attr: String, default fallback: Bool = false) -> Bool {
        guard let val = copyAttr(element, attr) else { return fallback }
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber { return n.boolValue }
        return fallback
    }

    private func asAXElements(_ ref: CFTypeRef?) -> [AXUIElement] {
        guard let ref, CFGetTypeID(ref) == CFArrayGetTypeID() else { return [] }
        let cfArr = ref as! CFArray
        let count = CFArrayGetCount(cfArr)
        var out: [AXUIElement] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(cfArr, i) else { continue }
            let item = Unmanaged<CFTypeRef>.fromOpaque(ptr).takeUnretainedValue()
            if CFGetTypeID(item) == AXUIElementGetTypeID() {
                out.append(item as! AXUIElement)
            }
        }
        return out
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        asAXElements(copyAttr(element, kAXChildrenAttribute))
    }

    private func actionNames(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let list = names as? [String] else {
            return []
        }
        return list
    }

    @discardableResult
    private func perform(_ action: String, on element: AXUIElement) -> AXError {
        AXUIElementPerformAction(element, action as CFString)
    }

    private enum WalkDecision {
        case continueWalk
        case skipChildren
        case stop
    }

    /// Batch-reads multiple string attributes in a single cross-process AX IPC call.
    private func stringAttrs(_ element: AXUIElement, _ attrs: [String]) -> [String: String] {
        let cfAttrs = attrs.map { $0 as CFString } as CFArray
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, cfAttrs, [], &valuesRef)
        guard err == .success, let arr = valuesRef else {
            var fallback: [String: String] = [:]
            for a in attrs { fallback[a] = stringAttr(element, a) }
            return fallback
        }
        let count = min(attrs.count, CFArrayGetCount(arr))
        var out: [String: String] = [:]
        out.reserveCapacity(count)
        for i in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(arr, i) else {
                out[attrs[i]] = ""
                continue
            }
            let item = Unmanaged<CFTypeRef>.fromOpaque(ptr).takeUnretainedValue()
            out[attrs[i]] = (item as? String) ?? ""
        }
        return out
    }

    private func walkTree(
        _ root: AXUIElement,
        skipOutline: Bool = true,
        maxDepth: Int = 18,
        maxNodes: Int = 4000,
        visitor: (AXUIElement, String) -> WalkDecision
    ) {
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while let (el, depth) = stack.popLast(), visited < maxNodes {
            visited += 1
            let role = stringAttr(el, kAXRoleAttribute)
            if skipOutline && role == "AXOutline" { continue }
            switch visitor(el, role) {
            case .stop:
                return
            case .skipChildren:
                continue
            case .continueWalk:
                break
            }
            if depth >= maxDepth { continue }
            let kids = children(of: el)
            for kid in kids.reversed() {
                stack.append((kid, depth + 1))
            }
        }
    }

    private func walk(
        _ root: AXUIElement,
        skipOutline: Bool = true,
        maxDepth: Int = 18,
        maxNodes: Int = 4000,
        visitor: (AXUIElement, String) -> Bool
    ) {
        walkTree(root, skipOutline: skipOutline, maxDepth: maxDepth, maxNodes: maxNodes) { el, role in
            visitor(el, role) ? .stop : .continueWalk
        }
    }

    private func findFirst(
        in root: AXUIElement,
        skipOutline: Bool = true,
        maxDepth: Int = 14,
        matching predicate: (AXUIElement, String) -> Bool
    ) -> AXUIElement? {
        var found: AXUIElement?
        walk(root, skipOutline: skipOutline, maxDepth: maxDepth) { el, role in
            if predicate(el, role) {
                found = el
                return true
            }
            return false
        }
        return found
    }

    // MARK: - Window & Title Helpers

    public static func normalizeWindowTitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "Gemini" { return "" }
        for prefix in ["Gemini - ", "Gemini — ", "Gemini – ", "Gemini: "] {
            if trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    public static func parseSidebarLabel(_ raw: String) -> ChatInfo {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var pinned = false
        var badge: ChatBadge?

        if text.hasSuffix(", Pinned") {
            pinned = true
            text = String(text.dropLast(", Pinned".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let badgeSuffixes: [(String, ChatBadge)] = [
            (", In progress", .inProgress),
            (", Needs attention", .needsAttention),
            (", Ready", .ready),
        ]
        for (suffix, parsedBadge) in badgeSuffixes {
            if text.hasSuffix(suffix) {
                badge = parsedBadge
                text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        if text.hasPrefix("\"") && text.hasSuffix("\"") && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.hasSuffix(", On this Mac") {
            text = String(text.dropLast(", On this Mac".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ChatInfo(title: text, pinned: pinned, badge: badge)
    }

    private func isRealWindow(_ element: AXUIElement, app: AXUIElement) -> Bool {
        guard !CFEqual(element, app) else { return false }
        return stringAttr(element, kAXRoleAttribute) == "AXWindow"
    }

    private func findMainWindow(app: AXUIElement) -> AXUIElement? {
        let windows = asAXElements(copyAttr(app, kAXWindowsAttribute)).filter {
            isRealWindow($0, app: app)
        }
        if !windows.isEmpty {
            let standard = windows.filter {
                stringAttr($0, kAXSubroleAttribute) == "AXStandardWindow"
                    && !stringAttr($0, kAXIdentifierAttribute).lowercased().contains("minichat")
            }
            if let first = standard.first {
                return first
            }
            return windows.first
        }
        if let mainRef = copyAttr(app, kAXMainWindowAttribute),
           CFGetTypeID(mainRef) == AXUIElementGetTypeID() {
            let mainEl = mainRef as! AXUIElement
            if isRealWindow(mainEl, app: app) {
                return mainEl
            }
        }
        return nil
    }

    /// Ensure Gemini.app has an accessible main window without stealing foreground focus.
    private func ensureMainWindowSilent(app: AXUIElement, pid: pid_t) -> AXUIElement? {
        if let win = findMainWindow(app: app) {
            return win
        }
        let rawWindows = asAXElements(copyAttr(app, kAXWindowsAttribute))
        if !rawWindows.isEmpty {
            // macOS AX is returning non-AXWindow stubs (e.g. AXApplication); avoid open -g spin loop.
            return nil
        }
        if boolAttr(app, kAXHiddenAttribute, default: false) {
            AXUIElementSetAttributeValue(app, kAXHiddenAttribute as CFString, kCFBooleanFalse)
            let deadline = Date().addingTimeInterval(1.2)
            while Date() < deadline {
                if let win = findMainWindow(app: app) {
                    return win
                }
                Thread.sleep(forTimeInterval: 0.06)
            }
        }
        // If Gemini.app is running with all windows closed, reopen in background (-g does not steal focus).
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-b", AppConstants.geminiBundleID]
        try? proc.run()
        proc.waitUntilExit()
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let win = findMainWindow(app: app) {
                return win
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
        return findMainWindow(app: app)
    }

    private func findSidebarOutline(in window: AXUIElement) -> AXUIElement? {
        findFirst(in: window, skipOutline: false, maxDepth: 12) { _, role in
            role == "AXOutline"
        }
    }

    private func ensureSidebarOutline(in window: AXUIElement) -> AXUIElement? {
        if let outline = findSidebarOutline(in: window) {
            return outline
        }
        if let toggle = findFirst(in: window, skipOutline: false, maxDepth: 10, matching: { el, role in
            guard role == "AXButton" else { return false }
            let id = stringAttr(el, kAXIdentifierAttribute).lowercased()
            let desc = stringAttr(el, kAXDescriptionAttribute).lowercased()
            return id == "sidebar_toggle" || desc.contains("sidebar")
        }) {
            if perform(kAXPressAction, on: toggle) == .success {
                let deadline = Date().addingTimeInterval(1.2)
                while Date() < deadline {
                    if let outline = findSidebarOutline(in: window) {
                        return outline
                    }
                    Thread.sleep(forTimeInterval: 0.06)
                }
            }
        }
        return findSidebarOutline(in: window)
    }

    private func sidebarButtons(in outline: AXUIElement) -> [(AXUIElement, ChatInfo)] {
        let rows = asAXElements(copyAttr(outline, kAXRowsAttribute))
        guard !rows.isEmpty else { return [] }
        var results: [(AXUIElement, ChatInfo)] = []
        for row in rows {
            guard let btn = findFirst(in: row, skipOutline: false, maxDepth: 6, matching: { _, role in
                role == "AXButton"
            }) else {
                continue
            }
            let ident = stringAttr(btn, kAXIdentifierAttribute)
            if ident.hasPrefix("notebooks/") || ident == "newNotebookRow" {
                continue
            }
            let raw = stringAttr(btn, kAXDescriptionAttribute).isEmpty
                ? stringAttr(btn, kAXTitleAttribute)
                : stringAttr(btn, kAXDescriptionAttribute)
            let info = Self.parseSidebarLabel(raw)
            guard !info.title.isEmpty else { continue }
            // Fast path: skip AXUIElementCopyActionNames IPC when identifier already confirms a conversation.
            if ident.hasPrefix("sidebar.conversation.") && !Self.sidebarStaticItems.contains(info.title) {
                results.append((btn, info))
                continue
            }
            let actions = actionNames(of: btn)
            if Self.sidebarStaticItems.contains(info.title) && !actions.contains("AXShowMenu") {
                continue
            }
            if ident.hasPrefix("sidebar.conversation.") || actions.contains("AXShowMenu") {
                results.append((btn, info))
            }
        }
        return results
    }

    private func findChatsMenuBarItem(app: AXUIElement) -> AXUIElement? {
        guard let mbRef = copyAttr(app, kAXMenuBarAttribute),
              CFGetTypeID(mbRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let mb = mbRef as! AXUIElement
        return findFirst(in: mb, skipOutline: false, maxDepth: 3) { el, role in
            role == "AXMenuBarItem"
                && ["chats", "conversations"].contains(stringAttr(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    private func menubarChatTitles(app: AXUIElement) -> [String] {
        let skip: Set<String> = ["recent", "recent chats", "view all chats", "search"]
        guard let chatMenu = findChatsMenuBarItem(app: app) else {
            return []
        }
        var titles: [String] = []
        walk(chatMenu, skipOutline: false, maxDepth: 4, maxNodes: 100) { el, role in
            if role == "AXMenuItem" {
                let t = stringAttr(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !skip.contains(t.lowercased()) && !titles.contains(t) {
                    titles.append(t)
                }
            }
            return false
        }
        return titles
    }

    private func findMenubarChatMenuItem(app: AXUIElement, title: String) -> AXUIElement? {
        guard let chatMenu = findChatsMenuBarItem(app: app) else {
            return nil
        }
        return findFirst(in: chatMenu, skipOutline: false, maxDepth: 4) { el, role in
            role == "AXMenuItem" && stringAttr(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines) == title
        }
    }

    private func waitForWindowTitle(app: AXUIElement, target: String, timeout: TimeInterval = 2.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let curWin = findMainWindow(app: app),
               Self.normalizeWindowTitle(stringAttr(curWin, kAXTitleAttribute)) == target {
                return true
            }
            Thread.sleep(forTimeInterval: 0.06)
        }
        return false
    }

    // MARK: - Public Driver Methods

    public var prefersDirectNewChat: Bool { true }

    public func activeChatTitle(pid: pid_t) -> String? {
        let app = appElement(pid: pid)
        guard let win = findMainWindow(app: app) else { return nil }
        let title = Self.normalizeWindowTitle(stringAttr(win, kAXTitleAttribute))
        return title.isEmpty ? nil : title
    }

    public func sidebarBadges(pid: pid_t) -> [String: ChatBadge?] {
        let app = appElement(pid: pid)
        guard let win = findMainWindow(app: app), let outline = findSidebarOutline(in: win) else {
            return [:]
        }
        var badges: [String: ChatBadge?] = [:]
        for (_, info) in sidebarButtons(in: outline) {
            if badges[info.title] == nil {
                badges[info.title] = info.badge
            }
        }
        return badges
    }

    public func prepareNewConversation(pid: pid_t, mode: ChatMode, workspace: String?) -> Result<Void, DriverError> {
        if let workspace {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: workspace, isDirectory: &isDir), isDir.boolValue else {
                return .failure(.workspaceNotFound(workspace))
            }
        }
        let app = appElement(pid: pid)
        guard let win = ensureMainWindowSilent(app: app, pid: pid) else { return .failure(.windowNotFound) }
        if !pressNewChat(app: app, win: win) {
            return .failure(.uiActionFailed("new_chat_failed"))
        }
        switch mode {
        case .task:
            if !ensureTaskMode(in: win) {
                return .failure(.uiActionFailed("task_mode_switch_failed"))
            }
            if let workspace {
                if case .failure(let err) = attachWorkspace(pid: pid, path: workspace) {
                    return .failure(err)
                }
            }
        case .chat:
            if !ensureChatMode(in: win) {
                return .failure(.uiActionFailed("chat_mode_switch_failed"))
            }
        }
        return .success(())
    }

    public func renameConversation(pid: pid_t, from currentTitle: String, to newTitle: String) -> String? {
        renameChat(pid: pid, from: currentTitle, to: newTitle)
    }

    public func listChats(pid: pid_t) -> ChatListSnapshot {
        let app = appElement(pid: pid)
        let win = ensureMainWindowSilent(app: app, pid: pid)
        var active: String?
        var chats: [ChatInfo] = []
        var seen: Set<String> = []
        if let win {
            active = Self.normalizeWindowTitle(stringAttr(win, kAXTitleAttribute))
            if let outline = ensureSidebarOutline(in: win) {
                for (_, info) in sidebarButtons(in: outline) {
                    if seen.insert(info.title).inserted {
                        chats.append(info)
                    }
                }
            }
        }
        for title in menubarChatTitles(app: app) where seen.insert(title).inserted {
            chats.append(ChatInfo(title: title))
        }
        return ChatListSnapshot(hasWindow: win != nil, activeTitle: active, chats: chats)
    }

    public func openChat(pid: pid_t, title: String) -> Bool {
        let target = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        let app = appElement(pid: pid)
        guard let win = ensureMainWindowSilent(app: app, pid: pid) else { return false }
        if Self.normalizeWindowTitle(stringAttr(win, kAXTitleAttribute)) == target {
            return true
        }
        if let outline = ensureSidebarOutline(in: win) {
            for (btn, info) in sidebarButtons(in: outline) where info.title == target {
                if perform(kAXPressAction, on: btn) == .success,
                   waitForWindowTitle(app: app, target: target) {
                    return true
                }
            }
        }
        if let menuItem = findMenubarChatMenuItem(app: app, title: target),
           perform(kAXPressAction, on: menuItem) == .success,
           waitForWindowTitle(app: app, target: target) {
            return true
        }
        return false
    }

    public static func isMergedResponseButton(identifier: String, description: String, title: String) -> Bool {
        let ident = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let standaloneIDs: Set<String> = [
            "copy-button",
            "code-widget-copy-button",
            "code-widget-download-button",
        ]
        guard !ident.isEmpty, !standaloneIDs.contains(ident), !Self.ignoredSendButtonIDs.contains(ident) else {
            return false
        }
        guard ident.contains("copy-button") || ident.contains("code-widget-") else {
            return false
        }
        let actionLabels: Set<String> = ["copy", "copy response", "copy code", "download", "download code"]
        let d = description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasResponseDesc = !d.isEmpty && !actionLabels.contains(d)
        let hasResponseTitle = !t.isEmpty && !actionLabels.contains(t)
        return hasResponseDesc || hasResponseTitle
    }

    public func snapshotChat(pid: pid_t) -> ChatSnapshot {
        let app = appElement(pid: pid)
        guard let win = findMainWindow(app: app) else {
            return ChatSnapshot(hasWindow: false, windowTitle: nil, isBusy: false)
        }
        let winTitle = Self.normalizeWindowTitle(stringAttr(win, kAXTitleAttribute))
        var isBusy = false
        var hasCopy = false
        var confirmationCard: String?
        var blocks: [String] = []

        let batchAttrs = [kAXIdentifierAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute]
        walkTree(win, skipOutline: true, maxDepth: 20, maxNodes: 5000) { el, role in
            if role == "AXTextArea" || role == "AXTextField" || role == "AXSearchField"
                || role == "AXMenuBar" || role == "AXToolbar" {
                return .skipChildren
            }
            let attrs = stringAttrs(el, batchAttrs)
            let ident = attrs[kAXIdentifierAttribute] ?? ""
            let desc = attrs[kAXDescriptionAttribute] ?? ""
            let title = attrs[kAXTitleAttribute] ?? ""
            let axVal = attrs[kAXValueAttribute] ?? ""

            if ident == "stop_button" || ident == "AGENT_WORK_PANE_STOP_BUTTON" {
                isBusy = true
            }
            for token in Self.confirmationCardTokens where ident.contains(token) {
                confirmationCard = token
            }
            if role == "AXButton" && isStopButton(ident: ident, desc: desc, title: title) {
                isBusy = true
                return .skipChildren
            }

            var extract = false
            if role == "AXButton" {
                let d = desc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if ident == "copy-button" || d == "copy" || d == "copy response" || t == "copy" {
                    hasCopy = true
                } else if Self.isMergedResponseButton(identifier: ident, description: desc, title: title) {
                    extract = true
                }
            } else if role == "AXStaticText" || role == "AXHeading" || role == "AXWebArea" {
                extract = true
            } else if role == "AXGroup" {
                if axVal.contains("Generating your response") {
                    isBusy = true
                }
            }

            if extract {
                let chosen = (desc.count > axVal.count ? desc : (axVal.isEmpty ? (desc.isEmpty ? title : desc) : axVal))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !chosen.isEmpty && !TranscriptDiff.isChrome(chosen) {
                    if chosen.contains("Generating your response") {
                        isBusy = true
                    }
                    if blocks.last != chosen {
                        blocks.append(chosen)
                    }
                }
            }
            return .continueWalk
        }

        return ChatSnapshot(
            hasWindow: true,
            windowTitle: winTitle,
            isBusy: isBusy,
            confirmationCard: confirmationCard,
            hasCopyButton: hasCopy,
            blocks: blocks
        )
    }

    public func submitPrompt(pid: pid_t, prompt: String) -> SubmitResult {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .preSubmitFailure("empty_prompt") }
        let app = appElement(pid: pid)
        guard let win = findMainWindow(app: app) else { return .preSubmitFailure("no_main_window") }
        guard let composer = findComposer(in: win) else { return .preSubmitFailure("composer_not_found") }

        AXUIElementSetAttributeValue(composer, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, "" as CFString)
        let setErr = AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, prompt as CFString)
        guard setErr == .success else { return .preSubmitFailure("ax_set_value_failed") }

        let actual = stringAttr(composer, kAXValueAttribute)
        let expectedPrefix = String(prompt.prefix(32))
        guard actual.hasPrefix(expectedPrefix) else { return .preSubmitFailure("ax_value_verify_failed") }

        var pressed = false
        var attempted = false
        let btnDeadline = Date().addingTimeInterval(1.5)
        while Date() < btnDeadline {
            if let sendBtn = findFirst(in: win, skipOutline: true, maxDepth: 14, matching: { el, role in
                self.isSendButton(el: el, role: role)
            }) {
                attempted = true
                if perform(kAXPressAction, on: sendBtn) == .success {
                    pressed = true
                    break
                }
                return .uncertainAfterPress
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if !pressed {
            return attempted ? .uncertainAfterPress : .preSubmitFailure("send_button_not_found_or_disabled")
        }

        let verifyDeadline = Date().addingTimeInterval(2.0)
        while Date() < verifyDeadline {
            if hasStopButton(in: win) {
                return .submitted
            }
            if let curComposer = findComposer(in: win) {
                let val = stringAttr(curComposer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if Self.composerPlaceholders.contains(val) {
                    return .submitted
                }
            }
            Thread.sleep(forTimeInterval: 0.06)
        }
        return .uncertainAfterPress
    }

    public func createConversation(
        pid: pid_t,
        title: String,
        mode: ChatMode = .task,
        workspace: String?,
        timeout: TimeInterval = 35.0
    ) -> Result<String, DriverError> {
        let target = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return .failure(.uiActionFailed("empty_title")) }
        if let workspace {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: workspace, isDirectory: &isDir), isDir.boolValue else {
                return .failure(.workspaceNotFound(workspace))
            }
        }
        let app = appElement(pid: pid)
        guard let win = ensureMainWindowSilent(app: app, pid: pid) else { return .failure(.windowNotFound) }

        // 1. Trigger New Chat
        if !pressNewChat(app: app, win: win) {
            return .failure(.uiActionFailed("new_chat_failed"))
        }
        // 2. Ensure requested mode (Task vs normal Chat)
        switch mode {
        case .task:
            if !ensureTaskMode(in: win) {
                return .failure(.uiActionFailed("task_mode_switch_failed"))
            }
            if let workspace {
                if case .failure(let err) = attachWorkspace(pid: pid, path: workspace) {
                    return .failure(err)
                }
            }
        case .chat:
            if !ensureChatMode(in: win) {
                return .failure(.uiActionFailed("chat_mode_switch_failed"))
            }
        }
        // 3. Submit short init prompt so Gemini creates the sidebar conversation
        let initPrompt = mode == .task
            ? "Initialize Task conversation '\(target)'. Reply with 'READY' only."
            : "Initialize chat '\(target)'. Reply with 'READY' only."
        let tailer = DiagnosticLogTailer()
        tailer.snapshot()
        switch submitPrompt(pid: pid, prompt: initPrompt) {
        case .submitted:
            break
        case .preSubmitFailure(let r):
            return .failure(.uiActionFailed(r))
        case .uncertainAfterPress:
            return .failure(.uiActionFailed("init_submit_uncertain"))
        }

        let deadline = Date().addingTimeInterval(max(10.0, timeout))
        var sawDone = false
        var settledAt: Date?
        var generatedTitle = ""
        while Date() < deadline {
            if tailer.pollEvents().contains(.turnDone) {
                sawDone = true
            }
            let snap = snapshotChat(pid: pid)
            if snap.confirmationCard != nil {
                return .failure(.uiActionFailed("init_requires_confirmation"))
            }
            generatedTitle = snap.windowTitle ?? ""
            if !snap.isBusy && (sawDone || snap.hasCopyButton) && !Self.newChatTitles.contains(generatedTitle) {
                if let since = settledAt {
                    if Date().timeIntervalSince(since) >= 1.0 { break }
                } else {
                    settledAt = Date()
                }
            } else {
                settledAt = nil
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        guard !Self.newChatTitles.contains(generatedTitle) else {
            return .failure(.uiActionFailed("auto_title_not_generated"))
        }
        // Attempt rename to requested title; fall back to generated title if rename UI unavailable
        let finalTitle = renameChat(pid: pid, from: generatedTitle, to: target) ?? generatedTitle
        return .success(finalTitle)
    }

    public func listBookmarkedFolders(pid: pid_t) -> [String] {
        let app = appElement(pid: pid)
        guard let win = ensureMainWindowSilent(app: app, pid: pid),
              let btn = findFolderMenuButton(in: win) else {
            return []
        }
        let (menu, items) = openMenuItems(app: app, win: win, button: btn)
        defer { closeMenu(menu: menu, fallbackButton: btn) }
        return extractFolderLabels(from: items).map(\.label)
    }

    public func attachWorkspace(pid: pid_t, path: String) -> Result<Void, DriverError> {
        let resolvedURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), isDir.boolValue else {
            return .failure(.workspaceNotFound(resolvedURL.path))
        }
        let targetPath = resolvedURL.path
        let targetName = resolvedURL.lastPathComponent
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let tildePath = targetPath.hasPrefix(homePath) ? "~" + targetPath.dropFirst(homePath.count) : targetPath

        let app = appElement(pid: pid)
        guard let win = ensureMainWindowSilent(app: app, pid: pid) else {
            return .failure(.windowNotFound)
        }

        if hasFolderChip(in: win, targetPath: targetPath, targetName: targetName) {
            return .success(())
        }

        // 1. Try silent selection from Gemini.app's Folders menu if present (e.g. fresh Task composer)
        if let btn = findFolderMenuButton(in: win) {
            let (menu, items) = openMenuItems(app: app, win: win, button: btn)
            if menu != nil {
                let candidates = extractFolderLabels(from: items)
                var exactMatches: [AXUIElement] = []
                var nameMatches: [AXUIElement] = []
                for entry in candidates {
                    let lbl = entry.label
                    if lbl == targetPath || lbl == tildePath {
                        exactMatches.append(entry.element)
                    } else if lbl.hasPrefix("/") || lbl.hasPrefix("~/") {
                        let candidateURL = URL(fileURLWithPath: (lbl as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
                        if candidateURL.path == targetPath {
                            exactMatches.append(entry.element)
                        }
                    } else if lbl == targetName {
                        nameMatches.append(entry.element)
                    }
                }
                let chosen: AXUIElement? = exactMatches.count == 1
                    ? exactMatches[0]
                    : (exactMatches.isEmpty && nameMatches.count == 1 ? nameMatches[0] : nil)
                if let targetItem = chosen, perform(kAXPressAction, on: targetItem) == .success {
                    let deadline = Date().addingTimeInterval(2.5)
                    while Date() < deadline {
                        if hasFolderChip(in: win, targetPath: targetPath, targetName: targetName) {
                            return .success(())
                        }
                        Thread.sleep(forTimeInterval: 0.08)
                    }
                } else {
                    closeMenu(menu: menu, fallbackButton: btn)
                }
            }
        }

        // 2. Use sanctioned LaunchServices public.item open (-g keeps focus in Antigravity)
        guard launchOpenInBackground(path: targetPath) else {
            return .failure(.uiActionFailed("launchservices_folder_open_failed:\(targetName)"))
        }
        var attemptedAutoApproveAt: Date?
        var deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if hasFolderChip(in: win, targetPath: targetPath, targetName: targetName) {
                return .success(())
            }
            if let promptWin = findFolderPermissionPromptWindow(app: app, folderName: targetName) {
                if attemptedAutoApproveAt == nil {
                    if pressAllowButton(in: promptWin) {
                        let now = Date()
                        attemptedAutoApproveAt = now
                        deadline = now.addingTimeInterval(3.0)
                        Thread.sleep(forTimeInterval: 0.15)
                        continue
                    }
                    return .failure(.uiActionFailed(
                        "folder_permission_required: Gemini.app is asking 'Allow Gemini to access files in \(targetName)?' and auto-approve failed."
                    ))
                } else if let pressedAt = attemptedAutoApproveAt, Date().timeIntervalSince(pressedAt) >= 1.5 {
                    return .failure(.uiActionFailed(
                        "folder_permission_required: Gemini.app is asking 'Allow Gemini to access files in \(targetName)?' and auto-approve did not dismiss the prompt."
                    ))
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return .failure(.uiActionFailed("folder_chip_not_verified:\(targetName)"))
    }

    public func attachFiles(pid: pid_t, paths: [String], timeout: TimeInterval = 15.0) -> Result<Void, DriverError> {
        guard !paths.isEmpty else { return .success(()) }
        let app = appElement(pid: pid)
        guard let win = ensureMainWindowSilent(app: app, pid: pid) else {
            return .failure(.windowNotFound)
        }

        for rawPath in paths {
            let resolvedURL = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), !isDir.boolValue else {
                return .failure(.fileNotFound(resolvedURL.path))
            }
            let fileName = resolvedURL.lastPathComponent
            guard launchOpenInBackground(path: resolvedURL.path) else {
                return .failure(.uiActionFailed("launchservices_file_open_failed:\(fileName)"))
            }

            // Wait for attachment chip (`AXStaticText val="<fileName>"`) and for upload indicator to finish.
            let start = Date()
            let deadline = start.addingTimeInterval(max(3.0, timeout))
            var sawChip = false
            while Date() < deadline {
                let (chipPresent, uploading) = attachmentUploadState(in: win, fileName: fileName)
                if chipPresent {
                    sawChip = true
                }
                if sawChip && !uploading && Date().timeIntervalSince(start) >= 0.4 {
                    break
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            let (finalChip, stillUploading) = attachmentUploadState(in: win, fileName: fileName)
            if !finalChip {
                return .failure(.uiActionFailed("file_attach_not_verified:\(fileName)"))
            }
            if stillUploading {
                return .failure(.uiActionFailed("file_upload_timeout:\(fileName)"))
            }
        }
        return .success(())
    }

    private func launchOpenInBackground(path: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-b", AppConstants.geminiBundleID, "--", path]
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func containsConfirmationCard(_ root: AXUIElement) -> Bool {
        var found = false
        walk(root, skipOutline: true, maxDepth: 16, maxNodes: 1500) { el, _ in
            let ident = stringAttr(el, kAXIdentifierAttribute)
            if !ident.isEmpty && Self.confirmationCardTokens.contains(where: { ident.contains($0) }) {
                found = true
                return true
            }
            return false
        }
        return found
    }

    private func findFolderPermissionPromptWindow(app: AXUIElement, folderName: String) -> AXUIElement? {
        func containsPrompt(_ root: AXUIElement) -> Bool {
            var matched = false
            walk(root, skipOutline: true, maxDepth: 16, maxNodes: 1500) { el, role in
                if role == "AXStaticText" || role == "AXHeading" {
                    let v = stringAttr(el, kAXValueAttribute)
                    let d = stringAttr(el, kAXDescriptionAttribute)
                    let t = stringAttr(el, kAXTitleAttribute)
                    for txt in [v, d, t] where !txt.isEmpty {
                        if txt.contains("Allow Gemini to access files in") && txt.contains(folderName) {
                            matched = true
                            return true
                        }
                    }
                }
                return false
            }
            return matched
        }

        let mainWin = findMainWindow(app: app)
        for win in asAXElements(copyAttr(app, kAXWindowsAttribute)) {
            for sheet in asAXElements(copyAttr(win, "AXSheets")) {
                if containsPrompt(sheet) && !containsConfirmationCard(sheet) { return sheet }
            }
            if let sheet = findFirst(in: win, skipOutline: true, maxDepth: 10, matching: { _, role in
                role == "AXSheet"
            }), containsPrompt(sheet) && !containsConfirmationCard(sheet) {
                return sheet
            }
            let isSeparateDialog = stringAttr(win, kAXSubroleAttribute) != "AXStandardWindow"
                || (mainWin.map { !CFEqual(win, $0) } ?? true)
            if isSeparateDialog && containsPrompt(win) && !containsConfirmationCard(win) {
                return win
            }
        }
        return nil
    }

    private func pressAllowButton(in promptContainer: AXUIElement) -> Bool {
        func buttonLabel(_ btn: AXUIElement) -> String {
            let t = stringAttr(btn, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
            let d = stringAttr(btn, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if !d.isEmpty { return d }
            for child in children(of: btn) {
                let v = stringAttr(child, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { return v }
            }
            return ""
        }

        guard let allowBtn = findFirst(in: promptContainer, skipOutline: true, maxDepth: 16, matching: { el, role in
            guard role == "AXButton" else { return false }
            return buttonLabel(el).caseInsensitiveCompare("Allow") == .orderedSame
                && boolAttr(el, kAXEnabledAttribute, default: true)
        }) else {
            return false
        }
        return perform(kAXPressAction, on: allowBtn) == .success
    }

    private func attachmentUploadState(in win: AXUIElement, fileName: String) -> (chipPresent: Bool, uploading: Bool) {
        var chipPresent = false
        var uploading = false
        walk(win, skipOutline: true, maxDepth: 14, maxNodes: 2500) { el, role in
            if role == "AXBusyIndicator" {
                let desc = stringAttr(el, kAXDescriptionAttribute).lowercased()
                if desc.contains("upload") || desc.isEmpty {
                    uploading = true
                }
                return false
            }
            if role == "AXStaticText" || role == "AXButton" {
                let v = stringAttr(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                let d = stringAttr(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                let t = stringAttr(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if v == fileName || d == fileName || t == fileName {
                    chipPresent = true
                }
            }
            return false
        }
        return (chipPresent, uploading)
    }

    private func hasFolderChip(in win: AXUIElement, targetPath: String, targetName: String) -> Bool {
        var found = false
        walk(win, skipOutline: true, maxDepth: 14, maxNodes: 2500) { el, role in
            let ident = stringAttr(el, kAXIdentifierAttribute).lowercased()
            let desc = stringAttr(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let title = stringAttr(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = stringAttr(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)

            if role == "AXButton" && ["folders", "attach", "remove"].contains(desc.lowercased()) {
                return false
            }
            for cand in [desc, title, val] where !cand.isEmpty {
                if cand == targetName || cand == targetPath
                    || cand == "Connected folder: \(targetName)"
                    || cand == "Remove \(targetName)" {
                    found = true
                    return true
                }
                if cand.hasPrefix("/") || cand.hasPrefix("~/") {
                    let p = URL(fileURLWithPath: (cand as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
                    if p == targetPath {
                        found = true
                        return true
                    }
                }
            }
            if ident.contains("folder") && ident.contains("chip") {
                for child in children(of: el) {
                    let txt = stringAttr(child, kAXValueAttribute).isEmpty
                        ? stringAttr(child, kAXTitleAttribute)
                        : stringAttr(child, kAXValueAttribute)
                    if txt.trimmingCharacters(in: .whitespacesAndNewlines) == targetName {
                        found = true
                        return true
                    }
                }
            }
            return false
        }
        return found
    }

    private func findFolderMenuButton(in win: AXUIElement) -> AXUIElement? {
        findFirst(in: win, skipOutline: true, maxDepth: 12, matching: { el, role in
            guard role == "AXButton" || role == "AXMenuButton" else { return false }
            let d = stringAttr(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let t = stringAttr(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return d == "folders" || t == "folders"
        })
    }

    private func openMenuItems(app: AXUIElement, win: AXUIElement, button: AXUIElement) -> (AXUIElement?, [AXUIElement]) {
        // AXPress on a popup menu button can block until the menu closes; trigger on a helper queue.
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            _ = self.perform(kAXPressAction, on: button)
        }

        var menuEl: AXUIElement?
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            menuEl = findFirst(in: button, skipOutline: false, maxDepth: 4) { _, role in role == "AXMenu" }
                ?? findFirst(in: win, skipOutline: true, maxDepth: 10) { _, role in role == "AXMenu" }
            if menuEl == nil {
                for w in asAXElements(copyAttr(app, kAXWindowsAttribute)) {
                    if let m = findFirst(in: w, skipOutline: true, maxDepth: 8, matching: { _, role in role == "AXMenu" }) {
                        menuEl = m
                        break
                    }
                }
            }
            if menuEl != nil { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard let menu = menuEl else { return (nil, []) }

        var items: [AXUIElement] = []
        walk(menu, skipOutline: false, maxDepth: 8, maxNodes: 300) { el, role in
            if role == "AXMenuItem" {
                items.append(el)
            }
            return false
        }
        return (menu, items)
    }

    private func extractFolderLabels(from items: [AXUIElement]) -> [(label: String, element: AXUIElement)] {
        let nonFolderItems: Set<String> = [
            "choose folder", "choose folder...", "choose folder…",
            "add folder", "add folder...", "add folder…",
            "select folder", "select folder...", "select folder…",
            "upload file", "upload files", "upload files...", "upload files…",
            "add files", "add files...", "add files…",
            "take screenshot", "share screen", "google drive",
            "import code", "folders", "recent folders", "connected folders",
        ]
        var results: [(String, AXUIElement)] = []
        for item in items {
            let title = stringAttr(item, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = stringAttr(item, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let label = !title.isEmpty ? title : desc
            guard !label.isEmpty else { continue }
            if nonFolderItems.contains(label.lowercased()) { continue }
            if !boolAttr(item, kAXEnabledAttribute, default: true) { continue }
            results.append((label, item))
        }
        return results
    }

    private func closeMenu(menu: AXUIElement?, fallbackButton: AXUIElement) {
        if let menu {
            _ = perform(kAXCancelAction, on: menu)
        }
        _ = perform(kAXCancelAction, on: fallbackButton)
    }

    public func focusGemini(pid: pid_t, chatTitle: String?) -> Bool {
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateIgnoringOtherApps])
        }
        if let chatTitle, !chatTitle.isEmpty {
            return openChat(pid: pid, title: chatTitle)
        }
        return true
    }

    public func dumpAccessibilityTree(pid: pid_t, maxDepth: Int = 8) -> String {
        let app = appElement(pid: pid)
        let hidden = boolAttr(app, kAXHiddenAttribute, default: false)
        let rawWindows = asAXElements(copyAttr(app, kAXWindowsAttribute))
        guard let win = ensureMainWindowSilent(app: app, pid: pid) else {
            let winDesc = rawWindows.map { w in
                let role = stringAttr(w, kAXRoleAttribute)
                return CFEqual(w, app) ? "\(role)(eqApp=true)" : role
            }
            return "No main window found for pid \(pid) (hidden=\(hidden), rawWindows=\(rawWindows.count) \(winDesc))"
        }
        var lines: [String] = []
        func recurse(_ el: AXUIElement, depth: Int, ancestors: [AXUIElement]) {
            guard depth <= maxDepth, lines.count < 800 else { return }
            let role = stringAttr(el, kAXRoleAttribute)
            let ident = stringAttr(el, kAXIdentifierAttribute)
            let title = stringAttr(el, kAXTitleAttribute)
            let desc = stringAttr(el, kAXDescriptionAttribute)
            let val = String(stringAttr(el, kAXValueAttribute).prefix(60)).replacingOccurrences(of: "\n", with: "\\n")
            let indent = String(repeating: "  ", count: depth)
            var parts = [role]
            if !ident.isEmpty { parts.append("id=\(ident)") }
            if !title.isEmpty { parts.append("title=\"\(title)\"") }
            if !desc.isEmpty { parts.append("desc=\"\(desc.prefix(60))\"") }
            if !val.isEmpty { parts.append("val=\"\(val)\"") }
            lines.append("\(indent)\(parts.joined(separator: " "))")
            let nextAncestors = ancestors + [el]
            for child in children(of: el) {
                if nextAncestors.contains(where: { CFEqual($0, child) }) { continue }
                recurse(child, depth: depth + 1, ancestors: nextAncestors)
            }
        }
        recurse(win, depth: 0, ancestors: [])
        return lines.joined(separator: "\n")
    }

    // MARK: - Private UI Helpers

    private func findComposer(in win: AXUIElement) -> AXUIElement? {
        findFirst(in: win, skipOutline: true, maxDepth: 14) { el, role in
            guard role == "AXTextArea" else { return false }
            let ident = stringAttr(el, kAXIdentifierAttribute)
            return ident != "settings_search_field" && ident != "gemini_search_text_field"
        }
    }

    private func isSendButton(el: AXUIElement, role: String) -> Bool {
        guard role == "AXButton" else { return false }
        let ident = stringAttr(el, kAXIdentifierAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.ignoredSendButtonIDs.contains(ident) { return false }
        if ident == "send_button" {
            return boolAttr(el, kAXEnabledAttribute, default: true)
        }
        let d = stringAttr(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = stringAttr(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["submit", "send", "send message"].contains(d) || ["submit", "send", "send message"].contains(t) {
            return boolAttr(el, kAXEnabledAttribute, default: true)
        }
        return false
    }

    private func isStopButton(ident: String, desc: String, title: String) -> Bool {
        if ident == "stop_button" || ident == "AGENT_WORK_PANE_STOP_BUTTON" { return true }
        let d = desc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["stop", "stop response", "stop generating"].contains(d)
            || ["stop", "stop response", "stop generating"].contains(t)
    }

    private func hasStopButton(in win: AXUIElement) -> Bool {
        findFirst(in: win, skipOutline: true, maxDepth: 14) { el, role in
            role == "AXButton" && isStopButton(
                ident: stringAttr(el, kAXIdentifierAttribute),
                desc: stringAttr(el, kAXDescriptionAttribute),
                title: stringAttr(el, kAXTitleAttribute)
            )
        } != nil
    }

    private func pressNewChat(app: AXUIElement, win: AXUIElement) -> Bool {
        if Self.newChatTitles.contains(Self.normalizeWindowTitle(stringAttr(win, kAXTitleAttribute))) {
            return true
        }
        if let btn = findFirst(in: win, skipOutline: false, maxDepth: 10, matching: { el, role in
            guard role == "AXButton" else { return false }
            let id = stringAttr(el, kAXIdentifierAttribute).lowercased()
            let d = stringAttr(el, kAXDescriptionAttribute).lowercased()
            let t = stringAttr(el, kAXTitleAttribute).lowercased()
            return id == "new-chat" || id == "new_chat" || id == "actions_bar_new_chat"
                || d == "new chat" || t == "new chat"
        }) {
            if !boolAttr(btn, kAXEnabledAttribute, default: true) { return true }
            if perform(kAXPressAction, on: btn) == .success {
                let deadline = Date().addingTimeInterval(2.0)
                while Date() < deadline {
                    if let cur = findMainWindow(app: app),
                       Self.newChatTitles.contains(Self.normalizeWindowTitle(stringAttr(cur, kAXTitleAttribute))) {
                        return true
                    }
                    Thread.sleep(forTimeInterval: 0.06)
                }
            }
        }
        return Self.newChatTitles.contains(Self.normalizeWindowTitle(stringAttr(win, kAXTitleAttribute)))
    }

    private func ensureTaskMode(in win: AXUIElement) -> Bool {
        func isTaskActive() -> Bool {
            if let btn = findFirst(in: win, skipOutline: true, maxDepth: 12, matching: { el, role in
                role == "AXButton" && stringAttr(el, kAXIdentifierAttribute) == "chat-input-mode-assign"
            }), boolAttr(btn, kAXSelectedAttribute, default: false) {
                return true
            }
            if let ta = findComposer(in: win) {
                let desc = stringAttr(ta, kAXDescriptionAttribute).lowercased()
                if desc.contains("assign a task") || desc.contains("describe a task") { return true }
            }
            return false
        }
        if isTaskActive() { return true }
        guard let btn = findFirst(in: win, skipOutline: true, maxDepth: 12, matching: { el, role in
            role == "AXButton" && (
                stringAttr(el, kAXIdentifierAttribute) == "chat-input-mode-assign"
                    || stringAttr(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines) == "Task"
            )
        }) else {
            return false
        }
        guard perform(kAXPressAction, on: btn) == .success else { return false }
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if isTaskActive() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return isTaskActive()
    }

    private func ensureChatMode(in win: AXUIElement) -> Bool {
        func isChatActive() -> Bool {
            if let btn = findFirst(in: win, skipOutline: true, maxDepth: 12, matching: { el, role in
                role == "AXButton" && (
                    stringAttr(el, kAXIdentifierAttribute) == "chat-input-mode-chat"
                        || stringAttr(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines) == "Chat"
                )
            }), boolAttr(btn, kAXSelectedAttribute, default: false) {
                return true
            }
            if let taskBtn = findFirst(in: win, skipOutline: true, maxDepth: 12, matching: { el, role in
                role == "AXButton" && stringAttr(el, kAXIdentifierAttribute) == "chat-input-mode-assign"
            }), boolAttr(taskBtn, kAXSelectedAttribute, default: false) {
                return false
            }
            if let ta = findComposer(in: win) {
                let desc = stringAttr(ta, kAXDescriptionAttribute).lowercased()
                if desc.contains("assign a task") || desc.contains("describe a task") { return false }
                if desc.contains("ask gemini") || desc.contains("message gemini") { return true }
            }
            return true
        }
        if isChatActive() { return true }
        guard let btn = findFirst(in: win, skipOutline: true, maxDepth: 12, matching: { el, role in
            role == "AXButton" && (
                stringAttr(el, kAXIdentifierAttribute) == "chat-input-mode-chat"
                    || stringAttr(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines) == "Chat"
            )
        }) else {
            return isChatActive()
        }
        guard perform(kAXPressAction, on: btn) == .success else { return false }
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if isChatActive() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return isChatActive()
    }

    private func renameChat(pid: pid_t, from currentTitle: String, to newTitle: String) -> String? {
        guard currentTitle != newTitle else { return newTitle }
        let app = appElement(pid: pid)
        guard let win = findMainWindow(app: app),
              let outline = findSidebarOutline(in: win),
              let targetBtn = sidebarButtons(in: outline).first(where: { $0.1.title == currentTitle })?.0 else {
            return nil
        }
        guard perform("AXShowMenu", on: targetBtn) == .success else { return nil }
        Thread.sleep(forTimeInterval: 0.15)
        guard let renameItem = findFirst(in: win, skipOutline: false, maxDepth: 12, matching: { el, role in
            role == "AXMenuItem" && stringAttr(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines) == "Rename"
        }) else {
            return nil
        }
        guard perform(kAXPressAction, on: renameItem) == .success else { return nil }
        Thread.sleep(forTimeInterval: 0.2)

        guard let tf = findFirst(in: win, skipOutline: false, maxDepth: 14, matching: { el, role in
            role == "AXTextField"
                && stringAttr(el, kAXIdentifierAttribute) != "settings_search_field"
                && stringAttr(el, kAXIdentifierAttribute) != "gemini_search_text_field"
        }) else {
            return nil
        }
        AXUIElementSetAttributeValue(tf, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(tf, kAXValueAttribute as CFString, newTitle as CFString)
        if let okBtn = findFirst(in: win, skipOutline: false, maxDepth: 14, matching: { el, role in
            guard role == "AXButton" else { return false }
            let id = stringAttr(el, kAXIdentifierAttribute)
            let t = stringAttr(el, kAXTitleAttribute)
            return id == "action-button-1" || ["Confirm", "OK", "Save", "Rename"].contains(t)
        }) {
            perform(kAXPressAction, on: okBtn)
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline {
                if let cur = findMainWindow(app: app),
                   Self.normalizeWindowTitle(stringAttr(cur, kAXTitleAttribute)) == newTitle {
                    return newTitle
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        return nil
    }
}
