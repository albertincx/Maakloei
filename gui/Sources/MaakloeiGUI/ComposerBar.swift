import AppKit
import Observation
import SwiftUI
import AVFoundation

@MainActor
@Observable
final class ComposerModel {
    var text: String = ""
    var hasContent: Bool = false
    var editorHeight: CGFloat = 22

    var workDir: String = ""
    var cachedFiles: [String] = []
    var mentionQuery: String? = nil
    var mentionRange: NSRange? = nil
    var filteredFiles: [String] = []
    var selectedIndex: Int = 0

    @ObservationIgnored weak var textView: NSTextView?
    @ObservationIgnored var isEditingFromTextView: Bool = false
    @ObservationIgnored private var cachedWorkDir: String = ""
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    let minHeight: CGFloat = 22
    let maxHeight: CGFloat = 160

    var isMentionOpen: Bool {
        mentionQuery != nil && !filteredFiles.isEmpty
    }

    func setWorkDir(_ dir: String) {
        guard dir != workDir else { return }
        workDir = dir
        refreshFiles(for: dir)
    }

    func refreshFiles(for dir: String) {
        scanTask?.cancel()
        guard !dir.isEmpty else {
            cachedFiles = []
            cachedWorkDir = ""
            recomputeFilteredFiles()
            return
        }
        cachedWorkDir = dir
        scanTask = Task.detached(priority: .userInitiated) {
            let files = Self.scanWorkspaceFilesBFS(root: dir, limit: 20_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.workDir == dir else { return }
                self.cachedFiles = files
                self.recomputeFilteredFiles()
            }
        }
    }

    func syncFromTextView(_ tv: NSTextView) {
        isEditingFromTextView = true
        defer { isEditingFromTextView = false }

        let current = tv.string
        text = current
        let nonEmpty = current.contains { !$0.isWhitespace && !$0.isNewline }
        if hasContent != nonEmpty {
            hasContent = nonEmpty
        }
        recalculateHeight(tv)
        updateMention(from: tv)
    }

    func updateMention(from tv: NSTextView) {
        let nsString = tv.string as NSString
        let sel = tv.selectedRange()
        guard sel.length == 0, sel.location <= nsString.length else {
            dismissMention()
            return
        }

        let cursor = sel.location
        let scanLimit = max(0, cursor - 120)
        var idx = cursor - 1
        var foundAt: Int? = nil

        while idx >= scanLimit {
            let ch = nsString.character(at: idx)
            if ch == 64 { // '@'
                if idx == 0 {
                    foundAt = idx
                } else {
                    let prev = nsString.character(at: idx - 1)
                    if let scalar = UnicodeScalar(prev),
                       !CharacterSet.alphanumerics.contains(scalar)
                    {
                        foundAt = idx
                    }
                }
                break
            }
            if let scalar = UnicodeScalar(ch),
               CharacterSet.whitespacesAndNewlines.contains(scalar)
            {
                break
            }
            idx -= 1
        }

        if let atPos = foundAt {
            let range = NSRange(location: atPos, length: cursor - atPos)
            let queryRange = NSRange(location: atPos + 1, length: cursor - atPos - 1)
            let query = nsString.substring(with: queryRange)
            mentionRange = range
            if mentionQuery != query {
                mentionQuery = query
                selectedIndex = 0
                recomputeFilteredFiles()
            }
            if cachedWorkDir != workDir || cachedFiles.isEmpty {
                refreshFiles(for: workDir)
            }
        } else {
            dismissMention()
        }
    }

    func recomputeFilteredFiles() {
        guard let query = mentionQuery else {
            if !filteredFiles.isEmpty { filteredFiles = [] }
            return
        }
        if query.isEmpty {
            filteredFiles = Array(cachedFiles.prefix(15))
            selectedIndex = 0
            return
        }

        let q = query.lowercased()
        var prefixMatches: [String] = []
        var nameMatches: [String] = []
        var pathMatches: [String] = []

        for path in cachedFiles {
            let lowerPath = path.lowercased()
            let fileName = (lowerPath as NSString).lastPathComponent
            if fileName.hasPrefix(q) {
                prefixMatches.append(path)
            } else if fileName.contains(q) {
                nameMatches.append(path)
            } else if lowerPath.contains(q) {
                pathMatches.append(path)
            }
            if prefixMatches.count >= 15 { break }
        }

        filteredFiles = Array((prefixMatches + nameMatches + pathMatches).prefix(15))
        if selectedIndex >= filteredFiles.count {
            selectedIndex = 0
        }
    }

    func moveSelection(_ delta: Int) {
        let count = filteredFiles.count
        guard count > 0 else { return }
        selectedIndex = (selectedIndex + delta + count) % count
    }

    func acceptSelectedMention() {
        guard !filteredFiles.isEmpty else { return }
        let idx = min(max(selectedIndex, 0), filteredFiles.count - 1)
        insertMention(filteredFiles[idx])
    }

