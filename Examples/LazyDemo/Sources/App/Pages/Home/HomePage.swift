import ElementaryUI
import WasmSplit

// The overview page (split module `HomePage`). Lazy like the others, so main holds only the app frame.

@WasmSplit(as: AnyView.self)
@View
struct HomePage {
    static let pages: [(route: AppRoute, summary: String)] = [
        (.guide, "A Markdown renderer with syntax highlighting and search, over a multi-chapter guide."),
        (.analytics, "A year of generated orders: filters, KPIs, SVG charts and a sortable table."),
        (.spreadsheet, "A spreadsheet with a formula parser, ranges, functions and dependency tracking."),
        (.board, "A kanban board: add, move, filter and search tasks, with animations."),
    ]

    init() {}

    var body: some View {
        section(.class("hero")) {
            h1 { "Lazy-loaded pages in Embedded Swift" }
            p {
                "This ElementaryUI app is one Swift executable. "
                code { "wasm-split" }
                " cut it into a main module and one module per page after linking. "
                "A page's code is downloaded the first time you open it; the list at the bottom shows each download."
            }
            p(.class("muted")) {
                "The pages themselves are generated filler, nonsense content that only gives each module some real code "
                "to carry. The feature on show is the lazy loading. "
                a(.href("https://github.com/elementary-swift/wasm-split")) { "Source and docs on GitHub" }
                "."
            }
        }
        div(.class("cards")) {
            for page in Self.pages {
                article(.class("card")) {
                    h3 { page.route.title }
                    p { page.summary }
                    p(.class("muted")) {
                        "Module "; code { page.route.module.name }
                    }
                }
            }
        }
    }
}
