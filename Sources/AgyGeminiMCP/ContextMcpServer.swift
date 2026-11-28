import AgyGeminiCore
import Darwin
import Foundation

/// Pure Swift stdlib-only stdio JSON-RPC 2.0 MCP server exposing global Gemini AGENTS.md and installed skills.
final class ContextMcpStdioServer {
    static let serverName = "gemini-context"
    static let serverVersion = AppConstants.version
    static let supportedVersions: Set<String> = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let defaultVersion = "2025-06-18"
    static let maxLineBytes = 512 * 1024
    static let maxListedSupportingFiles = 50
    static let maxFileBytes = 2 * 1024 * 1024

    private enum ContextError: Error, CustomStringConvertible {
        case invalidValue(String)
        case notFound(String)
        case ioError(String)

        var description: String {
            switch self {
            case .invalidValue(let msg), .notFound(let msg), .ioError(let msg):
                return msg
            }
        }
    }

    private struct SkillInfo {
        let slug: String
        let title: String
        let description: String
        let disableModelInvocation: Bool
        let directory: URL
        let skillFile: URL
    }

    private static let readOnlyAnnotations: [String: Any] = [
        "readOnlyHint": true,
        "destructiveHint": false,
        "idempotentHint": true,
        "openWorldHint": false,
    ]

