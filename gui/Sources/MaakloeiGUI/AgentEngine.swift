import Foundation
import Observation

struct ToolCall: Codable, Sendable {
    struct FunctionCall: Codable, Sendable {
        let name: String
        let arguments: String
    }

    let id: String
    let type: String
    let function: FunctionCall
}

struct APIMessage: Codable, Sendable {
    let role: String
    let content: String?
    let toolCalls: [ToolCall]?
    let toolCallId: String?

    enum CodingKeys: String, CodingKey {
        case role
        case content
        case toolCalls = "tool_calls"
        case toolCallId = "tool_call_id"
    }
}

struct Usage: Codable, Sendable {
    var promptTokens: Int = 0
    var completionTokens: Int = 0
    var totalTokens: Int = 0

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }

    mutating func add(_ other: Usage?) {
        guard let other else { return }
        promptTokens += other.promptTokens
        completionTokens += other.completionTokens
        totalTokens += other.totalTokens
    }
}

struct ChatCompletionResponse: Codable, Sendable {
    struct Choice: Codable, Sendable {
        let message: APIMessage
    }

    let choices: [Choice]
    let usage: Usage?
}

struct ModelsResponse: Codable, Sendable {
    struct ModelItem: Codable, Sendable {
        let id: String
    }

    let data: [ModelItem]
}

struct ChatEntry: Identifiable, Codable {
    enum Kind: Codable {
        case user(String)
        case assistant(text: String, elapsed: TimeInterval, usage: Usage)
        case tool(name: String, arguments: String, output: String, isRunning: Bool, duration: TimeInterval?)
        case status(String, isError: Bool)
    }

    let id: UUID
    let timestamp: Date
    var kind: Kind

    init(id: UUID = UUID(), timestamp: Date = Date(), kind: Kind) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
    }
}

@MainActor
@Observable
final class AgentEngine {
    var baseURL: String = "http://127.0.0.1:8080"
    var workDir: String
    var models: [String] = []
    var selectedModel: String = "" {
        didSet {
            if !selectedModel.isEmpty {
                UserDefaults.standard.set(selectedModel, forKey: "maakloei.selectedModel")
            }
        }
    }
    var entries: [ChatEntry] = []
    var isRunning: Bool = false
    var isLoadingModels: Bool = false
    var runStartDate: Date?

    private var allHistory: [ChatEntry] = []
    private var apiMessages: [APIMessage] = []
    private var currentTask: Task<Void, Never>?

    private static let retentionInterval: TimeInterval = 365 * 24 * 60 * 60
    private static let initialVisibleCount = 10

    var hasOlderHistory: Bool {
        entries.count < allHistory.count
    }

    init() {
        self.workDir = Self.resolveInitialWorkDir()
        self.selectedModel = UserDefaults.standard.string(forKey: "maakloei.selectedModel") ?? ""
        loadHistory()
    }

    private static func resolveInitialWorkDir() -> String {
        let fm = FileManager.default
        let isValidDir: (String?) -> String? = { path in
            guard let path, !path.isEmpty, path != "/" else { return nil }
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue ? path : nil
        }

        // 1. Prefer the shell's working directory when launched via `open ./gui/Maakloei.app`
        if let pwd = isValidDir(ProcessInfo.processInfo.environment["PWD"]) {
            return pwd
        }
        // 2. Fallback to process current directory (e.g. direct binary launch)
        if let cwd = isValidDir(fm.currentDirectoryPath) {
            return cwd
        }
        // 3. Fallback to last selected folder (e.g. launched from Finder/Spotlight)
        if let saved = isValidDir(UserDefaults.standard.string(forKey: "maakloei.workDir")) {
            return saved
        }
        return fm.homeDirectoryForCurrentUser.path
    }

    func loadMoreHistory(count: Int = 20) {
        let newCount = min(allHistory.count, entries.count + count)
        entries = Array(allHistory.suffix(newCount))
    }

    private static var historyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("Maakloei", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }

