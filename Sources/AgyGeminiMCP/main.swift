import AgyGeminiCore
import Darwin
import Foundation

// MARK: - LaunchAgent Management

private func launchAgentDir() -> URL {
    if let override = ProcessInfo.processInfo.environment["AGY_GEMINI_LAUNCHAGENT_DIR"], !override.isEmpty {
        return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
}

private func resolvedLabel() -> String {
    let raw = (ProcessInfo.processInfo.environment["AGY_GEMINI_LABEL"] ?? AppConstants.defaultLabel)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let valid = !raw.isEmpty
        && !raw.hasPrefix(".")
        && !raw.contains("..")
        && raw.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "." || scalar == "_" || scalar == "-"
        }
    guard valid else {
        printJSON(["ok": false, "error": "invalid_label", "message": "AGY_GEMINI_LABEL must contain only [A-Za-z0-9._-] and must not start with '.' or contain '..'"], toStderr: true)
        exit(2)
    }
    return raw
}

private func runProcess(_ executable: String, args: [String]) -> (Int32, String, String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = args
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do {
        try proc.run()
        // Drain stdout and stderr concurrently before waitUntilExit() to avoid
        // pipe-buffer deadlocks when child output exceeds ~64 KB.
        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let group = DispatchGroup()
        let outBox = DataBox()
        let errBox = DataBox()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        proc.waitUntilExit()
        group.wait()
        let out = String(decoding: outBox.data, as: UTF8.self)
        let err = String(decoding: errBox.data, as: UTF8.self)
        return (proc.terminationStatus, out, err)
    } catch {
        return (-1, "", "\(error)")
    }
}

