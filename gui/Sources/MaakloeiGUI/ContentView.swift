import AppKit
import SwiftUI

struct ContentView: View {
    @Bindable var engine: AgentEngine
    @Bindable var proxyManager: ProxyServerManager
    @State private var prompt: String = ""
    @State private var showChatsSidebar: Bool = false
    @State private var showServerLogs: Bool = false
    @State private var showConnectPopover: Bool = false
    @State private var connectURL: String = ""
    @State private var rapidModels: [RapidMLXModel] = []
    @State private var isFetchingRapidModels: Bool = false
    @State private var rapidModelsError: String?
    @State private var copiedRapidModel: String?

    var body: some View {
        HStack(spacing: 0) {
            if showChatsSidebar {
                chatsSidebar
                Divider()
            }
            VStack(spacing: 0) {
                topBar
                Divider()
                chatArea
                Divider()
                composerBar
            }
        }
        .sheet(isPresented: $showServerLogs) {
            ServerLogsSheet()
        }
        .task {
            if proxyManager.autoStart && !proxyManager.state.isRunningOrStarting {
                proxyManager.start(baseURL: engine.baseURL) {
                    await engine.fetchModels()
                }
            } else {
                await engine.fetchModels()
            }
        }
    }

    private var chatsSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Chats")
                    .font(.headline)
                Spacer()
                Button {
                    engine.startNewChat()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .help("Start New Chat (⌘N)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if engine.sessions.isEmpty {
                VStack(spacing: 6) {
                    Text("No saved chats yet")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(engine.sessions) { session in
                            let isActive = session.id == engine.activeSessionID
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        if engine.isSessionRunning(session.id) {
                                            ProgressView()
                                                .controlSize(.mini)
                                        }
                                        Text(session.title)
                                            .font(.callout.weight(isActive ? .semibold : .regular))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                    HStack(spacing: 4) {
                                        if let dir = session.workDir, !dir.isEmpty {
                                            Text(URL(fileURLWithPath: dir).lastPathComponent)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Text("·")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                        Text(session.updatedAt, style: .relative)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    engine.selectSession(id: session.id)
                                }

                                Button {
                                    engine.deleteSession(id: session.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .help("Delete chat")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(isActive ? Color.accentColor.opacity(0.16) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(8)
                }
            }
        }
        .frame(width: 230)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showChatsSidebar.toggle()
                }
            } label: {
                Label("Chats", systemImage: "sidebar.left")
                    .labelStyle(.iconOnly)
            }
            .help(showChatsSidebar ? "Hide chats" : "Show chats")

            Button {
                engine.startNewChat()
            } label: {
                Label("New Chat", systemImage: "square.and.pencil")
                    .lineLimit(1)
            }
            .help("Start New Chat (⌘N)")

            Menu {
                if !engine.recentWorkDirs.isEmpty {
                    Section("Recent Projects") {
                        ForEach(engine.recentWorkDirs, id: \.self) { dir in
                            Button {
                                engine.setWorkDir(dir)
                            } label: {
                                let name = URL(fileURLWithPath: dir).lastPathComponent
                                if dir == engine.workDir {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(name)
                                }
                            }
                            .help(dir)
                        }
                    }
                    Divider()
                }
                Button {
                    pickFolder()
                } label: {
                    Label("Select Folder…", systemImage: "folder.badge.plus")
                }
            } label: {
                Label(
                    engine.workDir.isEmpty ? "Select Folder…" : URL(fileURLWithPath: engine.workDir).lastPathComponent,
                    systemImage: "folder"
                )
                .lineLimit(1)
            }
            .help(engine.workDir.isEmpty ? "Select a project working directory" : engine.workDir)

            Spacer()

            serverControl

            HStack(spacing: 6) {
                if engine.models.isEmpty {
                    Text(engine.isLoadingModels ? "Loading models…" : "No models")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Model", selection: $engine.selectedModel) {
                        ForEach(engine.models, id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240)
                }

                Button {
                    Task { await engine.fetchModels() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(engine.isLoadingModels)
                .help("Refresh models")
            }

            Button {
                engine.clearChat()
            } label: {
                Image(systemName: "trash")
            }
            .help("Clear chat (⌘N)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var serverControl: some View {
        HStack(spacing: 10) {
            Toggle("Run server on Start this app", isOn: $proxyManager.autoStart)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption)
                .lineLimit(1)

            Toggle("Full offline", isOn: $proxyManager.fullOffline)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption)
                .lineLimit(1)
                .help("Prevent uv (PyPI) and Hugging Face Hub network requests. Restart server to apply.")

            HStack(spacing: 6) {
                Circle()
                    .fill(serverStatusColor)
                    .frame(width: 8, height: 8)
                Button {
                    proxyManager.toggle(baseURL: engine.baseURL) {
                        await engine.fetchModels()
                    }
                } label: {
                    Label(
                        proxyManager.state.isRunningOrStarting ? "Stop Server" : "Start Server",
                        systemImage: proxyManager.state.isRunningOrStarting ? "stop.fill" : "play.fill"
                    )
                }
                .help(serverStatusHelp)

                Button {
                    connectURL = engine.baseURL
                    showConnectPopover = true
                } label: {
                    Label("Connect", systemImage: "link")
                }
                .help("Connect to an existing MLX proxy server")
                .popover(isPresented: $showConnectPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Connect to Server")
                            .font(.headline)
                        TextField("http://127.0.0.1:8082", text: $connectURL)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                            .onSubmit {
                                connectToServer()
                            }
                        HStack(spacing: 4) {
                            Text("Fast server for MacBook:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Link("rapidmlx.com", destination: URL(string: "https://rapidmlx.com")!)
                                .font(.caption)
                        }

                        Divider()

                        HStack {
                            Button {
                                fetchRapidMLXModels()
                            } label: {
                                HStack(spacing: 6) {
                                    if isFetchingRapidModels {
                                        ProgressView()
                                            .controlSize(.mini)
                                    }
                                    Text("fetch 'rapid-mlx ls' models")
                                }
                            }
                            .disabled(isFetchingRapidModels)
                            Spacer()
                        }

                        if let rapidModelsError {
                            Text(rapidModelsError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                        }

                        if !rapidModels.isEmpty {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(rapidModels) { model in
                                        let isCopied = copiedRapidModel == model.target
                                        HStack(spacing: 8) {
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(model.target)
                                                    .font(.system(.caption, design: .monospaced))
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                if !model.size.isEmpty {
                                                    Text(model.size)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            Spacer()
                                            Button {
                                                let cmd = "rapid-mlx serve \(model.target)"
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(cmd, forType: .string)
                                                copiedRapidModel = model.target
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                                    if copiedRapidModel == model.target {
                                                        copiedRapidModel = nil
                                                    }
                                                }
                                            } label: {
                                                Label(
                                                    isCopied ? "Copied" : "Copy serve",
                                                    systemImage: isCopied ? "checkmark" : "doc.on.doc"
                                                )
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .help("Copy: rapid-mlx serve \(model.target)")
                                        }
                                    }
                                }
                            }
                            .frame(height: min(CGFloat(rapidModels.count) * 38 + 8, 200))
                        }

                        HStack {
                            Spacer()
                            Button("Cancel") {
                                showConnectPopover = false
                            }
                            Button("Connect") {
                                connectToServer()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(connectURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .frame(minWidth: 320, maxWidth: 460)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                }

                Button {
                    showServerLogs = true
                } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                }
                .help("Show server logs")
            }
        }
    }

    private func connectToServer() {
        var cleaned = connectURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else { return }
        engine.baseURL = cleaned
        showConnectPopover = false
        Task {
            await engine.fetchModels()
        }
    }

    private func fetchRapidMLXModels() {
        isFetchingRapidModels = true
        rapidModelsError = nil

        Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", "rapid-mlx ls"]
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            do {
                try process.run()
                process.waitUntilExit()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: outData, encoding: .utf8) ?? ""
                let errOutput = String(data: errData, encoding: .utf8) ?? ""

                if process.terminationStatus != 0 {
                    let msg = errOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayMsg = msg.isEmpty ? "rapid-mlx ls failed (exit \(process.terminationStatus))" : msg
                    AppLogger.error("rapid-mlx ls: \(displayMsg)")
                    await MainActor.run {
                        self.rapidModelsError = displayMsg
                        self.isFetchingRapidModels = false
                    }
                    return
                }

                let parsed = RapidMLXModel.parseCached(from: output)
                AppLogger.info("rapid-mlx ls: found \(parsed.count) cached model(s)")
                await MainActor.run {
                    self.rapidModels = parsed
                    if parsed.isEmpty {
                        self.rapidModelsError = "No cached models found."
                    }
                    self.isFetchingRapidModels = false
                }
            } catch {
                AppLogger.error("rapid-mlx ls launch failed: \(error.localizedDescription)")
                await MainActor.run {
                    self.rapidModelsError = error.localizedDescription
                    self.isFetchingRapidModels = false
                }
            }
        }
    }

    private var serverStatusColor: Color {
        switch proxyManager.state {
        case .running: return .green
        case .starting: return .orange
        case .error: return .red
        case .stopped: return .secondary.opacity(0.5)
        }
    }

    private var serverStatusHelp: String {
        switch proxyManager.state {
        case .running: return "MLX proxy is running (⌘⇧S to stop)"
        case .starting: return "Starting MLX proxy…"
        case .error(let msg): return "Server error: \(msg)"
        case .stopped: return "MLX proxy is stopped (⌘⇧S to start)"
        }
    }

    private var chatArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if engine.entries.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 32))
                                .foregroundStyle(.secondary)
                            Text("Maakloei Coding Agent")
                                .font(.title3.weight(.semibold))
                            Text("Select a folder and model above, then ask anything.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                    } else {
                        if engine.hasOlderHistory {
                            Button("Load older messages") {
                                engine.loadMoreHistory()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                        }
                        ForEach(engine.entries) { entry in
                            EntryRow(entry: entry) {
                                engine.deleteEntry(id: entry.id)
                            }
                            .id(entry.id)
                        }
                        if engine.isRunning && engine.activityPhase == .thinking {
                            ThinkingIndicatorRow(startDate: engine.runStartDate)
                                .id("thinking-indicator")
                        }
                    }
                }
                .padding(16)
            }
            .onChange(of: engine.entries.count) { _, _ in
                if engine.isRunning && engine.activityPhase == .thinking {
                    proxy.scrollTo("thinking-indicator", anchor: .bottom)
                } else if let last = engine.entries.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
            .onChange(of: engine.activityPhase) { _, phase in
                if phase == .thinking {
                    proxy.scrollTo("thinking-indicator", anchor: .bottom)
                }
            }
        }
    }