    private static let tools: [[String: Any]] = [
        [
            "name": "get_agents_md",
            "description": "Read the global Gemini AGENTS.md rules and engineering protocol.",
            "inputSchema": [
                "type": "object",
                "properties": [String: Any](),
                "additionalProperties": false,
            ],
            "annotations": readOnlyAnnotations,
        ],
        [
            "name": "list_skills",
            "description": "List installed skills with slug, title, description, and whether supporting files exist. Optionally filter by a case-insensitive substring query.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Optional substring filter matched against slug, title, and description.",
                    ],
                ],
                "additionalProperties": false,
            ],
            "annotations": readOnlyAnnotations,
        ],
        [
            "name": "read_skill",
            "description": "Read a skill's SKILL.md or a supporting file inside that skill's directory.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": [
                        "type": "string",
                        "description": "Skill slug (directory name) returned by list_skills.",
                    ],
                    "path": [
                        "type": "string",
                        "description": "Relative file path inside the skill directory (defaults to 'SKILL.md').",
                    ],
                ],
                "required": ["name"],
                "additionalProperties": false,
            ],
            "annotations": readOnlyAnnotations,
        ],
    ]

    private static let prompts: [[String: Any]] = [
        [
            "name": "load_agents_rules",
            "description": "Load global Gemini AGENTS.md rules into the conversation.",
            "arguments": [[String: Any]](),
        ],
        [
            "name": "load_skill",
            "description": "Load a specific installed Gemini skill (SKILL.md) into the conversation.",
            "arguments": [
                [
                    "name": "name",
                    "description": "Skill slug (directory name).",
                    "required": true,
                ],
            ],
        ],
    ]

    private let inFD: Int32
    private let outFD: Int32
    private let env: [String: String]

    init(inFD: Int32, outFD: Int32, env: [String: String] = ProcessInfo.processInfo.environment) {
        self.inFD = inFD
        self.outFD = outFD
        self.env = env
    }

    // MARK: - Main Loop

    func serve() -> Int32 {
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
                    processRawLine(lineBuf)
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
                            sendFrame(makeError(id: nil, code: -32600, message: "Invalid Request: frame too large"))
                        } else {
                            lineBuf.append(contentsOf: chunk[start..<nlOffset])
                            processRawLine(lineBuf)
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
                            sendFrame(makeError(id: nil, code: -32600, message: "Invalid Request: frame too large"))
                        } else {
                            lineBuf.append(contentsOf: chunk[start..<n])
                        }
                    }
                    start = n
                }
            }
        }
        return 0
    }

    // MARK: - JSON-RPC Framing

    private func processRawLine(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else {
            sendFrame(makeError(id: nil, code: -32700, message: "Parse error: invalid UTF-8"))
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }

        guard let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) else {
            sendFrame(makeError(id: nil, code: -32700, message: "Parse error: invalid JSON"))
            return
        }
        guard let msg = parsed as? [String: Any] else {
            sendFrame(makeError(id: nil, code: -32600, message: "Invalid Request: expected JSON object"))
            return
        }

        let hasID = msg.keys.contains("id")
        if !hasID {
            // JSON-RPC notification; never send a response.
            return
        }

        guard validRequestID(msg["id"]) else {
            sendFrame(makeError(id: nil, code: -32600, message: "Invalid Request: id must be string or integer"))
            return
        }
        let reqID = msg["id"]!

        if (msg["jsonrpc"] as? String) != "2.0" {
            sendFrame(makeError(id: reqID, code: -32600, message: "Invalid Request: jsonrpc must be '2.0'"))
            return
        }
        guard let method = msg["method"] as? String, !method.isEmpty else {
            sendFrame(makeError(id: reqID, code: -32600, message: "Invalid Request: method must be non-empty string"))
            return
        }

        let params: [String: Any]
        if let rawParams = msg["params"] {
            if rawParams is NSNull {
                params = [:]
            } else if let dict = rawParams as? [String: Any] {
                params = dict
            } else {
                sendFrame(makeError(id: reqID, code: -32602, message: "Invalid params: expected object"))
                return
            }
        } else {
            params = [:]
        }

        do {
            let response = try handleRequest(id: reqID, method: method, params: params)
            sendFrame(response)
        } catch {
            fputs("[\(Self.serverName)] error handling message: \(error)\n", stderr)
            sendFrame(makeError(id: reqID, code: -32603, message: "Internal error: \(error)"))
        }
    }

    private func handleRequest(id reqID: Any, method: String, params: [String: Any]) throws -> [String: Any] {
        switch method {
        case "initialize":
            let clientVer = params["protocolVersion"] as? String
            if params["protocolVersion"] != nil && !(params["protocolVersion"] is NSNull) && clientVer == nil {
                return makeError(id: reqID, code: -32602, message: "Invalid protocolVersion")
            }
            let chosen = clientVer.flatMap { Self.supportedVersions.contains($0) ? $0 : nil } ?? Self.defaultVersion
            return makeResult(id: reqID, result: [
                "protocolVersion": chosen,
                "capabilities": [
                    "tools": [String: Any](),
                    "resources": [String: Any](),
                    "prompts": [String: Any](),
                ],
                "serverInfo": ["name": Self.serverName, "version": Self.serverVersion],
                "instructions": "Exposes global Gemini AGENTS.md rules and installed skills. Call get_agents_md when engineering/assessment rules apply, and use list_skills / read_skill to load task-specific skills.",
            ])

        case "ping":
            return makeResult(id: reqID, result: [String: Any]())

        case "tools/list":
            return makeResult(id: reqID, result: ["tools": Self.tools])

        case "tools/call":
            return try handleToolsCall(id: reqID, params: params)

        case "resources/list":
            let skills = try discoverSkills()
            var resources: [[String: Any]] = [
                [
                    "uri": "agents://global",
                    "name": "Global AGENTS.md",
                    "description": "Global Gemini engineering and workflow rules (~/.gemini/AGENTS.md)",
                    "mimeType": "text/markdown",
                ],
            ]
            let slugAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
            for slug in skills.keys.sorted() {
                guard let skill = skills[slug] else { continue }
                let encodedSlug = skill.slug.addingPercentEncoding(withAllowedCharacters: slugAllowed) ?? skill.slug
                resources.append([
                    "uri": "skill://\(encodedSlug)",
                    "name": skill.title,
                    "description": skill.description.isEmpty ? "Skill \(skill.slug)" : skill.description,
                    "mimeType": "text/markdown",
                ])
            }
            return makeResult(id: reqID, result: ["resources": resources])

        case "resources/templates/list":
            return makeResult(id: reqID, result: [
                "resourceTemplates": [
                    [
                        "uriTemplate": "skill://{name}/{path}",
                        "name": "Skill Supporting File",
                        "description": "Read a supporting file inside a skill directory",
                        "mimeType": "text/markdown",
                    ],
                ],
            ])

        case "resources/read":
            return try handleResourcesRead(id: reqID, params: params)

        case "prompts/list":
            return makeResult(id: reqID, result: ["prompts": Self.prompts])

        case "prompts/get":
            return try handlePromptsGet(id: reqID, params: params)

        default:
            return makeError(id: reqID, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - Tool, Resource, Prompt Handlers

    private func unexpectedArgument(_ args: [String: Any], allowed: Set<String>, target: String) -> String? {
        for key in args.keys.sorted() where !allowed.contains(key) {
            return "Unexpected argument '\(key)' for \(target)"
        }
        return nil
    }

    private func handleToolsCall(id reqID: Any, params: [String: Any]) throws -> [String: Any] {
        guard let toolName = params["name"] as? String, !toolName.isEmpty else {
            return makeError(id: reqID, code: -32602, message: "Missing or invalid tool 'name'")
        }
        let arguments: [String: Any]
        if let rawArgs = params["arguments"], !(rawArgs is NSNull) {
            guard let dict = rawArgs as? [String: Any] else {
                return makeError(id: reqID, code: -32602, message: "Tool 'arguments' must be an object")
            }
            arguments = dict
        } else {
            arguments = [:]
        }

        switch toolName {
        case "get_agents_md":
            if let err = unexpectedArgument(arguments, allowed: [], target: "tool 'get_agents_md'") {
                return makeError(id: reqID, code: -32602, message: err)
            }
            do {
                let text = try readAgentsFile()
                return makeResult(id: reqID, result: toolResult(text, isError: false))
            } catch {
                return makeResult(id: reqID, result: toolResult("\(error)", isError: true))
            }

        case "list_skills":
            if let err = unexpectedArgument(arguments, allowed: ["query"], target: "tool 'list_skills'") {
                return makeError(id: reqID, code: -32602, message: err)
            }
            var query: String?
            if let rawQuery = arguments["query"], !(rawQuery is NSNull) {
                guard let q = rawQuery as? String else {
                    return makeError(id: reqID, code: -32602, message: "Argument 'query' must be a string")
                }
                query = q
            }
            let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let skills = try discoverSkills()
            var items: [[String: Any]] = []
            for slug in skills.keys.sorted() {
                guard let skill = skills[slug] else { continue }
                if !needle.isEmpty {
                    let matches = skill.slug.lowercased().contains(needle)
                        || skill.title.lowercased().contains(needle)
                        || skill.description.lowercased().contains(needle)
                    if !matches { continue }
                }
                items.append([
                    "slug": skill.slug,
                    "title": skill.title,
                    "description": skill.description,
                    "disable_model_invocation": skill.disableModelInvocation,
                    "has_supporting_files": !listSupportingFiles(skillDir: skill.directory).isEmpty,
                ])
            }
            let data = try JSONSerialization.data(withJSONObject: items, options: [.sortedKeys])
            let payload = String(decoding: data, as: UTF8.self)
            return makeResult(id: reqID, result: toolResult(payload, isError: false))

        case "read_skill":
            if let err = unexpectedArgument(arguments, allowed: ["name", "path"], target: "tool 'read_skill'") {
                return makeError(id: reqID, code: -32602, message: err)
            }
            guard let name = arguments["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return makeError(id: reqID, code: -32602, message: "Argument 'name' must be a non-empty string")
            }
            let relPath: String
            if let rawPath = arguments["path"], !(rawPath is NSNull) {
                guard let p = rawPath as? String else {
                    return makeError(id: reqID, code: -32602, message: "Argument 'path' must be a string")
                }
                relPath = p
            } else {
                relPath = "SKILL.md"
            }

            let skills = try discoverSkills()
            guard let skill = skills[name] else {
                return makeResult(
                    id: reqID,
                    result: toolResult(
                        "Unknown skill '\(name)'. Call list_skills to inspect available skill slugs.",
                        isError: true
                    )
                )
            }

            let target: URL
            var content: String
            do {
                target = try resolveSkillFile(skillDir: skill.directory, relPath: relPath)
                content = try readUTF8File(at: target)
            } catch {
                return makeResult(id: reqID, result: toolResult("\(error)", isError: true))
            }

            let canonicalSkillFile = skill.skillFile.resolvingSymlinksInPath().standardizedFileURL
            if target == canonicalSkillFile {
                let supporting = listSupportingFiles(skillDir: skill.directory)
                if !supporting.isEmpty {
                    let listed = supporting.prefix(Self.maxListedSupportingFiles)
                    var lines = listed.map { "- \($0)" }
                    if supporting.count > Self.maxListedSupportingFiles {
                        lines.append("- ... and \(supporting.count - Self.maxListedSupportingFiles) more")
                    }
                    let trimmedContent = trimTrailingWhitespace(content)
                    content = "\(trimmedContent)\n\n---\nSupporting files (pass as `path` to read_skill):\n" + lines.joined(separator: "\n")
                }
            }
            return makeResult(id: reqID, result: toolResult(content, isError: false))

        default:
            return makeError(id: reqID, code: -32602, message: "Unknown tool: \(toolName)")
        }
    }

    private func handleResourcesRead(id reqID: Any, params: [String: Any]) throws -> [String: Any] {
        guard let uri = params["uri"] as? String, !uri.isEmpty else {
            return makeError(id: reqID, code: -32602, message: "Missing or invalid resource 'uri'")
        }

        if uri == "agents://global" {
            do {
                let text = try readAgentsFile()
                return makeResult(id: reqID, result: [
                    "contents": [["uri": uri, "mimeType": "text/markdown", "text": text]],
                ])
            } catch {
                return makeError(id: reqID, code: -32002, message: "\(error)")
            }
        }

        if uri.hasPrefix("skill://") {
            var rest = String(uri.dropFirst("skill://".count))
            if let cutoff = [rest.firstIndex(of: "?"), rest.firstIndex(of: "#")].compactMap({ $0 }).min() {
                rest = String(rest[..<cutoff])
            }
            let rawSlug: String
            let rawSubpath: String
            if let slashIdx = rest.firstIndex(of: "/") {
                rawSlug = String(rest[..<slashIdx])
                rawSubpath = String(rest[rest.index(after: slashIdx)...])
            } else {
                rawSlug = rest
                rawSubpath = ""
            }
            guard let slug = rawSlug.removingPercentEncoding else {
                return makeError(id: reqID, code: -32602, message: "Invalid percent-encoding in resource URI: \(uri)")
            }
            guard !slug.isEmpty else {
                return makeError(id: reqID, code: -32002, message: "Invalid skill resource URI: \(uri)")
            }
            let relPath: String
            if rawSubpath.isEmpty {
                relPath = "SKILL.md"
            } else {
                guard let decoded = rawSubpath.removingPercentEncoding else {
                    return makeError(id: reqID, code: -32602, message: "Invalid percent-encoding in resource URI: \(uri)")
                }
                relPath = decoded
            }

            let skills = try discoverSkills()
            guard let skill = skills[slug] else {
                return makeError(id: reqID, code: -32002, message: "Skill resource not found: \(uri)")
            }

            do {
                let target = try resolveSkillFile(skillDir: skill.directory, relPath: relPath)
                let text = try readUTF8File(at: target)
                let ext = target.pathExtension.lowercased()
                let mimeType = (ext == "md" || ext == "markdown") ? "text/markdown" : "text/plain"
                return makeResult(id: reqID, result: [
                    "contents": [["uri": uri, "mimeType": mimeType, "text": text]],
                ])
            } catch let err as ContextError {
                switch err {
                case .invalidValue:
                    return makeError(id: reqID, code: -32602, message: "\(err)")
                case .notFound, .ioError:
                    return makeError(id: reqID, code: -32002, message: "\(err)")
                }
            } catch {
                return makeError(id: reqID, code: -32002, message: "\(error)")
            }
        }

        return makeError(id: reqID, code: -32002, message: "Unknown resource URI: \(uri)")
    }

    private func handlePromptsGet(id reqID: Any, params: [String: Any]) throws -> [String: Any] {
        guard let promptName = params["name"] as? String, !promptName.isEmpty else {
            return makeError(id: reqID, code: -32602, message: "Missing or invalid prompt 'name'")
        }
        let arguments: [String: Any]
        if let rawArgs = params["arguments"], !(rawArgs is NSNull) {
            guard let dict = rawArgs as? [String: Any] else {
                return makeError(id: reqID, code: -32602, message: "Prompt 'arguments' must be an object")
            }
            arguments = dict
        } else {
            arguments = [:]
        }

        switch promptName {
        case "load_agents_rules":
            if let err = unexpectedArgument(arguments, allowed: [], target: "prompt 'load_agents_rules'") {
                return makeError(id: reqID, code: -32602, message: err)
            }
            do {
                let text = try readAgentsFile()
                return makeResult(id: reqID, result: [
                    "description": "Global Gemini AGENTS.md rules",
                    "messages": [["role": "user", "content": ["type": "text", "text": text]]],
                ])
            } catch {
                return makeError(id: reqID, code: -32002, message: "\(error)")
            }

        case "load_skill":
            if let err = unexpectedArgument(arguments, allowed: ["name"], target: "prompt 'load_skill'") {
                return makeError(id: reqID, code: -32602, message: err)
            }
            guard let skillName = arguments["name"] as? String, !skillName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return makeError(id: reqID, code: -32602, message: "Missing required prompt argument 'name'")
            }
            let skills = try discoverSkills()
            guard let skill = skills[skillName] else {
                return makeError(id: reqID, code: -32602, message: "Unknown skill: \(skillName)")
            }
            do {
                let resolvedSkillFile = try resolveSkillFile(skillDir: skill.directory, relPath: "SKILL.md")
                let text = try readUTF8File(at: resolvedSkillFile)
                return makeResult(id: reqID, result: [
                    "description": skill.description.isEmpty ? skill.title : skill.description,
                    "messages": [["role": "user", "content": ["type": "text", "text": text]]],
                ])
            } catch {
                return makeError(id: reqID, code: -32002, message: "\(error)")
            }

        default:
            return makeError(id: reqID, code: -32602, message: "Unknown prompt: \(promptName)")
        }
    }

    // MARK: - AGENTS.md & Skill Discovery

    private func expandPath(_ raw: String) -> URL {
        URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL
    }

    private func agentsPath() -> URL {
        expandPath(env["GEMINI_AGENTS_PATH"] ?? "~/.gemini/AGENTS.md")
    }

    private func readAgentsFile() throws -> String {
        let url = agentsPath().resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw ContextError.notFound("AGENTS.md not found at \(url.path)")
        }
        return try readUTF8File(at: url)
    }

    private func readUTF8File(at url: URL) throws -> String {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > Int64(Self.maxFileBytes) {
            throw ContextError.ioError("File exceeds maximum size of \(Self.maxFileBytes) bytes: \(url.path)")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ContextError.ioError("Failed to read \(url.path): \(error.localizedDescription)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ContextError.ioError("File is not valid UTF-8: \(url.path)")
        }
        return text
    }

    private func skillRoots() throws -> [URL] {
        if let dirsOverride = env["GEMINI_SKILLS_DIRS"], !dirsOverride.isEmpty {
            return dirsOverride
                .split(separator: ":")
                .map(String.init)
                .filter { !$0.isEmpty }
                .map(expandPath)
        }

        let configOverride = env["GEMINI_SKILLS_CONFIG"] ?? ""
        let configPath = expandPath(configOverride.isEmpty ? "~/.gemini/config/skills.json" : configOverride)
        if !configOverride.isEmpty && !FileManager.default.fileExists(atPath: configPath.path) {
            throw ContextError.invalidValue("Skills config not found: \(configPath.path)")
        }
        if FileManager.default.fileExists(atPath: configPath.path) {
            let data: Data
            let parsed: Any
            do {
                data = try Data(contentsOf: configPath)
                parsed = try JSONSerialization.jsonObject(with: data)
            } catch {
                throw ContextError.invalidValue("Failed to parse skills config \(configPath.path): \(error.localizedDescription)")
            }
            guard let dict = parsed as? [String: Any], let entries = dict["entries"] as? [Any] else {
                throw ContextError.invalidValue("Invalid skills config schema in \(configPath.path): expected object with 'entries' list")
            }
            var roots: [URL] = []
            for (idx, rawEntry) in entries.enumerated() {
                guard let entry = rawEntry as? [String: Any],
                      let pathStr = entry["path"] as? String,
                      !pathStr.isEmpty else {
                    throw ContextError.invalidValue("Invalid entry at index \(idx) in \(configPath.path): expected non-empty string 'path'")
                }
                roots.append(expandPath(pathStr))
            }
            return roots
        }

        return [
            expandPath("~/.agents/skills"),
            expandPath("~/.gemini/skills"),
        ]
    }

    private func discoverSkills() throws -> [String: SkillInfo] {
        let fm = FileManager.default
        var skills: [String: SkillInfo] = [:]

        for root in try skillRoots() {
            var rootIsDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
                fputs("[\(Self.serverName)] warning: skill root not found: \(root.path)\n", stderr)
                continue
            }

            let rootSkillFile = root.appendingPathComponent("SKILL.md")
            var rootSkillIsDir: ObjCBool = false
            let candidates: [URL]
            if fm.fileExists(atPath: rootSkillFile.path, isDirectory: &rootSkillIsDir), !rootSkillIsDir.boolValue {
                candidates = [root]
            } else {
                do {
                    let children = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    candidates = children.sorted { $0.lastPathComponent < $1.lastPathComponent }
                } catch {
                    fputs("[\(Self.serverName)] warning: failed to read skill root \(root.path): \(error.localizedDescription)\n", stderr)
                    continue
                }
            }

            for entry in candidates {
                let name = entry.lastPathComponent
                if name.hasPrefix(".") { continue }
                var entryIsDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &entryIsDir), entryIsDir.boolValue else {
                    continue
                }
                let rawSkillFile = entry.appendingPathComponent("SKILL.md")
                var sfIsDir: ObjCBool = false
                guard fm.fileExists(atPath: rawSkillFile.path, isDirectory: &sfIsDir), !sfIsDir.boolValue else {
                    continue
                }

                let skillFile: URL
                let text: String
                do {
                    skillFile = try resolveSkillFile(skillDir: entry, relPath: "SKILL.md")
                    text = try readUTF8File(at: skillFile)
                } catch {
                    fputs("[\(Self.serverName)] warning: failed to read \(rawSkillFile.path): \(error)\n", stderr)
                    continue
                }
                let frontmatter = Self.parseFrontmatter(text)
                let title = (frontmatter["name"].flatMap { $0.isEmpty ? nil : $0 }) ?? name
                let desc = frontmatter["description"] ?? ""
                let disableModel = frontmatter["disable-model-invocation"]?.lowercased() == "true"

                skills[name] = SkillInfo(
                    slug: name,
                    title: title,
                    description: desc,
                    disableModelInvocation: disableModel,
                    directory: entry,
                    skillFile: skillFile
                )
            }
        }
        return skills
    }

    // MARK: - Path Confinement & Supporting Files

    private func resolveSkillFile(skillDir: URL, relPath: String) throws -> URL {
        if relPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || relPath.contains("\0") {
            throw ContextError.invalidValue("Path must be a non-empty relative path")
        }
        if relPath.hasPrefix("/") {
            throw ContextError.invalidValue("Absolute paths are not allowed: \(relPath)")
        }

        let rootResolved = skillDir.resolvingSymlinksInPath().standardizedFileURL
        let joined = rootResolved.appendingPathComponent(relPath).standardizedFileURL
        let target = joined.resolvingSymlinksInPath().standardizedFileURL

        let rootPrefix = rootResolved.path.hasSuffix("/") ? rootResolved.path : rootResolved.path + "/"
        if target.path != rootResolved.path && !target.path.hasPrefix(rootPrefix) {
            throw ContextError.invalidValue("Path escapes skill directory: \(relPath)")
        }
        if target.path == rootResolved.path {
            throw ContextError.notFound("Skill file not found: \(relPath)")
        }
        let canonicalRel = String(target.path.dropFirst(rootPrefix.count))
        if canonicalRel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
            throw ContextError.invalidValue("Hidden files are not allowed: \(relPath)")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir), !isDir.boolValue else {
            throw ContextError.notFound("Skill file not found: \(relPath)")
        }
        return target
    }

    private func listSupportingFiles(skillDir: URL) -> [String] {
        let fm = FileManager.default
        let rootResolved = skillDir.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = rootResolved.path.hasSuffix("/") ? rootResolved.path : rootResolved.path + "/"
        var files: [String] = []
        var stack: [(URL, String)] = [(rootResolved, "")]

        while let (dir, relPrefix) = stack.popLast() {
            let dirEntries: [URL]
            do {
                dirEntries = try fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey],
                    options: []
                )
            } catch {
                fputs("[\(Self.serverName)] warning: failed to list directory \(dir.path): \(error.localizedDescription)\n", stderr)
                continue
            }
            let entries = dirEntries.sorted { $0.lastPathComponent < $1.lastPathComponent }

            var subdirs: [(URL, String)] = []
            for entry in entries {
                let name = entry.lastPathComponent
                if name.hasPrefix(".") { continue }
                let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"

                let vals: URLResourceValues
                do {
                    vals = try entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
                } catch {
                    fputs("[\(Self.serverName)] warning: failed to inspect \(entry.path): \(error.localizedDescription)\n", stderr)
                    continue
                }
                let isSymlink = vals.isSymbolicLink == true
                if isSymlink {
                    let resolved = entry.resolvingSymlinksInPath().standardizedFileURL
                    var targetIsDir: ObjCBool = false
                    guard resolved.path.hasPrefix(rootPrefix),
                          fm.fileExists(atPath: resolved.path, isDirectory: &targetIsDir),
                          !targetIsDir.boolValue else {
                        continue
                    }
                    if rel != "SKILL.md" {
                        files.append(rel)
                    }
                } else if vals.isDirectory == true {
                    subdirs.append((entry, rel))
                } else if vals.isRegularFile == true {
                    if rel != "SKILL.md" {
                        files.append(rel)
                    }
                }
            }
            for sub in subdirs.reversed() {
                stack.append(sub)
            }
        }
        return files.sorted()
    }

    // MARK: - YAML Frontmatter Parser

    static func parseFrontmatter(_ text: String) -> [String: String] {
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let lines = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard !lines.isEmpty, trimTrailingWhitespace(lines[0]) == "---" else { return [:] }

        var endIdx = -1
        for i in 1..<lines.count where trimTrailingWhitespace(lines[i]) == "---" {
            endIdx = i
            break
        }
        guard endIdx != -1 else { return [:] }

        let fmLines = Array(lines[1..<endIdx])
        var result: [String: String] = [:]
        var idx = 0

        while idx < fmLines.count {
            let line = fmLines[idx]
            let stripped = line.trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty || stripped.hasPrefix("#") {
                idx += 1
                continue
            }
            if let first = line.first, first.isWhitespace || first == "-" {
                idx += 1
                continue
            }
            guard let colonIdx = line.firstIndex(of: ":") else {
                idx += 1
                continue
            }
            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if key.isEmpty {
                idx += 1
                continue
            }

            if val == ">" || val == ">-" || val == "|" || val == "|-" {
                let folded = val.hasPrefix(">")
                let (parsedVal, nextIdx) = consumeBlockScalar(fmLines, startIdx: idx + 1, folded: folded)
                result[key] = parsedVal
                idx = nextIdx
                continue
            }

            if val.isEmpty {
                idx += 1
                while idx < fmLines.count {
                    let nxt = fmLines[idx]
                    if nxt.trimmingCharacters(in: .whitespaces).isEmpty
                        || (nxt.first?.isWhitespace == true)
                        || nxt.hasPrefix("-") {
                        idx += 1
                    } else {
                        break
                    }
                }
                continue
            }

            result[key] = unquoteScalar(val)
            idx += 1
        }
        return result
    }

    private static func unquoteScalar(_ val: String) -> String {
        if val.count >= 2, val.first == "\"", val.last == "\"" {
            let chars = Array(val.dropFirst().dropLast())
            var out = ""
            var i = 0
            while i < chars.count {
                if chars[i] == "\\", i + 1 < chars.count {
                    let nxt = chars[i + 1]
                    if nxt == "\"" || nxt == "\\" {
                        out.append(nxt)
                        i += 2
                        continue
                    }
                    if nxt == "n" {
                        out.append("\n")
                        i += 2
                        continue
                    }
                }
                out.append(chars[i])
                i += 1
            }
            return out
        }

        if val.count >= 2, val.first == "'", val.last == "'" {
            let inner = String(val.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'").replacingOccurrences(of: "\\'", with: "'")
        }

        return val
    }

    private static func consumeBlockScalar(_ lines: [String], startIdx: Int, folded: Bool) -> (String, Int) {
        var collected: [String] = []
        var idx = startIdx
        while idx < lines.count {
            let line = lines[idx]
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                collected.append("")
                idx += 1
                continue
            }
            if line.first?.isWhitespace == true {
                collected.append(line)
                idx += 1
                continue
            }
            break
        }

        let nonEmpty = collected.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return ("", idx) }

        let baseIndent = nonEmpty.map { line -> Int in
            line.prefix(while: { $0 == " " || $0 == "\t" }).count
        }.min() ?? 0

        let dedented = collected.map { line -> String in
            line.isEmpty ? "" : String(line.dropFirst(min(baseIndent, line.count)))
        }

        if !folded {
            return (dedented.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), idx)
        }

        var paragraphs: [String] = []
        var current: [String] = []
        for line in dedented {
            let stripped = line.trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty {
                if !current.isEmpty {
                    paragraphs.append(current.joined(separator: " "))
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(stripped)
            }
        }
        if !current.isEmpty {
            paragraphs.append(current.joined(separator: " "))
        }
        return (paragraphs.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines), idx)
    }

    private static func trimTrailingWhitespace(_ s: String) -> String {
        var end = s.endIndex
        while end > s.startIndex {
            let prev = s.index(before: end)
            if s[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return String(s[..<end])
    }

    private func trimTrailingWhitespace(_ s: String) -> String {
        Self.trimTrailingWhitespace(s)
    }

    // MARK: - JSON-RPC Helpers

    private func validRequestID(_ value: Any?) -> Bool {
        guard let value else { return false }
        if value is String { return true }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return false }
            let d = num.doubleValue
            return d.isFinite && floor(d) == d
        }
        return false
    }

    private func toolResult(_ text: String, isError: Bool) -> [String: Any] {
        [
            "content": [["type": "text", "text": text]],
            "isError": isError,
        ]
    }

    private func makeResult(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func makeError(id: Any?, code: Int, message: String) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": ["code": code, "message": message],
        ]
    }

    private func sendFrame(_ obj: [String: Any]) {
        var data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        } catch {
            fputs("[\(Self.serverName)] failed to encode frame: \(error)\n", stderr)
            return
        }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(outFD, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    fputs("[\(Self.serverName)] write failed: errno=\(errno)\n", stderr)
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
    }
}