private func agentInfo(label: String) -> [String: Any] {
    let plist = launchAgentDir().appendingPathComponent("\(label).plist")
    let (rc, stdout, _) = runProcess("/bin/launchctl", args: ["print", "gui/\(getuid())/\(label)"])
    var loaded = false
    var state = "unloaded"
    var pid: Int?
    if rc == 0 {
        loaded = true
        if let r = stdout.range(of: #"state\s*=\s*(\S+)"#, options: .regularExpression) {
            state = stdout[r].components(separatedBy: "=").last?.trimmingCharacters(in: .whitespaces) ?? "loaded"
        }
        if let r = stdout.range(of: #"\bpid\s*=\s*(\d+)"#, options: .regularExpression),
           let numStr = stdout[r].components(separatedBy: "=").last?.trimmingCharacters(in: .whitespaces),
           let parsed = Int(numStr) {
            pid = parsed
        }
    }
    return [
        "label": label,
        "plist": plist.path,
        "plistExists": FileManager.default.fileExists(atPath: plist.path),
        "loaded": loaded,
        "state": state,
        "pid": pid as Any,
    ]
}

private func resolveDaemonBinary() -> URL {
    let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let dir = exeURL.deletingLastPathComponent()
    let appBin = dir.appendingPathComponent("AgyGeminiDaemon.app/Contents/MacOS/AgyGeminiDaemon")
    if FileManager.default.isExecutableFile(atPath: appBin.path) {
        return appBin
    }
    let sibling = dir.appendingPathComponent("AgyGeminiDaemon")
    if FileManager.default.isExecutableFile(atPath: sibling.path) {
        return sibling
    }
    return appBin
}

private func bootoutAndWait(label: String) {
    _ = runProcess("/bin/launchctl", args: ["bootout", "gui/\(getuid())/\(label)"])
    let deadline = Date().addingTimeInterval(3.0)
    while Date() < deadline {
        if (agentInfo(label: label)["loaded"] as? Bool) != true {
            break
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    Thread.sleep(forTimeInterval: 0.25)
}

private func installService(stateDir: URL, label: String, daemonBin: URL?) -> Int32 {
    let bin = daemonBin ?? resolveDaemonBinary()
    guard FileManager.default.isExecutableFile(atPath: bin.path) else {
        printJSON(["ok": false, "error": "daemon_binary_not_found", "message": "Build AgyGeminiDaemon.app first (expected at \(bin.path))"], toStderr: true)
        return 2
    }
    let logsDir = stateDir.appendingPathComponent("logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let plistURL = launchAgentDir().appendingPathComponent("\(label).plist")
    try? FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let plistDict: [String: Any] = [
        "Label": label,
        "ProgramArguments": [bin.path, "--root", stateDir.path],
        "RunAtLoad": true,
        "KeepAlive": true,
        "ThrottleInterval": 10,
        "ProcessType": "Interactive",
        "WorkingDirectory": stateDir.path,
        "Umask": 0o077,
        "EnvironmentVariables": [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "AGY_GEMINI_ROOT": stateDir.path,
            "AGY_GEMINI_LABEL": label,
        ],
        "StandardOutPath": logsDir.appendingPathComponent("daemon.stdout.log").path,
        "StandardErrorPath": logsDir.appendingPathComponent("daemon.stderr.log").path,
    ]

    if (agentInfo(label: label)["loaded"] as? Bool) == true {
        bootoutAndWait(label: label)
    }
    guard let data = try? PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0) else {
        printJSON(["ok": false, "error": "plist_encode_failed"], toStderr: true)
        return 2
    }
    do {
        try data.write(to: plistURL, options: .atomic)
        chmod(plistURL.path, 0o600)
    } catch {
        printJSON(["ok": false, "error": "plist_write_failed", "message": "\(error)"], toStderr: true)
        return 2
    }
    let (rc, _, stderr) = runProcess("/bin/launchctl", args: ["bootstrap", "gui/\(getuid())", plistURL.path])
    if rc != 0 {
        printJSON(["ok": false, "error": "launchctl_bootstrap_failed", "message": stderr.trimmingCharacters(in: .whitespacesAndNewlines)], toStderr: true)
        return 2
    }
    printJSON(["ok": true, "installed": plistURL.path, "daemonBinary": bin.path, "agent": agentInfo(label: label)])
    return 0
}

private func printJSON(_ obj: Any, toStderr: Bool = false) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        return
    }
    if toStderr {
        fputs(text + "\n", stderr)
    } else {
        print(text)
    }
}

private func encodePretty<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(value), let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

// MARK: - CLI Entrypoint

umask(0o077)
var stateDir = AppConstants.defaultStateDir()
var rawArgs = Array(CommandLine.arguments.dropFirst())

if rawArgs.count >= 2, rawArgs[0] == "--root" {
    stateDir = URL(fileURLWithPath: rawArgs[1]).standardizedFileURL
    rawArgs.removeFirst(2)
}

private func printUsage(to stream: UnsafeMutablePointer<FILE>) {
    fputs("Usage: agy-gemini [--root <dir>] <mcp|context-mcp|doctor|chats|folders|chat|run|task|dump-ax|service|--version|--help>\n", stream)
}

guard let cmd = rawArgs.first else {
    printUsage(to: stderr)
    exit(2)
}
let rest = Array(rawArgs.dropFirst())
let socketURL = AppConstants.defaultSocketURL(stateDir: stateDir)

switch cmd {
case "--help", "-h", "help":
    printUsage(to: stdout)
    exit(0)

case "--version", "-v", "version":
    print("\(AppConstants.serverName) \(AppConstants.version)")
    exit(0)

case "mcp":
    // Protect stdout JSON-RPC framing: duplicate stdout for framed writes, redirect fd 1 -> stderr.
    let realOutFD = dup(STDOUT_FILENO)
    guard realOutFD >= 0 else { exit(2) }
    dup2(STDERR_FILENO, STDOUT_FILENO)
    let server = McpStdioServer(socketURL: socketURL, inFD: STDIN_FILENO, outFD: realOutFD)
    let rc = server.serve()
    Darwin.close(realOutFD)
    exit(rc)

case "context-mcp":
    // Stateless stdio MCP server exposing global GEMINI.md / AGENTS.md and installed skills for Gemini.app.
    let realOutFD = dup(STDOUT_FILENO)
    guard realOutFD >= 0 else { exit(2) }
    dup2(STDERR_FILENO, STDOUT_FILENO)
    let server = ContextMcpStdioServer(inFD: STDIN_FILENO, outFD: realOutFD)
    let rc = server.serve()
    Darwin.close(realOutFD)
    exit(rc)

case "doctor":
    let label = resolvedLabel()
    let info = agentInfo(label: label)
    let client = UnixSocketClient(socketURL: socketURL)
    let daemonBin = resolveDaemonBinary()
    if let resp = try? client.send(IPCRequest(op: "status")), resp.ok == true, let st = resp.status {
        let stage: String
        let ready: Bool
        let next: String?
        if !st.axTrusted {
            stage = "accessibility"
            ready = false
            next = "Enable Device Control and Data Access (macOS 27+) or Accessibility (macOS 13-26) in System Settings -> Privacy & Security for: \(daemonBin.path)"
        } else if st.screenLocked {
            stage = "screen"
            ready = false
            next = "Unlock the macOS screen."
        } else if !st.geminiRunning {
            stage = "gemini"
            ready = false
            next = "Launch /Applications/Gemini.app."
        } else {
            stage = "ok"
            ready = true
            next = nil
        }
        printJSON([
            "ready": ready,
            "stage": stage,
            "next": next as Any,
            "socket": socketURL.path,
            "daemonBinary": daemonBin.path,
            "agent": info,
            "status": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(st))) as Any,
        ])
        exit(ready ? 0 : 1)
    } else {
        printJSON([
            "ready": false,
            "stage": "daemon",
            "next": "Start AgyGeminiDaemon (run `agy-gemini service install` or launch AgyGeminiDaemon.app).",
            "socket": socketURL.path,
            "daemonBinary": daemonBin.path,
            "agent": info,
        ])
        exit(1)
    }

