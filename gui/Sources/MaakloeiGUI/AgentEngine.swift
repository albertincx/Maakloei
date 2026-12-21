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

struct ChatSession: Identifiable, Codable {
    let id: UUID
    var title: String
    let createdAt: Date
    var updatedAt: Date
    var workDir: String?
    var entries: [ChatEntry]

    init(
        id: UUID = UUID(),
        title: String = "New Chat",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        workDir: String? = nil,
        entries: [ChatEntry] = []
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.workDir = workDir
        self.entries = entries
    }
}

private enum SafePathError: Error, Sendable {
    case invalidWorkDir
    case outsideWorkDir
    case protectedPath

    var message: String {
        switch self {
        case .invalidWorkDir:
            return "Error: invalid or unsafe working directory"
        case .outsideWorkDir:
            return "Error: path is outside working directory"
        case .protectedPath:
            return "Error: access to protected path (.git or .env) is not allowed"
        }
    }
}

@MainActor
@Observable
final class AgentEngine {
    var baseURL: String = "http://127.0.0.1:8082" {
        didSet {
            if !baseURL.isEmpty {
                UserDefaults.standard.set(baseURL, forKey: "maakloei.baseURL")
            }
        }
    }
    var workDir: String
    var recentWorkDirs: [String] = []
    var models: [String] = []
    var selectedModel: String = "" {
        didSet {
            if !selectedModel.isEmpty {
                UserDefaults.standard.set(selectedModel, forKey: "maakloei.selectedModel")
            }
        }
    }
    enum ActivityPhase: Equatable {
        case idle
        case thinking
        case runningTool(String)
    }

    private struct SessionRunState {
        var task: Task<Void, Never>?
        var activityPhase: ActivityPhase = .idle
        var startDate: Date?
    }

    var entries: [ChatEntry] = []
    var sessions: [ChatSession] = []
    var activeSessionID: UUID?
    var isLoadingModels: Bool = false

    private var runStates: [UUID: SessionRunState] = [:]

    var isRunning: Bool {
        guard let id = activeSessionID else { return false }
        return runStates[id]?.task != nil
    }

    var activityPhase: ActivityPhase {
        guard let id = activeSessionID else { return .idle }
        return runStates[id]?.activityPhase ?? .idle
    }

    var runStartDate: Date? {
        guard let id = activeSessionID else { return nil }
        return runStates[id]?.startDate
    }

    func isSessionRunning(_ id: UUID) -> Bool {
        runStates[id]?.task != nil
    }

    private static let retentionInterval: TimeInterval = 365 * 24 * 60 * 60
    private static let initialVisibleCount = 10

    private var activeSessionEntries: [ChatEntry] {
        guard let id = activeSessionID,
              let session = sessions.first(where: { $0.id == id }) else {
            return []
        }
        return session.entries
    }

    var hasOlderHistory: Bool {
        entries.count < activeSessionEntries.count
    }

    init() {
        if let savedURL = UserDefaults.standard.string(forKey: "maakloei.baseURL"), !savedURL.isEmpty {
            self.baseURL = savedURL
        }
        self.workDir = Self.resolveInitialWorkDir()
        self.recentWorkDirs = Self.loadRecentWorkDirs(initial: self.workDir)
        self.selectedModel = UserDefaults.standard.string(forKey: "maakloei.selectedModel") ?? ""
        loadSessions()
    }

    nonisolated static func isValidWorkDir(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved != "/", resolved != "/Users", resolved != home else {
            return false
        }
        return true
    }

    private static func resolveInitialWorkDir() -> String {
        let fm = FileManager.default
        let validPath: (String?) -> String? = { path in
            guard let path, Self.isValidWorkDir(path) else { return nil }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }

        // 1. Prefer the shell's working directory when launched via `open ./gui/Maakloei.app`
        if let pwd = validPath(ProcessInfo.processInfo.environment["PWD"]) {
            return pwd
        }
        // 2. Fallback to process current directory (e.g. direct binary launch)
        if let cwd = validPath(fm.currentDirectoryPath) {
            return cwd
        }
        // 3. Fallback to last selected folder (e.g. launched from Finder/Spotlight)
        if let saved = validPath(UserDefaults.standard.string(forKey: "maakloei.workDir")) {
            return saved
        }
        // Never fall back to `/` or the user's home directory; require explicit project folder selection.
        return ""
    }

