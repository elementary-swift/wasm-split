import BitCollections

/// How shared code is placed. A chunk is the code and data reached by several split modules.
public struct SplitOptions: Sendable {
    /// A chunk moves into main if its size is at most `mainShare × main's size × (modules using it / all modules)`.
    /// Everyone pays for it at startup, so this is for small code that most modules need.
    public var mainShare: Double
    /// Otherwise a chunk is copied into every unit that uses it if `size × (modules using it − 1)` is at most this
    /// many bytes: the most a user downloads twice by opening all of those modules. First visits don't get bigger.
    public var copyLimit: Int

    public init(mainShare: Double = 0.02, copyLimit: Int = 64 * 1024) {
        self.mainShare = mainShare
        self.copyLimit = copyLimit
    }

    /// Every chunk stays a separate file.
    public static let separateChunks = SplitOptions(mainShare: 0, copyLimit: 0)
}

/// Where every function ends up, and in which order modules must be loaded.
public struct SplitPlan: Sendable {
    public enum ChunkPlacement: Sendable, Equatable {
        /// Moved into main.
        case main
        /// Copied into each unit that uses it.
        case copied
        /// Its own file, loaded before the modules that use it.
        case file
    }

    public struct Chunk: Sendable {
        public let modules: [String]
        /// Code and data bytes, before optimization.
        public let size: Int
        public let placement: ChunkPlacement
    }

    public enum UnitKind: Sendable, Equatable {
        case main
        case module(String)
        /// Code shared by several split modules; instantiated before any of them.
        case chunk([String])
    }

    public struct Unit: Sendable {
        public let kind: UnitKind
        /// File name stem (`<input stem>.<fileStem>.wasm`).
        public let fileStem: String
        /// Functions that live only in this unit, in original index order. Empty for main (main keeps everything else).
        public let functions: [UInt32]
        /// Functions of copied chunks that this unit defines too (other units have their own copies).
        public let copies: [UInt32]
        /// Data nodes (see `DependencyGraph`) that this unit's data segments write, and only it.
        let data: [Int]
        /// Read-only data of copied chunks that this unit writes too (copies write the same bytes).
        let dataCopies: [Int]
        /// Units that must be instantiated before this one, in load order.
        public let dependencies: [Int]
    }

    public let splitPoints: [SplitPoint]
    /// Unit 0 is always main.
    public let units: [Unit]
    /// For each split module name, the units to instantiate (in order) to make it callable. Empty if it stayed in main.
    public let moduleLoadOrder: [String: [Int]]
    /// For each split point (same order as `splitPoints`), the unit that defines its export.
    public let splitPointUnits: [Int]
    /// Every chunk of shared code and where it went, larger sharing sets first.
    public let chunks: [Chunk]
    /// Unit of every function (0 = main, `copiedFunction` = copied into several units).
    let unitOfFunction: [Int32]

    static let copiedFunction = -1

    /// The single unit that defines `function`, or `copiedFunction`.
    func unit(of function: UInt32) -> Int { Int(unitOfFunction[Int(function)]) }

    /// Data nodes that some split unit writes: main has zeros there.
    var movedData: [Int] { Array(Set(units.flatMap { $0.data + $0.dataCopies })).sorted() }
}

extension SplitPlan {
    /// Split modules are tracked as the bits of a `UInt64`.
    static let maxModules = 64

    /// Everything that stays in main: reachable from main's roots, where every node that no split export reaches
    /// counts as a root. A function only moves if nothing that stays in main can reach it.
    /// When `parents` is non-empty (sized `nodeCount`), the search tree is recorded for explanations.
    static func mainReach(
        module: borrowing WasmModule,
        graph: borrowing DependencyGraph,
        splitPoints: [SplitPoint],
        parents: inout [Int32]
    ) -> BitSet {
        var inSplitReach = BitSet()
        graph.reach(from: splitPoints.map { Int($0.exportFunction) }, into: &inSplitReach)

        let markerExports = Set(splitPoints.map(\.exportFunction))
        var roots: [Int] = []
        if let start = module.start { roots.append(Int(start)) }
        for export in module.exports where export.kind == .function && !markerExports.contains(export.index) {
            roots.append(Int(export.index))
        }
        roots += 0..<module.importedFunctionCount
        roots += module.unslottedElementFunctions.lazy.map { Int($0) }
        roots += graph.pinned.lazy.map { Int($0.function) }
        roots += graph.unattributedTargets.lazy.map { Int($0) }
        roots += graph.dataRoots
        roots += (0..<graph.nodeCount).lazy.filter { !inSplitReach.contains($0) }

        var inMain = BitSet()
        graph.reach(from: roots, into: &inMain, parents: &parents)
        return inMain
    }

