import SwiftUI

/// A small Markdown renderer for assistant replies: paragraphs, headings,
/// bullet and numbered lists, fenced code, and inline bold, italics, code
/// and links. Text is selectable.
struct Prose: View {
    let text: String

    private enum Block {
        case paragraph(String)
        case heading(String)
        case bullets([String])
        case numbered([String])
        case code(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.parse(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let string):
                    Text(Self.inline(string)).lineSpacing(3)
                case .heading(let string):
                    Text(Self.inline(string)).font(.headline).padding(.top, 2)
                case .bullets(let items):
                    list(items) { _ in "•" }
                case .numbered(let items):
                    list(items) { "\($0 + 1)." }
                case .code(let string):
                    CodeBlock(code: string)
                }
            }
        }
        .font(.body)
        .foregroundStyle(Palette.ink)
        .tint(Palette.chestnut)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func list(_ items: [String], marker: @escaping (Int) -> String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(marker(index)).foregroundStyle(Palette.inkSoft).monospacedDigit()
                        .frame(minWidth: 14, alignment: .trailing)
                    Text(Self.inline(item)).lineSpacing(3)
                }
            }
        }
    }

    static func inline(_ string: String) -> AttributedString {
        var result = (try? AttributedString(markdown: string,
                                           options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(string)
        for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
            result[run.range].font = .system(.subheadline, design: .monospaced)
            result[run.range].backgroundColor = Palette.sunken
        }
        return result
    }

    private static func parse(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var bullets: [String] = []
        var numbered: [String] = []
        var code: [String]?

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))); paragraph = [] }
            if !bullets.isEmpty { blocks.append(.bullets(bullets)); bullets = [] }
            if !numbered.isEmpty { blocks.append(.numbered(numbered)); numbered = [] }
        }

        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))); code = nil }
                else { flush(); code = [] }
                continue
            }
            if code != nil { code?.append(rawLine); continue }
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("#") {
                flush()
                blocks.append(.heading(String(line.drop { $0 == "#" || $0 == " " })))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                if !paragraph.isEmpty || !numbered.isEmpty { flush() }
                bullets.append(String(line.dropFirst(2)))
            } else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
                      line[line.index(after: dot)...].hasPrefix(" ") {
                if !paragraph.isEmpty || !bullets.isEmpty { flush() }
                numbered.append(String(line[line.index(dot, offsetBy: 2)...]))
            } else {
                if !bullets.isEmpty || !numbered.isEmpty { flush() }
                paragraph.append(line)
            }
        }
        if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))) }
        flush()
        return blocks
    }
}

/// Fenced code. Lines starting with + or - are tinted like a diff.
struct CodeBlock: View {
    let code: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(code.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .foregroundStyle(line.hasPrefix("+") ? Palette.ok : line.hasPrefix("-") ? Palette.stop : Palette.ink)
                }
            }
            .font(.system(.footnote, design: .monospaced))
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.sunken, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .textSelection(.enabled)
    }
}