    func loadMoreHistory(count: Int = 20) {
        let all = activeSessionEntries
        let newCount = min(all.count, entries.count + count)
        entries = Array(all.suffix(newCount))
    }

    private static var appSupportDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("Maakloei", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var sessionsFileURL: URL {
        appSupportDir.appendingPathComponent("chats.json")
    }

    private static var legacyHistoryFileURL: URL {
        appSupportDir.appendingPathComponent("history.json")
    }

    private static func titleFromEntries(_ entries: [ChatEntry]) -> String {
        for entry in entries {
            if case .user(let text) = entry.kind {
                let singleLine = text
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !singleLine.isEmpty {
                    return singleLine.count > 48 ? String(singleLine.prefix(48)) + "…" : singleLine
                }
            }
        }
        return "New Chat"
    }

    private func loadSessions() {
        let cutoff = Date().addingTimeInterval(-Self.retentionInterval)
        if let data = try? Data(contentsOf: Self.sessionsFileURL),
           let decoded = try? JSONDecoder().decode([ChatSession].self, from: data) {
            let valid = decoded
                .filter { $0.updatedAt >= cutoff }
                .sorted { $0.updatedAt > $1.updatedAt }
            sessions = valid
            if let first = valid.first {
                activeSessionID = first.id
                if let sessionWorkDir = first.workDir, Self.isValidWorkDir(sessionWorkDir) {
                    workDir = URL(fileURLWithPath: sessionWorkDir).resolvingSymlinksInPath().standardizedFileURL.path
                }
                entries = Array(first.entries.suffix(Self.initialVisibleCount))
            }
            if valid.count != decoded.count {
                saveSessions()
            }
            return
        }

        // Migrate legacy single-stream history.json if present
        if let data = try? Data(contentsOf: Self.legacyHistoryFileURL),
           let decoded = try? JSONDecoder().decode([ChatEntry].self, from: data) {
            let valid = decoded.filter { $0.timestamp >= cutoff }
            guard !valid.isEmpty else { return }
            let migrated = ChatSession(
                title: Self.titleFromEntries(valid),
                createdAt: valid.first?.timestamp ?? Date(),
                updatedAt: valid.last?.timestamp ?? Date(),
                entries: valid
            )
            sessions = [migrated]
            activeSessionID = migrated.id
            entries = Array(valid.suffix(Self.initialVisibleCount))
            saveSessions()
        }
    }

    private func saveSessions() {
        let cutoff = Date().addingTimeInterval(-Self.retentionInterval)
        sessions.removeAll { $0.updatedAt < cutoff }
        let snapshot = sessions
        let url = Self.sessionsFileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func buildAPIMessages(from sessionEntries: [ChatEntry], workDir: String) -> [APIMessage] {
        var messages: [APIMessage] = []
        if !workDir.isEmpty {
            let systemPrompt = loadSystemPrompt(workDir: workDir)
            messages.append(APIMessage(role: "system", content: systemPrompt, toolCalls: nil, toolCallId: nil))
        }
        for entry in sessionEntries {
            switch entry.kind {
            case .user(let text):
                messages.append(APIMessage(role: "user", content: text, toolCalls: nil, toolCallId: nil))
            case .assistant(let text, _, _):
                messages.append(APIMessage(role: "assistant", content: text, toolCalls: nil, toolCallId: nil))
            case .tool, .status:
                break
            }
        }
        return messages
    }

    private func ensureActiveSession(for entry: ChatEntry) -> Int {
        if let id = activeSessionID, let idx = sessions.firstIndex(where: { $0.id == id }) {
            return idx
        }
        let session = ChatSession(
            title: Self.titleFromEntries([entry]),
            createdAt: entry.timestamp,
            updatedAt: entry.timestamp,
            workDir: workDir.isEmpty ? nil : workDir,
            entries: []
        )
        sessions.insert(session, at: 0)
        activeSessionID = session.id
        return 0
    }

    private func appendEntry(_ entry: ChatEntry, toSession sessionID: UUID? = nil, persist: Bool = true) {
        let targetID = sessionID ?? activeSessionID
        if targetID == activeSessionID {
            entries.append(entry)
        }
        if persist {
            let idx: Int
            if let targetID, let existingIdx = sessions.firstIndex(where: { $0.id == targetID }) {
                idx = existingIdx
            } else {
                idx = ensureActiveSession(for: entry)
            }
            sessions[idx].entries.append(entry)
            sessions[idx].updatedAt = entry.timestamp
            if sessions[idx].title == "New Chat" {
                sessions[idx].title = Self.titleFromEntries(sessions[idx].entries)
            }
            if idx != 0 {
                let updated = sessions.remove(at: idx)
                sessions.insert(updated, at: 0)
            }
            saveSessions()
        }
    }

    private func updateEntry(id: UUID, kind: ChatEntry.Kind, inSession sessionID: UUID? = nil) {
        let targetID = sessionID ?? activeSessionID
        if targetID == activeSessionID, let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].kind = kind
        }
        if let targetID,
           let sIdx = sessions.firstIndex(where: { $0.id == targetID }),
           let eIdx = sessions[sIdx].entries.firstIndex(where: { $0.id == id }) {
            sessions[sIdx].entries[eIdx].kind = kind
            sessions[sIdx].updatedAt = Date()
            saveSessions()
        }
    }

