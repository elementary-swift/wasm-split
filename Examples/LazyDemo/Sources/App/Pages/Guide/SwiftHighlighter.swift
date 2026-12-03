// A Swift tokenizer for the guide's code blocks.

struct Token {
    enum Kind: Equatable {
        case plain, keyword, type, string, number, comment, attribute

        var name: String {
            switch self {
            case .plain: "plain"
            case .keyword: "keyword"
            case .type: "type"
            case .string: "string"
            case .number: "number"
            case .comment: "comment"
            case .attribute: "attribute"
            }
        }
    }

    var kind: Kind
    var text: String
}

enum Highlighter {
    static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "guard", "return", "struct", "enum", "case", "switch", "for", "in",
        "while", "import", "async", "await", "throws", "throw", "try", "do", "catch", "some", "any", "self",
        "Self", "static", "private", "fileprivate", "public", "internal", "init", "extension", "protocol",
        "where", "true", "false", "nil", "consuming", "borrowing", "inout", "typealias", "default", "break",
    ]

    static func lineCount(_ source: String) -> Int {
        source.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
    }

    static func tokens(_ source: String) -> [Token] {
        let chars = Array(source)
        var tokens: [Token] = []
        var index = 0

        func push(_ kind: Token.Kind, _ start: Int) {
            let text = String(chars[start..<index])
            if kind == .plain, let last = tokens.last, last.kind == .plain {
                tokens[tokens.count - 1].text += text
            } else {
                tokens.append(Token(kind: kind, text: text))
            }
        }

        while index < chars.count {
            let start = index
            let char = chars[index]
            if char == "/", index + 1 < chars.count, chars[index + 1] == "/" {
                while index < chars.count, chars[index] != "\n" { index += 1 }
                push(.comment, start)
            } else if char == "\"" {
                index += 1
                while index < chars.count, chars[index] != "\"", chars[index] != "\n" {
                    if chars[index] == "\\" { index += 1 }
                    index += 1
                }
                index = min(index + 1, chars.count)
                push(.string, start)
            } else if char == "@" || char == "#" {
                index += 1
                while index < chars.count, chars[index].isLetter || chars[index].isNumber { index += 1 }
                push(.attribute, start)
            } else if char.isNumber {
                while index < chars.count, chars[index].isNumber || chars[index] == "_" || chars[index] == "." {
                    index += 1
                }
                push(.number, start)
            } else if char.isLetter || char == "_" {
                while index < chars.count, chars[index].isLetter || chars[index].isNumber || chars[index] == "_" {
                    index += 1
                }
                let word = String(chars[start..<index])
                push(keywords.contains(word) ? .keyword : char.isUppercase ? .type : .plain, start)
            } else {
                index += 1
                push(.plain, start)
            }
        }
        return tokens
    }
}
