// Helpers used by several pages: number formatting, search matching and a seeded random generator.

/// Number formatting without Foundation (Embedded Swift has no `String(format:)`).
enum Format {
    static func fixed(_ value: Double, decimals: Int = 0, grouping: Bool = true) -> String {
        // Int is 32 bits on wasm32: compute in Int64.
        if !value.isFinite { return "–" }
        var scale: Int64 = 1
        for _ in 0..<decimals { scale *= 10 }
        let negative = value < 0
        let scaled = Int64((abs(value) * Double(scale)).rounded())
        let whole = scaled / scale
        var text = grouping ? grouped(whole) : String(whole)
        if decimals > 0 {
            var fraction = String(scaled % scale)
            while fraction.utf8.count < decimals { fraction = "0" + fraction }
            text += "." + fraction
        }
        return negative && scaled != 0 ? "-" + text : text
    }

    static func grouped(_ value: some BinaryInteger) -> String {
        let digits = Array(String(value).utf8)
        var out: [UInt8] = []
        out.reserveCapacity(digits.count + digits.count / 3)
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(UInt8(ascii: ",")) }
            out.append(digit)
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func currency(_ value: Double) -> String {
        abs(value) >= 1_000_000
            ? "$" + fixed(value / 1_000_000, decimals: 2) + "M"
            : abs(value) >= 10_000 ? "$" + fixed(value / 1_000, decimals: 1) + "k" : "$" + fixed(value, decimals: 0)
    }

    static func percent(_ ratio: Double) -> String {
        fixed(ratio * 100, decimals: 1) + "%"
    }
}

/// Case-insensitive substring search over UTF-8 (ASCII folding), without `_StringProcessing`.
func matches(_ text: String, _ query: String) -> Bool {
    if query.isEmpty { return true }
    let haystack = Array(text.utf8)
    let needle = Array(query.utf8)
    guard needle.count <= haystack.count else { return false }
    func fold(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte + 32 : byte }
    outer: for start in 0...(haystack.count - needle.count) {
        for offset in needle.indices where fold(haystack[start + offset]) != fold(needle[offset]) {
            continue outer
        }
        return true
    }
    return false
}

/// A small deterministic random number generator, so generated data is the same on every run.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
}