    private static let maxRecentWorkDirs = 10

    private static func loadRecentWorkDirs(initial: String) -> [String] {
        var list: [String] = []
        let saved = UserDefaults.standard.stringArray(forKey: "maakloei.recentWorkDirs") ?? []
        for path in saved where Self.isValidWorkDir(path) {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
            if !list.contains(resolved) {
                list.append(resolved)
            }
        }
        if !initial.isEmpty, Self.isValidWorkDir(initial) {
            let resolved = URL(fileURLWithPath: initial).resolvingSymlinksInPath().standardizedFileURL.path
            list.removeAll { $0 == resolved }
            list.insert(resolved, at: 0)
        }
        return Array(list.prefix(maxRecentWorkDirs))
    }

    private func recordRecentWorkDir(_ resolved: String) {
        recentWorkDirs.removeAll { $0 == resolved }
        recentWorkDirs.insert(resolved, at: 0)
        if recentWorkDirs.count > Self.maxRecentWorkDirs {
            recentWorkDirs = Array(recentWorkDirs.prefix(Self.maxRecentWorkDirs))
        }
        UserDefaults.standard.set(recentWorkDirs, forKey: "maakloei.recentWorkDirs")
    }

    func setWorkDir(_ path: String) {
        guard Self.isValidWorkDir(path) else {
            AppLogger.warning("Refused invalid working directory: \(path)")
            entries.append(ChatEntry(kind: .status("Refusing to use root or home directory as working directory. Please select a project subfolder.", isError: true)))
            return
        }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        if resolved != workDir {
            if activeSessionID != nil {
                activeSessionID = nil
                entries.removeAll()
            }
        }
        workDir = resolved
        UserDefaults.standard.set(resolved, forKey: "maakloei.workDir")
        recordRecentWorkDir(resolved)
    }