    private func loadHistory() {
        let url = Self.historyFileURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([ChatEntry].self, from: data) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-Self.retentionInterval)
        let valid = decoded.filter { $0.timestamp >= cutoff }
        allHistory = valid
        entries = Array(valid.suffix(Self.initialVisibleCount))
        if valid.count != decoded.count {
            saveHistory()
        }
    }

    private func saveHistory() {
        let cutoff = Date().addingTimeInterval(-Self.retentionInterval)
        allHistory.removeAll { $0.timestamp < cutoff }
        let snapshot = allHistory
        let url = Self.historyFileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func appendEntry(_ entry: ChatEntry, persist: Bool = true) {
        entries.append(entry)
        if persist {
            allHistory.append(entry)
            saveHistory()
        }
    }

    private func updateEntry(id: UUID, kind: ChatEntry.Kind) {
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].kind = kind
        }
        if let idx = allHistory.firstIndex(where: { $0.id == id }) {
            allHistory[idx].kind = kind
        }
        saveHistory()
    }

    func setWorkDir(_ path: String) {
        workDir = path
        UserDefaults.standard.set(path, forKey: "maakloei.workDir")
    }

    func clearChat() {
        cancel()
        entries.removeAll()
        apiMessages.removeAll()
    }

    func cancel() {
        currentTask?.cancel()
        currentTask = nil
    }

    func fetchModels() async {
        isLoadingModels = true
        defer { isLoadingModels = false }

        guard let url = URL(string: "\(baseURL)/v1/models") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
            let ids = decoded.data.map(\.id)
            models = ids
            if selectedModel.isEmpty || !ids.contains(selectedModel) {
                selectedModel = ids.first ?? ""
            }
        } catch {
            entries.append(ChatEntry(kind: .status("Failed to load models from \(baseURL): \(error.localizedDescription)", isError: true)))
        }
    }

    func send(prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }

        if apiMessages.isEmpty {
            apiMessages.append(APIMessage(role: "system", content: loadSystemPrompt(workDir: workDir), toolCalls: nil, toolCallId: nil))
        }
        apiMessages.append(APIMessage(role: "user", content: trimmed, toolCalls: nil, toolCallId: nil))
        appendEntry(ChatEntry(kind: .user(trimmed)))

        isRunning = true
        let start = Date()
        runStartDate = start
        let activeModel = selectedModel
        let activeDir = workDir
        let endpoint = "\(baseURL)/v1/chat/completions"

        currentTask = Task { [weak self] in
            guard let self else { return }
            var totalUsage = Usage()

            defer {
                self.isRunning = false
                self.runStartDate = nil
                self.currentTask = nil
            }

            do {
                while !Task.isCancelled {
                    let (msg, usage) = try await Self.callLLM(
                        endpoint: endpoint,
                        model: activeModel,
                        messages: self.apiMessages
                    )
                    totalUsage.add(usage)
                    self.apiMessages.append(msg)

                    let toolCalls = msg.toolCalls ?? []
                    if toolCalls.isEmpty {
                        let elapsed = Date().timeIntervalSince(start)
                        self.appendEntry(
                            ChatEntry(kind: .assistant(text: msg.content ?? "", elapsed: elapsed, usage: totalUsage))
                        )
                        break
                    }

                    for tc in toolCalls {
                        try Task.checkCancellation()
                        let toolEntryID = UUID()
                        let toolStart = Date()
                        self.appendEntry(
                            ChatEntry(
                                id: toolEntryID,
                                kind: .tool(
                                    name: tc.function.name,
                                    arguments: tc.function.arguments,
                                    output: "",
                                    isRunning: true,
                                    duration: nil
                                )
                            )
                        )

                        let output = await Task.detached(priority: .userInitiated) {
                            Self.execTool(workDir: activeDir, name: tc.function.name, rawArgs: tc.function.arguments)
                        }.value
                        try Task.checkCancellation()

                        let duration = Date().timeIntervalSince(toolStart)
                        self.updateEntry(
                            id: toolEntryID,
                            kind: .tool(
                                name: tc.function.name,
                                arguments: tc.function.arguments,
                                output: output,
                                isRunning: false,
                                duration: duration
                            )
                        )
                        self.apiMessages.append(
                            APIMessage(role: "tool", content: output, toolCalls: nil, toolCallId: tc.id)
                        )
                    }
                }
            } catch is CancellationError {
                self.entries.append(ChatEntry(kind: .status("Cancelled.", isError: false)))
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                self.entries.append(ChatEntry(kind: .status("Cancelled.", isError: false)))
            } catch {
                self.entries.append(ChatEntry(kind: .status("Error: \(error.localizedDescription)", isError: true)))
            }
        }
    }

    private func loadSystemPrompt(workDir: String) -> String {
        var base = "You are a coding agent. Always start with grep to locate relevant files and line numbers before calling read_file. Use read_file with start_line and end_line to read only the needed lines, then call edit_file."
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = [
            URL(fileURLWithPath: workDir).appendingPathComponent("AGENTS.md").path,
            URL(fileURLWithPath: home).appendingPathComponent(".config/agent/AGENTS.md").path
        ]
        for path in paths {
            if let data = FileManager.default.contents(atPath: path),
               let text = String(data: data, encoding: .utf8),
               !text.isEmpty {
                base += "\n\n# Project Rules\n" + text
            }
        }
        return base
    }

    private static func callLLM(
        endpoint: String,
        model: String,
        messages: [APIMessage]
    ) async throws -> (APIMessage, Usage?) {
        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }

        var payload: [String: Any] = [
            "messages": try JSONSerialization.jsonObject(with: JSONEncoder().encode(messages)),
            "tools": toolDefinitions,
            "max_tokens": 4096
        ]
        if !model.isEmpty {
            payload["model"] = model
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer local", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "MaakloeiGUI", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(body)"
            ])
        }

        let decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        guard let first = decoded.choices.first else {
            let raw = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "MaakloeiGUI", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Empty response from model: \(raw)"
            ])
        }
        return (first.message, decoded.usage)
    }

    private static let toolDefinitions: [[String: Any]] = [
        [
            "type": "function",
            "function": [
                "name": "grep",
                "description": "Search for a text pattern across project files with line numbers. Always use this first to locate relevant code before calling read_file.",
                "parameters": [
                    "type": "object",
                    "properties": ["pattern": ["type": "string"]],
                    "required": ["pattern"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "list_files",
                "description": "List all files in the project folder",
                "parameters": ["type": "object", "properties": [String: Any]()]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "read_file",
                "description": "Read a file's contents (or a specific line range). Prefer passing start_line and end_line from grep results instead of reading the whole file.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string"],
                        "start_line": ["type": "integer"],
                        "end_line": ["type": "integer"]
                    ],
                    "required": ["path"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "edit_file",
                "description": "Replace exact old_text with new_text in a file",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string"],
                        "old_text": ["type": "string"],
                        "new_text": ["type": "string"]
                    ],
                    "required": ["path", "old_text", "new_text"]
                ]
            ]
        ]
    ]

    nonisolated private static func execTool(workDir: String, name: String, rawArgs: String) -> String {
        let argsData = rawArgs.data(using: .utf8) ?? Data()
        let args = (try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]) ?? [:]

        switch name {
        case "list_files":
            let rootURL = URL(fileURLWithPath: workDir).standardizedFileURL
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return "Error: unable to list files"
            }
            var files: [String] = []
            let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                if name == ".git" || name == "node_modules" {
                    enumerator.skipDescendants()
                    continue
                }
                let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if !isDir {
                    let full = fileURL.standardizedFileURL.path
                    let rel = full.hasPrefix(rootPrefix) ? String(full.dropFirst(rootPrefix.count)) : full
                    files.append(rel)
                }
            }
            return files.sorted().joined(separator: "\n")

        case "read_file":
            guard let path = args["path"] as? String else { return "Error: missing path" }
            let full = URL(fileURLWithPath: workDir).appendingPathComponent(path)
            do {
                let text = try String(contentsOf: full, encoding: .utf8)
                let startLine = (args["start_line"] as? Int) ?? 0
                let endLine = (args["end_line"] as? Int) ?? 0
                if startLine > 0 || endLine > 0 {
                    let lines = text.components(separatedBy: "\n")
                    let start = max(1, startLine)
                    let end = (endLine <= 0 || endLine > lines.count) ? lines.count : endLine
                    guard start <= lines.count else {
                        return "Error: start_line \(start) exceeds file length (\(lines.count) lines)"
                    }
                    return "Lines \(start)-\(end) of \(lines.count):\n" + lines[(start - 1)...(end - 1)].joined(separator: "\n")
                }
                return text
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "edit_file":
            guard let path = args["path"] as? String,
                  let oldText = args["old_text"] as? String,
                  let newText = args["new_text"] as? String else {
                return "Error: missing arguments"
            }
            let full = URL(fileURLWithPath: workDir).appendingPathComponent(path)
            do {
                let content = try String(contentsOf: full, encoding: .utf8)
                let updated: String
                if let range = content.range(of: oldText) {
                    updated = content.replacingCharacters(in: range, with: newText)
                } else {
                    let normContent = content.replacingOccurrences(of: "\r\n", with: "\n")
                    let normOld = oldText.replacingOccurrences(of: "\r\n", with: "\n")
                    let normNew = newText.replacingOccurrences(of: "\r\n", with: "\n")
                    if let range = normContent.range(of: normOld) {
                        updated = normContent.replacingCharacters(in: range, with: normNew)
                    } else if let replaced = Self.replaceTrimmedLines(in: normContent, old: normOld, new: normNew) {
                        updated = replaced
                    } else {
                        return "Error: old_text not found in file"
                    }
                }
                try updated.write(to: full, atomically: true, encoding: .utf8)
                return "OK"
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "grep":
            guard let pattern = args["pattern"] as? String else { return "Error: missing pattern" }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
            process.arguments = ["-rnEI", "--exclude-dir=.git", "--exclude-dir=node_modules", "--", pattern, "."]
            process.currentDirectoryURL = URL(fileURLWithPath: workDir)

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let out = String(data: data, encoding: .utf8) ?? ""
                return out.isEmpty ? "No matches found" : out
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        default:
            return "Unknown tool"
        }
    }

    nonisolated private static func replaceTrimmedLines(in content: String, old: String, new: String) -> String? {
        let fileLines = content.components(separatedBy: "\n")
        let oldLines = old.trimmingCharacters(in: CharacterSet(charactersIn: "\n")).components(separatedBy: "\n")
        guard !oldLines.isEmpty, oldLines.count <= fileLines.count else { return nil }

        for i in 0...(fileLines.count - oldLines.count) {
            var matched = true
            for j in 0..<oldLines.count {
                if fileLines[i + j].trimmingCharacters(in: .whitespaces) != oldLines[j].trimmingCharacters(in: .whitespaces) {
                    matched = false
                    break
                }
            }
            if matched {
                var result = Array(fileLines[0..<i])
                result.append(contentsOf: new.components(separatedBy: "\n"))
                result.append(contentsOf: fileLines[(i + oldLines.count)...])
                return result.joined(separator: "\n")
            }
        }
        return nil
    }
}
