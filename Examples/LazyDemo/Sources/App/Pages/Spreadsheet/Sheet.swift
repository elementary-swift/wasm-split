// The sheet: raw cell input and computed values.

struct CellRef: Hashable {
    var column: Int
    var row: Int

    var name: String { Sheet.columnName(column) + String(row + 1) }
}

struct Sheet {
    static let columns = 8
    static let rows = 24

    var raw: [CellRef: String] = [:]

    static func columnName(_ column: Int) -> String {
        String(UnicodeScalar(UInt8(ascii: "A") + UInt8(column)))
    }

    /// A household budget with sums, averages, conditionals and cross references.
    static func budget() -> Sheet {
        var sheet = Sheet()
        let header = ["Item", "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Total"]
        for (column, title) in header.enumerated() { sheet.raw[CellRef(column: column, row: 0)] = title }
        let items: [(String, [Int])] = [
            ("Salary", [4200, 4200, 4350, 4350, 4350, 4500]),
            ("Freelance", [600, 0, 950, 300, 1200, 400]),
            ("Rent", [-1450, -1450, -1450, -1450, -1450, -1450]),
            ("Groceries", [-420, -380, -455, -410, -398, -470]),
            ("Transport", [-95, -110, -90, -130, -105, -98]),
            ("Utilities", [-180, -175, -140, -120, -95, -90]),
            ("Leisure", [-250, -310, -190, -420, -280, -360]),
        ]
        for (offset, item) in items.enumerated() {
            let row = offset + 1
            sheet.raw[CellRef(column: 0, row: row)] = item.0
            for (month, value) in item.1.enumerated() { sheet.raw[CellRef(column: month + 1, row: row)] = String(value) }
            sheet.raw[CellRef(column: 7, row: row)] = "=SUM(B\(row + 1):G\(row + 1))"
        }
        let net = items.count + 2
        sheet.raw[CellRef(column: 0, row: net - 1)] = "Net"
        for column in 1...7 {
            let name = columnName(column)
            sheet.raw[CellRef(column: column, row: net - 1)] = "=SUM(\(name)2:\(name)\(items.count + 1))"
        }
        sheet.raw[CellRef(column: 0, row: net + 1)] = "Average net"
        sheet.raw[CellRef(column: 1, row: net + 1)] = "=ROUND(AVG(B\(net):G\(net)), 2)"
        sheet.raw[CellRef(column: 0, row: net + 2)] = "Best month"
        sheet.raw[CellRef(column: 1, row: net + 2)] = "=MAX(B\(net):G\(net))"
        sheet.raw[CellRef(column: 0, row: net + 3)] = "Savings rate"
        sheet.raw[CellRef(column: 1, row: net + 3)] = "=ROUND(H\(net) / (H2 + H3) * 100, 1)"
        sheet.raw[CellRef(column: 0, row: net + 4)] = "On track?"
        sheet.raw[CellRef(column: 1, row: net + 4)] = "=IF(B\(net + 3) >= 20, 1, 0)"
        sheet.raw[CellRef(column: 0, row: net + 6)] = "Try: edit a number, or type =B2*12 into an empty cell."
        return sheet
    }
}

enum CellValue: Equatable {
    case empty
    case number(Double)
    case text(String)
    case error(String)

    var display: String {
        switch self {
        case .empty: ""
        case .number(let value): Format.fixed(value, decimals: value == value.rounded() ? 0 : 2)
        case .text(let text): text
        case .error(let code): code
        }
    }

    var isNumber: Bool {
        if case .number = self { return true }
        return false
    }
}