case "chats":
    let client = UnixSocketClient(socketURL: socketURL)
    do {
        let resp = try client.send(IPCRequest(op: "list_chats"))
        encodePretty(resp)
        exit(resp.ok == true ? 0 : 1)
    } catch {
        printJSON(["ok": false, "error": "daemon_unavailable", "message": "\(error)"], toStderr: true)
        exit(2)
    }

case "chat":
    var chat: String?
    var message: String?
    var files: [String] = []
    var waitSec: Double? = 60.0
    var i = 0
    while i < rest.count {
        switch rest[i] {
        case "--chat":
            guard i + 1 < rest.count else { fputs("Missing value for --chat\n", stderr); exit(2) }
            chat = rest[i + 1]; i += 2
        case "--message":
            guard i + 1 < rest.count else { fputs("Missing value for --message\n", stderr); exit(2) }
            message = rest[i + 1]; i += 2
        case "--file":
            guard i + 1 < rest.count else { fputs("Missing value for --file\n", stderr); exit(2) }
            files.append(rest[i + 1]); i += 2
        case "--no-wait":
            waitSec = nil; i += 1
        case "--wait":
            if i + 1 < rest.count, let v = Double(rest[i + 1]), v.isFinite, v > 0 {
                waitSec = v; i += 2
            } else if i + 1 < rest.count, !rest[i + 1].hasPrefix("-") {
                fputs("Invalid value for --wait: \(rest[i + 1])\n", stderr); exit(2)
            } else {
                waitSec = 60.0; i += 1
            }
        default:
            fputs("Unknown option for 'chat': \(rest[i])\n", stderr)
            exit(2)
        }
    }
    guard let chat, let message else {
        fputs("Usage: agy-gemini chat --chat <title> --message <text> [--file <path> ...] [--wait <seconds> | --no-wait]\n", stderr)
        exit(2)
    }
    let client = UnixSocketClient(socketURL: socketURL)
    do {
        let resp = try client.send(
            IPCRequest(op: "run_task", chat: chat, prompt: message, mode: .chat, workspace: nil, files: files.isEmpty ? nil : files, createIfMissing: true, waitSeconds: waitSec),
            onProgress: { msg in fputs("[progress] \(msg)\n", stderr) }
        )
        encodePretty(resp)
        exit(resp.ok == true ? 0 : 1)
    } catch {
        printJSON(["ok": false, "error": "daemon_unavailable", "message": "\(error)"], toStderr: true)
        exit(2)
    }

case "run":
    var chat: String?
    var prompt: String?
    var workspace: String?
    var files: [String] = []
    var waitSec: Double?
    var i = 0
    while i < rest.count {
        switch rest[i] {
        case "--chat":
            guard i + 1 < rest.count else { fputs("Missing value for --chat\n", stderr); exit(2) }
            chat = rest[i + 1]; i += 2
        case "--prompt":
            guard i + 1 < rest.count else { fputs("Missing value for --prompt\n", stderr); exit(2) }
            prompt = rest[i + 1]; i += 2
        case "--workspace":
            guard i + 1 < rest.count else { fputs("Missing value for --workspace\n", stderr); exit(2) }
            workspace = rest[i + 1]; i += 2
        case "--file":
            guard i + 1 < rest.count else { fputs("Missing value for --file\n", stderr); exit(2) }
            files.append(rest[i + 1]); i += 2
        case "--wait":
            if i + 1 < rest.count, let v = Double(rest[i + 1]), v.isFinite, v > 0 {
                waitSec = v; i += 2
            } else if i + 1 < rest.count, !rest[i + 1].hasPrefix("-") {
                fputs("Invalid value for --wait: \(rest[i + 1])\n", stderr); exit(2)
            } else {
                waitSec = 60.0; i += 1
            }
        default:
            fputs("Unknown option for 'run': \(rest[i])\n", stderr)
            exit(2)
        }
    }
    guard let chat, let prompt else {
        fputs("Usage: agy-gemini run --chat <title> --prompt <text> [--workspace <dir>] [--file <path> ...] [--wait [seconds]]\n", stderr)
        exit(2)
    }
    let client = UnixSocketClient(socketURL: socketURL)
    do {
        let resp = try client.send(
            IPCRequest(op: "run_task", chat: chat, prompt: prompt, workspace: workspace, files: files.isEmpty ? nil : files, createIfMissing: true, waitSeconds: waitSec),
            onProgress: { msg in fputs("[progress] \(msg)\n", stderr) }
        )
        encodePretty(resp)
        exit(resp.ok == true ? 0 : 1)
    } catch {
        printJSON(["ok": false, "error": "daemon_unavailable", "message": "\(error)"], toStderr: true)
        exit(2)
    }

