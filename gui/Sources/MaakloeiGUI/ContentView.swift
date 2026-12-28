import AppKit
import AVFoundation
import SwiftUI

struct ContentView: View {
    @Bindable var engine: AgentEngine
    @Bindable var proxyManager: ProxyServerManager
    @State private var showChatsSidebar: Bool = false
    @State private var showServerLogs: Bool = false
    @AppStorage("maakloei.hideWelcomeMessage") private var hideWelcomeMessage: Bool = false
    @AppStorage("maakloei.proxyMaxToolChars") private var proxyMaxToolChars: String = "8000"
    @AppStorage("maakloei.proxyTemperature") private var proxyTemperature: String = ""
    @AppStorage("maakloei.proxyTopP") private var proxyTopP: String = ""
    @AppStorage("maakloei.proxyTopK") private var proxyTopK: String = ""
    @State private var showWelcomeSheet: Bool = false
    @StateObject private var audioRecorder: AudioRecorder = AudioRecorder()
    @State private var recordingFileName: String? = nil
    @State private var showSettings: Bool = false
    @State private var showConnectionsMarketplace: Bool = false
    @State private var connectURL: String = ""
    @State private var rapidModels: [RapidMLXModel] = []
    @State private var isFetchingRapidModels: Bool = false
    @State private var rapidModelsError: String?
    @State private var copiedRapidModel: String?
    @State private var copiedProxyCmd: Bool = false
    @State private var isRapidProxyRunning: Bool? = nil
    @State private var isSelectingMessages: Bool = false
    @State private var selectedEntryIDs: Set<UUID> = []
    @State private var copiedSelectedMessages: Bool = false

