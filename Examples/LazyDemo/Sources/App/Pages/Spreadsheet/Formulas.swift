// The formula language: a Pratt parser and an evaluator with functions, ranges and cycle detection.

indirect enum Expr {
    case number(Double)
    case ref(CellRef)
    case range(CellRef, CellRef)
    case unary(UInt8, Expr)
    case binary(UInt8, Expr, Expr)
    case call(String, [Expr])
}

struct FormulaError: Error {
    var code: String
}

/// A Pratt parser over the formula's UTF-8 bytes.
struct FormulaParser {
    private let bytes: [UInt8]
    private var index = 0

    init(_ source: String) { bytes = Array(source.utf8) }

    static func parse(_ source: String) throws(FormulaError) -> Expr {
        var parser = FormulaParser(source)
        let expr = try parser.expression(0)
        parser.skipSpaces()
        guard parser.index == parser.bytes.count else { throw FormulaError(code: "#PARSE!") }
        return expr
    }

    private mutating func skipSpaces() {
        while index < bytes.count, bytes[index] == UInt8(ascii: " ") { index += 1 }
    }

    private mutating func peek() -> UInt8? {
        skipSpaces()
        return index < bytes.count ? bytes[index] : nil
    }

    private static func precedence(_ op: UInt8) -> Int? {
        switch op {
        case UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "="): 1
        case UInt8(ascii: "+"), UInt8(ascii: "-"): 2
        case UInt8(ascii: "*"), UInt8(ascii: "/"): 3
        case UInt8(ascii: "^"): 4
        default: nil
        }
    }

    private mutating func expression(_ minimum: Int) throws(FormulaError) -> Expr {
        var left = try prefix()
        while let op = peek(), let precedence = Self.precedence(op), precedence > minimum {
            index += 1
            var code = op
            // Two-byte comparisons are encoded as their first byte plus a flag bit.
            if op == UInt8(ascii: "<") || op == UInt8(ascii: ">"), index < bytes.count, bytes[index] == UInt8(ascii: "=") {
                index += 1
                code |= 0x80
            } else if op == UInt8(ascii: "<"), index < bytes.count, bytes[index] == UInt8(ascii: ">") {
                index += 1
                code = 0x21  // "!" for not-equal
            }
            let right = try expression(op == UInt8(ascii: "^") ? precedence - 1 : precedence)
            left = .binary(code, left, right)
        }
        return left
    }

    private mutating func prefix() throws(FormulaError) -> Expr {
        guard let byte = peek() else { throw FormulaError(code: "#PARSE!") }
        if byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") {
            index += 1
            return .unary(byte, try expression(3))
        }
        if byte == UInt8(ascii: "(") {
            index += 1
            let inner = try expression(0)
            guard peek() == UInt8(ascii: ")") else { throw FormulaError(code: "#PARSE!") }
            index += 1
            return inner
        }
        if isDigit(byte) || byte == UInt8(ascii: ".") { return .number(number()) }
        if isLetter(byte) {
            let word = identifier()
            if peek() == UInt8(ascii: "(") {
                index += 1
                var arguments: [Expr] = []
                if peek() != UInt8(ascii: ")") {
                    repeat {
                        arguments.append(try expression(0))
                    } while consume(UInt8(ascii: ",")) || consume(UInt8(ascii: ";"))
                }
                guard consume(UInt8(ascii: ")")) else { throw FormulaError(code: "#PARSE!") }
                return .call(word, arguments)
            }
            guard let start = Self.reference(word) else { throw FormulaError(code: "#NAME?") }
            if consume(UInt8(ascii: ":")) {
                skipSpaces()
                guard let end = Self.reference(identifier()) else { throw FormulaError(code: "#REF!") }
                return .range(start, end)
            }
            return .ref(start)
        }
        throw FormulaError(code: "#PARSE!")
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard peek() == byte else { return false }
        index += 1
        return true
    }

    private mutating func number() -> Double {
        var whole = 0.0
        var fraction = 0.0
        var scale = 1.0
        var seenDot = false
        while index < bytes.count, isDigit(bytes[index]) || (!seenDot && bytes[index] == UInt8(ascii: ".")) {
            let byte = bytes[index]
            if byte == UInt8(ascii: ".") {
                seenDot = true
            } else if seenDot {
                scale /= 10
                fraction += Double(byte - UInt8(ascii: "0")) * scale
            } else {
                whole = whole * 10 + Double(byte - UInt8(ascii: "0"))
            }
            index += 1
        }
        return whole + fraction
    }

    private mutating func identifier() -> String {
        let start = index
        while index < bytes.count, isLetter(bytes[index]) || isDigit(bytes[index]) { index += 1 }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    static func reference(_ word: String) -> CellRef? {
        let bytes = Array(word.utf8)
        guard bytes.count >= 2 else { return nil }
        let letter = bytes[0] & ~0x20  // uppercase
        guard letter >= UInt8(ascii: "A"), letter < UInt8(ascii: "A") + UInt8(Sheet.columns) else { return nil }
        var row = 0
        for byte in bytes.dropFirst() {
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
            row = row * 10 + Int(byte - UInt8(ascii: "0"))
        }
        guard row >= 1, row <= Sheet.rows else { return nil }
        return CellRef(column: Int(letter - UInt8(ascii: "A")), row: row - 1)
    }

    private func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }
    private func isLetter(_ byte: UInt8) -> Bool {
        (byte | 0x20) >= UInt8(ascii: "a") && (byte | 0x20) <= UInt8(ascii: "z")
    }
}

/// Evaluates every cell once, memoized, reporting cycles as `#CYCLE!`.
struct Evaluator {
    let sheet: Sheet
    private(set) var values: [CellRef: CellValue] = [:]
    private var visiting: Set<CellRef> = []
    private var parsed: [CellRef: Result<Expr, FormulaError>] = [:]

