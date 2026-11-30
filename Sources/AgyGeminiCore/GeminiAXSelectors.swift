import Foundation

/// Centralized Accessibility identifiers, labels, and tokens for Google Gemini Desktop (`Gemini.app`).
/// Keeping UI selectors in one place makes adapting to Gemini.app updates a single-file change.
enum GeminiAXSelectors {
    /// Per-call AX IPC messaging timeout (seconds) to prevent a stalled Gemini.app UI thread
    /// from freezing the daemon's serial coordinator queue.
    static let axMessagingTimeout: Float = 2.0

    static let sidebarStaticItems: Set<String> = [
        "Library", "Images", "Scheduled", "Students", "More",
        "Notebooks", "Projects", "Schedules", "Skills",
    ]

    static let newChatTitles: Set<String> = ["", "New chat", "New Chat"]

    static let confirmationCardTokens: [String] = [
        "ActionCardRemyConfirmationCard",
        "ActionCardRemyElicitationCard",
        "AgentWaitingForInputRow",
        "InlineConfirmationSlotView",
        "tab_stop_Continue",
    ]

    static let composerPlaceholders: Set<String> = [
        "", "Ask Gemini", "Assign a task", "Describe a task",
        "Message Gemini", "What's next?", "What’s next?",
    ]

    static let ignoredSendButtonIDs: Set<String> = [
        "mic_button", "stc_button", "sidebar_toggle",
        "sidebar_header_search", "tempChat_button",
        "collapse_button", "tab_stop_model_selector",
    ]

    static let standaloneResponseButtonIDs: Set<String> = [
        "copy-button",
        "code-widget-copy-button",
        "code-widget-download-button",
    ]

    static let stopButtonIDs: Set<String> = [
        "stop_button",
        "AGENT_WORK_PANE_STOP_BUTTON",
    ]

    static let searchFieldIDs: Set<String> = [
        "settings_search_field",
        "gemini_search_text_field",
    ]

    static let taskModeButtonID = "chat-input-mode-assign"
    static let chatModeButtonID = "chat-input-mode-chat"
    static let sendButtonID = "send_button"
}