    private var composerBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask Maakloei…", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...8)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                )
                .onSubmit {
                    submitPrompt()
                }

            if engine.isRunning {
                if let start = engine.runStartDate {
                    TimelineView(.periodic(from: start, by: 1.0)) { ctx in
                        let secs = Int(ctx.date.timeIntervalSince(start))
                        Text("\(secs)s")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    engine.cancel()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(.escape, modifiers: [])
            } else {
                Button {
                    submitPrompt()
                } label: {
                    Label("Send", systemImage: "paperplane.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(.bar)
    }

    private func submitPrompt() {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if engine.workDir.isEmpty {
            pickFolder()
            guard !engine.workDir.isEmpty else { return }
        }
        let text = prompt
        prompt = ""
        engine.send(prompt: text)
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !engine.workDir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: engine.workDir)
        }
        if panel.runModal() == .OK, let url = panel.url {
            engine.setWorkDir(url.path)
        }
    }
}

private struct EntryRow: View {
    let entry: ChatEntry
    let onDelete: () -> Void
    @State private var expandedTool: Bool

    init(entry: ChatEntry, onDelete: @escaping () -> Void) {
        self.entry = entry
        self.onDelete = onDelete
        if case .tool(let name, _, _, _, _) = entry.kind, name == "edit_file" {
            _expandedTool = State(initialValue: true)
        } else {
            _expandedTool = State(initialValue: false)
        }
    }

    private static func estimateTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.utf8.count + 3) / 4)
    }

    var body: some View {
        switch entry.kind {
        case .user(let text):
            let tokens = Self.estimateTokens(text)
            HStack {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    HStack(spacing: 6) {
                        Text("~\(tokens) tok")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        CopyButton(text: text)
                        MessageMenuButton(onDelete: onDelete)
                    }
                    .padding(.trailing, 4)
                }
            }

        case .assistant(let text, let elapsed, let usage):
            VStack(alignment: .leading, spacing: 6) {
                MarkdownView(text: text)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                HStack(spacing: 8) {
                    if usage.totalTokens > 0 {
                        Text(String(
                            format: "Done in %.2fs  •  %d tok (%d in, %d out)",
                            elapsed,
                            usage.totalTokens,
                            usage.promptTokens,
                            usage.completionTokens
                        ))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    } else {
                        Text(String(
                            format: "Done in %.2fs  •  ~%d tok",
                            elapsed,
                            Self.estimateTokens(text)
                        ))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }

                    CopyButton(text: text)
                    MessageMenuButton(onDelete: onDelete)
                }
                .padding(.leading, 4)
            }

        case .tool(let name, let arguments, let output, let isRunning, let duration):
            let isError = !isRunning && output.hasPrefix("Error:")
            let editArgs = name == "edit_file" ? EditFileArgs.parse(arguments) : nil
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: expandedTool ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)

                        if isRunning {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(isError ? .red : .green)
                                .font(.caption)
                        }

                        Text(name)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 4))

                        if let editArgs {
                            Text(editArgs.path)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)

                            let stats = editArgs.diffStats
                            HStack(spacing: 4) {
                                if stats.added > 0 {
                                    Text("+\(stats.added)")
                                        .foregroundStyle(.green)
                                }
                                if stats.removed > 0 {
                                    Text("-\(stats.removed)")
                                        .foregroundStyle(.red)
                                }
                            }
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        } else if !arguments.isEmpty && arguments != "{}" {
                            Text(arguments)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if !isRunning {
                            let argTokens = Self.estimateTokens(arguments)
                            let outTokens = Self.estimateTokens(output)
                            let totalToolTokens = argTokens + outTokens
                            Text("~\(totalToolTokens) tok")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .help("Args: ~\(argTokens) tok, Output: ~\(outTokens) tok")
                        }

                        if let duration {
                            Text(duration < 1 ? String(format: "%.0fms", duration * 1000) : String(format: "%.2fs", duration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        expandedTool.toggle()
                    }

                    MessageMenuButton(onDelete: onDelete)
                }

                if expandedTool {
                    VStack(alignment: .leading, spacing: 6) {
                        if let editArgs {
                            EditFileDiffView(args: editArgs)
                        } else if !arguments.isEmpty && arguments != "{}" {
                            Text("Arguments")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(arguments)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .textBackgroundColor))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }

                        if !output.isEmpty && !(editArgs != nil && output == "OK") {
                            let maxPreview = 500
                            let isTruncated = output.utf8.count > maxPreview
                            let displayOutput = isTruncated
                                ? String(output.prefix(maxPreview)) + "\n… (truncated, \(output.utf8.count) bytes total)"
                                : output
                            Text("Output")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ScrollView {
                                Text(displayOutput)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 200)
                            .padding(6)
                            .background(Color(nsColor: .textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )

        case .status(let message, let isError):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(isError ? .red : .secondary)
                    .textSelection(.enabled)
                CopyButton(text: message)
                MessageMenuButton(onDelete: onDelete)
            }
            .padding(.horizontal, 4)
        }
    }
}