    func insertMention(_ relativePath: String) {
        guard let tv = textView, let range = mentionRange else {
            dismissMention()
            return
        }
        let nsText = tv.string as NSString
        guard range.location != NSNotFound,
              range.location + range.length <= nsText.length
        else {
            dismissMention()
            return
        }

        let replacement = "@\(relativePath) "
        isEditingFromTextView = true
        if tv.shouldChangeText(in: range, replacementString: replacement) {
            tv.replaceCharacters(in: range, with: replacement)
            tv.didChangeText()
            let newCursor = range.location + (replacement as NSString).length
            tv.setSelectedRange(NSRange(location: newCursor, length: 0))
        }
        text = tv.string
        hasContent = text.contains { !$0.isWhitespace && !$0.isNewline }
        recalculateHeight(tv)
        isEditingFromTextView = false

        dismissMention()
        tv.window?.makeFirstResponder(tv)
    }

    func dismissMention() {
        if mentionQuery != nil { mentionQuery = nil }
        if mentionRange != nil { mentionRange = nil }
        if !filteredFiles.isEmpty { filteredFiles = [] }
        selectedIndex = 0
    }

    func clearText() {
        text = ""
        hasContent = false
        editorHeight = minHeight
        dismissMention()
        if let tv = textView, !tv.string.isEmpty {
            isEditingFromTextView = true
            tv.string = ""
            isEditingFromTextView = false
        }
    }

    func recalculateHeight(_ tv: NSTextView) {
        guard let layoutManager = tv.layoutManager,
              let textContainer = tv.textContainer else { return }
        if editorHeight >= maxHeight && tv.string.utf16.count > 2000 {
            return
        }
        layoutManager.ensureLayout(for: textContainer)
        let usedRect = layoutManager.usedRect(for: textContainer)
        let inset = tv.textContainerInset.height * 2
        let newHeight = min(max(ceil(usedRect.height + inset), minHeight), maxHeight)
        if abs(editorHeight - newHeight) > 0.5 {
            editorHeight = newHeight
        }
    }

    nonisolated private static func scanWorkspaceFilesBFS(root: String, limit: Int) -> [String] {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

        let ignoredDirs: Set<String> = [
            ".git", ".build", ".venv", "venv", "env", "node_modules",
            "DerivedData", "__pycache__", "target", "dist", "build", "out",
            "Pods", "vendor", "coverage", ".next", ".nuxt", ".cache",
            ".idea", ".vscode", ".swiftpm", ".pytest_cache", ".mypy_cache",
            ".ruff_cache", ".tox", ".turbo", ".gradle"
        ]

        let fm = FileManager.default
        var queue: [URL] = [rootURL]
        var queueIndex = 0
        var results: [String] = []
        results.reserveCapacity(512)

        while queueIndex < queue.count && results.count < limit {
            let dirURL = queue[queueIndex]
            queueIndex += 1

            guard let entries = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            let sorted = entries.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for entry in sorted {
                let name = entry.lastPathComponent
                if name == ".DS_Store" { continue }
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                let isDir = values?.isDirectory ?? false
                let isPkg = values?.isPackage ?? false
                if isDir {
                    if !isPkg && !ignoredDirs.contains(name) {
                        queue.append(entry)
                    }
                    continue
                }
                let fullPath = entry.standardizedFileURL.path
                if fullPath.hasPrefix(rootPrefix) {
                    results.append(String(fullPath.dropFirst(rootPrefix.count)))
                }
                if results.count >= limit { break }
            }
        }

        return results
    }
}

struct ComposerBar: View {
    let workDir: String
    let isRunning: Bool
    let runStartDate: Date?
    let onSubmit: (String) -> Bool
    let onCancel: () -> Void
    @StateObject var audioRecorder: AudioRecorder = AudioRecorder()
    @State private var isRecording: Bool = false
    @State private var model = ComposerModel()
    @State private var recordingFileName: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            if model.mentionQuery != nil {
                mentionSuggestionsView
            }

