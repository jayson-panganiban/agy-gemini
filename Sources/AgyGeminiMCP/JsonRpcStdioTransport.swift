import Darwin
import Foundation

/// Shared stdio JSON-RPC 2.0 transport and message helpers used by both
/// `McpStdioServer` and `ContextMcpStdioServer`.
final class JsonRpcStdioTransport: @unchecked Sendable {
    static let maxLineBytes = 512 * 1024
    static let supportedVersions: Set<String> = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let defaultVersion = "2025-06-18"

    let inFD: Int32
    let outFD: Int32
    private let logTag: String
    private let writeLock = NSLock()

    init(inFD: Int32, outFD: Int32, logTag: String) {
        self.inFD = inFD
        self.outFD = outFD
        self.logTag = logTag
    }

    /// Reads newline-delimited frames from `inFD`, enforcing `maxLineBytes` and invoking
    /// `onLine` for each non-oversized frame. Returns once EOF or read error occurs.
    func readLoop(onLine: (Data) -> Void) {
        signal(SIGPIPE, SIG_IGN)
        var lineBuf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var droppingOversized = false

        while true {
            let n = Darwin.read(inFD, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 {
                if !droppingOversized && !lineBuf.isEmpty {
                    onLine(lineBuf)
                }
                break
            }

            var start = 0
            while start < n {
                if let nlOffset = chunk[start..<n].firstIndex(of: 0x0A) {
                    if droppingOversized {
                        droppingOversized = false
                        lineBuf.removeAll(keepingCapacity: true)
                    } else {
                        let partCount = nlOffset - start
                        if lineBuf.count + partCount > Self.maxLineBytes {
                            lineBuf.removeAll(keepingCapacity: true)
                            sendFrame(Self.makeError(id: nil, code: -32600, message: "Invalid Request: frame too large"))
                        } else {
                            lineBuf.append(contentsOf: chunk[start..<nlOffset])
                            onLine(lineBuf)
                            lineBuf.removeAll(keepingCapacity: true)
                        }
                    }
                    start = nlOffset + 1
                } else {
                    if !droppingOversized {
                        let partCount = n - start
                        if lineBuf.count + partCount > Self.maxLineBytes {
                            droppingOversized = true
                            lineBuf.removeAll(keepingCapacity: true)
                            sendFrame(Self.makeError(id: nil, code: -32600, message: "Invalid Request: frame too large"))
                        } else {
                            lineBuf.append(contentsOf: chunk[start..<n])
                        }
                    }
                    start = n
                }
            }
        }
    }

    func sendFrame(_ obj: [String: Any], sortedKeys: Bool = false) {
        let options: JSONSerialization.WritingOptions = sortedKeys ? [.sortedKeys] : []
        var data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: obj, options: options)
        } catch {
            fputs("[\(logTag)] failed to encode frame: \(error)\n", stderr)
            return
        }
        data.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(outFD, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    fputs("[\(logTag)] write failed: errno=\(errno)\n", stderr)
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
    }

    static func validRequestID(_ value: Any?) -> Bool {
        guard let value else { return false }
        if value is String { return true }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return false }
            let d = num.doubleValue
            return d.isFinite && floor(d) == d
        }
        return false
    }

    static func requestIDKey(_ value: Any?) -> String? {
        if let s = value as? String { return "s:\(s)" }
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return "i:\(num.int64Value)"
        }
        return nil
    }

    static func makeResult(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func makeError(id: Any?, code: Int, message: String) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": ["code": code, "message": message],
        ]
    }

    static func toolTextResult(_ text: String, isError: Bool) -> [String: Any] {
        [
            "content": [["type": "text", "text": text]],
            "isError": isError,
        ]
    }
}
