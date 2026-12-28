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

private final class SessionPersistenceQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var latestSnapshot: [ChatSession]?
    private var isScheduled = false
    private let queue = DispatchQueue(label: "maakloei.sessions.save", qos: .utility)

    func scheduleSave(_ sessions: [ChatSession], to url: URL) {
        lock.lock()
        latestSnapshot = sessions
        let shouldDispatch = !isScheduled
        if shouldDispatch {
            isScheduled = true
        }
        lock.unlock()

        guard shouldDispatch else { return }
        queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.flush(to: url)
        }
    }

    private func flush(to url: URL) {
        while true {
            lock.lock()
            guard let snapshot = latestSnapshot else {
                isScheduled = false
                lock.unlock()
                return
            }
            latestSnapshot = nil
            lock.unlock()

            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

private final class CancellableProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var isCancelled = false

    func attach(_ proc: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            return false
        }
        process = proc
        return true
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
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
    var apiKey: String = "" {
        didSet {
            UserDefaults.standard.set(apiKey, forKey: "maakloei.apiKey")
        }
    }
    var useLocalToolCalls: Bool = false {
        didSet {
            UserDefaults.standard.set(useLocalToolCalls, forKey: "maakloei.useLocalToolCalls")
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
    private static let maxPersistedToolOutputChars = 16_000
    private static let maxHistoryPromptBytes = 140_000
    nonisolated private static let maxReadFileChars = 32_000
    nonisolated private static let maxGrepOutputBytes = 24_000
    private static let persistenceQueue = SessionPersistenceQueue()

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
        self.apiKey = UserDefaults.standard.string(forKey: "maakloei.apiKey") ?? ""
        if UserDefaults.standard.object(forKey: "maakloei.useLocalToolCalls") != nil {
            self.useLocalToolCalls = UserDefaults.standard.bool(forKey: "maakloei.useLocalToolCalls")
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

    private static func sanitizeLoadedEntries(_ entries: [ChatEntry]) -> (entries: [ChatEntry], changed: Bool) {
        var changed = false
        let cleaned = entries.map { entry -> ChatEntry in
            var copy = entry
            if case .tool(let name, let arguments, let output, let isRunning, let duration) = copy.kind {
                let fixedOutput = Self.capToolOutputForStorage(
                    isRunning && output.isEmpty ? "Interrupted." : output
                )
                if isRunning || fixedOutput != output {
                    copy.kind = .tool(
                        name: name,
                        arguments: arguments,
                        output: fixedOutput,
                        isRunning: false,
                        duration: duration
                    )
                    changed = true
                }
            }
            return copy
        }
        return (cleaned, changed)
    }

    private static func capToolOutputForStorage(_ output: String) -> String {
        guard output.count > maxPersistedToolOutputChars else { return output }
        let omitted = output.count - maxPersistedToolOutputChars
        return String(output.prefix(maxPersistedToolOutputChars))
            + "\n… [truncated \(omitted) chars for storage]"
    }

    private func loadSessions() {
        let cutoff = Date().addingTimeInterval(-Self.retentionInterval)
        if let data = try? Data(contentsOf: Self.sessionsFileURL),
           let decoded = try? JSONDecoder().decode([ChatSession].self, from: data) {
            var didSanitize = false
            let valid = decoded
                .filter { $0.updatedAt >= cutoff }
                .map { session -> ChatSession in
                    var copy = session
                    let (sanitized, changed) = Self.sanitizeLoadedEntries(copy.entries)
                    if changed {
                        copy.entries = sanitized
                        didSanitize = true
                    }
                    return copy
                }
                .sorted { $0.updatedAt > $1.updatedAt }
            sessions = valid
            if let first = valid.first {
                activeSessionID = first.id
                if let sessionWorkDir = first.workDir, Self.isValidWorkDir(sessionWorkDir) {
                    workDir = URL(fileURLWithPath: sessionWorkDir).resolvingSymlinksInPath().standardizedFileURL.path
                }
                entries = Array(first.entries.suffix(Self.initialVisibleCount))
            }
            if valid.count != decoded.count || didSanitize {
                saveSessions()
            }
            return
        }

        // Migrate legacy single-stream history.json if present
        if let data = try? Data(contentsOf: Self.legacyHistoryFileURL),
           let decoded = try? JSONDecoder().decode([ChatEntry].self, from: data) {
            let (sanitized, _) = Self.sanitizeLoadedEntries(decoded.filter { $0.timestamp >= cutoff })
            guard !sanitized.isEmpty else { return }
            let migrated = ChatSession(
                title: Self.titleFromEntries(sanitized),
                createdAt: sanitized.first?.timestamp ?? Date(),
                updatedAt: sanitized.last?.timestamp ?? Date(),
                entries: sanitized
            )
            sessions = [migrated]
            activeSessionID = migrated.id
            entries = Array(sanitized.suffix(Self.initialVisibleCount))
            saveSessions()
        }
    }

    private func saveSessions() {
        let cutoff = Date().addingTimeInterval(-Self.retentionInterval)
        sessions.removeAll { $0.updatedAt < cutoff }
        Self.persistenceQueue.scheduleSave(sessions, to: Self.sessionsFileURL)
    }

    private func buildAPIMessages(from sessionEntries: [ChatEntry], workDir: String) -> [APIMessage] {
        var systemMessages: [APIMessage] = []
        if !workDir.isEmpty {
            let systemPrompt = loadSystemPrompt(workDir: workDir)
            systemMessages.append(APIMessage(role: "system", content: systemPrompt, toolCalls: nil, toolCallId: nil))
        }

        struct PendingTool {
            let id: String
            let name: String
            let arguments: String
            let output: String
        }

        var turnGroups: [[APIMessage]] = []
        var currentGroup: [APIMessage] = []
        var pendingTools: [PendingTool] = []

        func flushPendingTools(followedByAssistant: Bool) {
            guard !pendingTools.isEmpty else { return }
            if !currentGroup.isEmpty {
                if useLocalToolCalls {
                    let callBlocks = pendingTools.map { tool in
                        "<tool_call>\n{\"name\": \"\(tool.name)\", \"arguments\": \(tool.arguments.isEmpty ? "{}" : tool.arguments)}\n</tool_call>"
                    }.joined(separator: "\n")
                    currentGroup.append(APIMessage(role: "assistant", content: callBlocks, toolCalls: nil, toolCallId: nil))
                    let responseBlocks = pendingTools.map { tool -> String in
                        let capped = tool.output.count > 8_000
                            ? String(tool.output.prefix(8_000)) + "\n… [truncated historical tool output]"
                            : tool.output
                        return "<tool_response name=\"\(tool.name)\">\n\(capped)\n</tool_response>"
                    }.joined(separator: "\n")
                    currentGroup.append(APIMessage(role: "user", content: responseBlocks, toolCalls: nil, toolCallId: nil))
                } else {
                    let calls = pendingTools.map {
                        ToolCall(
                            id: $0.id,
                            type: "function",
                            function: .init(name: $0.name, arguments: $0.arguments)
                        )
                    }
                    currentGroup.append(APIMessage(role: "assistant", content: nil, toolCalls: calls, toolCallId: nil))
                    for tool in pendingTools {
                        let capped = tool.output.count > 8_000
                            ? String(tool.output.prefix(8_000)) + "\n… [truncated historical tool output]"
                            : tool.output
                        currentGroup.append(APIMessage(role: "tool", content: capped, toolCalls: nil, toolCallId: tool.id))
                    }
                }
                if !followedByAssistant {
                    currentGroup.append(APIMessage(role: "assistant", content: "(Interrupted.)", toolCalls: nil, toolCallId: nil))
                }
            }
            pendingTools.removeAll()
        }

        for entry in sessionEntries {
            switch entry.kind {
            case .user(let text):
                flushPendingTools(followedByAssistant: false)
                if !currentGroup.isEmpty {
                    turnGroups.append(currentGroup)
                    currentGroup = []
                }
                currentGroup.append(APIMessage(role: "user", content: text, toolCalls: nil, toolCallId: nil))
            case .assistant(let text, _, _):
                flushPendingTools(followedByAssistant: true)
                currentGroup.append(APIMessage(role: "assistant", content: text, toolCalls: nil, toolCallId: nil))
            case .tool(let name, let arguments, let output, let isRunning, _):
                guard !isRunning else { break }
                let callID = "call_" + entry.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
                pendingTools.append(PendingTool(id: String(callID), name: name, arguments: arguments, output: output))
            case .status:
                break
            }
        }
        flushPendingTools(followedByAssistant: false)
        if !currentGroup.isEmpty {
            turnGroups.append(currentGroup)
        }

        func estimateBytes(_ msgs: [APIMessage]) -> Int {
            msgs.reduce(0) { acc, m in
                let contentBytes = m.content?.utf8.count ?? 0
                let toolBytes = (m.toolCalls ?? []).reduce(0) {
                    $0 + $1.function.name.utf8.count + $1.function.arguments.utf8.count + 64
                }
                return acc + contentBytes + toolBytes + 48
            }
        }

        let sysBytes = estimateBytes(systemMessages)
        var selectedGroups: [[APIMessage]] = []
        var usedBytes = sysBytes
        for (idx, group) in turnGroups.enumerated().reversed() {
            let groupBytes = estimateBytes(group)
            let isLatestTurn = idx == turnGroups.count - 1
            if !isLatestTurn && (usedBytes + groupBytes > Self.maxHistoryPromptBytes) {
                break
            }
            selectedGroups.append(group)
            usedBytes += groupBytes
        }

        return systemMessages + selectedGroups.reversed().flatMap { $0 }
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

    private static func sanitizedEntryForStorage(_ entry: ChatEntry) -> ChatEntry {
        guard case .tool(let name, let arguments, let output, let isRunning, let duration) = entry.kind else {
            return entry
        }
        let capped = capToolOutputForStorage(output)
        guard capped != output else { return entry }
        var copy = entry
        copy.kind = .tool(name: name, arguments: arguments, output: capped, isRunning: isRunning, duration: duration)
        return copy
    }

    private func appendEntry(_ entry: ChatEntry, toSession sessionID: UUID? = nil, persist: Bool = true) {
        let storedEntry = Self.sanitizedEntryForStorage(entry)
        let targetID = sessionID ?? activeSessionID
        if targetID == activeSessionID {
            entries.append(storedEntry)
        }
        if persist {
            let idx: Int
            if let targetID, let existingIdx = sessions.firstIndex(where: { $0.id == targetID }) {
                idx = existingIdx
            } else {
                idx = ensureActiveSession(for: storedEntry)
            }
            sessions[idx].entries.append(storedEntry)
            sessions[idx].updatedAt = storedEntry.timestamp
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
        let storedKind: ChatEntry.Kind
        if case .tool(let name, let arguments, let output, let isRunning, let duration) = kind {
            storedKind = .tool(
                name: name,
                arguments: arguments,
                output: Self.capToolOutputForStorage(output),
                isRunning: isRunning,
                duration: duration
            )
        } else {
            storedKind = kind
        }
        let targetID = sessionID ?? activeSessionID
        if targetID == activeSessionID, let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].kind = storedKind
        }
        if let targetID,
           let sIdx = sessions.firstIndex(where: { $0.id == targetID }),
           let eIdx = sessions[sIdx].entries.firstIndex(where: { $0.id == id }) {
            sessions[sIdx].entries[eIdx].kind = storedKind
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

    nonisolated static func apiEndpoint(baseURL: String, path: String) -> String {
        var cleaned = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        var cleanPath = path
        while cleanPath.hasPrefix("/") {
            cleanPath.removeFirst()
        }
        let lower = cleaned.lowercased()
        let hasVersionedPath =
            lower.hasSuffix("/v1")
            || lower.hasSuffix("/v1beta/openai")
            || lower.hasSuffix("/openai")
        return hasVersionedPath ? "\(cleaned)/\(cleanPath)" : "\(cleaned)/v1/\(cleanPath)"
    }

    func fetchModels() async {
        isLoadingModels = true
        defer { isLoadingModels = false }

        guard let url = URL(string: Self.apiEndpoint(baseURL: baseURL, path: "models")) else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let hint = http.statusCode == 401 ? " (check API Key in Settings)" : ""
                throw NSError(domain: "MaakloeiGUI", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "HTTP \(http.statusCode)\(hint)"
                ])
            }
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
        let activeAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let enableLocalTools = useLocalToolCalls
        let endpoint = Self.apiEndpoint(baseURL: baseURL, path: "chat/completions")

        let systemRules = messages
            .filter { $0.role == "system" }
            .compactMap { $0.content }
            .joined(separator: "\n\n")
        if !systemRules.isEmpty {
            AppLogger.info("Rules sent to model (\(activeModel)):\n\(systemRules)")
        }

        let task = Task { [weak self] in
            guard let self else { return }
            var totalUsage = Usage()
            var activeToolMeta: (id: UUID, name: String, arguments: String, start: Date)?
            var emptyToolRetries = 0
            let maxEmptyToolRetries = 2

            defer {
                self.runStates.removeValue(forKey: sessionID)
            }

            @MainActor
            func finalizeActiveTool(output: String) {
                guard let meta = activeToolMeta else { return }
                activeToolMeta = nil
                self.updateEntry(
                    id: meta.id,
                    kind: .tool(
                        name: meta.name,
                        arguments: meta.arguments,
                        output: output,
                        isRunning: false,
                        duration: Date().timeIntervalSince(meta.start)
                    ),
                    inSession: sessionID
                )
            }

            do {
                while !Task.isCancelled {
                    self.runStates[sessionID]?.activityPhase = .thinking
                    let (msg, usage) = try await Self.callLLM(
                        endpoint: endpoint,
                        model: activeModel,
                        apiKey: activeAPIKey,
                        messages: messages,
                        includeTools: !enableLocalTools
                    )
                    totalUsage.add(usage)
                    messages.append(msg)

                    let nativeToolCalls = msg.toolCalls ?? []
                    let parsedToolCalls = nativeToolCalls.isEmpty
                        ? Self.parseTextToolCalls(from: msg.content ?? "")
                        : []
                    let isTextBasedToolCall = !parsedToolCalls.isEmpty
                    let toolCalls = isTextBasedToolCall ? parsedToolCalls : nativeToolCalls
                    if toolCalls.isEmpty {
                        let content = msg.content ?? ""
                        if Self.isEmptyOrMalformedToolResponse(content), emptyToolRetries < maxEmptyToolRetries {
                            emptyToolRetries += 1
                            AppLogger.error("Empty or unparsed tool call response from model; retrying (\(emptyToolRetries)/\(maxEmptyToolRetries)).")
                            messages.append(
                                APIMessage(
                                    role: "user",
                                    content: "Your previous response was empty or contained an incomplete/unparsed tool call. Please retry: either call a valid tool with a function name and JSON arguments, or answer directly in plain text.",
                                    toolCalls: nil,
                                    toolCallId: nil
                                )
                            )
                            continue
                        }
                        let elapsed = Date().timeIntervalSince(start)
                        self.appendEntry(
                            ChatEntry(kind: .assistant(text: content, elapsed: elapsed, usage: totalUsage)),
                            toSession: sessionID
                        )
                        break
                    }
                    emptyToolRetries = 0

                    var textToolResponses: [String] = []
                    for tc in toolCalls {
                        try Task.checkCancellation()
                        self.runStates[sessionID]?.activityPhase = .runningTool(tc.function.name)
                        let toolEntryID = UUID()
                        let toolStart = Date()
                        activeToolMeta = (toolEntryID, tc.function.name, tc.function.arguments, toolStart)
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

                        let processBox = CancellableProcessBox()
                        let output = await withTaskCancellationHandler {
                            await Task.detached(priority: .userInitiated) {
                                Self.execTool(
                                    workDir: activeDir,
                                    name: tc.function.name,
                                    rawArgs: tc.function.arguments,
                                    processBox: processBox
                                )
                            }.value
                        } onCancel: {
                            processBox.cancel()
                        }
                        try Task.checkCancellation()

                        let duration = Date().timeIntervalSince(toolStart)
                        if output.hasPrefix("Error:") {
                            AppLogger.error("Tool \(tc.function.name) failed: \(output)")
                        }
                        activeToolMeta = nil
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
                        if isTextBasedToolCall {
                            textToolResponses.append("<tool_response name=\"\(tc.function.name)\">\n\(output)\n</tool_response>")
                        } else {
                            messages.append(
                                APIMessage(role: "tool", content: output, toolCalls: nil, toolCallId: tc.id)
                            )
                        }
                    }
                    if isTextBasedToolCall && !textToolResponses.isEmpty {
                        messages.append(
                            APIMessage(role: "user", content: textToolResponses.joined(separator: "\n"), toolCalls: nil, toolCallId: nil)
                        )
                    }
                }
            } catch is CancellationError {
                finalizeActiveTool(output: "Cancelled.")
                self.appendEntry(ChatEntry(kind: .status("Cancelled.", isError: false)), toSession: sessionID, persist: false)
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                finalizeActiveTool(output: "Cancelled.")
                self.appendEntry(ChatEntry(kind: .status("Cancelled.", isError: false)), toSession: sessionID, persist: false)
            } catch {
                finalizeActiveTool(output: "Error: \(error.localizedDescription)")
                AppLogger.error("Agent error: \(error.localizedDescription)")
                self.appendEntry(ChatEntry(kind: .status("Error: \(error.localizedDescription)", isError: true)), toSession: sessionID, persist: false)
            }
        }

        runStates[sessionID] = SessionRunState(task: task, activityPhase: .thinking, startDate: start)
    }

    private func loadSystemPrompt(workDir: String) -> String {
        var base = """
        You are a helpful coding assistant working inside the project directory.
        - For greetings, casual messages, or general questions that do not involve project files, reply directly in plain text without calling any tools.
        - When the user asks to add, change, fix, or implement a feature in the project, you MUST inspect the relevant project file(s) with read_file and apply the code changes with edit_file. Do not just describe how to do it or link to external tools.
        - Use relative paths within the project folder only. If read_file fails because a path is a directory, call list_files with that path.
        - Use grep to search across multiple files when you do not know which file to open. If the target file is already obvious (e.g. from list_files) or if grep returns no matches (such as when adding a new feature that does not exist yet), call read_file directly on the relevant file.
        - Use web_search ONLY when the user explicitly asks for up-to-date information or external documentation from the internet—never use web_search as a fallback for reading or editing local project files.
        - Never call edit_file unless the user asks to modify, add, or fix code.
        """
        if useLocalToolCalls {
            base += """

            # Local Tools (App-Managed Tool Calling)
            You have access to these tools executed on the user's Mac:
            - list_files: {"path": "optional relative subdirectory"} — List files in the project folder or a subdirectory.
            - grep: {"pattern": "text pattern"} — Search for a text pattern across project files with line numbers.
            - read_file: {"path": "relative file path", "start_line": 1, "end_line": 100} — Read a file's contents (start_line and end_line are optional).
            - edit_file: {"path": "relative file path", "old_text": "exact text", "new_text": "replacement text"} — Edit a file.
            - web_search: {"query": "search query"} — Search the web for up-to-date information.
            - spannercg_explore: {"query": "symbol or question"} — Explore the SpannerCG code graph for symbols, call paths, and blast radius in the current project (omit "repo" for the local project; only pass "repo" for a different repo on a shared instance).

            CRITICAL: Never guess, invent, or hallucinate file names, directory listings, or file contents. Whenever you need to call a tool, output ONLY a <tool_call> block in this exact JSON format and stop so the app can run it and return a <tool_response>:
            <tool_call>
            {"name": "list_files", "arguments": {}}
            </tool_call>
            """
        }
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

    private static func isEmptyOrMalformedToolResponse(_ content: String) -> Bool {
        if content.range(of: "<tool_call", options: .caseInsensitive) != nil {
            return true
        }
        var stripped = content
        if let thinkRegex = try? NSRegularExpression(
            pattern: #"<think>[\s\S]*?</think>"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(location: 0, length: (stripped as NSString).length)
            stripped = thinkRegex.stringByReplacingMatches(in: stripped, options: [], range: range, withTemplate: "")
        }
        if let unclosedThink = stripped.range(of: "<think>", options: .caseInsensitive) {
            stripped = String(stripped[..<unclosedThink.lowerBound])
        }
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func parseTextToolCalls(from content: String) -> [ToolCall] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<tool_call>\s*([\s\S]*?)\s*</tool_call>"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }
        let nsContent = content as NSString
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: nsContent.length))
        var results: [ToolCall] = []

        for match in matches {
            guard match.numberOfRanges >= 2 else { continue }
            var body = nsContent.substring(with: match.range(at: 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if body.hasPrefix("```") {
                if let firstNewline = body.firstIndex(of: "\n") {
                    body = String(body[body.index(after: firstNewline)...])
                }
                if body.hasSuffix("```") {
                    body = String(body.dropLast(3))
                }
                body = body.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            guard let obj = parseToolCallJSON(body),
                  let name = obj["name"] as? String,
                  !name.isEmpty else {
                continue
            }

            let argsString: String
            if let str = obj["arguments"] as? String {
                argsString = str
            } else if let dict = obj["arguments"],
                      JSONSerialization.isValidJSONObject(dict),
                      let argData = try? JSONSerialization.data(withJSONObject: dict),
                      let encoded = String(data: argData, encoding: .utf8) {
                argsString = encoded
            } else {
                argsString = "{}"
            }

            results.append(
                ToolCall(
                    id: "app_tc_\(UUID().uuidString.prefix(8))",
                    type: "function",
                    function: .init(name: name, arguments: argsString)
                )
            )
        }
        if !results.isEmpty {
            return results
        }
        let bareJSONCalls = parseBareJSONToolCalls(from: content)
        if !bareJSONCalls.isEmpty {
            return bareJSONCalls
        }
        return parseBareFunctionToolCalls(from: content)
    }

    private static func makeToolCall(
        from obj: [String: Any],
        requireKnownTool: Bool,
        requireArgumentsKey: Bool = false
    ) -> ToolCall? {
        guard let name = obj["name"] as? String, !name.isEmpty else {
            return nil
        }
        if requireKnownTool && !knownToolNames.contains(name) {
            return nil
        }
        if requireArgumentsKey && obj["arguments"] == nil {
            return nil
        }

        let argsString: String
        if let str = obj["arguments"] as? String {
            argsString = str
        } else if let dict = obj["arguments"],
                  JSONSerialization.isValidJSONObject(dict),
                  let argData = try? JSONSerialization.data(withJSONObject: dict),
                  let encoded = String(data: argData, encoding: .utf8) {
            argsString = encoded
        } else {
            argsString = "{}"
        }

        return ToolCall(
            id: "app_tc_\(UUID().uuidString.prefix(8))",
            type: "function",
            function: .init(name: name, arguments: argsString)
        )
    }

    private static func parseBareJSONToolCalls(from content: String) -> [ToolCall] {
        var text = stripThinkBlocks(from: content).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.hasPrefix("`") && text.hasSuffix("`") && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if text.hasPrefix("{"), let obj = parseToolCallJSON(text),
           let call = makeToolCall(from: obj, requireKnownTool: true) {
            return [call]
        }

        if text.hasPrefix("["),
           let data = text.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            let calls = arr.compactMap { makeToolCall(from: $0, requireKnownTool: true) }
            if calls.count == arr.count && !calls.isEmpty {
                return calls
            }
        }

        // Fallback: extract one or more embedded {"name": "...", "arguments": ...} JSON objects
        // from responses that include surrounding prose, markdown fences, or multiple JSON lines.
        let extracted = extractJSONObjects(from: text)
        var calls: [ToolCall] = []
        for candidate in extracted {
            if let obj = parseToolCallJSON(candidate),
               let call = makeToolCall(from: obj, requireKnownTool: true, requireArgumentsKey: true) {
                calls.append(call)
            }
        }
        return calls
    }

    private static func extractJSONObjects(from text: String) -> [String] {
        var objects: [String] = []
        var depth = 0
        var inString = false
        var escaped = false
        var startIndex: String.Index?

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    if depth == 0 {
                        startIndex = idx
                    }
                    depth += 1
                } else if ch == "}" {
                    if depth > 0 {
                        depth -= 1
                        if depth == 0, let start = startIndex {
                            let end = text.index(after: idx)
                            objects.append(String(text[start..<end]))
                            startIndex = nil
                        }
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return objects
    }

    private static let knownToolPrimaryParam: [String: String] = [
        "grep": "pattern",
        "list_files": "path",
        "read_file": "path",
        "web_search": "query",
        "spannercg_explore": "query"
    ]

    private static let knownToolNames: Set<String> = [
        "grep", "list_files", "read_file", "edit_file", "web_search", "spannercg_explore"
    ]

    private static func stripThinkBlocks(from content: String) -> String {
        var stripped = content
        if let thinkRegex = try? NSRegularExpression(
            pattern: #"<think>[\s\S]*?</think>"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(location: 0, length: (stripped as NSString).length)
            stripped = thinkRegex.stringByReplacingMatches(in: stripped, options: [], range: range, withTemplate: "")
        }
        if let unclosedThink = stripped.range(of: "<think>", options: .caseInsensitive) {
            stripped = String(stripped[..<unclosedThink.lowerBound])
        }
        return stripped
    }

    private static func parseBareFunctionToolCalls(from content: String) -> [ToolCall] {
        var text = stripThinkBlocks(from: content).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        // Unwrap a single fenced code block if the entire visible response is fenced.
        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Unwrap inline backticks if the entire response is wrapped like `list_files()`.
        if text.hasPrefix("`") && text.hasSuffix("`") && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }

        guard let callRegex = try? NSRegularExpression(
            pattern: #"^([a-zA-Z_][a-zA-Z0-9_]*)\(([\s\S]*)\)$"#
        ) else {
            return []
        }

        var results: [ToolCall] = []
        for line in lines {
            let nsLine = line as NSString
            guard let match = callRegex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)),
                  match.numberOfRanges >= 3 else {
                // Only treat as bare tool calls if every non-empty line is a valid known tool call.
                return []
            }
            let name = nsLine.substring(with: match.range(at: 1))
            guard knownToolNames.contains(name) else {
                return []
            }
            let rawArgs = nsLine.substring(with: match.range(at: 2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let argsJSON = parseBareCallArguments(rawArgs, toolName: name) else {
                return []
            }
            results.append(
                ToolCall(
                    id: "app_tc_\(UUID().uuidString.prefix(8))",
                    type: "function",
                    function: .init(name: name, arguments: argsJSON)
                )
            )
        }
        return results
    }

    private static func parseBareCallArguments(_ rawArgs: String, toolName: String) -> String? {
        if rawArgs.isEmpty {
            return "{}"
        }
        if rawArgs.hasPrefix("{"), let obj = parseToolCallJSON(rawArgs),
           JSONSerialization.isValidJSONObject(obj),
           let data = try? JSONSerialization.data(withJSONObject: obj),
           let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }

        var dict: [String: Any] = [:]
        // Try keyword arguments: key="value", key='value', key=123, key=true
        if let kwRegex = try? NSRegularExpression(
            pattern: #"([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*(?:"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'|(-?\d+)|(true|false))"#
        ) {
            let nsArgs = rawArgs as NSString
            let matches = kwRegex.matches(in: rawArgs, range: NSRange(location: 0, length: nsArgs.length))
            if !matches.isEmpty {
                for m in matches {
                    let key = nsArgs.substring(with: m.range(at: 1))
                    if m.range(at: 2).location != NSNotFound {
                        dict[key] = nsArgs.substring(with: m.range(at: 2))
                    } else if m.range(at: 3).location != NSNotFound {
                        dict[key] = nsArgs.substring(with: m.range(at: 3))
                    } else if m.range(at: 4).location != NSNotFound,
                              let intVal = Int(nsArgs.substring(with: m.range(at: 4))) {
                        dict[key] = intVal
                    } else if m.range(at: 5).location != NSNotFound {
                        dict[key] = (nsArgs.substring(with: m.range(at: 5)) == "true")
                    }
                }
            }
        }

        // Fallback: single positional string argument, e.g. grep("foo") or list_files("src")
        if dict.isEmpty, let primary = knownToolPrimaryParam[toolName] {
            if (rawArgs.hasPrefix("\"") && rawArgs.hasSuffix("\"")) ||
               (rawArgs.hasPrefix("'") && rawArgs.hasSuffix("'")),
               rawArgs.count >= 2 {
                dict[primary] = String(rawArgs.dropFirst().dropLast())
            } else {
                return nil
            }
        }

        guard !dict.isEmpty,
              JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let encoded = String(data: data, encoding: .utf8) else {
            return nil
        }
        return encoded
    }

    private static func parseToolCallJSON(_ body: String) -> [String: Any]? {
        if let data = body.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }

        // Repair common LLM JSON typos inside <tool_call> (trailing commas, missing closing braces/brackets).
        var repaired = body.replacingOccurrences(
            of: #",\s*([}\]])"#,
            with: "$1",
            options: .regularExpression
        )

        var stack: [Character] = []
        var inString = false
        var escaped = false
        for ch in repaired {
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                continue
            }
            switch ch {
            case "\"":
                inString = true
            case "{":
                stack.append("}")
            case "[":
                stack.append("]")
            case "}", "]":
                if stack.last == ch {
                    stack.removeLast()
                }
            default:
                break
            }
        }

        if !stack.isEmpty {
            repaired.append(contentsOf: stack.reversed())
        }

        guard let repairedData = repaired.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: repairedData) as? [String: Any] else {
            return nil
        }
        return obj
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
        apiKey: String,
        messages: [APIMessage],
        includeTools: Bool
    ) async throws -> (APIMessage, Usage?) {
        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }

        var payload: [String: Any] = [
            "messages": try JSONSerialization.jsonObject(with: JSONEncoder().encode(messages)),
            "max_tokens": 4096
        ]
        if includeTools {
            payload["tools"] = toolDefinitions
        }
        if !model.isEmpty {
            payload["model"] = model
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let token = apiKey.isEmpty ? "local" : apiKey
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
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
        ],
        [
            "type": "function",
            "function": [
                "name": "spannercg_explore",
                "description": "Query the SpannerCG code graph for symbols, call paths, blast radius, and code snippets across the current repo or another indexed repo.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "Natural language question or symbol name to explore in the code graph."],
                        "repo": ["type": "string", "description": "Optional. Omit for the current local project. Only set when querying a different repository on a shared SpannerCG instance."]
                    ],
                    "required": ["query"]
                ]
            ]
        ]
    ]

    nonisolated private static func execTool(
        workDir: String,
        name: String,
        rawArgs: String,
        processBox: CancellableProcessBox
    ) -> String {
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
                "DerivedData", "target", "venv", ".venv", "__pycache__", "Pods", "cache"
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
            let fileValues = try? full.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
            if fileValues?.isDirectory == true {
                return "Error: '\(path)' is a directory, not a file. Call list_files with path=\"\(path)\" to see its contents."
            }
            guard fileValues?.isRegularFile == true else {
                return "Error: file '\(path)' does not exist or is not a regular file. Call list_files to check available files."
            }
            if let fileSize = fileValues?.fileSize, fileSize > 5 * 1024 * 1024 {
                return "Error: file '\(path)' is too large (\(fileSize) bytes > 5 MB). Use grep to search specific lines instead."
            }
            do {
                let text = try String(contentsOf: full, encoding: .utf8)
                let startLine = (args["start_line"] as? Int) ?? 0
                let endLine = (args["end_line"] as? Int) ?? 0
                let output: String
                if startLine > 0 || endLine > 0 {
                    let lines = text.components(separatedBy: "\n")
                    let start = max(1, startLine)
                    let end = (endLine <= 0 || endLine > lines.count) ? lines.count : endLine
                    guard start <= lines.count else {
                        return "Error: start_line \(start) exceeds file length (\(lines.count) lines)"
                    }
                    output = "Lines \(start)-\(end) of \(lines.count):\n" + lines[(start - 1)...(end - 1)].joined(separator: "\n")
                } else {
                    output = text
                }
                if output.count > Self.maxReadFileChars {
                    let totalLines = text.components(separatedBy: "\n").count
                    return String(output.prefix(Self.maxReadFileChars))
                        + "\n… [truncated at \(Self.maxReadFileChars) chars (\(totalLines) total lines); pass start_line and end_line to read remaining sections]"
                }
                return output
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
                if updated == content {
                    return "Error: no changes made (old_text and new_text are identical)."
                }
                try updated.write(to: full, atomically: true, encoding: .utf8)
                return "OK"
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "grep":
            guard let pattern = args["pattern"] as? String else { return "Error: missing pattern" }
            let rootURL = URL(fileURLWithPath: workDir).resolvingSymlinksInPath().standardizedFileURL
            let arguments = [
                "-rnEI",
                "--exclude-dir=.git",
                "--exclude-dir=cache",
                "--exclude-dir=node_modules",
                "--exclude-dir=.build",
                "--exclude-dir=build",
                "--exclude-dir=dist",
                "--exclude-dir=DerivedData",
                "--exclude-dir=target",
                "--exclude-dir=venv",
                "--exclude-dir=.venv",
                "--exclude-dir=__pycache__",
                "--exclude-dir=Pods",
                "--exclude=.git",
                "--exclude=.env",
                "--exclude=.env.*",
                "--",
                pattern,
                "."
            ]
            return Self.runBoundedProcess(
                executableURL: URL(fileURLWithPath: "/usr/bin/grep"),
                arguments: arguments,
                currentDirectoryURL: rootURL,
                maxBytes: Self.maxGrepOutputBytes,
                emptyMessage: "No matches found",
                truncationHint: "narrow your grep pattern",
                processBox: processBox
            )

        case "web_search":
            guard let toolURL = Self.resolveWebToolURL() else {
                return "Error: web_tool binary not found. Please rebuild the app using gui/build.sh."
            }
            return Self.runBoundedProcess(
                executableURL: toolURL,
                arguments: [rawArgs],
                currentDirectoryURL: nil,
                maxBytes: Self.maxGrepOutputBytes,
                emptyMessage: "No results found",
                truncationHint: "reduce max_results",
                processBox: processBox
            )

        case "spannercg_explore":
            guard let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty else {
                return "Error: missing query"
            }
            guard let spannercgURL = Self.resolveSpannerCGURL() else {
                return "Error: spannercg CLI not found. Install it with 'npm install -g @google-cloud/spannercg' and run 'spannercg connect' or 'spannercg setup'. See README.md for setup instructions."
            }
            let rootURL = URL(fileURLWithPath: workDir).resolvingSymlinksInPath().standardizedFileURL
            var arguments = ["explore"]
            if let repo = (args["repo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !repo.isEmpty,
               repo != ".",
               repo != rootURL.lastPathComponent {
                arguments.append(contentsOf: ["--repo", repo])
            }
            arguments.append(query)
            var env = ProcessInfo.processInfo.environment
            let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "\(FileManager.default.homeDirectoryForCurrentUser.path)/.npm-global/bin"]
            let currentPath = env["PATH"] ?? "/usr/bin:/bin"
            env["PATH"] = (extraPaths + [currentPath]).joined(separator: ":")
            return Self.runBoundedProcess(
                executableURL: spannercgURL,
                arguments: arguments,
                currentDirectoryURL: rootURL,
                environment: env,
                maxBytes: Self.maxGrepOutputBytes,
                emptyMessage: "No results found",
                truncationHint: "narrow your query",
                processBox: processBox
            )

        default:
            return "Unknown tool"
        }
    }

    nonisolated private static func runBoundedProcess(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]? = nil,
        maxBytes: Int,
        emptyMessage: String,
        truncationHint: String,
        processBox: CancellableProcessBox
    ) -> String {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }
        if let environment {
            process.environment = environment
        }

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        guard processBox.attach(process) else {
            return "Cancelled."
        }

        do {
            try process.run()
            let readHandle = pipe.fileHandleForReading
            var collected = Data()
            var wasTruncated = false

            while let chunk = try readHandle.read(upToCount: 8192), !chunk.isEmpty {
                let remaining = maxBytes - collected.count
                if chunk.count <= remaining {
                    collected.append(chunk)
                } else {
                    if remaining > 0 {
                        collected.append(chunk.prefix(remaining))
                    }
                    wasTruncated = true
                    if process.isRunning {
                        process.terminate()
                    }
                    break
                }
            }
            try? readHandle.close()
            process.waitUntilExit()

            var out = String(decoding: collected, as: UTF8.self)
            if wasTruncated {
                if let lastNewline = out.lastIndex(of: "\n") {
                    out = String(out[..<lastNewline])
                }
                out += "\n… [truncated at \(maxBytes) bytes; \(truncationHint)]"
            }
            return out.isEmpty ? emptyMessage : out
        } catch {
            return "Error: \(error.localizedDescription)"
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

    nonisolated private static func resolveSpannerCGURL() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var searchDirs: [String] = []
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            searchDirs.append(contentsOf: envPath.split(separator: ":").map(String.init))
        }
        searchDirs.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "/usr/bin"
        ])
        for dir in searchDirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("spannercg")
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    nonisolated private static func isProtectedComponents<S: StringProtocol>(_ components: [S]) -> Bool {
        for comp in components {
            if comp.lowercased() == ".git" || comp.lowercased() == "cache" {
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
            .map { $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
            .filter { !$0.isEmpty }

        guard !fileLines.isEmpty, !oldLines.isEmpty else {
            return "Error: old_text not found in file. Call read_file to inspect the exact current contents before retrying."
        }

        let normFileLines = fileLines.map { $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let oldSet = Set(oldLines)
        let windowSize = max(oldLines.count, 1)

        var bestStart: Int?
        var bestScore = 0

        let maxStart = max(0, fileLines.count - 1)
        for i in 0...maxStart {
            let end = min(fileLines.count, i + windowSize)
            var score = 0
            for j in i..<end {
                if oldSet.contains(normFileLines[j]) {
                    score += 1
                }
            }
            // Prefer higher overlap; tie-break by matching the first non-empty old line at index i.
            if score > bestScore || (score > 0 && score == bestScore && normFileLines[i] == oldLines[0] && bestStart.map({ normFileLines[$0] != oldLines[0] }) == true) {
                bestScore = score
                bestStart = i
            }
        }

        // Fallback: if no full line matched, search for the longest distinctive line as a substring.
        if bestStart == nil, let longest = oldLines.max(by: { $0.count < $1.count }), longest.count >= 8 {
            let needle = String(longest.prefix(40))
            if let idx = normFileLines.firstIndex(where: { $0.contains(needle) }) {
                bestStart = idx
            }
        }

        if let matchIdx = bestStart {
            let start = max(0, matchIdx - 1)
            let end = min(fileLines.count - 1, matchIdx + max(oldLines.count, 5) + 1)
            let snippet = (start...end).map { "\($0 + 1): \(fileLines[$0])" }.joined(separator: "\n")
            return "Error: old_text not found in file. Nearest match starts at line \(start + 1):\n\(snippet)\nUse the exact lines from the file before retrying edit_file."
        }

        return "Error: old_text not found in file. Call read_file to inspect the exact current contents before retrying."
    }
}