    init(sheet: Sheet) {
        self.sheet = sheet
        for ref in sheet.raw.keys { _ = value(of: ref) }
    }

    mutating func value(of ref: CellRef) -> CellValue {
        if let cached = values[ref] { return cached }
        guard let raw = sheet.raw[ref], !raw.isEmpty else { return .empty }
        if visiting.contains(ref) { return .error("#CYCLE!") }
        visiting.insert(ref)
        let result: CellValue
        if raw.hasPrefix("=") {
            do throws(FormulaError) {
                result = .number(try evaluate(try expression(for: ref, raw)))
            } catch {
                result = .error(error.code)
            }
        } else if let number = Self.parseNumber(raw) {
            result = .number(number)
        } else {
            result = .text(raw)
        }
        visiting.remove(ref)
        values[ref] = result
        return result
    }

    private mutating func expression(for ref: CellRef, _ raw: String) throws(FormulaError) -> Expr {
        if parsed[ref] == nil {
            do throws(FormulaError) {
                parsed[ref] = .success(try FormulaParser.parse(String(raw.dropFirst())))
            } catch {
                parsed[ref] = .failure(error)
            }
        }
        return try parsed[ref]!.get()
    }

    static func parseNumber(_ text: String) -> Double? {
        var bytes = Array(text.utf8)
        var sign = 1.0
        if bytes.first == UInt8(ascii: "-") {
            sign = -1
            bytes.removeFirst()
        }
        guard !bytes.isEmpty, bytes.allSatisfy({ ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9")) || $0 == UInt8(ascii: ".") })
        else { return nil }
        guard case .number(let value)? = try? FormulaParser.parse(String(decoding: bytes, as: UTF8.self)) else { return nil }
        return sign * value
    }

    private mutating func number(_ ref: CellRef) throws(FormulaError) -> Double {
        switch value(of: ref) {
        case .number(let value): return value
        case .empty: return 0
        case .text: throw FormulaError(code: "#VALUE!")
        case .error(let code): throw FormulaError(code: code)
        }
    }

    private mutating func evaluate(_ expr: Expr) throws(FormulaError) -> Double {
        switch expr {
        case .number(let value):
            return value
        case .ref(let ref):
            return try number(ref)
        case .range:
            throw FormulaError(code: "#VALUE!")
        case .unary(let op, let operand):
            let value = try evaluate(operand)
            return op == UInt8(ascii: "-") ? -value : value
        case .binary(let op, let lhs, let rhs):
            let a = try evaluate(lhs)
            let b = try evaluate(rhs)
            switch op {
            case UInt8(ascii: "+"): return a + b
            case UInt8(ascii: "-"): return a - b
            case UInt8(ascii: "*"): return a * b
            case UInt8(ascii: "/"):
                guard b != 0 else { throw FormulaError(code: "#DIV/0!") }
                return a / b
            case UInt8(ascii: "^"): return power(a, b)
            case UInt8(ascii: "<"): return a < b ? 1 : 0
            case UInt8(ascii: ">"): return a > b ? 1 : 0
            case UInt8(ascii: "<") | 0x80: return a <= b ? 1 : 0
            case UInt8(ascii: ">") | 0x80: return a >= b ? 1 : 0
            case UInt8(ascii: "="): return a == b ? 1 : 0
            default: return a != b ? 1 : 0
            }
        case .call(let name, let arguments):
            return try call(name, arguments)
        }
    }

    /// Flattens arguments (ranges expand to their cells, empty and text cells are skipped).
    private mutating func numbers(_ arguments: [Expr]) throws(FormulaError) -> [Double] {
        var result: [Double] = []
        for argument in arguments {
            if case .range(let from, let to) = argument {
                for row in min(from.row, to.row)...max(from.row, to.row) {
                    for column in min(from.column, to.column)...max(from.column, to.column) {
                        switch value(of: CellRef(column: column, row: row)) {
                        case .number(let value): result.append(value)
                        case .error(let code): throw FormulaError(code: code)
                        case .empty, .text: break
                        }
                    }
                }
            } else {
                result.append(try evaluate(argument))
            }
        }
        return result
    }

    private mutating func call(_ name: String, _ arguments: [Expr]) throws(FormulaError) -> Double {
        switch name.uppercased() {
        case "SUM": return try numbers(arguments).reduce(0, +)
        case "AVG", "AVERAGE":
            let values = try numbers(arguments)
            guard !values.isEmpty else { throw FormulaError(code: "#DIV/0!") }
            return values.reduce(0, +) / Double(values.count)
        case "MIN": return try numbers(arguments).min() ?? 0
        case "MAX": return try numbers(arguments).max() ?? 0
        case "COUNT": return Double(try numbers(arguments).count)
        case "ABS":
            guard arguments.count == 1 else { throw FormulaError(code: "#ARGS!") }
            return abs(try evaluate(arguments[0]))
        case "ROUND":
            guard arguments.count == 2 else { throw FormulaError(code: "#ARGS!") }
            let value = try evaluate(arguments[0])
            let scale = power(10, (try evaluate(arguments[1])).rounded())
            return (value * scale).rounded() / scale
        case "IF":
            guard arguments.count == 3 else { throw FormulaError(code: "#ARGS!") }
            return try evaluate(arguments[0]) != 0 ? evaluate(arguments[1]) : evaluate(arguments[2])
        default:
            throw FormulaError(code: "#NAME?")
        }
    }

    private func power(_ base: Double, _ exponent: Double) -> Double {
        guard exponent == exponent.rounded(), abs(exponent) < 64 else { return .nan }
        var result = 1.0
        for _ in 0..<Int(abs(exponent)) { result *= base }
        return exponent < 0 ? 1 / result : result
    }
}