    var body: some View {
        HStack(spacing: 0) {
            if showChatsSidebar {
                chatsSidebar
                Divider()
            }
            VStack(spacing: 0) {
                topBar
                Divider()
                if isSelectingMessages {
                    selectionBar
                    Divider()
                }
                chatArea
                Divider()
                ComposerBar(
                    workDir: engine.workDir,
                    isRunning: engine.isRunning,
                    runStartDate: engine.runStartDate,
                    onSubmit: { text in
                        submitPrompt(text)
                    },
                    onCancel: {
                        engine.cancel()
                    },
                    audioRecorder: audioRecorder
                )
            }
        }
        .sheet(isPresented: $showServerLogs) {
            ServerLogsSheet()
        }
        .sheet(isPresented: $showSettings) {
            settingsSheet
        }
        .sheet(isPresented: $showWelcomeSheet) {
            WelcomeSheet(hideWelcomeMessage: $hideWelcomeMessage)
        }
        .onChange(of: engine.activeSessionID) { _, _ in
            isSelectingMessages = false
            selectedEntryIDs.removeAll()
        }
        .onAppear {
            if !hideWelcomeMessage {
                showWelcomeSheet = true
            }
        }
        .task {
            if proxyManager.autoStart && !proxyManager.state.isRunningOrStarting {
                proxyManager.start(baseURL: engine.baseURL, apiKey: engine.apiKey) {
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

            settingsButton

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
                if isSelectingMessages {
                    isSelectingMessages = false
                    selectedEntryIDs.removeAll()
                } else {
                    isSelectingMessages = true
                }
            } label: {
                Image(systemName: isSelectingMessages ? "checkmark.circle.fill" : "checkmark.circle")
            }
            .disabled(engine.entries.isEmpty && !isSelectingMessages)
            .help(isSelectingMessages ? "Exit message selection" : "Select messages to copy")

            Button {
                isSelectingMessages = false
                selectedEntryIDs.removeAll()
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

    private var settingsButton: some View {
        Button {
            connectURL = engine.baseURL
            showSettings = true
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(serverStatusColor)
                    .frame(width: 8, height: 8)
                Label("Settings", systemImage: "gearshape")
                    .lineLimit(1)
            }
        }
        .help("Server & connection settings (\(serverStatusHelp))")
    }

    private var settingsSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Settings")
                    .font(.headline)
                Spacer()
                Button("Done") {
                    showSettings = false
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Local Server")
                        .font(.subheadline.weight(.semibold))

                    HStack(spacing: 8) {
                        Circle()
                            .fill(serverStatusColor)
                            .frame(width: 8, height: 8)
                        Text(serverStatusHelp)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            proxyManager.toggle(baseURL: engine.baseURL, apiKey: engine.apiKey) {
                                await engine.fetchModels()
                            }
                        } label: {
                            Label(
                                proxyManager.state.isRunningOrStarting ? "Stop Server" : "Start Server",
                                systemImage: proxyManager.state.isRunningOrStarting ? "stop.fill" : "play.fill"
                            )
                        }
                        Button {
                            showSettings = false
                            DispatchQueue.main.async {
                                showServerLogs = true
                            }
                        } label: {
                            Label("Logs", systemImage: "doc.text.magnifyingglass")
                        }
                        .help("Show server logs")
                    }

                    Toggle("Run server on Start this app", isOn: $proxyManager.autoStart)
                        .toggleStyle(.checkbox)

                    Toggle("Full offline", isOn: $proxyManager.fullOffline)
                        .toggleStyle(.checkbox)
                        .help("Prevent uv (PyPI) and Hugging Face Hub network requests. Restart server to apply.")
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Connect to Server")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button {
                            showConnectionsMarketplace = true
                        } label: {
                            Label("Marketplace", systemImage: "storefront")
                        }
                        .controlSize(.small)
                        .help("Browse OpenAI-compatible AI provider presets")
                    }

                    HStack(spacing: 8) {
                        TextField("http://127.0.0.1:8082", text: $connectURL)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                connectToServer()
                            }
                        Button("Connect") {
                            connectToServer()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(connectURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    SecureField("API Key (optional)", text: $engine.apiKey)
                        .textFieldStyle(.roundedBorder)

                    Toggle("Use tool call by this app", isOn: $engine.useLocalToolCalls)
                        .toggleStyle(.checkbox)
                        .help("Handle tool calling via prompt (<tool_call>) in this app for remote servers/models that don't support OpenAI native tools.")

                    HStack(spacing: 4) {
                        Text("Fast server for MacBook:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Link("rapidmlx.com", destination: URL(string: "https://rapidmlx.com")!)
                            .font(.caption)
                    }

                    HStack(spacing: 8) {
                        Text("Max tool chars:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("8000", text: $proxyMaxToolChars)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .help("Value passed to --max-tool-chars when copying the proxy command")
                        Spacer()
                        HStack(spacing: 5) {
                            Circle()
                                .fill(isRapidProxyRunning == true ? Color.green : (isRapidProxyRunning == false ? Color.gray : Color.orange))
                                .frame(width: 7, height: 7)
                            Text(
                                isRapidProxyRunning == true
                                    ? "Proxy running (:8081)"
                                    : (isRapidProxyRunning == false ? "Proxy stopped" : "Checking proxy…")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Temp:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("1.0", text: $proxyTemperature)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 56)
                            .help("Optional --temperature override for rapid-mlx-proxy.py (e.g. 1.0)")

                        Text("Top-p:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("0.95", text: $proxyTopP)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 56)
                            .help("Optional --top-p override for rapid-mlx-proxy.py (e.g. 0.95)")

                        Text("Top-k:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("64", text: $proxyTopK)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 56)
                            .help("Optional --top-k override for rapid-mlx-proxy.py (e.g. 64)")
                    }

                    HStack {
                        // Hidden: Button {
                        //     runRapidMLXProxyInTerminal()
                        // } label: {
                        //     Label("Run Proxy", systemImage: "terminal")
                        // }
                        // .help("Open Terminal and run: python3 rapid-mlx-proxy.py --port 8081 --upstream http://127.0.0.1:8000 --max-tool-chars 8000")

                        Button {
                            let cmd = rapidMLXProxyShellCommand()
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(cmd, forType: .string)
                            copiedProxyCmd = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copiedProxyCmd = false
                            }
                        } label: {
                            Label(
                                copiedProxyCmd ? "Copied" : "Copy cmd",
                                systemImage: copiedProxyCmd ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .help("Copy command to run rapid-mlx-proxy.py in Terminal")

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
                }

                Divider()

                HStack {
                    Button {
                        showSettings = false
                        DispatchQueue.main.async {
                            showWelcomeSheet = true
                        }
                    } label: {
                        Label("Show Welcome Message", systemImage: "hand.wave")
                    }
                    Spacer()
                }
            }
            .padding(16)
        }
        .frame(width: 460)
        .sheet(isPresented: $showConnectionsMarketplace) {
            ConnectionsMarketplaceSheet(
                currentBaseURL: connectURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? engine.baseURL
                    : connectURL
            ) { selectedURL in
                connectURL = selectedURL
                showConnectionsMarketplace = false
            }
        }
        .task {
            await checkRapidMLXProxyStatus()
        }
    }

    private func checkRapidMLXProxyStatus() async {
        isRapidProxyRunning = nil
        guard let url = URL(string: "http://127.0.0.1:8081/v1/models") else {
            isRapidProxyRunning = false
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            isRapidProxyRunning = (response as? HTTPURLResponse) != nil
        } catch {
            isRapidProxyRunning = false
        }
    }

    private func connectToServer() {
        var cleaned = connectURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else { return }
        engine.baseURL = cleaned
        showSettings = false
        Task {
            await engine.fetchModels()
        }
    }

    private func rapidMLXProxyShellCommand() -> String {
        let fm = FileManager.default
        var candidates: [URL] = []

        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("rapid-mlx-proxy.py"))
        candidates.append(cwd.deletingLastPathComponent().appendingPathComponent("rapid-mlx-proxy.py"))

        var dir = Bundle.main.bundleURL
        for _ in 0..<6 {
            candidates.append(dir.appendingPathComponent("rapid-mlx-proxy.py"))
            dir.deleteLastPathComponent()
        }

        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(sourceRoot.appendingPathComponent("rapid-mlx-proxy.py"))

        let proxyDir = candidates.first(where: { fm.fileExists(atPath: $0.path) })?
            .deletingLastPathComponent().path ?? sourceRoot.path

        let escapedDir = proxyDir.replacingOccurrences(of: "'", with: "'\\''")
        let trimmedChars = proxyMaxToolChars.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxToolChars = Int(trimmedChars).flatMap { $0 > 0 ? $0 : nil } ?? 8000
        var upstream = connectURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if upstream.isEmpty {
            upstream = engine.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while upstream.hasSuffix("/") {
            upstream.removeLast()
        }
        if upstream.isEmpty {
            upstream = "http://127.0.0.1:8000"
        }
        var cmd = "cd '\(escapedDir)' && python3 rapid-mlx-proxy.py --port 8081 --upstream \(upstream) --max-tool-chars \(maxToolChars)"
        if let temp = Double(proxyTemperature.trimmingCharacters(in: .whitespacesAndNewlines)) {
            cmd += " --temperature \(temp)"
        }
        if let topP = Double(proxyTopP.trimmingCharacters(in: .whitespacesAndNewlines)) {
            cmd += " --top-p \(topP)"
        }
        if let topK = Int(proxyTopK.trimmingCharacters(in: .whitespacesAndNewlines)) {
            cmd += " --top-k \(topK)"
        }
        return cmd
    }

    private func runRapidMLXProxyInTerminal() {
        if proxyManager.state.isRunningOrStarting {
            proxyManager.stop()
        }
        connectURL = "http://127.0.0.1:8081"
        engine.baseURL = "http://127.0.0.1:8081"

        let shellCmd = rapidMLXProxyShellCommand()
        let appleScriptCmd = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "tell application \"Terminal\" to activate",
            "-e", "tell application \"Terminal\" to do script \"\(appleScriptCmd)\""
        ]
        process.terminationHandler = { _ in }
        do {
            try process.run()
        } catch {
            AppLogger.error("Failed to open Terminal for rapid-mlx-proxy.py: \(error.localizedDescription)")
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
                // Drain stdout and stderr concurrently BEFORE waitUntilExit() to avoid 64 KB pipe deadlocks.
                async let outRead = Task.detached(priority: .userInitiated) {
                    outPipe.fileHandleForReading.readDataToEndOfFile()
                }.value
                async let errRead = Task.detached(priority: .userInitiated) {
                    errPipe.fileHandleForReading.readDataToEndOfFile()
                }.value
                let (outData, errData) = await (outRead, errRead)
                process.waitUntilExit()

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

    private var selectionBar: some View {
        HStack(spacing: 10) {
            Text("\(selectedEntryIDs.count) selected")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)

            Button(selectedEntryIDs.count == engine.entries.count && !engine.entries.isEmpty ? "Deselect All" : "Select All") {
                if selectedEntryIDs.count == engine.entries.count {
                    selectedEntryIDs.removeAll()
                } else {
                    selectedEntryIDs = Set(engine.entries.map(\.id))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(engine.entries.isEmpty)

            Spacer()

            Button {
                copySelectedMessages()
            } label: {
                Label(
                    copiedSelectedMessages ? "Copied" : "Copy Selected",
                    systemImage: copiedSelectedMessages ? "checkmark" : "doc.on.doc"
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(selectedEntryIDs.isEmpty)

            Button("Done") {
                isSelectingMessages = false
                selectedEntryIDs.removeAll()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func copySelectedMessages() {
        let selected = engine.entries.filter { selectedEntryIDs.contains($0.id) }
        guard !selected.isEmpty else { return }

        let combined: String
        if selected.count == 1, let only = selected.first {
            combined = Self.plainText(for: only)
        } else {
            combined = selected.map { Self.labeledText(for: $0) }.joined(separator: "\n\n")
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(combined, forType: .string)
        copiedSelectedMessages = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedSelectedMessages = false
        }
    }

    private static func plainText(for entry: ChatEntry) -> String {
        switch entry.kind {
        case .user(let text):
            return text
        case .assistant(let text, _, _):
            return text
        case .tool(let name, let arguments, let output, _, _):
            var parts = ["Tool: \(name)"]
            if !arguments.isEmpty { parts.append("Arguments: \(arguments)") }
            if !output.isEmpty { parts.append(output) }
            return parts.joined(separator: "\n")
        case .status(let message, _):
            return message
        }
    }

    private static func labeledText(for entry: ChatEntry) -> String {
        switch entry.kind {
        case .user(let text):
            return "User:\n\(text)"
        case .assistant(let text, _, _):
            return "Assistant:\n\(text)"
        case .tool(let name, let arguments, let output, _, _):
            var parts = ["Tool (\(name)):"]
            if !arguments.isEmpty { parts.append("Arguments: \(arguments)") }
            if !output.isEmpty { parts.append(output) }
            return parts.joined(separator: "\n")
        case .status(let message, _):
            return "Status:\n\(message)"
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
                            let isSelected = selectedEntryIDs.contains(entry.id)
                            HStack(alignment: .top, spacing: 8) {
                                if isSelectingMessages {
                                    Button {
                                        if isSelected {
                                            selectedEntryIDs.remove(entry.id)
                                        } else {
                                            selectedEntryIDs.insert(entry.id)
                                        }
                                    } label: {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.top, 8)
                                }
                                EntryRow(
                                    entry: entry,
                                    onSelect: {
                                        isSelectingMessages = true
                                        selectedEntryIDs.insert(entry.id)
                                    },
                                    onDelete: {
                                        selectedEntryIDs.remove(entry.id)
                                        engine.deleteEntry(id: entry.id)
                                    }
                                )
                            }
                            .padding(isSelectingMessages ? 4 : 0)
                            .background(
                                isSelectingMessages && isSelected
                                    ? Color.accentColor.opacity(0.08)
                                    : Color.clear
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .id(entry.id)
                        }
                        if engine.isRunning && engine.activityPhase == .thinking {
                            ThinkingIndicatorRow(startDate: engine.runStartDate) {
                                engine.cancel()
                            }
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

    private func submitPrompt(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if engine.workDir.isEmpty {
            pickFolder()
            guard !engine.workDir.isEmpty else { return false }
        }
        engine.send(prompt: text)
        return true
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
    let onSelect: () -> Void
    let onDelete: () -> Void
    @State private var expandedTool: Bool

    init(entry: ChatEntry, onSelect: @escaping () -> Void, onDelete: @escaping () -> Void) {
        self.entry = entry
        self.onSelect = onSelect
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
                        MessageMenuButton(onSelect: onSelect, onDelete: onDelete)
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
                    MessageMenuButton(onSelect: onSelect, onDelete: onDelete)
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
                                if stats.added == 0 && stats.removed == 0 {
                                    Text("no changes")
                                        .foregroundStyle(.secondary)
                                } else {
                                    if stats.added > 0 {
                                        Text("+\(stats.added)")
                                            .foregroundStyle(.green)
                                    }
                                    if stats.removed > 0 {
                                        Text("-\(stats.removed)")
                                            .foregroundStyle(.red)
                                    }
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

                    MessageMenuButton(onSelect: onSelect, onDelete: onDelete)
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
                            let isTruncated = output.count > maxPreview
                            let displayOutput = isTruncated
                                ? String(output.prefix(maxPreview)) + "\n… (truncated, \(output.count) chars / \(output.utf8.count) bytes total)"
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
                MessageMenuButton(onSelect: onSelect, onDelete: onDelete)
            }
            .padding(.horizontal, 4)
        }
    }
}

private struct MessageMenuButton: View {
    let onSelect: () -> Void
    let onDelete: () -> Void
    @State private var showDeleteConfirm = false

    var body: some View {
        Menu {
            Button {
                onSelect()
            } label: {
                Label("Select", systemImage: "checkmark.circle")
            }
            Divider()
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
    let sideBySideRows: [SideBySideRow]
    let diffStats: (added: Int, removed: Int)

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

    private final class CachedBox {
        let value: EditFileArgs
        init(_ value: EditFileArgs) { self.value = value }
    }

    private static let cache: NSCache<NSString, CachedBox> = {
        let c = NSCache<NSString, CachedBox>()
        c.countLimit = 128
        return c
    }()

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try container.decode(String.self, forKey: .path)
        self.oldText = try container.decode(String.self, forKey: .oldText)
        self.newText = try container.decode(String.self, forKey: .newText)

        let rows = Self.computeSideBySideRows(oldText: oldText, newText: newText)
        self.sideBySideRows = rows
        var added = 0
        var removed = 0
        for row in rows {
            if row.left.kind == .removed { removed += 1 }
            if row.right.kind == .added { added += 1 }
        }
        self.diffStats = (added, removed)
    }

    static func parse(_ raw: String) -> EditFileArgs? {
        let key = raw as NSString
        if let cached = cache.object(forKey: key) {
            return cached.value
        }
        guard let data = raw.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(EditFileArgs.self, from: data) else {
            return nil
        }
        if raw.utf8.count <= 131_072 {
            cache.setObject(CachedBox(parsed), forKey: key)
        }
        return parsed
    }

    private static func computeSideBySideRows(oldText: String, newText: String) -> [SideBySideRow] {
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
            .fixedSize(horizontal: false, vertical: true)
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

    private static let maxTailBytes: UInt64 = 65_536

    private func loadLog() {
        let next = Self.readLogTail(atPath: selectedLog.path, maxBytes: Self.maxTailBytes)
        if next != logText {
            logText = next
        }
    }

    private static func readLogTail(atPath path: String, maxBytes: UInt64) -> String {
        let url = URL(fileURLWithPath: path)
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return ""
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return "" }
        let startOffset = fileSize > maxBytes ? fileSize - maxBytes : 0
        try? handle.seek(toOffset: startOffset)
        guard let data = try? handle.readToEnd(), !data.isEmpty else {
            return ""
        }
        var text = String(decoding: data, as: UTF8.self)
        if startOffset > 0 {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = "… (showing last \(maxBytes / 1024) KB of \(fileSize / 1024) KB)\n"
                    + String(text[text.index(after: firstNewline)...])
            }
        }
        return text
    }
}

private struct ThinkingIndicatorRow: View {
    let startDate: Date?
    let onCancel: () -> Void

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
            Spacer()
            Button {
                onCancel()
            } label: {
                Label("Cancel", systemImage: "xmark.circle")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Cancel request (Esc)")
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

private struct WelcomeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var hideWelcomeMessage: Bool

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)

                Text("Welcome to Maakloei")
                    .font(.title2.bold())

                Text("Your local AI coding assistant powered by MLX.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                VStack(alignment: .leading, spacing: 8) {
                    Label("Select a project folder from the top bar.", systemImage: "folder")
                    Label("Start the local server or connect to an existing one.", systemImage: "server.rack")
                    Label("Pick a model and start chatting.", systemImage: "bubble.left.and.bubble.right")
                    Divider()
                    Label("Run proxy first:", systemImage: "play.fill")
                    Text("python3 rapid-mlx-proxy.py --port 8081 --upstream http://127.0.0.1:8000 --max-tool-chars 8000")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                    Label("Make sure the Rapid MLX proxy is running before starting the server.", systemImage: "exclamationmark.triangle")
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .padding(24)

            Divider()

            HStack {
                Toggle("Don't show this again", isOn: $hideWelcomeMessage)
                    .toggleStyle(.checkbox)

                Spacer()

                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 420)
    }
}

// MARK: - Audio Recorder
class AudioRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published var isRecording: Bool = false
    @Published var recordingURL: URL?
    @Published var recordingDuration: TimeInterval = 0
    
    private var audioRecorder: AVAudioRecorder?
    private var fileManager = FileManager.default
    
    let documentDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    
    func startRecording() {
        guard !isRecording else { return }
        
        let fileName = UUID().uuidString + ".m4a"
        let fileURL = documentDirectory.appendingPathComponent(fileName)
        
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        
        do {
            let recorder = try AVAudioRecorder(url: fileURL, settings: settings)
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            recorder.prepareToRecord()
            recorder.record()
            
            self.audioRecorder = recorder
            isRecording = true
            recordingURL = fileURL
            recordingDuration = 0
        } catch {
            print("Failed to start recording: \(error)")
        }
    }
    
    func stopRecording() {
        guard isRecording else { return }
        
        audioRecorder?.stop()
        isRecording = false
    }
    
    // MARK: - AVAudioRecorderDelegate
    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        if flag {
            recordingURL = recorder.url
        }
    }
    
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        if let error = error {
            print("Audio recording encode error: \(error)")
        }
        isRecording = false
        audioRecorder = nil
    }
    
    func audioRecorderShouldAllowOthersToRecord() -> Bool {
        return true
    }

    
    func audioRecorderDidStartRecording(_ recorder: AVAudioRecorder) {
        isRecording = true
        recordingURL = recorder.url
    }
    
    func audioRecorderPauseWasRequested() {
        audioRecorder?.stop()
    }
    
    func audioRecorderPlayWasRequested() {
        audioRecorder?.record()
    }
}

private struct ConnectionProviderPreset: Identifiable {
    let id: String
    let name: String
    let baseURL: String
    let icon: String
    let subtitle: String
    let requiresAccountID: Bool

    static let all: [ConnectionProviderPreset] = [
        ConnectionProviderPreset(
            id: "google-ai-studio",
            name: "Google AI Studio",
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai/",
            icon: "sparkles",
            subtitle: "Gemini models via OpenAI-compatible API",
            requiresAccountID: false
        ),
        ConnectionProviderPreset(
            id: "openrouter",
            name: "OpenRouter",
            baseURL: "https://openrouter.ai/api/v1",
            icon: "arrow.triangle.branch",
            subtitle: "Unified API for multiple AI providers",
            requiresAccountID: false
        ),
        ConnectionProviderPreset(
            id: "groq",
            name: "Groq",
            baseURL: "https://api.groq.com/openai/v1",
            icon: "bolt.fill",
            subtitle: "Ultra-fast LPU inference",
            requiresAccountID: false
        ),
        ConnectionProviderPreset(
            id: "cerebras",
            name: "Cerebras",
            baseURL: "https://api.cerebras.ai/v1",
            icon: "cpu.fill",
            subtitle: "Wafer-scale high-speed inference",
            requiresAccountID: false
        ),
        ConnectionProviderPreset(
            id: "cloudflare-workers-ai",
            name: "Cloudflare Workers AI",
            baseURL: "https://api.cloudflare.com/client/v4/accounts/{ACCOUNT_ID}/ai/v1",
            icon: "cloud.fill",
            subtitle: "Serverless edge AI models",
            requiresAccountID: true
        ),
        ConnectionProviderPreset(
            id: "nvidia-nim",
            name: "NVIDIA NIM",
            baseURL: "https://integrate.api.nvidia.com/v1",
            icon: "gpu",
            subtitle: "NVIDIA hosted foundation models",
            requiresAccountID: false
        ),
        ConnectionProviderPreset(
            id: "sambanova",
            name: "SambaNova",
            baseURL: "https://api.sambanova.ai/v1",
            icon: "waveform.path.ecg",
            subtitle: "Fast RDU cloud inference",
            requiresAccountID: false
        ),
        ConnectionProviderPreset(
            id: "cohere",
            name: "Cohere",
            baseURL: "https://api.cohere.ai/compatibility/v1",
            icon: "text.bubble.fill",
            subtitle: "Command models via OpenAI compatibility API",
            requiresAccountID: false
        ),
    ]
}

private struct ConnectionsMarketplaceSheet: View {
    let currentBaseURL: String
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""
    @State private var cloudflareAccountID: String = ""

    private var filteredProviders: [ConnectionProviderPreset] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return ConnectionProviderPreset.all }
        return ConnectionProviderPreset.all.filter {
            $0.name.lowercased().contains(q)
                || $0.baseURL.lowercased().contains(q)
                || $0.subtitle.lowercased().contains(q)
        }
    }

    private func normalized(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return s.lowercased()
    }

    private func resolvedURL(for provider: ConnectionProviderPreset) -> String {
        if provider.requiresAccountID {
            let trimmed = cloudflareAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return provider.baseURL.replacingOccurrences(of: "{ACCOUNT_ID}", with: trimmed)
            }
        }
        return provider.baseURL
    }

    private func isActive(_ provider: ConnectionProviderPreset) -> Bool {
        let current = normalized(currentBaseURL)
        guard !current.isEmpty else { return false }
        if provider.requiresAccountID {
            return current.hasPrefix("https://api.cloudflare.com/client/v4/accounts/")
                && current.hasSuffix("/ai/v1")
        }
        return current == normalized(provider.baseURL)
    }

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Connections Marketplace", systemImage: "storefront")
                    .font(.headline)
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                TextField("Search providers…", text: $searchText)
                    .textFieldStyle(.roundedBorder)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(filteredProviders) { provider in
                            let active = isActive(provider)
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Image(systemName: provider.icon)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 24, height: 24)
                                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(provider.name)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        Text(provider.subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 0)

                                    if active {
                                        Text("Active")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.green)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.green.opacity(0.14), in: Capsule())
                                    }
                                }

                                Text(provider.baseURL)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)

                                if provider.requiresAccountID {
                                    TextField("Cloudflare Account ID", text: $cloudflareAccountID)
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                }

                                HStack {
                                    Spacer()
                                    Button(active ? "Selected" : "Use") {
                                        onSelect(resolvedURL(for: provider))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(active ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.2), lineWidth: 1)
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(16)
        }
        .frame(width: 600, height: 480)
    }
}