private struct MessageMenuButton: View {
    let onDelete: () -> Void
    @State private var showDeleteConfirm = false

    var body: some View {
        Menu {
            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(90))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Message actions")
        .confirmationDialog(
            "Delete this message?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                onDelete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently remove the message from the conversation.")
        }
    }
}

private struct EditFileArgs: Decodable {
    let path: String
    let oldText: String
    let newText: String

    enum CodingKeys: String, CodingKey {
        case path
        case oldText = "old_text"
        case newText = "new_text"
    }

    enum SideCellKind {
        case unchanged
        case removed
        case added
        case empty
    }

    struct SideCell {
        let kind: SideCellKind
        let text: String
    }

    struct SideBySideRow: Identifiable {
        let id: Int
        let left: SideCell
        let right: SideCell
    }

    static func parse(_ raw: String) -> EditFileArgs? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(EditFileArgs.self, from: data)
    }

    var sideBySideRows: [SideBySideRow] {
        let normOld = oldText.replacingOccurrences(of: "\r\n", with: "\n")
        let normNew = newText.replacingOccurrences(of: "\r\n", with: "\n")
        let oldLines = normOld.isEmpty ? [] : normOld.components(separatedBy: "\n")
        let newLines = normNew.isEmpty ? [] : normNew.components(separatedBy: "\n")

        let difference = newLines.difference(from: oldLines)
        var removedIndices = Set<Int>()
        var insertedIndices = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _):
                removedIndices.insert(offset)
            case .insert(let offset, _, _):
                insertedIndices.insert(offset)
            }
        }

        var rows: [SideBySideRow] = []
        var oldIdx = 0
        var newIdx = 0
        var nextID = 0

        while oldIdx < oldLines.count || newIdx < newLines.count {
            var removedBlock: [String] = []
            while oldIdx < oldLines.count && removedIndices.contains(oldIdx) {
                removedBlock.append(oldLines[oldIdx])
                oldIdx += 1
            }

            var addedBlock: [String] = []
            while newIdx < newLines.count && insertedIndices.contains(newIdx) {
                addedBlock.append(newLines[newIdx])
                newIdx += 1
            }

            let pairCount = max(removedBlock.count, addedBlock.count)
            for i in 0..<pairCount {
                let leftCell: SideCell = i < removedBlock.count
                    ? SideCell(kind: .removed, text: removedBlock[i])
                    : SideCell(kind: .empty, text: "")
                let rightCell: SideCell = i < addedBlock.count
                    ? SideCell(kind: .added, text: addedBlock[i])
                    : SideCell(kind: .empty, text: "")
                rows.append(SideBySideRow(id: nextID, left: leftCell, right: rightCell))
                nextID += 1
            }

            if oldIdx < oldLines.count && newIdx < newLines.count {
                let text = oldLines[oldIdx]
                rows.append(SideBySideRow(
                    id: nextID,
                    left: SideCell(kind: .unchanged, text: text),
                    right: SideCell(kind: .unchanged, text: text)
                ))
                nextID += 1
                oldIdx += 1
                newIdx += 1
            }
        }

        return rows
    }

    var diffStats: (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for row in sideBySideRows {
            if row.left.kind == .removed { removed += 1 }
            if row.right.kind == .added { added += 1 }
        }
        return (added, removed)
    }
}

