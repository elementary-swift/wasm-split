// The board's tasks, stages and priorities.

enum Stage: Int, CaseIterable {
    case backlog, doing, review, done

    var title: String {
        switch self {
        case .backlog: "Backlog"
        case .doing: "In progress"
        case .review: "Review"
        case .done: "Done"
        }
    }
}

enum Priority: Int, CaseIterable {
    case low, medium, high

    var title: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    var tone: String {
        switch self {
        case .low: "neutral"
        case .medium: "info"
        case .high: "warn"
        }
    }
}

struct BoardTask {
    var id: Int
    var title: String
    var tag: String
    var stage: Stage
    var priority: Priority
    var estimate: Int
    var starred = false

    static let tags = ["splitter", "macro", "loader", "docs", "demo"]

    static func samples() -> [BoardTask] {
        let titles = [
            "Model data symbols in the graph", "Move data used by one module", "Prefetch modules on hover",
            "Content-hash output file names", "Merge tiny chunks", "Explain pinned functions",
            "Overload labels in the hash", "Throwing split points in examples", "Node fetchModule example",
            "Document the type-erased page", "Upstream into PackageToJS", "Validate outputs in tests",
            "C fixture for the reader", "Measure Unicode table sizes", "Retry with backoff in the loader",
            "Size budget check in CI", "Preload tags from the manifest", "Support threads",
            "Full Swift metadata", "Benchmark load times",
        ]
        var rng = SplitMix64(seed: 7)
        return titles.enumerated().map { index, title in
            BoardTask(
                id: index + 1,
                title: title,
                tag: tags[Int(rng.next() % UInt64(tags.count))],
                stage: Stage(rawValue: Int(rng.next() % 4))!,
                priority: Priority(rawValue: Int(rng.next() % 3))!,
                estimate: 1 + Int(rng.next() % 8),
                starred: rng.next() % 5 == 0
            )
        }
    }
}