case "task":
    guard let tid = rest.first, !tid.hasPrefix("-") else {
        fputs("Usage: agy-gemini task <task_id> [--wait <seconds>]\n", stderr)
        exit(2)
    }
    var waitSec: Double?
    if rest.count == 3, rest[1] == "--wait", let v = Double(rest[2]), v.isFinite, v > 0 {
        waitSec = v
    } else if rest.count > 1 {
        fputs("Usage: agy-gemini task <task_id> [--wait <seconds>]\n", stderr)
        exit(2)
    }
    let client = UnixSocketClient(socketURL: socketURL)
    do {
        let req = waitSec != nil
            ? IPCRequest(op: "wait_task", taskId: tid, waitSeconds: waitSec)
            : IPCRequest(op: "get_task", taskId: tid)
        let resp = try client.send(req, onProgress: { msg in fputs("[progress] \(msg)\n", stderr) })
        encodePretty(resp)
        exit(resp.ok == true ? 0 : 1)
    } catch {
        printJSON(["ok": false, "error": "daemon_unavailable", "message": "\(error)"], toStderr: true)
        exit(2)
    }

case "folders":
    let client = UnixSocketClient(socketURL: socketURL)
    do {
        let resp = try client.send(IPCRequest(op: "list_folders"))
        encodePretty(resp)
        exit(resp.ok == true ? 0 : 1)
    } catch {
        printJSON(["ok": false, "error": "daemon_unavailable", "message": "\(error)"], toStderr: true)
        exit(2)
    }

case "dump-ax":
    let client = UnixSocketClient(socketURL: socketURL)
    do {
        let resp = try client.send(IPCRequest(op: "dump_ax"))
        if resp.ok == true, let dump = resp.axDump {
            print(dump)
            exit(0)
        }
        encodePretty(resp)
        exit(1)
    } catch {
        printJSON(["ok": false, "error": "daemon_unavailable", "message": "\(error)"], toStderr: true)
        exit(2)
    }

case "service":
    guard let action = rest.first else {
        fputs("Usage: agy-gemini service <install|uninstall|restart|status>\n", stderr)
        exit(2)
    }
    let label = resolvedLabel()
    switch action {
    case "install":
        var binOverride: URL?
        if rest.count >= 3, rest[1] == "--daemon-bin" {
            binOverride = URL(fileURLWithPath: rest[2]).standardizedFileURL
        }
        exit(installService(stateDir: stateDir, label: label, daemonBin: binOverride))
    case "uninstall":
        let plist = launchAgentDir().appendingPathComponent("\(label).plist")
        _ = runProcess("/bin/launchctl", args: ["bootout", "gui/\(getuid())/\(label)"])
        let removed = (try? FileManager.default.removeItem(at: plist)) != nil
        printJSON(["ok": true, "label": label, "removed": removed, "plist": plist.path])
        exit(0)
    case "restart":
        let plist = launchAgentDir().appendingPathComponent("\(label).plist")
        guard FileManager.default.fileExists(atPath: plist.path) else {
            printJSON(["ok": false, "error": "launchagent_not_installed", "plist": plist.path], toStderr: true)
            exit(2)
        }
        bootoutAndWait(label: label)
        let (rc, _, stderr) = runProcess("/bin/launchctl", args: ["bootstrap", "gui/\(getuid())", plist.path])
        if rc != 0 {
            printJSON(["ok": false, "error": "launchctl_bootstrap_failed", "message": stderr.trimmingCharacters(in: .whitespacesAndNewlines)], toStderr: true)
            exit(2)
        }
        printJSON(["ok": true, "label": label, "agent": agentInfo(label: label)])
        exit(0)
    case "status":
        printJSON(["agent": agentInfo(label: label)])
        exit(0)
    default:
        fputs("Unknown service action: \(action)\n", stderr)
        exit(2)
    }

default:
    fputs("Unknown command: \(cmd)\n", stderr)
    exit(2)
}
