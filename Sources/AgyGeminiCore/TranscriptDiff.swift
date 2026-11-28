import Foundation

/// Pure-function reply extractor that diffs post-turn AX text blocks against the pre-send baseline.
/// Zero prompt-framing sentinels and zero outbox file-write instructions required.
public enum TranscriptDiff {
    private static let uiChromeExact: Set<String> = [
        "Gemini",
        "Gemini said",
        "Show thinking",
        "Hide thinking",
        "Copy",
        "Copy response",
        "Export to Docs",
        "Send feedback",
        "Good response",
        "Bad response",
        "Reply",
        "Try again",
        "Completed",
        "Working",
        "Ask Gemini",
        "Assign a task",
        "Describe a task",
        "Message Gemini",
        "Chat",
        "Task",
        "Folders",
        "Submit",
        "Send",
        "Stop",
        "Stop response",
        "Speak to Window",
        "What's next?",
        "What’s next?",
        "Tag me in! What's next?",
        "Tag me in! What’s next?",
        "Gemini is AI and can make mistakes.",
    ]

    public static func isChrome(_ block: String) -> Bool {
        let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if uiChromeExact.contains(trimmed) { return true }
        if trimmed.contains("what's on your mind?") || trimmed.contains("what’s on your mind?") {
            return true
        }
        return false
    }

    /// Extract new reply text that appeared after `baselineBlocks` and after the echoed `sentPrompt`.
    public static func extractReply(
        baselineBlocks: [String],
        currentBlocks: [String],
        sentPrompt: String,
        maxBytes: Int = AppConstants.maxReplyBytes
    ) -> String {
        // 1. Skip common prefix matching the pre-send baseline.
        var idx = 0
        let limit = min(baselineBlocks.count, currentBlocks.count)
        while idx < limit && baselineBlocks[idx] == currentBlocks[idx] {
            idx += 1
        }
        var tail = Array(currentBlocks[idx...])

        // 2. If the user's prompt was echoed at the start of the new tail, strip it.
        let normalizedPrompt = sentPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedPrompt.isEmpty {
            let promptLines = normalizedPrompt
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            // Check exact single-block match for full prompt
            if let firstMatch = tail.firstIndex(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedPrompt
            }) {
                tail = Array(tail[(firstMatch + 1)...])
            } else if !promptLines.isEmpty,
                      tail.count >= promptLines.count,
                      zip(tail, promptLines).allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines) == $1 }) {
                tail = Array(tail[promptLines.count...])
            } else if let firstLine = promptLines.first,
                      let firstMatch = tail.firstIndex(where: {
                          $0.trimmingCharacters(in: .whitespacesAndNewlines) == firstLine
                      }),
                      firstMatch <= 2 {
                tail = Array(tail[(firstMatch + 1)...])
            }
        }

        // 3. Filter UI chrome and collapse consecutive duplicates.
        var cleaned: [String] = []
        for block in tail {
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            if isChrome(trimmed) { continue }
            if cleaned.last == trimmed { continue }
            cleaned.append(trimmed)
        }

        let joined = cleaned.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return clipUTF8(joined, maxBytes: maxBytes)
    }

    /// Check whether `sentPrompt` (or its first 48 chars) appears in new blocks after `baselineBlocks`.
    /// Used to reconcile an uncertain post-press dispatch without re-sending.
    public static func promptAppearedAfterBaseline(
        baselineBlocks: [String],
        currentBlocks: [String],
        sentPrompt: String
    ) -> Bool {
        var idx = 0
        let limit = min(baselineBlocks.count, currentBlocks.count)
        while idx < limit && baselineBlocks[idx] == currentBlocks[idx] {
            idx += 1
        }
        let needle = String(sentPrompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
        guard !needle.isEmpty else { return false }
        for block in currentBlocks[idx...] {
            if block.contains(needle) {
                return true
            }
        }
        return false
    }

    public static func clipUTF8(_ text: String, maxBytes: Int) -> String {
        let data = Data(text.utf8)
        guard data.count > maxBytes else { return text }
        let notice = "\n\n[Note: Reply clipped at \(maxBytes) bytes; view full transcript in Gemini.app.]"
        let budget = max(256, maxBytes - Data(notice.utf8).count)
        var end = budget
        while end > 0 && (data[end] & 0xC0) == 0x80 {
            end -= 1
        }
        let prefix = String(decoding: data.prefix(end), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix + notice
    }
}