            HStack(alignment: .bottom, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    if model.text.isEmpty && !audioRecorder.isRecording {
                        Text("Ask Maakloei… (type @ to attach a file, or press mic to record)")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .allowsHitTesting(false)
                    }

                    PromptTextView(
                        model: model,
                        onSubmit: handleSubmit
                    )
                    .frame(height: model.editorHeight)
                }
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                )

                if isRunning {
                    if let start = runStartDate {
                        TimelineView(.periodic(from: start, by: 1.0)) { ctx in
                            let secs = Int(ctx.date.timeIntervalSince(start))
                            Text("\(secs)s")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        onCancel()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .keyboardShortcut(.escape, modifiers: [])
                } else if audioRecorder.isRecording {
                    Button {
                        audioRecorder.stopRecording()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .keyboardShortcut(.escape, modifiers: [])
                } else {
                    Button {
                        handleSubmit()
                    } label: {
                        Label("Send", systemImage: "paperplane.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.hasContent)

                    // Button {
                    //     if audioRecorder.isRecording {
                    //         audioRecorder.stopRecording()
                    //     } else {
                    //         audioRecorder.startRecording()
                    //     }
                    // } label: {
                    //     Label(
                    //         audioRecorder.isRecording ? "Stop" : "Record",
                    //         systemImage: audioRecorder.isRecording ? "stop.fill" : "mic.fill"
                    //     )
                    // }
                    // .buttonStyle(.bordered)
                    // .tint(audioRecorder.isRecording ? .red : .green)
                }
            }
            .padding(12)
            .background(.bar)
        }
        .onAppear {
            model.setWorkDir(workDir)
        }
        .onChange(of: workDir) { _, newDir in
            model.setWorkDir(newDir)
        }
        .onChange(of: audioRecorder) { _, _ in
            isRecording = audioRecorder.isRecording
            if let url = audioRecorder.recordingURL {
                let fileName = url.lastPathComponent
                recordingFileName = fileName
            } else {
                recordingFileName = nil
            }
        }
    }

    @ViewBuilder
    private var mentionSuggestionsView: some View {
        let items = model.filteredFiles
        let query = model.mentionQuery ?? ""
        VStack(alignment: .leading, spacing: 0) {
            if workDir.isEmpty {
                Text("Select a project folder first to search files.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            } else if items.isEmpty {
                Text(query.isEmpty ? "No files found" : "No files matching \"\(query)\"")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element) { idx, path in
                                let fileName = (path as NSString).lastPathComponent
                                let dirPath = (path as NSString).deletingLastPathComponent
                                Button {
                                    model.insertMention(path)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "doc.text")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(fileName)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if !dirPath.isEmpty {
                                            Text(dirPath)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        idx == model.selectedIndex
                                            ? Color.accentColor.opacity(0.2)
                                            : Color.clear
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(path)
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 240)
                    .onChange(of: model.selectedIndex) { _, newIdx in
                        if newIdx >= 0 && newIdx < items.count {
                            proxy.scrollTo(items[newIdx], anchor: .center)
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.15), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 6, y: -2)
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private func handleSubmit() {
        guard !isRunning else { return }
        
        if isRecording {
            audioRecorder.stopRecording()
            if let url = audioRecorder.recordingURL {
                let data = try? Data(contentsOf: url); guard data != nil else {
                    print("Failed to load recording: \(url)")
                    return
                }
                // TODO: Add transcription here (using Whisper or Speech framework)
                // For now, save the audio file and let the user know
                model.text = "[Audio recording saved: \(url.lastPathComponent)]\n\nPlease review the audio file. Transcription will be added when voice-to-text is enabled."
                model.hasContent = true
                if onSubmit(model.text) {
                    model.clearText()
                }
            }
        } else if model.hasContent {
            if onSubmit(model.text) {
                model.clearText()
            }
        }
    }
}

private struct PromptTextView: NSViewRepresentable {
    let model: ComposerModel
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onSubmit: onSubmit)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = SubmitNSTextView()
        textView.delegate = context.coordinator
        textView.model = model
        textView.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.onSubmit()
        }
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        // Disable heavy automatic text checking so pasting large text stays fast.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false

        scrollView.documentView = textView
        model.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.onSubmit = onSubmit
        guard let textView = scrollView.documentView as? SubmitNSTextView else { return }
        textView.model = model
        model.textView = textView

        if !model.isEditingFromTextView && textView.string != model.text {
            textView.string = model.text
            model.recalculateHeight(textView)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: ComposerModel
        var onSubmit: () -> Void

        init(model: ComposerModel, onSubmit: @escaping () -> Void) {
            self.model = model
            self.onSubmit = onSubmit
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            model.syncFromTextView(textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !model.isEditingFromTextView,
                  let textView = notification.object as? NSTextView else { return }
            model.updateMention(from: textView)
        }
    }
}

private final class SubmitNSTextView: NSTextView {
    weak var model: ComposerModel?
    var onSubmit: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if let model, model.isMentionOpen {
            switch event.keyCode {
            case 126: // Up arrow
                model.moveSelection(-1)
                return
            case 125: // Down arrow
                model.moveSelection(1)
                return
            case 36, 76, 48: // Return, Numpad Enter, Tab
                if modifiers.isEmpty && !hasMarkedText() {
                    model.acceptSelectedMention()
                    return
                }
            case 53: // Escape
                model.dismissMention()
                return
            default:
                break
            }
        }

        // Return / Numpad Enter without modifiers submits (unless IME is composing).
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn && modifiers.isEmpty && !hasMarkedText() {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }
}
