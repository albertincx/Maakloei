import AppKit
import SwiftUI

struct ContentView: View {
    @Bindable var engine: AgentEngine
    @Bindable var proxyManager: ProxyServerManager
    @State private var prompt: String = ""

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            chatArea
            Divider()
            composerBar
        }
        .task {
            await engine.fetchModels()
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                pickFolder()
            } label: {
                Label(URL(fileURLWithPath: engine.workDir).lastPathComponent, systemImage: "folder")
                    .lineLimit(1)
            }
            .help(engine.workDir)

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
                    .frame(maxWidth: 280)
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
                            EntryRow(entry: entry)
                                .id(entry.id)
                        }
                    }
                }
                .padding(16)
            }
            .onChange(of: engine.entries.count) { _, _ in
                if let last = engine.entries.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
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
        let text = prompt
        prompt = ""
        engine.send(prompt: text)
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: engine.workDir)
        if panel.runModal() == .OK, let url = panel.url {
            engine.setWorkDir(url.path)
        }
    }
}

private struct EntryRow: View {
    let entry: ChatEntry
    @State private var expandedTool = false

    var body: some View {
        switch entry.kind {
        case .user(let text):
            HStack(alignment: .bottom, spacing: 6) {
                Spacer(minLength: 60)
                CopyButton(text: text)
                Text(text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.16))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }

        case .assistant(let text, let elapsed, let usage):
            VStack(alignment: .leading, spacing: 6) {
                MarkdownView(text: text)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                HStack(spacing: 8) {
                    Text(String(
                        format: "Done in %.2fs  •  %d tokens (%d prompt, %d completion)",
                        elapsed,
                        usage.totalTokens,
                        usage.promptTokens,
                        usage.completionTokens
                    ))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                    CopyButton(text: text)
                }
                .padding(.leading, 4)
            }

        case .tool(let name, let arguments, let output, let isRunning, let duration):
            let isError = !isRunning && output.hasPrefix("Error:")
            DisclosureGroup(isExpanded: $expandedTool) {
                VStack(alignment: .leading, spacing: 6) {
                    if !arguments.isEmpty && arguments != "{}" {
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

                    if !output.isEmpty {
                        let maxPreview = 500
                        let displayOutput = output.count > maxPreview
                            ? String(output.prefix(maxPreview)) + "\n… (truncated, \(output.count) chars total)"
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
                .padding(.top, 4)
            } label: {
                HStack(spacing: 8) {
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

                    if !arguments.isEmpty && arguments != "{}" {
                        Text(arguments)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if let duration {
                        Text(duration < 1 ? String(format: "%.0fms", duration * 1000) : String(format: "%.2fs", duration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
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
            Text(message)
                .font(.callout)
                .foregroundStyle(isError ? .red : .secondary)
                .padding(.horizontal, 4)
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
