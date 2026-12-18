import ElementaryUI
import WasmSplit

// The spreadsheet page (split module `SpreadsheetPage`): editable cells with formulas, ranges and undo.

@WasmSplit(as: AnyView.self)
@View
struct SpreadsheetPage {
    @State var sheet: Sheet

    init() {
        sheet = Sheet.budget()
    }
    @State var selected = CellRef(column: 1, row: 1)
    @State var draft = ""
    @State var edited = false
    @State var history: [Sheet] = []

    func select(_ ref: CellRef) {
        selected = ref
        draft = sheet.raw[ref] ?? ""
        edited = false
    }

    /// Writes the formula bar into the selected cell, if the user typed in it.
    func commit() {
        guard edited else { return }
        edited = false
        guard (sheet.raw[selected] ?? "") != draft else { return }
        history.append(sheet)
        if history.count > 50 { history.removeFirst() }
        sheet.raw[selected] = draft.isEmpty ? nil : draft
    }

    func move(_ dColumn: Int, _ dRow: Int) {
        commit()
        select(
            CellRef(
                column: min(max(selected.column + dColumn, 0), Sheet.columns - 1),
                row: min(max(selected.row + dRow, 0), Sheet.rows - 1)
            )
        )
    }

    var body: some View {
        let evaluator = Evaluator(sheet: sheet)
        let errors = evaluator.values.values.filter { if case .error = $0 { true } else { false } }.count
        let formulas = sheet.raw.values.filter { $0.hasPrefix("=") }.count

        PageHeader(title: "Spreadsheet", subtitle: "Formulas are parsed and evaluated in Swift on every edit.")
        div(.class("stats")) {
            StatCard(label: "Cells", value: Format.grouped(sheet.raw.count))
            StatCard(label: "Formulas", value: Format.grouped(formulas))
            StatCard(label: "Errors", value: Format.grouped(errors), detail: errors == 0 ? "none" : "see red cells")
        }
        div(.class("panel")) {
            div(.class("formula-bar")) {
                span(.class("cell-name")) { selected.name }
                input(.type(.text), .placeholder("Value or =formula"))
                    .bindValue($draft)
                    .onInput { _ in edited = true }
                    .onKeyDown { event in
                        switch event.key {
                        case "Enter": move(0, 1)
                        case "Escape": select(selected)
                        default: break
                        }
                    }
                button(.class("primary")) { "Apply" }.onClick { _ in commit() }
                button { "Undo" }
                    .onClick { _ in
                        guard let previous = history.popLast() else { return }
                        sheet = previous
                        select(selected)
                    }
            }
            .onAppear { select(selected) }
            div(.class("table-wrap")) {
                table(.class("grid")) {
                    thead {
                        tr {
                            th {}
                            for column in 0..<Sheet.columns { th { Sheet.columnName(column) } }
                        }
                    }
                    tbody {
                        ForEach(0..<Sheet.rows) { row in
                            tr {
                                th { String(row + 1) }
                                ForEach(0..<Sheet.columns) { column in
                                    let ref = CellRef(column: column, row: row)
                                    let value = evaluator.values[ref] ?? .empty
                                    td(.class(cellClass(ref, value))) { value.display }
                                        .onClick { _ in
                                            commit()
                                            select(ref)
                                        }
                                }
                            }
                        }
                    }
                }
            }
            p(.class("muted")) {
                "Functions: SUM, AVG, MIN, MAX, COUNT, ABS, ROUND, IF. Operators: + - * / ^ < > <= >= = <>. "
                "Click a cell to edit it; Enter applies and moves down, Escape cancels."
            }
        }
    }

    func cellClass(_ ref: CellRef, _ value: CellValue) -> String {
        var classes = "cell"
        if ref == selected { classes += " selected" }
        if value.isNumber { classes += " num" }
        if case .error = value { classes += " error" }
        if sheet.raw[ref]?.hasPrefix("=") == true { classes += " formula" }
        if ref.row == 0 { classes += " head" }
        return classes
    }
}
