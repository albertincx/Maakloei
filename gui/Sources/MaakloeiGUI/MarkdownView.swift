import AppKit
import SwiftUI

struct MarkdownView: View {
    let text: String

    fileprivate enum ProseSegment: Identifiable {
        case heading(id: Int, level: Int, attributed: AttributedString)
        case paragraph(id: Int, attributed: AttributedString)

        var id: Int {
            switch self {
            case .heading(let id, _, _): return id
            case .paragraph(let id, _): return id
            }
        }
    }

    fileprivate enum Block: Identifiable {
        case prose(id: Int, [ProseSegment])
        case code(id: Int, language: String, content: String)

        var id: Int {
            switch self {
            case .prose(let id, _): return id
            case .code(let id, _, _): return id
            }
        }
    }

    private final class CachedBlocks {
        let blocks: [Block]
        init(_ blocks: [Block]) { self.blocks = blocks }
    }

    private static let cache: NSCache<NSString, CachedBlocks> = {
        let c = NSCache<NSString, CachedBlocks>()
        c.countLimit = 256
        return c
    }()

    private var blocks: [Block] {
        let key = text as NSString
        if let cached = Self.cache.object(forKey: key) {
            return cached.blocks
        }
        let parsed = Self.parseBlocks(text)
        if text.utf8.count <= 131_072 {
            Self.cache.setObject(CachedBlocks(parsed), forKey: key)
        }
        return parsed
    }

    private static func parseBlocks(_ text: String) -> [Block] {
        var result: [Block] = []
        let lines = text.components(separatedBy: "\n")
        var inCode = false
        var codeLang = ""
        var buffer: [String] = []
        var nextID = 0

        func flushProse() {
            let joined = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.prose(id: nextID, parseProseSegments(joined)))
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

    private static func parseProseSegments(_ content: String) -> [ProseSegment] {
        var result: [ProseSegment] = []
        var buf: [String] = []
        var nextID = 0

        func makeInline(_ raw: String) -> AttributedString {
            if let attr = try? AttributedString(
                markdown: raw,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ) {
                return attr
            }
            return AttributedString(raw)
        }

        func flush() {
            let joined = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.paragraph(id: nextID, attributed: makeInline(joined)))
                nextID += 1
            }
            buf.removeAll()
        }

        for line in content.components(separatedBy: "\n") {
            if line.hasPrefix("### ") {
                flush()
                result.append(.heading(id: nextID, level: 3, attributed: makeInline(String(line.dropFirst(4)))))
                nextID += 1
            } else if line.hasPrefix("## ") {
                flush()
                result.append(.heading(id: nextID, level: 2, attributed: makeInline(String(line.dropFirst(3)))))
                nextID += 1
            } else if line.hasPrefix("# ") {
                flush()
                result.append(.heading(id: nextID, level: 1, attributed: makeInline(String(line.dropFirst(2)))))
                nextID += 1
            } else {
                buf.append(line)
            }
        }
        flush()
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                switch block {
                case .prose(_, let segments):
                    ProseMarkdownView(segments: segments)
                case .code(_, let lang, let code):
                    CodeBlockView(language: lang, code: code)
                }
            }
        }
        .textSelection(.enabled)
    }
}

private struct ProseMarkdownView: View {
    let segments: [MarkdownView.ProseSegment]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(segments) { seg in
                switch seg {
                case .heading(_, let level, let attr):
                    Text(attr)
                        .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                        .padding(.top, 4)
                case .paragraph(_, let attr):
                    Text(attr)
                        .font(.body)
                }
            }
        }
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
