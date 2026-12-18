import ElementaryUI

// SVG line and bar charts.

@View
struct LineChart {
    var values: [Double]

    static let width = 560.0, height = 200.0, padding = 28.0

    var body: some View {
        let maximum = max(values.max() ?? 1, 1)
        let step = values.count > 1 ? (Self.width - 2 * Self.padding) / Double(values.count - 1) : 0
        let points = values.enumerated().map { index, value in
            (x: Self.padding + Double(index) * step, y: Self.height - Self.padding - value / maximum * (Self.height - 2 * Self.padding))
        }
        let line = points.enumerated().map { index, point in
            (index == 0 ? "M" : "L") + Format.fixed(point.x, decimals: 1, grouping: false) + " "
                + Format.fixed(point.y, decimals: 1, grouping: false)
        }.joined(separator: " ")
        let baseline = Format.fixed(Self.height - Self.padding, decimals: 1, grouping: false)
        let area =
            line + " L" + Format.fixed(points.last?.x ?? 0, decimals: 1, grouping: false) + " " + baseline + " L"
            + Format.fixed(Self.padding, decimals: 1, grouping: false) + " " + baseline + " Z"

        SVG.svg(.viewBox(0, 0, .init(Self.width), .init(Self.height)), .class("chart")) {
            for fraction in [0.0, 0.5, 1.0] {
                let y = Self.height - Self.padding - fraction * (Self.height - 2 * Self.padding)
                SVG.line(.x1(.init(Self.padding)), .y1(.init(y)), .x2(.init(Self.width - Self.padding)), .y2(.init(y)), .class("grid"))
                SVG.text(.x(4), .y(.init(y + 4)), .class("axis")) { Format.currency(maximum * fraction) }
            }
            SVG.path(.d(area), .class("area"))
            SVG.path(.d(line), .class("line"))
            for (index, point) in points.enumerated() {
                SVG.circle(.cx(.init(point.x)), .cy(.init(point.y)), .r(3), .class("point")) {
                    SVG.title { "#\(index + 1): \(Format.currency(values[index]))" }
                }
            }
        }
    }
}

@View
struct BarChart {
    var items: [(label: String, value: Double)]

    var body: some View {
        let maximum = max(items.map { $0.value }.max() ?? 1, 1)
        div(.class("bars")) {
            for item in items {
                div(.class("bar-row")) {
                    span(.class("bar-label")) { item.label }
                    div(.class("bar-track")) {
                        div(.class("bar"), .style(["width": Format.fixed(item.value / maximum * 100, decimals: 1, grouping: false) + "%"]))
                        {}
                    }
                    span(.class("bar-value")) { Format.currency(item.value) }
                }
            }
        }
    }
}
