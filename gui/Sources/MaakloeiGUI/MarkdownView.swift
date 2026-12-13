import AppKit
import SwiftUI

struct MarkdownView: View {
    let text: String

    private enum Block: Identifiable {
        case prose(id: Int, String)
        case code(id: Int, language: String, content: String)

        var id: Int {
            switch self {
            case .prose(let id, _): return id
            case .code(let id, _, _): return id
            }
        }
    }

    private var blocks: [Block] {
        var result: [Block] = []
        let lines = text.components(separatedBy: "\n")
        var inCode = false
        var codeLang = ""
        var buffer: [String] = []
        var nextID = 0

        func flushProse() {
            let joined = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.prose(id: nextID, joined))
                nextID += 1
            }
            buffer.removeAll()
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    result.append(.code(id: nextID, language: codeLang, content: buffer.joined(separator: "\n")))
                    nextID += 1
                    buffer.removeAll()
                    codeLang = ""
                    inCode = false
                } else {
                    flushProse()
                    codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
            } else {
                buffer.append(line)
            }
        }

        if inCode {
            result.append(.code(id: nextID, language: codeLang, content: buffer.joined(separator: "\n")))
        } else {
            flushProse()
        }

        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                switch block {
                case .prose(_, let content):
                    ProseMarkdownView(content: content)
                case .code(_, let lang, let code):
                    CodeBlockView(language: lang, code: code)
                }
            }
        }
        .textSelection(.enabled)
    }
}

private struct ProseMarkdownView: View {
    let content: String

    private enum Segment: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _): return id
            case .paragraph(let id, _): return id
            }
        }
    }

    private var segments: [Segment] {
        var result: [Segment] = []
        var buf: [String] = []
        var nextID = 0

        func flush() {
            let joined = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.paragraph(id: nextID, text: joined))
                nextID += 1
            }
            buf.removeAll()
        }

        for line in content.components(separatedBy: "\n") {
            if line.hasPrefix("### ") {
                flush()
                result.append(.heading(id: nextID, level: 3, text: String(line.dropFirst(4))))
                nextID += 1
            } else if line.hasPrefix("## ") {
                flush()
                result.append(.heading(id: nextID, level: 2, text: String(line.dropFirst(3))))
                nextID += 1
            } else if line.hasPrefix("# ") {
                flush()
                result.append(.heading(id: nextID, level: 1, text: String(line.dropFirst(2))))
                nextID += 1
            } else {
                buf.append(line)
            }
        }
        flush()
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(segments) { seg in
                switch seg {
                case .heading(_, let level, let text):
                    inlineText(text)
                        .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                        .padding(.top, 4)
                case .paragraph(_, let text):
                    inlineText(text)
                        .font(.body)
                }
            }
        }
    }

    private func inlineText(_ raw: String) -> Text {
        if let attr = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(raw)
    }
}

private struct CodeBlockView: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06))

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }
}