    func deleteEntry(id: UUID) {
        entries.removeAll { $0.id == id }
        if let sessionID = activeSessionID,
           let sIdx = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[sIdx].entries.removeAll { $0.id == id }
            saveSessions()
        }
    }

    func startNewChat() {
        activeSessionID = nil
        entries.removeAll()
        if let saved = UserDefaults.standard.string(forKey: "maakloei.workDir"),
           Self.isValidWorkDir(saved) {
            workDir = URL(fileURLWithPath: saved).resolvingSymlinksInPath().standardizedFileURL.path
        }
    }

    func selectSession(id: UUID) {
        guard id != activeSessionID,
              let session = sessions.first(where: { $0.id == id }) else {
            return
        }
        activeSessionID = session.id
        if let sessionWorkDir = session.workDir, Self.isValidWorkDir(sessionWorkDir) {
            workDir = URL(fileURLWithPath: sessionWorkDir).resolvingSymlinksInPath().standardizedFileURL.path
        }
        entries = Array(session.entries.suffix(Self.initialVisibleCount))
    }

    func deleteSession(id: UUID) {
        cancelSession(id: id)
        sessions.removeAll { $0.id == id }
        saveSessions()
        if activeSessionID == id {
            if let next = sessions.first {
                activeSessionID = next.id
                if let sessionWorkDir = next.workDir, Self.isValidWorkDir(sessionWorkDir) {
                    workDir = URL(fileURLWithPath: sessionWorkDir).resolvingSymlinksInPath().standardizedFileURL.path
                }
                entries = Array(next.entries.suffix(Self.initialVisibleCount))
            } else {
                startNewChat()
            }
        }
    }

    func clearChat() {
        startNewChat()
    }

    func cancel() {
        guard let id = activeSessionID else { return }
        cancelSession(id: id)
    }

    private func cancelSession(id: UUID) {
        runStates[id]?.task?.cancel()
        runStates.removeValue(forKey: id)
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
            AppLogger.error("Failed to load models from \(baseURL): \(error.localizedDescription)")
            entries.append(ChatEntry(kind: .status("Failed to load models from \(baseURL): \(error.localizedDescription)", isError: true)))
        }
    }

    func send(prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        guard Self.isValidWorkDir(workDir) else {
            entries.append(ChatEntry(kind: .status("Please select a valid project folder first (root and home directories are not allowed).", isError: true)))
            return
        }

        appendEntry(ChatEntry(kind: .user(trimmed)))
        guard let sessionID = activeSessionID else { return }

        let sessionEntries = sessions.first(where: { $0.id == sessionID })?.entries ?? []
        var messages = buildAPIMessages(from: sessionEntries, workDir: workDir)

        let start = Date()
        let activeModel = selectedModel
        let activeDir = workDir
        let endpoint = "\(baseURL)/v1/chat/completions"

        let task = Task { [weak self] in
            guard let self else { return }
            var totalUsage = Usage()

            defer {
                self.runStates.removeValue(forKey: sessionID)
            }

            do {
                while !Task.isCancelled {
                    self.runStates[sessionID]?.activityPhase = .thinking
                    let (msg, usage) = try await Self.callLLM(
                        endpoint: endpoint,
                        model: activeModel,
                        messages: messages
                    )
                    totalUsage.add(usage)
                    messages.append(msg)

                    let toolCalls = msg.toolCalls ?? []
                    if toolCalls.isEmpty {
                        let elapsed = Date().timeIntervalSince(start)
                        self.appendEntry(
                            ChatEntry(kind: .assistant(text: msg.content ?? "", elapsed: elapsed, usage: totalUsage)),
                            toSession: sessionID
                        )
                        break
                    }

                    for tc in toolCalls {
                        try Task.checkCancellation()
                        self.runStates[sessionID]?.activityPhase = .runningTool(tc.function.name)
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
                            ),
                            toSession: sessionID
                        )

                        let output = await Task.detached(priority: .userInitiated) {
                            Self.execTool(workDir: activeDir, name: tc.function.name, rawArgs: tc.function.arguments)
                        }.value
                        try Task.checkCancellation()

                        let duration = Date().timeIntervalSince(toolStart)
                        if output.hasPrefix("Error:") {
                            AppLogger.error("Tool \(tc.function.name) failed: \(output)")
                        }
                        self.updateEntry(
                            id: toolEntryID,
                            kind: .tool(
                                name: tc.function.name,
                                arguments: tc.function.arguments,
                                output: output,
                                isRunning: false,
                                duration: duration
                            ),
                            inSession: sessionID
                        )
                        messages.append(
                            APIMessage(role: "tool", content: output, toolCalls: nil, toolCallId: tc.id)
                        )
                    }
                }
            } catch is CancellationError {
                self.appendEntry(ChatEntry(kind: .status("Cancelled.", isError: false)), toSession: sessionID, persist: false)
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                self.appendEntry(ChatEntry(kind: .status("Cancelled.", isError: false)), toSession: sessionID, persist: false)
            } catch {
                AppLogger.error("Agent error: \(error.localizedDescription)")
                self.appendEntry(ChatEntry(kind: .status("Error: \(error.localizedDescription)", isError: true)), toSession: sessionID, persist: false)
            }
        }

        runStates[sessionID] = SessionRunState(task: task, activityPhase: .thinking, startDate: start)
    }

    private func loadSystemPrompt(workDir: String) -> String {
        var base = "You are a helpful coding assistant confined to the project working directory. For greetings, casual messages, or general questions that do not require inspecting project files, reply directly in plain text without calling any tools. Use web_search when the user asks for up-to-date information from the internet. Never call edit_file unless the user explicitly asks to modify code. Only when the user asks to inspect or edit project files: start with grep to locate relevant files and line numbers, after calling list_files always call grep first to find relevant symbols and line numbers before calling read_file, use read_file with start_line and end_line to read only the needed lines, if read_file fails because a path is a directory call list_files with that path, and use relative paths within the project folder only."
        if case .success(let projectAgentsURL) = Self.resolveSafePath(workDir: workDir, relativePath: "AGENTS.md"),
           (try? projectAgentsURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
           let data = try? Data(contentsOf: projectAgentsURL),
           let text = String(data: data, encoding: .utf8),
           !text.isEmpty {
            base += "\n\n# Project Rules\n" + text
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let globalPath = URL(fileURLWithPath: home).appendingPathComponent(".config/agent/AGENTS.md").path
        if let data = FileManager.default.contents(atPath: globalPath),
           let text = String(data: data, encoding: .utf8),
           !text.isEmpty {
            base += "\n\n# Project Rules\n" + text
        }
        return base
    }

    private static let llmSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config)
    }()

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
        req.timeoutInterval = 600
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer local", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await llmSession.data(for: req)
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
                "description": "List files in the project folder or a specific subdirectory. After calling list_files, use grep first to locate relevant symbols and line numbers before calling read_file.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": [
                            "type": "string",
                            "description": "Optional relative subdirectory path within the project (defaults to project root)."
                        ]
                    ]
                ]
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
        ],
        [
            "type": "function",
            "function": [
                "name": "web_search",
                "description": "Search the internet for up-to-date information, documentation, or answers.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "The search query."],
                        "max_results": ["type": "integer", "description": "Maximum number of results to return (default 5, max 10)."]
                    ],
                    "required": ["query"]
                ]
            ]
        ]
    ]

    nonisolated private static func execTool(workDir: String, name: String, rawArgs: String) -> String {
        guard Self.isValidWorkDir(workDir) else {
            return SafePathError.invalidWorkDir.message
        }
        let argsData = rawArgs.data(using: .utf8) ?? Data()
        let args = (try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]) ?? [:]

        switch name {
        case "list_files":
            let rootURL = URL(fileURLWithPath: workDir).resolvingSymlinksInPath().standardizedFileURL
            let fm = FileManager.default
            let targetURL: URL
            if let rawPath = args["path"] as? String {
                let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed == "." || trimmed == "./" {
                    targetURL = rootURL
                } else {
                    switch Self.resolveSafePath(workDir: workDir, relativePath: trimmed) {
                    case .success(let resolved):
                        var isDir: ObjCBool = false
                        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
                            return "Error: directory not found: \(trimmed)"
                        }
                        targetURL = resolved
                    case .failure(let err):
                        return err.message
                    }
                }
            } else {
                targetURL = rootURL
            }
            guard let enumerator = fm.enumerator(
                at: targetURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                return "Error: unable to list files"
            }
            var files: [String] = []
            let maxFiles = 200
            var truncated = false
            let ignoredDirs: Set<String> = [
                ".git", "node_modules", ".build", "build", "dist",
                "DerivedData", "target", "venv", ".venv", "__pycache__", "Pods"
            ]
            let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                if ignoredDirs.contains(name) {
                    enumerator.skipDescendants()
                    continue
                }
                let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
                if values?.isSymbolicLink == true {
                    let resolved = fileURL.resolvingSymlinksInPath().standardizedFileURL
                    guard resolved.path.hasPrefix(rootPrefix) else { continue }
                    let relResolved = String(resolved.path.dropFirst(rootPrefix.count))
                    if Self.isProtectedComponents(relResolved.split(separator: "/")) { continue }
                    let targetValues = try? resolved.resourceValues(forKeys: [.isRegularFileKey])
                    guard targetValues?.isRegularFile == true else { continue }
                } else if values?.isDirectory == true {
                    continue
                }
                let full = fileURL.standardizedFileURL.path
                guard full.hasPrefix(rootPrefix) else { continue }
                let rel = String(full.dropFirst(rootPrefix.count))
                if Self.isProtectedComponents(rel.split(separator: "/")) { continue }
                if files.count >= maxFiles {
                    truncated = true
                    break
                }
                files.append(rel)
            }
            var result = files.sorted().joined(separator: "\n")
            if truncated {
                result += "\n… (truncated at \(maxFiles) files; pass a `path` subdirectory to narrow results)"
            }
            return result

        case "read_file":
            guard let path = args["path"] as? String else { return "Error: missing path" }
            let full: URL
            switch Self.resolveSafePath(workDir: workDir, relativePath: path) {
            case .success(let url):
                full = url
            case .failure(let err):
                return err.message
            }
            let fileValues = try? full.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if fileValues?.isDirectory == true {
                return "Error: '\(path)' is a directory, not a file. Call list_files with path=\"\(path)\" to see its contents."
            }
            guard fileValues?.isRegularFile == true else {
                return "Error: file '\(path)' does not exist or is not a regular file. Call list_files to check available files."
            }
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
            let full: URL
            switch Self.resolveSafePath(workDir: workDir, relativePath: path) {
            case .success(let url):
                full = url
            case .failure(let err):
                return err.message
            }
            let fileValues = try? full.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if fileValues?.isDirectory == true {
                return "Error: '\(path)' is a directory, not a file. Call list_files with path=\"\(path)\" to see its contents."
            }
            guard fileValues?.isRegularFile == true else {
                return "Error: file '\(path)' does not exist or is not a regular file. Call list_files to check available files."
            }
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
                    } else if let replaced = Self.replaceNormalizedWhitespaceLines(in: normContent, old: normOld, new: normNew) {
                        updated = replaced
                    } else {
                        return Self.oldTextNotFoundError(in: normContent, old: normOld)
                    }
                }
                try updated.write(to: full, atomically: true, encoding: .utf8)
                return "OK"
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "grep":
            guard let pattern = args["pattern"] as? String else { return "Error: missing pattern" }
            let rootURL = URL(fileURLWithPath: workDir).resolvingSymlinksInPath().standardizedFileURL
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
            process.arguments = [
                "-rnEI",
                "--exclude-dir=.git",
                "--exclude-dir=node_modules",
                "--exclude=.git",
                "--exclude=.env",
                "--exclude=.env.*",
                "--",
                pattern,
                "."
            ]
            process.currentDirectoryURL = rootURL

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

        case "web_search":
            guard let toolURL = Self.resolveWebToolURL() else {
                return "Error: web_tool binary not found. Please rebuild the app using gui/build.sh."
            }
            let process = Process()
            process.executableURL = toolURL
            process.arguments = [rawArgs]

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let out = String(data: data, encoding: .utf8) ?? ""
                return out.isEmpty ? "No results found" : out
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        default:
            return "Unknown tool"
        }
    }

    nonisolated private static func resolveWebToolURL() -> URL? {
        let fm = FileManager.default
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let bundled = execDir.appendingPathComponent("web_tool")
            if fm.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        for candidate in [
            cwd.appendingPathComponent("web_tool"),
            cwd.appendingPathComponent("gui/web_tool")
        ] {
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    nonisolated private static func isProtectedComponents<S: StringProtocol>(_ components: [S]) -> Bool {
        for comp in components {
            if comp.lowercased() == ".git" {
                return true
            }
        }
        if let last = components.last?.lowercased() {
            if last == ".env" {
                return true
            }
            if last.hasPrefix(".env.") {
                let allowedTemplates: Set<String> = [".env.example", ".env.sample", ".env.template"]
                if !allowedTemplates.contains(last) {
                    return true
                }
            }
        }
        return false
    }

    nonisolated private static func resolveSafePath(workDir: String, relativePath: String) -> Result<URL, SafePathError> {
        guard Self.isValidWorkDir(workDir) else {
            return .failure(.invalidWorkDir)
        }
        guard !relativePath.isEmpty,
              !relativePath.contains("\0"),
              !relativePath.hasPrefix("/"),
              !relativePath.hasPrefix("~") else {
            return .failure(.outsideWorkDir)
        }

        let rawParts = relativePath.split(separator: "/")
        guard !rawParts.contains("..") else {
            return .failure(.outsideWorkDir)
        }
        if Self.isProtectedComponents(rawParts) {
            return .failure(.protectedPath)
        }

        let rootURL = URL(fileURLWithPath: workDir).resolvingSymlinksInPath().standardizedFileURL
        let rootPath = rootURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        let candidateURL = rootURL.appendingPathComponent(relativePath).standardizedFileURL
        guard candidateURL.path.hasPrefix(rootPrefix) else {
            return .failure(.outsideWorkDir)
        }

        let relCandidate = String(candidateURL.path.dropFirst(rootPrefix.count))
        let candidateParts = relCandidate.split(separator: "/").map(String.init)
        guard !candidateParts.isEmpty else {
            return .failure(.outsideWorkDir)
        }
        if Self.isProtectedComponents(candidateParts) {
            return .failure(.protectedPath)
        }

        let fm = FileManager.default
        var currentURL = rootURL
        for part in candidateParts {
            currentURL = currentURL.appendingPathComponent(part)
            if let dest = try? fm.destinationOfSymbolicLink(atPath: currentURL.path) {
                let destURL: URL
                if dest.hasPrefix("/") {
                    destURL = URL(fileURLWithPath: dest).standardizedFileURL
                } else {
                    destURL = currentURL.deletingLastPathComponent().appendingPathComponent(dest).standardizedFileURL
                }
                let resolvedDest = destURL.resolvingSymlinksInPath().standardizedFileURL
                guard resolvedDest.path == rootPath || resolvedDest.path.hasPrefix(rootPrefix) else {
                    return .failure(.outsideWorkDir)
                }
            }
        }

        let resolvedURL = candidateURL.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedURL.path.hasPrefix(rootPrefix) else {
            return .failure(.outsideWorkDir)
        }

        let resolvedRel = String(resolvedURL.path.dropFirst(rootPrefix.count))
        if Self.isProtectedComponents(resolvedRel.split(separator: "/")) {
            return .failure(.protectedPath)
        }

        return .success(resolvedURL)
    }

    nonisolated private static func replaceTrimmedLines(in content: String, old: String, new: String) -> String? {
        return replaceLines(in: content, old: old, new: new) { line in
            line.trimmingCharacters(in: .whitespaces)
        }
    }

    nonisolated private static func replaceNormalizedWhitespaceLines(in content: String, old: String, new: String) -> String? {
        return replaceLines(in: content, old: old, new: new) { line in
            line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
    }

    nonisolated private static func replaceLines(
        in content: String,
        old: String,
        new: String,
        normalize: (String) -> String
    ) -> String? {
        let fileLines = content.components(separatedBy: "\n")
        let oldTrimmed = old.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
        let newTrimmed = new.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
        let oldLines = oldTrimmed.components(separatedBy: "\n")
        guard !oldTrimmed.isEmpty, !oldLines.isEmpty, oldLines.count <= fileLines.count else { return nil }

        let normOldLines = oldLines.map(normalize)
        var matchIndex: Int?

        for i in 0...(fileLines.count - oldLines.count) {
            var matched = true
            for j in 0..<oldLines.count {
                if normalize(fileLines[i + j]) != normOldLines[j] {
                    matched = false
                    break
                }
            }
            if matched {
                if matchIndex != nil {
                    // Ambiguous match: refuse to guess
                    return nil
                }
                matchIndex = i
            }
        }

        guard let i = matchIndex else { return nil }
        var result = Array(fileLines[0..<i])
        if !newTrimmed.isEmpty {
            result.append(contentsOf: newTrimmed.components(separatedBy: "\n"))
        }
        result.append(contentsOf: fileLines[(i + oldLines.count)...])
        return result.joined(separator: "\n")
    }

    nonisolated private static func oldTextNotFoundError(in content: String, old: String) -> String {
        let fileLines = content.components(separatedBy: "\n")
        let oldLines = old
            .trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if let firstAnchor = oldLines.first {
            let normAnchor = firstAnchor.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if let matchIdx = fileLines.firstIndex(where: {
                $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") == normAnchor
            }) {
                let start = max(0, matchIdx)
                let end = min(fileLines.count - 1, matchIdx + max(oldLines.count, 5))
                let snippet = (start...end).map { "\($0 + 1): \(fileLines[$0])" }.joined(separator: "\n")
                return "Error: old_text not found in file. Nearest match starts at line \(start + 1):\n\(snippet)\nUse the exact lines from the file before retrying edit_file."
            }
        }

        return "Error: old_text not found in file. Call read_file to inspect the exact current contents before retrying."
    }
}
