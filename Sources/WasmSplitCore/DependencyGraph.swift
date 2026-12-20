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

/// Intervals (e.g. data symbols) sorted by start, for "which ones contain x" queries.
private struct IntervalIndex {
    struct Interval {
        var start: Int
        var end: Int
        var node: Int
    }
    let intervals: [Interval]
    /// The largest end among `intervals[...i]`.
    let prefixMaxEnd: [Int]

    init(_ intervals: [Interval]) {
        self.intervals = intervals.sorted { $0.start < $1.start }
        var prefixMaxEnd: [Int] = []
        prefixMaxEnd.reserveCapacity(intervals.count)
        for interval in self.intervals { prefixMaxEnd.append(max(prefixMaxEnd.last ?? Int.min, interval.end)) }
        self.prefixMaxEnd = prefixMaxEnd
    }

    func forEach(containing x: Int, _ body: (Int) -> Void) {
        var i = intervals.partitioningIndex { $0.start > x } - 1
        while i >= 0, prefixMaxEnd[i] > x {
            if intervals[i].end > x { body(intervals[i].node) }
            i -= 1
        }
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
    /// For each data node, its bytes in the module and the data segment they are in.
    let dataBytes: [(range: Range<Int>, segment: Int)]
    /// Data nodes that stay in main whatever reaches them:
    /// - in a segment without a fixed address (passive, or not at a constant offset);
    /// - in a segment other than `.rodata`, `.data` and `.bss`: code walks a custom section through its
    ///   `__start_`/`__stop_` symbols, which no relocation ties to the entries;
    /// - containing the address an exported global starts with: the host may read it at any time.
    let dataRoots: [Int]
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
        var dataBytes: [(range: Range<Int>, segment: Int)] = []
        var dataRoots: [Int] = []
        var fileRanges: [IntervalIndex.Interval] = []
        var addressRanges: [IntervalIndex.Interval] = []
        /// Address of each data node in a segment with a fixed address.
        var dataAddresses: [Int?] = []
        func isStandardSegment(_ segment: Int) -> Bool {
            guard segment < module.dataSegmentNames.count else { return false }
            let name = module.dataSegmentNames[segment]
            return [".rodata", ".data", ".bss"].contains { name == $0 || name.hasPrefix($0 + ".") }
        }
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
                let segment = Int(symbol.dataSegment)
                let start = module.dataSegments[segment].lowerBound + Int(symbol.dataOffset)
                let end = start + Int(symbol.dataSize)
                guard end <= module.dataSegments[segment].upperBound else {
                    throw WasmSplitError("data symbol \(module.symbolName(i) ?? "?") extends past its segment")
                }
                fileRanges.append(.init(start: start, end: end, node: node))
                dataBytes.append((start..<end, segment))
                let address = module.dataSegmentAddresses[segment].map { Int($0) + Int(symbol.dataOffset) }
                dataAddresses.append(address)
                if let address { addressRanges.append(.init(start: address, end: address + Int(symbol.dataSize), node: node)) }
                if address == nil || !isStandardSegment(segment) { dataRoots.append(node) }
            default:
                break
            }
        }
        let nodeCount = functionCount + dataSymbols.count
        let files = IntervalIndex(fileRanges)
        let addresses = IntervalIndex(addressRanges)

        // The host can read what an exported global points to.
        for export in module.exports where export.kind == .global {
            guard let value = module.globalInitialValues[Int(export.index)] else { continue }
            addresses.forEach(containing: Int(UInt32(bitPattern: value))) { dataRoots.append($0) }
        }

        /// Data symbols that `symbol + addend` lands in when it leaves the symbol itself: code may use it to reach
        /// another symbol's bytes (or an index bias may only look that way).
        func landings(of reloc: Relocation, target: Int32) -> [Int] {
            guard reloc.type.isMemoryAddress, target >= functionCount,
                let address = dataAddresses[Int(target) - functionCount]
            else { return [] }
            let size = dataBytes[Int(target) - functionCount].range.count
            guard reloc.addend < 0 || reloc.addend >= Int64(size) else { return [] }
            var found: [Int] = []
            addresses.forEach(containing: address + Int(reloc.addend)) { found.append($0) }
            return found
        }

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
                for node in landings(of: reloc, target: symbolNode[Int(reloc.index)]) { addEdge(function, Int32(node)) }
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
        let dataRanges = files.intervals
        let prefixMaxEnd = files.prefixMaxEnd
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
            let all = [Int(target)] + landings(of: reloc, target: target)
            var attributed = false
            files.forEach(containing: reloc.offset) { source in
                for node in all { addEdge(source, Int32(node)) }
                attributed = true
            }
            if !attributed { unattributed += all.map { UInt32($0) } }
        }

        self.functionCount = functionCount
        self.nodeCount = nodeCount
        self.dataSymbols = dataSymbols
        self.dataBytes = dataBytes
        self.dataRoots = dataRoots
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
