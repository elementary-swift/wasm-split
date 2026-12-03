import BitCollections
import DequeModule

/// Edges in compressed sparse row form: the successors of node `i` are `targets[offsets[i]..<offsets[i + 1]]`.
struct AdjacencyList {
    private let offsets: [Int]
    private let targets: [UInt32]

    init(nodeCount: Int, sources: [UInt32], targets edgeTargets: [UInt32]) {
        var offsets = [Int](repeating: 0, count: nodeCount + 1)
        for s in sources { offsets[Int(s) + 1] += 1 }
        for i in 0..<nodeCount { offsets[i + 1] += offsets[i] }
        var cursor = offsets
        var targets = [UInt32](repeating: 0, count: edgeTargets.count)
        for (s, t) in zip(sources, edgeTargets) {
            targets[cursor[Int(s)]] = t
            cursor[Int(s)] += 1
        }
        self.offsets = offsets
        self.targets = targets
    }

    @_lifetime(borrow self)
    func successors(of node: Int) -> Span<UInt32> {
        targets.span.extracting(offsets[node]..<offsets[node + 1])
    }
}

/// Dependency graph over functions and data symbols.
///
/// Node ids: `0..<functionCount` are functions; data symbols follow.
struct DependencyGraph: ~Copyable {
    let functionCount: Int
    let nodeCount: Int
    /// For each data node, its symbol index (for diagnostics).
    let dataSymbols: [Int]
    /// Every dependency: code and data relocations, plus direct references found without one.
    let edges: AdjacencyList
    /// Direct references only (`call`, `return_call`, `ref.func`): each must resolve to a body in the same unit
    /// or to an import. Function nodes only.
    let directReferences: AdjacencyList

    /// Functions used by some `ref.func`.
    let refFuncTargets: BitSet
    /// Function nodes whose bodies cannot be moved, with the reason.
    let pinned: [(function: UInt32, reason: String)]
    /// Nodes referenced from data we could not attribute to any data symbol (kept in main).
    let unattributedTargets: [UInt32]

    @_lifetime(borrow self)
    func successors(of node: Int) -> Span<UInt32> { edges.successors(of: node) }

    func isFunction(_ node: Int) -> Bool { node < functionCount }