    static func compute(
        module: borrowing WasmModule,
        graph: borrowing DependencyGraph,
        splitPoints: [SplitPoint],
        options: SplitOptions
    ) throws(WasmSplitError) -> SplitPlan {
        var noParents: [Int32] = []
        let inMain = mainReach(module: module, graph: graph, splitPoints: splitPoints, parents: &noParents)

        // Owners: the set of split modules (as bits) that reach each node without passing through main.
        let moduleNames = Array(Set(splitPoints.map(\.moduleName))).sorted()
        guard moduleNames.count <= maxModules else {
            throw WasmSplitError("\(moduleNames.count) split modules; at most \(maxModules) are supported")
        }
        var owners = [UInt64](repeating: 0, count: graph.nodeCount)
        for (moduleIndex, name) in moduleNames.enumerated() {
            var visited = BitSet()
            let entries = splitPoints.lazy.filter { $0.moduleName == name }.map { Int($0.exportFunction) }
            graph.reach(from: entries, into: &visited, excluding: inMain)
            for node in visited where node >= module.importedFunctionCount { owners[node] |= 1 << UInt64(moduleIndex) }
        }
        var groups: [UInt64: [UInt32]] = [:]
        for function in module.importedFunctionCount..<module.functionCount where owners[function] != 0 {
            groups[owners[function], default: []].append(UInt32(function))
        }
        // Data goes where the code that uses it goes. Aliased symbols reach each other, so they share owners.
        var dataGroups: [UInt64: [Int]] = [:]
        for node in graph.functionCount..<graph.nodeCount where owners[node] != 0 {
            dataGroups[owners[node], default: []].append(node)
        }
        func dataSize(_ nodes: [Int]) -> Int { nodes.reduce(0) { $0 + graph.dataBytes[$1 - graph.functionCount].range.count } }
        /// Writing it again when another copy is instantiated would undo what the code wrote since.
        func isWritable(_ node: Int) -> Bool {
            let segment = graph.dataBytes[node - graph.functionCount].segment
            return segment >= module.dataSegmentNames.count || !module.dataSegmentNames[segment].hasPrefix(".rodata")
        }

        func members(_ set: UInt64) -> [String] { moduleNames.indices.filter { set & (1 << UInt64($0)) != 0 }.map { moduleNames[$0] } }
        /// Chunks shared by more modules first; ties by their sorted member lists.
        func precedes(_ a: UInt64, _ b: UInt64) -> Bool {
            if a.nonzeroBitCount != b.nonzeroBitCount { return a.nonzeroBitCount > b.nonzeroBitCount }
            let difference = a ^ b
            return a & (difference & (~difference &+ 1)) != 0  // the lowest differing member is in `a`
        }

        // Place chunks, larger sharing sets first: a chunk only references main and chunks shared by more modules,
        // so those are decided before it.
        let allChunkKeys = Set(groups.keys).union(dataGroups.keys).filter { $0.nonzeroBitCount > 1 }.sorted(by: precedes)
        let movedSize = groups.values.reduce(0) { $0 + module.codeSize(of: $1) } + dataGroups.values.reduce(0) { $0 + dataSize($1) }
        let allCode = module.codeSize(of: module.definedFunctions.lazy.map { UInt32($0) })
        let mainSize = allCode + module.dataSegments.reduce(0) { $0 + $1.count } - movedSize
        let entryPoints = Set(splitPoints.map(\.exportFunction))
        var placement: [UInt64: ChunkPlacement] = [:]
        var chunks: [Chunk] = []
        for key in allChunkKeys {
            let functions = groups[key] ?? []
            let size = module.codeSize(of: functions) + dataSize(dataGroups[key] ?? [])
            var referenced = Set<UInt64>()
            for function in functions {
                let targets = graph.directReferences.successors(of: Int(function))
                for i in targets.indices where owners[Int(targets[i])] != key { referenced.insert(owners[Int(targets[i])]) }
            }
            referenced.remove(0)
            let mainBudget = options.mainShare * Double(mainSize) * Double(key.nonzeroBitCount) / Double(moduleNames.count)
            let place: ChunkPlacement =
                if Double(size) <= mainBudget, referenced.allSatisfy({ placement[$0] == .main }) { .main }
                // A split entry point has one unit the loader forwards to, so its chunk is never copied.
                else if size * (key.nonzeroBitCount - 1) <= options.copyLimit, !functions.contains(where: entryPoints.contains) {
                    .copied
                } else { .file }
            placement[key] = place
            chunks.append(Chunk(modules: members(key), size: size, placement: place))
        }
        for (key, place) in placement where place == .main {
            for function in groups.removeValue(forKey: key) ?? [] { owners[Int(function)] = 0 }
            dataGroups[key] = nil
        }
        let copiedKeys = allChunkKeys.filter { placement[$0] == .copied }
        var isCopied = BitSet()
        for key in copiedKeys {
            for function in groups[key] ?? [] { isCopied.insert(Int(function)) }
            // Writable data stays in main instead: one copy, which only the code of the chunk's modules uses.
            dataGroups[key]?.removeAll(where: isWritable)
        }

        /// Copied functions that a chunk file's functions reach through direct references (also through other copies).
        func copiesNeeded(by functions: [UInt32]) -> [UInt32] {
            var seen = BitSet()
            var queue = functions
            var head = 0
            while head < queue.count {
                let targets = graph.directReferences.successors(of: Int(queue[head]))
                head += 1
                for i in targets.indices where isCopied.contains(Int(targets[i])) && seen.insert(Int(targets[i])).inserted {
                    queue.append(targets[i])
                }
            }
            return seen.map { UInt32($0) }
        }

        // Unit layout: main, one unit per split module, then the chunk files (larger owner sets first).
        let chunkKeys = allChunkKeys.filter { placement[$0] == .file }
        var units = [Unit(kind: .main, fileStem: "main", functions: [], copies: [], data: [], dataCopies: [], dependencies: [])]
        var unitForModule: [Int: Int] = [:]
        var unitForChunk: [UInt64: Int] = [:]
        // A module gets its own unit for its own functions, or for copies of chunks it uses.
        let modulesWithUnits = moduleNames.indices.filter { m in
            groups[1 << UInt64(m)] != nil || dataGroups[1 << UInt64(m)] != nil || copiedKeys.contains { $0 & (1 << UInt64(m)) != 0 }
        }
        for (chunkIndex, key) in chunkKeys.enumerated() {
            unitForChunk[key] = 1 + modulesWithUnits.count + chunkIndex
        }
        /// Chunk files every module in `set` needs, excluding `set`'s own chunk.
        func chunkDependencies(of set: UInt64) -> [Int] {
            chunkKeys.compactMap { key in set & key == set && key != set ? unitForChunk[key] : nil }
        }

        for moduleIndex in modulesWithUnits {
            let bit: UInt64 = 1 << UInt64(moduleIndex)
            unitForModule[moduleIndex] = units.count
            units.append(
                Unit(
                    kind: .module(moduleNames[moduleIndex]),
                    fileStem: sanitize(moduleNames[moduleIndex]),
                    functions: groups[bit] ?? [],
                    // Every function of a copied chunk is used by each of its modules (possibly only through data),
                    // and whatever a copied chunk calls directly is in main, a chunk file, or another copied chunk
                    // of the same module.
                    copies: copiedKeys.filter { $0 & bit != 0 }.flatMap { groups[$0] ?? [] },
                    data: dataGroups[bit] ?? [],
                    dataCopies: copiedKeys.filter { $0 & bit != 0 }.flatMap { dataGroups[$0] ?? [] },
                    dependencies: chunkDependencies(of: bit)
                )
            )
        }
        for (chunkIndex, key) in chunkKeys.enumerated() {
            let functions = groups[key] ?? []
            units.append(
                Unit(
                    kind: .chunk(members(key)),
                    fileStem: "chunk\(chunkIndex)",
                    functions: functions,
                    copies: copiesNeeded(by: functions),
                    // Copied data it uses is written by the module units, which are instantiated before any code runs.
                    data: dataGroups[key] ?? [],
                    dataCopies: [],
                    dependencies: chunkDependencies(of: key)
                )
            )
        }

        // File systems may ignore case, and chunk stems share the module name space.
        var stems: [String: String] = [:]
        for unit in units.dropFirst() {
            let label =
                switch unit.kind {
                case .main: "main"
                case .module(let name): "module '\(name)'"
                case .chunk: "a shared chunk"
                }
            if let other = stems.updateValue(label, forKey: unit.fileStem.lowercased()) {
                throw WasmSplitError("\(other) and \(label) would both be written to '\(unit.fileStem)'; rename one of them")
            }
        }

        var unitOfFunction = [Int32](repeating: 0, count: module.functionCount)
        for (index, unit) in units.enumerated() {
            for function in unit.functions { unitOfFunction[Int(function)] = Int32(index) }
        }
        for function in isCopied { unitOfFunction[function] = Int32(copiedFunction) }

        var moduleLoadOrder: [String: [Int]] = [:]
        for (moduleIndex, name) in moduleNames.enumerated() {
            let bit: UInt64 = 1 << UInt64(moduleIndex)
            moduleLoadOrder[name] = unitForModule[moduleIndex].map { units[$0].dependencies + [$0] } ?? chunkDependencies(of: bit)
        }

        return SplitPlan(
            splitPoints: splitPoints,
            units: units,
            moduleLoadOrder: moduleLoadOrder,
            splitPointUnits: splitPoints.map { Int(unitOfFunction[Int($0.exportFunction)]) },
            chunks: chunks,
            unitOfFunction: unitOfFunction
        )
    }

    private static func sanitize(_ name: String) -> String {
        String(
            name.unicodeScalars.map { scalar -> Character in
                switch scalar {
                case "a"..."z", "A"..."Z", "0"..."9", "-", "_": Character(scalar)
                default: "_"
                }
            }
        )
    }
}