private struct EditFileDiffView: View {
    let args: EditFileArgs

    var body: some View {
        let rows = args.sideBySideRows
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Old")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 1)

                Text("New")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.primary.opacity(0.04))

            Divider()

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        HStack(alignment: .top, spacing: 0) {
                            diffCell(row.left)
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(width: 1)
                            diffCell(row.right)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .textSelection(.enabled)
            }
            .frame(maxHeight: 280)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func diffCell(_ cell: EditFileArgs.SideCell) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(prefix(for: cell.kind))
                .foregroundStyle(prefixColor(for: cell.kind))
                .frame(width: 10, alignment: .center)
            Text(cell.text.isEmpty ? " " : cell.text)
                .foregroundStyle(textColor(for: cell.kind))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(.caption, design: .monospaced))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(backgroundColor(for: cell.kind))
    }

    private func prefix(for kind: EditFileArgs.SideCellKind) -> String {
        switch kind {
        case .removed: return "-"
        case .added: return "+"
        case .unchanged, .empty: return " "
        }
    }

    private func prefixColor(for kind: EditFileArgs.SideCellKind) -> Color {
        switch kind {
        case .removed: return .red
        case .added: return .green
        case .unchanged, .empty: return .secondary
        }
    }

    private func textColor(for kind: EditFileArgs.SideCellKind) -> Color {
        switch kind {
        case .removed: return .red
        case .added: return .green
        case .unchanged: return .primary
        case .empty: return .clear
        }
    }

    private func backgroundColor(for kind: EditFileArgs.SideCellKind) -> Color {
        switch kind {
        case .removed: return Color.red.opacity(0.12)
        case .added: return Color.green.opacity(0.12)
        case .unchanged: return .clear
        case .empty: return Color.primary.opacity(0.025)
        }
    }
}

private struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.caption)
                .foregroundStyle(copied ? .green : .secondary)
        }
        .buttonStyle(.borderless)
        .help(copied ? "Copied" : "Copy")
    }
}

private struct ServerLogsSheet: View {
    enum LogSource: String, CaseIterable, Identifiable {
        case app = "App"
        case proxy = "Proxy"
        case server = "MLX Server"

        var id: String { rawValue }

        var path: String {
            switch self {
            case .app: return AppLogger.logPath
            case .proxy: return "/tmp/mlx-proxy.log"
            case .server: return "/tmp/mlx-server.log"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var selectedLog: LogSource = .app
    @State private var logText: String = ""
    @State private var copied: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Logs")
                    .font(.headline)

                Picker("Log", selection: $selectedLog) {
                    ForEach(LogSource.allCases) { source in
                        Text(source.rawValue).tag(source)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 300)

                Spacer()

                Button {
                    loadLog()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh logs")

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(logText, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(copied ? .green : .primary)
                }
                .disabled(logText.isEmpty)
                .help(copied ? "Copied" : "Copy logs")

                Button("Clear") {
                    try? "".write(toFile: selectedLog.path, atomically: true, encoding: .utf8)
                    loadLog()
                }
                .disabled(logText.isEmpty)

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(12)
            .background(.bar)

            Divider()

            ScrollView {
                if logText.isEmpty {
                    Text("No logs yet at \(selectedLog.path)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                } else {
                    Text(logText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 640, minHeight: 420)
        .task(id: selectedLog) {
            while !Task.isCancelled {
                loadLog()
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    private func loadLog() {
        logText = (try? String(contentsOfFile: selectedLog.path, encoding: .utf8)) ?? ""
    }
}

private struct ThinkingIndicatorRow: View {
    let startDate: Date?

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            TimelineView(.periodic(from: startDate ?? .now, by: 0.45)) { ctx in
                let step = Int(ctx.date.timeIntervalSinceReferenceDate / 0.45) % 4
                let dots = String(repeating: ".", count: step)
                Text("Thinking\(dots)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 74, alignment: .leading)
            }
            if let startDate {
                TimelineView(.periodic(from: startDate, by: 1.0)) { ctx in
                    let secs = max(0, Int(ctx.date.timeIntervalSince(startDate)))
                    Text("\(secs)s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RapidMLXModel: Identifiable {
    let id: String
    let target: String
    let hfRepo: String
    let size: String

    static func parseCached(from output: String) -> [RapidMLXModel] {
        // Strip ANSI escape sequences if present
        let cleaned = output.replacingOccurrences(
            of: #"\u{001B}\[[0-9;]*[A-Za-z]"#,
            with: "",
            options: .regularExpression
        )
        let lines = cleaned.components(separatedBy: .newlines)

        var inCachedSection = false
        var seenHeader = false
        var models: [RapidMLXModel] = []
        var seenTargets = Set<String>()

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("Cached models") {
                inCachedSection = true
                continue
            }
            guard inCachedSection else { continue }

            if line.hasPrefix("Total:") || line.hasPrefix("Tip:") || line.hasPrefix("Next:") {
                break
            }
            if line.hasPrefix("Alias") && line.contains("HF repo") {
                seenHeader = true
                continue
            }
            if line.allSatisfy({ $0 == "─" || $0 == "-" }) {
                continue
            }
            guard seenHeader else { continue }

            // Split columns separated by 2+ spaces
            let cols = line
                .replacingOccurrences(of: #"\s{2,}"#, with: "\t", options: .regularExpression)
                .components(separatedBy: "\t")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            guard cols.count >= 2 else { continue }
            let alias = cols[0]
            let hfRepo = cols[1]
            let size = cols.count >= 3 ? cols[2] : ""

            // Skip incomplete / draft sidecar / non-repo note lines
            if alias == "(incomplete)" || alias == "(draft sidecar)" || !hfRepo.contains("/") {
                continue
            }

            let target = (alias == "(unmapped)" || alias.isEmpty) ? hfRepo : alias
            guard seenTargets.insert(target).inserted else { continue }
            models.append(RapidMLXModel(id: target, target: target, hfRepo: hfRepo, size: size))
        }

        return models
    }
}
