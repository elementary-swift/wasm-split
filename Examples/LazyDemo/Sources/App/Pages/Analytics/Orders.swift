// The data: a year of generated orders, and their summaries.

struct Order {
    var day: Int
    var region: Int
    var product: Int
    var channel: Int
    var units: Int
    var revenue: Double
}

enum Catalog {
    static let regions = ["North America", "Europe", "Asia Pacific", "Latin America", "Middle East"]
    static let channels = ["Web", "Mobile", "Partner"]
    static let products: [(name: String, category: String, price: Double)] = [
        ("Aurora Desk", "Furniture", 480), ("Basalt Chair", "Furniture", 260), ("Cirrus Lamp", "Lighting", 89),
        ("Delta Monitor Arm", "Accessories", 129), ("Ember Heater", "Climate", 149), ("Fjord Shelf", "Furniture", 199),
        ("Glacier Fan", "Climate", 79), ("Halo Light Bar", "Lighting", 59), ("Isle Footrest", "Accessories", 45),
        ("Juniper Planter", "Decor", 35),
    ]
}

enum Orders {
    static let days = 365

    /// Orders with weekly and yearly seasonality, growth, and per-region and per-product weights.
    static func generate(count: Int, seed: UInt64) -> [Order] {
        var rng = SplitMix64(seed: seed)
        let regionWeights = [0.34, 0.28, 0.22, 0.10, 0.06]
        let productWeights = [0.06, 0.10, 0.14, 0.09, 0.07, 0.08, 0.12, 0.16, 0.10, 0.08]
        let channelWeights = [0.55, 0.30, 0.15]
        var orders: [Order] = []
        orders.reserveCapacity(count)
        while orders.count < count {
            let day = Int(rng.unit() * Double(days))
            let weekday = day % 7
            let season = 1 + 0.35 * cosine(Double(day - 330) / Double(days) * 2 * .pi)
            let weekly = weekday >= 5 ? 0.7 : 1.0
            let growth = 0.75 + 0.5 * Double(day) / Double(days)
            guard rng.unit() < season * weekly * growth / 1.9 else { continue }
            let product = pick(productWeights, &rng)
            let units = 1 + Int(rng.unit() * rng.unit() * 6)
            let discount = rng.unit() < 0.2 ? 0.85 : 1.0
            orders.append(
                Order(
                    day: day,
                    region: pick(regionWeights, &rng),
                    product: product,
                    channel: pick(channelWeights, &rng),
                    units: units,
                    revenue: Catalog.products[product].price * Double(units) * discount
                )
            )
        }
        return orders
    }

    static func pick(_ weights: [Double], _ rng: inout SplitMix64) -> Int {
        var roll = rng.unit()
        for (index, weight) in weights.enumerated() {
            roll -= weight
            if roll < 0 { return index }
        }
        return weights.count - 1
    }

    /// cos(x) by its Taylor series around the nearest multiple of 2π (no libm in this demo).
    static func cosine(_ x: Double) -> Double {
        var x = x
        let twoPi = 2 * Double.pi
        x -= (x / twoPi).rounded() * twoPi
        let x2 = x * x
        var term = 1.0
        var sum = 1.0
        for n in stride(from: 2, through: 20, by: 2) {
            term *= -x2 / Double((n - 1) * n)
            sum += term
        }
        return sum
    }
}

struct Summary {
    var revenue = 0.0
    var orders = 0
    var units = 0

    var averageOrder: Double { orders == 0 ? 0 : revenue / Double(orders) }

    mutating func add(_ order: Order) {
        revenue += order.revenue
        orders += 1
        units += order.units
    }
}

struct Row {
    var region: Int
    var product: Int
    var summary = Summary()

    var name: String { Catalog.products[product].name }
    var category: String { Catalog.products[product].category }
}
