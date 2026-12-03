import ElementaryUI

// Views used by several pages but not by main, so wasm-split keeps them out of main.

@View
struct PageHeader {
    var title: String
    var subtitle: String

    var body: some View {
        div(.class("page-header")) {
            h2 { title }
            p(.class("muted")) { subtitle }
        }
    }
}

@View
struct StatCard {
    var label: String
    var value: String
    var detail: String = ""
    var trend: Double? = nil

    var body: some View {
        div(.class("stat")) {
            span(.class("stat-label")) { label }
            span(.class("stat-value")) { value }
            if let trend {
                span(.class(trend >= 0 ? "stat-trend up" : "stat-trend down")) {
                    (trend >= 0 ? "▲ " : "▼ ") + Format.percent(abs(trend))
                }
            } else if !detail.isEmpty {
                span(.class("stat-trend")) { detail }
            }
        }
    }
}

@View
struct SearchField {
    var text: Binding<String>
    var placeholder: String

    var body: some View {
        div(.class("search")) {
            input(.type(.text), .placeholder(placeholder))
                .bindValue(text)
            if !text.wrappedValue.isEmpty {
                button(.class("ghost"), .title("Clear")) { "×" }
                    .onClick { _ in text.wrappedValue = "" }
            }
        }
    }
}

/// A row of buttons that selects one of a few options.
@View
struct Segmented {
    var options: [String]
    var selection: Binding<Int>

    var body: some View {
        div(.class("segmented")) {
            ForEach(options.indices) { index in
                button(.class(index == selection.wrappedValue ? "seg active" : "seg")) { options[index] }
                    .onClick { _ in selection.wrappedValue = index }
            }
        }
    }
}

@View
struct Badge {
    var text: String
    var tone: String = "neutral"

    var body: some View {
        span(.class("badge \(tone)")) { text }
    }
}
