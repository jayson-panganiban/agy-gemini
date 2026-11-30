import Darwin
import Foundation

public enum IPCError: Error, Sendable {
    case socketPathTooLong(String)
    case bindFailed(Int32)
    case connectFailed(Int32)
    case ioFailed(String)
    case invalidResponse
}

/// POSIX AF_UNIX stream server speaking newline-delimited JSON frames (with streaming progress support).
public final class UnixSocketServer: @unchecked Sendable {
    private static let maxConcurrentClients = 32
    private static let requestReadTimeoutSeconds = 10

    public let socketURL: URL
    private let coordinator: TaskCoordinator
    private let acceptQueue = DispatchQueue(label: "local.agy-gemini.ipc.accept")
    private let clientQueue = DispatchQueue(label: "local.agy-gemini.ipc.clients", attributes: .concurrent)
    private let clientSem = DispatchSemaphore(value: maxConcurrentClients)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    public init(socketURL: URL, coordinator: TaskCoordinator) {
        self.socketURL = socketURL
        self.coordinator = coordinator
    }

    deinit {
        stop()
    }

    public func start() throws {
        signal(SIGPIPE, SIG_IGN)
        let path = socketURL.path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw IPCError.socketPathTooLong(path)
        }
        try? FileManager.default.createDirectory(
            at: socketURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.bindFailed(errno) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            path.withCString { cstr in
                _ = strncpy(ptr, cstr, MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1)
            }
        }

