// A small Markdown parser: headings, paragraphs, quotes, lists, code, tables and inline styles.

indirect enum Block {
    case heading(Int, [Inline])
    case paragraph([Inline])
    case quote([Inline])
    case list(ordered: Bool, [[Inline]])
    case code(language: String, String)
    case table(header: [[Inline]], rows: [[[Inline]]])
    case rule

    var plainText: String {
        switch self {
        case .heading(_, let text), .paragraph(let text), .quote(let text): Inline.plain(text)
        case .list(_, let items): items.map(Inline.plain).joined(separator: " · ")
        case .code(_, let source): source
        case .table(let header, let rows):
            (header + rows.flatMap { $0 }).map(Inline.plain).joined(separator: " ")
        case .rule: ""
        }
    }
}

enum Inline {
    case text(String)
    case code(String)
    case strong(String)
    case emphasis(String)
    case link(String, url: String)

    static func plain(_ spans: [Inline]) -> String {
        var out = ""
        for span in spans {
            switch span {
            case .text(let t), .code(let t), .strong(let t), .emphasis(let t), .link(let t, _): out += t
            }
        }
        return out
    }
}

/// A line-based Markdown subset: ATX headings, paragraphs, block quotes, lists, fenced code,
/// pipe tables, rules, and inline code, bold, italics and links.
enum Markdown {
    static func parse(_ source: String) -> [Block] {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [Block] = []
        var paragraph: [String] = []
        var index = 0

        func flushParagraph() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(inline(paragraph.joined(separator: " "))))
                paragraph.removeAll()
            }
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = trim(line)
            if trimmed.isEmpty {
                flushParagraph()
                index += 1
            } else if trimmed.hasPrefix("```") {
                flushParagraph()
                let language = trim(String(trimmed.dropFirst(3)))
                var code: [String] = []
                index += 1
                while index < lines.count, !trim(lines[index]).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(.code(language: language, code.joined(separator: "\n")))
            } else if trimmed.hasPrefix("#") {
                flushParagraph()
                let level = trimmed.prefix { $0 == "#" }.count
                blocks.append(.heading(level, inline(trim(String(trimmed.dropFirst(level))))))
                index += 1
            } else if trimmed == "---" {
                flushParagraph()
                blocks.append(.rule)
                index += 1
            } else if trimmed.hasPrefix("> ") {
                flushParagraph()
                var quote: [String] = []
                while index < lines.count, trim(lines[index]).hasPrefix(">") {
                    quote.append(trim(String(trim(lines[index]).dropFirst())))
                    index += 1
                }
                blocks.append(.quote(inline(quote.joined(separator: " "))))
            } else if let marker = listMarker(trimmed) {
                flushParagraph()
                var items: [[Inline]] = []
                while index < lines.count, let next = listMarker(trim(lines[index])), next.ordered == marker.ordered {
                    items.append(inline(String(trim(lines[index]).dropFirst(next.length))))
                    index += 1
                }
                blocks.append(.list(ordered: marker.ordered, items))
            } else if trimmed.hasPrefix("|") {
                flushParagraph()
                var rows: [[[Inline]]] = []
                while index < lines.count, trim(lines[index]).hasPrefix("|") {
                    let cells = tableCells(trim(lines[index]))
                    if !cells.allSatisfy({ $0.allSatisfy { $0 == "-" || $0 == ":" || $0 == " " } }) {
                        rows.append(cells.map(inline))
                    }
                    index += 1
                }
                if let header = rows.first {
                    blocks.append(.table(header: header, rows: Array(rows.dropFirst())))
                }
            } else {
                paragraph.append(trimmed)
                index += 1
            }
        }
        flushParagraph()
        return blocks
    }

    static func listMarker(_ line: String) -> (ordered: Bool, length: Int)? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") { return (false, 2) }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") { return (true, digits.count + 2) }
        return nil
    }

    static func tableCells(_ line: String) -> [String] {
        var cells = line.split(separator: "|", omittingEmptySubsequences: false).map { trim(String($0)) }
        if cells.first?.isEmpty == true { cells.removeFirst() }
        if cells.last?.isEmpty == true { cells.removeLast() }
        return cells
    }

    static func inline(_ text: String) -> [Inline] {
        var spans: [Inline] = []
        var plain = ""
        var rest = Substring(text)

        func emit(_ span: Inline) {
            if !plain.isEmpty {
                spans.append(.text(plain))
                plain = ""
            }
            spans.append(span)
        }

        while let first = rest.first {
            if first == "`", let end = rest.dropFirst().firstIndex(of: "`") {
                emit(.code(String(rest[rest.index(after: rest.startIndex)..<end])))
                rest = rest[rest.index(after: end)...]
            } else if rest.hasPrefix("**"), let end = find("**", in: rest.dropFirst(2)) {
                emit(.strong(String(rest.dropFirst(2)[..<end])))
                rest = rest[rest.index(end, offsetBy: 2)...]
            } else if first == "*" || first == "_", let end = rest.dropFirst().firstIndex(of: first),
                end > rest.index(after: rest.startIndex)
            {
                emit(.emphasis(String(rest[rest.index(after: rest.startIndex)..<end])))
                rest = rest[rest.index(after: end)...]
            } else if first == "[", let close = rest.firstIndex(of: "]"),
                rest[rest.index(after: close)...].hasPrefix("("),
                let paren = rest[close...].firstIndex(of: ")")
            {
                let label = String(rest[rest.index(after: rest.startIndex)..<close])
                let url = String(rest[rest.index(close, offsetBy: 2)..<paren])
                emit(.link(label, url: url))
                rest = rest[rest.index(after: paren)...]
            } else {
                plain.append(first)
                rest = rest.dropFirst()
            }
        }
        if !plain.isEmpty { spans.append(.text(plain)) }
        return spans
    }

    static func find(_ needle: String, in text: Substring) -> Substring.Index? {
        var index = text.startIndex
        while index < text.endIndex {
            if text[index...].hasPrefix(needle) { return index }
            index = text.index(after: index)
        }
        return nil
    }

    static func trim(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let start = scalars.firstIndex(where: { !$0.properties.isWhitespace }) else { return "" }
        let end = scalars.lastIndex(where: { !$0.properties.isWhitespace })!
        return String(scalars[start...end])
    }

    static func snippet(_ text: String, limit: Int) -> String {
        let flat = String(text.map { $0 == "\n" ? " " : $0 })
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }
}
