import ElementaryUI
import WasmSplit

// The analytics page (split module `AnalyticsPage`): filters, KPIs, charts and a sortable table over generated orders.

@WasmSplit(as: AnyView.self)
@View
struct AnalyticsPage {
    var orders: [Order]

    init(orderCount: Int, seed: UInt64) {
        orders = Orders.generate(count: orderCount, seed: seed)
    }

    @State var period = 1
    @State var region = 0
    @State var channel = 0
    @State var query = ""
    @State var sortColumn = 4
    @State var ascending = false
    @State var page = 0

    static let periods = [30, 90, 365]
    static let pageSize = 10

    var periodDays: Int { Self.periods[period] }

    func included(_ order: Order) -> Bool {
        (region == 0 || order.region == region - 1) && (channel == 0 || order.channel == channel - 1)
    }

    func summary(from start: Int, to end: Int) -> Summary {
        var summary = Summary()
        for order in orders where order.day >= start && order.day < end && included(order) { summary.add(order) }
        return summary
    }

    /// Revenue per bucket over the selected period: days for 30, weeks otherwise.
    var series: [Double] {
        let start = Orders.days - periodDays
        let bucket = periodDays <= 30 ? 1 : 7
        var values = [Double](repeating: 0, count: (periodDays + bucket - 1) / bucket)
        for order in orders where order.day >= start && included(order) {
            values[(order.day - start) / bucket] += order.revenue
        }
        return values
    }

    var rows: [Row] {
        let start = Orders.days - periodDays
        var rows: [Row] = []
        for r in Catalog.regions.indices where region == 0 || r == region - 1 {
            for p in Catalog.products.indices { rows.append(Row(region: r, product: p)) }
        }
        let productCount = Catalog.products.count
        let firstRegion = region == 0 ? 0 : region - 1
        for order in orders where order.day >= start && included(order) {
            rows[(order.region - firstRegion) * productCount + order.product].summary.add(order)
        }
        rows = rows.filter { $0.summary.orders > 0 && (matches($0.name, query) || matches($0.category, query)) }
        rows.sort { a, b in
            let less: Bool
            switch sortColumn {
            case 0: less = a.name < b.name
            case 1: less = Catalog.regions[a.region] < Catalog.regions[b.region]
            case 2: less = a.summary.orders < b.summary.orders
            case 3: less = a.summary.units < b.summary.units
            default: less = a.summary.revenue < b.summary.revenue
            }
            return ascending ? less : !less
        }
        return rows
    }

    func sort(by column: Int) {
        if sortColumn == column {
            ascending.toggle()
        } else {
            sortColumn = column
            ascending = column <= 1
        }
        page = 0
    }

    var body: some View {
        let current = summary(from: Orders.days - periodDays, to: Orders.days)
        let previous = summary(from: Orders.days - 2 * periodDays, to: Orders.days - periodDays)
        let allRows = rows
        let pageCount = max(1, (allRows.count + Self.pageSize - 1) / Self.pageSize)
        let shown = allRows.dropFirst(min(page, pageCount - 1) * Self.pageSize).prefix(Self.pageSize)

        PageHeader(title: "Analytics", subtitle: "\(Format.grouped(orders.count)) generated orders, aggregated in Swift.")
        div(.class("filters")) {
            Segmented(options: ["30 days", "90 days", "Year"], selection: $period)
            Segmented(options: ["All regions"] + Catalog.regions, selection: $region)
            Segmented(options: ["All channels"] + Catalog.channels, selection: $channel)
        }
        div(.class("stats")) {
            StatCard(label: "Revenue", value: Format.currency(current.revenue), trend: change(current.revenue, previous.revenue))
            StatCard(label: "Orders", value: Format.grouped(current.orders), trend: change(Double(current.orders), Double(previous.orders)))
            StatCard(
                label: "Average order",
                value: Format.currency(current.averageOrder),
                trend: change(current.averageOrder, previous.averageOrder)
            )
            StatCard(label: "Units", value: Format.grouped(current.units), trend: change(Double(current.units), Double(previous.units)))
        }
        div(.class("charts")) {
            div(.class("panel")) {
                h3 { periodDays <= 30 ? "Revenue per day" : "Revenue per week" }
                LineChart(values: series)
            }
            div(.class("panel")) {
                h3 { "Revenue by product" }
                BarChart(items: productTotals())
            }
        }
        div(.class("panel")) {
            div(.class("panel-bar")) {
                h3 { "Breakdown" }
                SearchField(text: $query, placeholder: "Filter products")
            }
            div(.class("table-wrap")) {
                table(.class("data")) {
                    thead {
                        tr {
                            ForEach(0..<5) { index in
                                th(.class(index >= 2 ? "num sortable" : "sortable")) {
                                    ["Product", "Region", "Orders", "Units", "Revenue"][index]
                                    if index == sortColumn { ascending ? " ▲" : " ▼" }
                                }
                                .onClick { _ in sort(by: index) }
                            }
                            th(.class("num")) { "Share" }
                        }
                    }
                    tbody {
                        for row in shown {
                            tr {
                                td {
                                    row.name
                                    " "
                                    Badge(text: row.category)
                                }
                                td { Catalog.regions[row.region] }
                                td(.class("num")) { Format.grouped(row.summary.orders) }
                                td(.class("num")) { Format.grouped(row.summary.units) }
                                td(.class("num")) { Format.currency(row.summary.revenue) }
                                td(.class("num")) {
                                    Format.percent(current.revenue == 0 ? 0 : row.summary.revenue / current.revenue)
                                }
                            }
                        }
                    }
                }
            }
            div(.class("pager")) {
                button { "← Previous" }.onClick { _ in page = max(0, page - 1) }
                span(.class("muted")) { "Page \(min(page, pageCount - 1) + 1) of \(pageCount) · \(allRows.count) rows" }
                button { "Next →" }.onClick { _ in page = min(pageCount - 1, page + 1) }
            }
        }
    }

    func productTotals() -> [(label: String, value: Double)] {
        let start = Orders.days - periodDays
        var totals = [Double](repeating: 0, count: Catalog.products.count)
        for order in orders where order.day >= start && included(order) { totals[order.product] += order.revenue }
        return Catalog.products.indices
            .map { (Catalog.products[$0].name, totals[$0]) }
            .sorted { $0.1 > $1.1 }
    }

    func change(_ now: Double, _ before: Double) -> Double? {
        before == 0 ? nil : (now - before) / before
    }
}