        let oldMask = umask(0o077)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw IPCError.bindFailed(err)
        }
        chmod(path, 0o600)

        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw IPCError.bindFailed(err)
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptNext()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        acceptSource = source
        source.resume()
    }

    public func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        unlink(socketURL.path)
    }

    private func acceptNext() {
        guard listenFD >= 0 else { return }
        let clientFD = Darwin.accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }
        var one: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Self.requestReadTimeoutSeconds, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard clientSem.wait(timeout: .now()) == .success else {
            Self.writeFrame(IPCFrame.error(code: "server_busy", message: "Too many concurrent daemon connections"), to: clientFD)
            Darwin.close(clientFD)
            return
        }
        let sem = clientSem
        clientQueue.async { [weak self] in
            defer { sem.signal() }
            guard let self else {
                Darwin.close(clientFD)
                return
            }
            self.handleClient(fd: clientFD)
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }
        guard let line = Self.readLine(fd: fd, maxBytes: 512 * 1024),
              let req = try? JSONDecoder().decode(IPCRequest.self, from: line) else {
            Self.writeFrame(IPCFrame.error(code: "invalid_ipc_request", message: "Malformed IPC request"), to: fd)
            return
        }

        switch req.op {
        case "status":
            Self.writeFrame(IPCFrame(type: "response", ok: true, status: coordinator.currentStatus()), to: fd)

        case "list_chats":
            switch coordinator.listChats() {
            case .success(let list):
                Self.writeFrame(IPCFrame(type: "response", ok: true, chatList: list), to: fd)
            case .failure(let err):
                Self.writeFrame(IPCFrame.error(code: err.code, message: err.message), to: fd)
            }

        case "run_task":
            guard let chat = req.chat, let prompt = req.prompt else {
                Self.writeFrame(IPCFrame.error(code: "invalid_params", message: "chat and prompt are required"), to: fd)
                return
            }
            switch coordinator.submitTask(
                chatTitle: chat,
                prompt: prompt,
                mode: req.mode ?? .task,
                workspace: req.workspace,
                files: req.files,
                createIfMissing: req.createIfMissing ?? true,
                idempotencyKey: req.idempotencyKey
            ) {
            case .failure(let err):
                Self.writeFrame(IPCFrame.error(code: err.code, message: err.message), to: fd)
            case .success(let task):
                if let waitSec = req.waitSeconds, waitSec > 0 {
                    let finalTask = coordinator.waitForTask(task.taskId, timeoutSeconds: waitSec) { msg in
                        Self.writeFrame(.progress(msg), to: fd)
                    } ?? task
                    Self.writeFrame(IPCFrame(type: "response", ok: true, task: finalTask), to: fd)
                } else {
                    Self.writeFrame(IPCFrame(type: "response", ok: true, task: task), to: fd)
                }
            }

        case "get_task":
            guard let tid = req.taskId else {
                Self.writeFrame(IPCFrame.error(code: "invalid_params", message: "taskId is required"), to: fd)
                return
            }
            guard let task = coordinator.getTask(tid) else {
                Self.writeFrame(IPCFrame.error(code: "task_not_found", message: "Task not found: \(tid)"), to: fd)
                return
            }
            Self.writeFrame(IPCFrame(type: "response", ok: true, task: task), to: fd)

        case "wait_task":
            guard let tid = req.taskId else {
                Self.writeFrame(IPCFrame.error(code: "invalid_params", message: "taskId is required"), to: fd)
                return
            }
            let waitSec = min(300.0, max(0.1, req.waitSeconds ?? 30.0))
            guard let task = coordinator.waitForTask(tid, timeoutSeconds: waitSec, onProgress: { msg in
                Self.writeFrame(.progress(msg), to: fd)
            }) else {
                Self.writeFrame(IPCFrame.error(code: "task_not_found", message: "Task not found: \(tid)"), to: fd)
                return
            }
            Self.writeFrame(IPCFrame(type: "response", ok: true, task: task), to: fd)

        case "read_chat":
            guard let chat = req.chat else {
                Self.writeFrame(IPCFrame.error(code: "invalid_params", message: "chat is required"), to: fd)
                return
            }
            switch coordinator.readChatTranscript(chatTitle: chat) {
            case .success(let text):
                Self.writeFrame(IPCFrame(type: "response", ok: true, transcript: text), to: fd)
            case .failure(let err):
                Self.writeFrame(IPCFrame.error(code: err.code, message: err.message), to: fd)
            }

        case "focus_chat":
            let ok = coordinator.focusChat(req.chat)
            Self.writeFrame(IPCFrame(type: "response", ok: ok), to: fd)

        case "list_folders":
            switch coordinator.listFolders() {
            case .success(let folders):
                Self.writeFrame(IPCFrame(type: "response", ok: true, folders: folders), to: fd)
            case .failure(let err):
                Self.writeFrame(IPCFrame.error(code: err.code, message: err.message), to: fd)
            }

        case "dump_ax":
            switch coordinator.dumpAX() {
            case .success(let dump):
                Self.writeFrame(IPCFrame(type: "response", ok: true, axDump: dump), to: fd)
            case .failure(let err):
                Self.writeFrame(IPCFrame.error(code: err.code, message: err.message), to: fd)
            }

        default:
            Self.writeFrame(IPCFrame.error(code: "unknown_op", message: "Unknown IPC op: \(req.op)"), to: fd)
        }
    }

    static func writeFrame(_ frame: IPCFrame, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(frame) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
    }

    static func readLine(fd: Int32, maxBytes: Int) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < maxBytes {
            let remaining = maxBytes - buffer.count
            let toRead = min(chunk.count, remaining)
            let n = Darwin.read(fd, &chunk, toRead)
            if n == 0 {
                return buffer.isEmpty ? nil : buffer
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if let nlIdx = chunk[0..<n].firstIndex(of: 0x0A) {
                buffer.append(contentsOf: chunk[0..<nlIdx])
                return buffer
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
        return nil
    }
}

/// Client speaking to `AgyGeminiDaemon` over its local `0o600` Unix domain socket.
public final class UnixSocketClient: @unchecked Sendable {
    public let socketURL: URL

    public init(socketURL: URL = AppConstants.defaultSocketURL()) {
        self.socketURL = socketURL
    }

    public func send(
        _ request: IPCRequest,
        timeoutSeconds: TimeInterval? = nil,
        cancelCheck: (@Sendable () -> Bool)? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> IPCFrame {
        signal(SIGPIPE, SIG_IGN)
        let path = socketURL.path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw IPCError.socketPathTooLong(path)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.connectFailed(errno) }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 150_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            path.withCString { cstr in
                _ = strncpy(ptr, cstr, MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1)
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else { throw IPCError.connectFailed(errno) }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        try payload.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw IPCError.ioFailed("write failed: \(errno)")
                }
                if n == 0 { throw IPCError.ioFailed("write failed: EOF") }
                sent += n
            }
        }

        let effectiveTimeout: TimeInterval = timeoutSeconds ?? {
            if let waitSec = request.waitSeconds, waitSec > 0 {
                return min(360.0, waitSec + 20.0)
            }
            return 30.0
        }()
        let deadline = Date().addingTimeInterval(max(1.0, effectiveTimeout))

        var lineBuf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let cancelCheck, cancelCheck() {
                throw IPCError.ioFailed("cancelled")
            }
            if Date() >= deadline {
                throw IPCError.ioFailed("timed out waiting for daemon response")
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    continue
                }
                throw IPCError.ioFailed("read failed: \(errno)")
            }
            if n == 0 {
                throw IPCError.invalidResponse
            }
            lineBuf.append(contentsOf: chunk[0..<n])
            while let nl = lineBuf.firstIndex(of: 0x0A) {
                let line = Data(lineBuf[..<nl])
                lineBuf.removeSubrange(...nl)
                guard !line.isEmpty else { continue }
                let frame = try JSONDecoder().decode(IPCFrame.self, from: line)
                if frame.type == "progress" {
                    if let msg = frame.progressMessage {
                        onProgress?(msg)
                    }
                    continue
                }
                return frame
            }
        }
    }
}
