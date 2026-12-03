import ElementaryUI
import WasmSplit

// The guide page (split module `GuidePage`): Markdown chapters with syntax highlighting and full-text search.

@WasmSplit(as: AnyView.self)
@View
struct GuidePage {
    var chapters: [Chapter]

    init() {
        chapters = GuideContent.chapters.map(Chapter.init)
    }
    @State var selected = 0
    @State var query = ""

    var hits: [(chapter: Int, snippet: String)] {
        guard query.utf8.count >= 2 else { return [] }
        var result: [(chapter: Int, snippet: String)] = []
        for (index, chapter) in chapters.enumerated() {
            for block in chapter.blocks {
                let text = block.plainText
                if matches(text, query) { result.append((index, Markdown.snippet(text, limit: 110))) }
            }
        }
        return result
    }

    var body: some View {
        PageHeader(title: "Guide", subtitle: "\(chapters.count) chapters, rendered from Markdown in Swift.")
        div(.class("guide")) {
            aside(.class("toc")) {
                SearchField(text: $query, placeholder: "Search the guide")
                ol {
                    ForEach(chapters.indices) { index in
                        li {
                            button(.class(index == selected ? "toc-item active" : "toc-item")) { chapters[index].title }
                                .onClick { _ in
                                    selected = index
                                    query = ""
                                }
                        }
                    }
                }
            }
            article(.class("prose")) {
                if query.utf8.count >= 2 {
                    SearchResults(hits: hits, chapters: chapters, query: query) { chapter in
                        selected = chapter
                        query = ""
                    }
                } else {
                    ChapterView(chapter: chapters[selected])
                    div(.class("pager")) {
                        if selected > 0 {
                            button { "← \(chapters[selected - 1].title)" }.onClick { _ in selected -= 1 }
                        }
                        if selected + 1 < chapters.count {
                            button(.class("next")) { "\(chapters[selected + 1].title) →" }.onClick { _ in selected += 1 }
                        }
                    }
                }
            }
        }
    }
}

@View
struct SearchResults {
    var hits: [(chapter: Int, snippet: String)]
    var chapters: [Chapter]
    var query: String
    var open: (Int) -> Void

    var body: some View {
        h3 { "\(hits.count) result\(hits.count == 1 ? "" : "s") for “\(query)”" }
        ul(.class("results")) {
            ForEach(hits.indices) { index in
                let hit = hits[index]
                li {
                    button(.class("result")) {
                        strong { chapters[hit.chapter].title }
                        span(.class("muted")) { hit.snippet }
                    }
                    .onClick { _ in open(hit.chapter) }
                }
            }
        }
    }
}

@View
struct ChapterView {
    var chapter: Chapter

    var body: some View {
        for block in chapter.blocks {
            BlockView(block: block)
        }
    }
}

@View
struct BlockView {
    var block: Block

    var body: some View {
        switch block {
        case .heading(let level, let text):
            if level == 1 {
                h2 { InlineView(spans: text) }
            } else if level == 2 {
                h3 { InlineView(spans: text) }
            } else {
                h4 { InlineView(spans: text) }
            }
        case .paragraph(let text):
            p { InlineView(spans: text) }
        case .quote(let text):
            blockquote { InlineView(spans: text) }
        case .list(let ordered, let items):
            if ordered {
                ol { for item in items { li { InlineView(spans: item) } } }
            } else {
                ul { for item in items { li { InlineView(spans: item) } } }
            }
        case .code(let language, let source):
            CodeBlock(language: language, source: source)
        case .table(let header, let rows):
            div(.class("table-wrap")) {
                table {
                    thead { tr { for cell in header { th { InlineView(spans: cell) } } } }
                    tbody {
                        for row in rows {
                            tr { for cell in row { td { InlineView(spans: cell) } } }
                        }
                    }
                }
            }
        case .rule:
            hr()
        }
    }
}

@View
struct InlineView {
    var spans: [Inline]

    var body: some View {
        for span in spans {
            switch span {
            case .text(let text): text
            case .code(let text): code { text }
            case .strong(let text): strong { text }
            case .emphasis(let text): em { text }
            case .link(let text, let url): a(.href(url), .custom(name: "target", value: "_blank")) { text }
            }
        }
    }
}

@View
struct CodeBlock {
    var language: String
    var source: String
    @State var copied = false

    var body: some View {
        div(.class("code")) {
            div(.class("code-bar")) {
                span { language.isEmpty ? "text" : language }
                span(.class("muted")) { "\(Highlighter.lineCount(source)) lines" }
            }
            pre {
                code {
                    if language == "swift" {
                        for token in Highlighter.tokens(source) {
                            if token.kind == .plain {
                                token.text
                            } else {
                                span(.class("tk-\(token.kind.name)")) { token.text }
                            }
                        }
                    } else {
                        source
                    }
                }
            }
        }
    }
}

struct Chapter {
    var title: String
    var blocks: [Block]
    var plainText: String

    init(_ source: (title: String, markdown: String)) {
        title = source.title
        blocks = Markdown.parse(source.markdown)
        plainText = source.markdown
    }
}