    init(module: borrowing WasmModule) throws(WasmSplitError) {
        let functionCount = module.functionCount

        // Map symbols to nodes.
        var symbolNode = [Int32](repeating: -1, count: module.symbols.count)
        var dataSymbols: [Int] = []
        struct DataRange { var start: Int; var end: Int; var node: Int }
        var dataRanges: [DataRange] = []
        for (i, symbol) in module.symbols.enumerated() {
            switch symbol.kind {
            case .function:
                symbolNode[i] = Int32(symbol.index)
            case .data where !symbol.isUndefined && !symbol.isAbsolute && symbol.dataSize > 0:
                guard Int(symbol.dataSegment) < module.dataSegments.count else {
                    throw WasmSplitError("data symbol \(module.symbolName(i) ?? "?") references missing segment \(symbol.dataSegment)")
                }
                let node = functionCount + dataSymbols.count
                symbolNode[i] = Int32(node)
                dataSymbols.append(i)
                let start = module.dataSegments[Int(symbol.dataSegment)].lowerBound + Int(symbol.dataOffset)
                dataRanges.append(DataRange(start: start, end: start + Int(symbol.dataSize), node: node))
            default:
                break
            }
        }
        let nodeCount = functionCount + dataSymbols.count

        var sources: [UInt32] = []
        var targets: [UInt32] = []
        func addEdge(_ from: Int, _ to: Int32) {
            guard to >= 0 else { return }
            sources.append(UInt32(from))
            targets.append(UInt32(to))
        }
        var directSources: [UInt32] = []
        var directTargets: [UInt32] = []

        // Function bodies: relocations, plus the instructions for references the linker wrote without one.
        var pinned: [(UInt32, String)] = []
        var refFuncTargets = BitSet()
        for (ordinal, code) in module.codes.enumerated() {
            let function = module.importedFunctionCount + ordinal
            var relocatedFields: [Int] = []  // sorted, like the relocations
            for reloc in module.codeRelocations(in: code.expression.indices) {
                switch reloc.type {
                case .typeIndexLEB, .tableNumberLEB:
                    continue
                // GLOBAL_INDEX_* with a data or function symbol is a GOT access (`GOT.data.internal.*`,
                // `GOT.func.internal.*`): a real dependency. Plain global symbols have no node and add no edge.
                case .tagIndexLEB, .functionOffsetI32, .functionOffsetI64, .sectionOffsetI32:
                    pinned.append((UInt32(function), "uses relocation \(reloc.type)"))
                    continue
                default:
                    break
                }
                guard Int(reloc.index) < symbolNode.count else { throw WasmSplitError("relocation symbol \(reloc.index) out of range") }
                addEdge(function, symbolNode[Int(reloc.index)])
                if reloc.type.isFunctionIndex {
                    relocatedFields.append(reloc.offset)
                    directSources.append(UInt32(function))
                    directTargets.append(module.symbols[Int(reloc.index)].index)
                }
            }
            let scan = try BodyScan(code)
            for target in scan.refFuncTargets { refFuncTargets.insert(Int(target)) }
            var next = 0
            for ref in scan.functionReferences {
                while next < relocatedFields.count, relocatedFields[next] < ref.fieldOffset { next += 1 }
                if next < relocatedFields.count, relocatedFields[next] == ref.fieldOffset { continue }
                addEdge(function, Int32(ref.function))
                pinned.append((UInt32(function), "references \(module.functionName(ref.function)) without a relocation"))
            }
            if scan.usesDataSegments { pinned.append((UInt32(function), "uses memory.init/data.drop")) }
            if scan.usesElementSegments { pinned.append((UInt32(function), "uses table.init/elem.drop")) }
            if scan.usesTags { pinned.append((UInt32(function), "uses exception tags")) }
        }

        // Data: attribute each relocation to every data symbol containing it (aliases share ranges).
        dataRanges.sort { $0.start < $1.start }
        var prefixMaxEnd: [Int] = []
        prefixMaxEnd.reserveCapacity(dataRanges.count)
        for range in dataRanges { prefixMaxEnd.append(max(prefixMaxEnd.last ?? 0, range.end)) }
        // Overlapping data symbols are the same memory (e.g. class metadata `…Mf` and its address point
        // `…N`): link each cluster both ways, so reaching one alias reaches all and none is an orphan root.
        var clusterStart = 0
        for i in dataRanges.indices.dropFirst() {
            if dataRanges[i].start < prefixMaxEnd[i - 1] {
                addEdge(dataRanges[clusterStart].node, Int32(dataRanges[i].node))
                addEdge(dataRanges[i].node, Int32(dataRanges[clusterStart].node))
            } else {
                clusterStart = i
            }
        }
        var unattributed: [UInt32] = []
        for reloc in module.dataRelocations {
            guard Int(reloc.index) < symbolNode.count else { throw WasmSplitError("relocation symbol \(reloc.index) out of range") }
            let target = symbolNode[Int(reloc.index)]
            guard target >= 0 else { continue }
            var i = dataRanges.partitioningIndex { $0.start > reloc.offset } - 1
            var attributed = false
            while i >= 0, prefixMaxEnd[i] > reloc.offset {
                if dataRanges[i].end > reloc.offset {
                    addEdge(dataRanges[i].node, target)
                    attributed = true
                }
                i -= 1
            }
            if !attributed { unattributed.append(UInt32(target)) }
        }

        self.functionCount = functionCount
        self.nodeCount = nodeCount
        self.dataSymbols = dataSymbols
        self.edges = AdjacencyList(nodeCount: nodeCount, sources: sources, targets: targets)
        self.directReferences = AdjacencyList(nodeCount: functionCount, sources: directSources, targets: directTargets)
        self.refFuncTargets = refFuncTargets
        self.pinned = pinned
        self.unattributedTargets = unattributed
    }

    /// Breadth-first reachability from `roots`, never entering nodes in `excluded`.
    /// When `parents` is non-empty (sized `nodeCount`), the search tree is recorded into it for explanations.
    func reach(
        from roots: some Sequence<Int>,
        into visited: inout BitSet,
        excluding excluded: BitSet = BitSet(),
        parents: inout [Int32]
    ) {
        let recordParents = !parents.isEmpty
        var queue = Deque<Int>()
        for root in roots where !excluded.contains(root) && visited.insert(root).inserted {
            queue.append(root)
        }
        while let node = queue.popFirst() {
            let next = successors(of: node)
            for i in next.indices {
                let target = Int(next[i])
                if excluded.contains(target) || !visited.insert(target).inserted { continue }
                if recordParents { parents[target] = Int32(node) }
                queue.append(target)
            }
        }
    }

    /// Like `reach(from:into:excluding:parents:)`, without recording the search tree.
    func reach(from roots: some Sequence<Int>, into visited: inout BitSet, excluding excluded: BitSet = BitSet()) {
        var noParents: [Int32] = []
        reach(from: roots, into: &visited, excluding: excluded, parents: &noParents)
    }
}
