import Foundation

public enum GeminiLogEvent: Sendable, Equatable {
    case turnStarted
    case planReceived
    case toolExecuting(String)
    case streaming
    case turnDone
}

/// Incrementally tails `~/Library/Caches/com.google.GeminiMacOS/Logs/diagnostic*.log` across rotations.
public final class DiagnosticLogTailer: @unchecked Sendable {
    public let logDirectory: URL
    private let lock = NSLock()
    private var currentFile: URL?
    private var fileOffset: UInt64 = 0
    private var lineRemainder: String = ""

    private var dirFD: Int32 = -1
    private var dirSource: DispatchSourceFileSystemObject?

    public init(logDirectory: URL = AppConstants.defaultGeminiLogsDir()) {
        self.logDirectory = logDirectory
    }

    deinit {
        stopWatching()
    }

    public func snapshot() {
        lock.lock()
        defer { lock.unlock() }
        let newest = newestLogLocked()
        currentFile = newest
        lineRemainder = ""
        if let newest, let size = fileSize(newest) {
            fileOffset = size
        } else {
            fileOffset = 0
        }
    }

    public func startWatching(queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) {
        stopWatching()
        let fd = open(logDirectory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .attrib],
            queue: queue
        )
        source.setEventHandler(handler: onChange)
        source.setCancelHandler {
            close(fd)
        }
        lock.lock()
        dirFD = fd
        dirSource = source
        lock.unlock()
        source.resume()
    }

    public func stopWatching() {
        lock.lock()
        let src = dirSource
        dirSource = nil
        dirFD = -1
        lock.unlock()
        src?.cancel()
    }

    /// Reads any newly appended log lines and returns parsed structured events in order.
    public func pollEvents() -> [GeminiLogEvent] {
        lock.lock()
        defer { lock.unlock() }

        let newest = newestLogLocked()
        var chunks: [String] = []

        if let cur = currentFile, let newest, cur != newest {
            if let tail = readDelta(cur, from: fileOffset) {
                chunks.append(tail)
            }
            currentFile = newest
            fileOffset = 0
            lineRemainder = ""
        } else if currentFile == nil, let newest {
            currentFile = newest
            fileOffset = 0
            lineRemainder = ""
        }

        if let cur = currentFile {
            let sz = fileSize(cur) ?? 0
            if sz < fileOffset {
                fileOffset = 0
                lineRemainder = ""
            }
            if sz > fileOffset, let delta = readDelta(cur, from: fileOffset) {
                fileOffset = sz
                chunks.append(delta)
            }
        }

        guard !chunks.isEmpty else { return [] }
        let combined = lineRemainder + chunks.joined()
        var lines = combined.components(separatedBy: .newlines)
        if combined.hasSuffix("\n") {
            lineRemainder = ""
        } else {
            lineRemainder = String((lines.popLast() ?? "").suffix(512))
        }

        var events: [GeminiLogEvent] = []
        for line in lines {
            if let ev = Self.parseLine(line) {
                events.append(ev)
            }
        }
        return events
    }

    public static func parseLine(_ line: String) -> GeminiLogEvent? {
        if line.contains("agentModeTask: succeeded")
            || line.contains("agentModeTask: ended")
            || line.contains("removeStreamingConversation()") {
            return .turnDone
        }
        if let range = line.range(of: "Executing function call") {
            let suffix = line[range.upperBound...]
            if let colon = suffix.firstIndex(of: ":") {
                let tool = suffix[suffix.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !tool.isEmpty {
                    return .toolExecuting(tool)
                }
            }
            return .toolExecuting("tool")
        }
        if line.contains("agentModeTask: planReceived") {
            return .planReceived
        }
        if line.contains("agentModeTask: started") || line.contains("finishSending") {
            return .turnStarted
        }
        if line.contains("addStreamingConversation") {
            return .streaming
        }
        return nil
    }

    private func newestLogLocked() -> URL? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: logDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let matching = entries.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("diagnostic") && name.hasSuffix(".log")
        }
        return matching.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if da != db { return da < db }
            return a.lastPathComponent < b.lastPathComponent
        }
    }

    private func fileSize(_ url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else {
            return nil
        }
        return num.uint64Value
    }

    private func readDelta(_ url: URL, from offset: UInt64) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: offset)
            let data = fh.readDataToEndOfFile()
            guard !data.isEmpty else { return nil }
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }
}
