import BitCollections

/// An output file of a split or unsplit run.
public struct OutputFile: Sendable {
    public let name: String
    public let bytes: [UInt8]
}

/// Splits a linked module at its split points (`@WasmSplit` functions and initializers).
///
/// ```swift
/// let splitter = try Splitter(wasm: bytes)
/// for file in try splitter.split(mainFileName: "App.wasm") { write(file) }
/// ```
public struct Splitter: ~Copyable {
    let module: WasmModule
    let graph: DependencyGraph
    public let plan: SplitPlan

    public init(wasm bytes: [UInt8], options: SplitOptions = SplitOptions()) throws(WasmSplitError) {
        let module = try WasmModule(bytes: bytes)
        guard module.hasRelocations else {
            throw WasmSplitError(
                "the module has no relocation info: link with `-Xlinker --emit-relocs`, and don't optimize before splitting "
                    + "(`swift package js --no-optimize`)"
            )
        }
        if let section = module.dataSegmentNames.first(where: { $0.hasPrefix("swift5_") }) {
            // The full Swift runtime discovers conformances and type metadata by scanning these sections,
            // which the reachability analysis doesn't model yet.
            throw WasmSplitError("found runtime metadata section '\(section)': only Embedded Swift is supported for now")
        }
        let splitPoints = try SplitMarker.find(in: module)
        let graph = try DependencyGraph(module: module)
        plan = try SplitPlan.compute(module: module, graph: graph, splitPoints: splitPoints, options: options)
        self.graph = graph
        self.module = module
    }

    /// Emits the patched main module (named `mainFileName`), one module per split unit, and the loader files.
    public func split(mainFileName: String) throws(WasmSplitError) -> [OutputFile] {
        let emitted = try Emitter.emit(module: module, plan: plan, graph: graph)
        let stem = Self.stem(of: mainFileName)
        let unitFiles: [String?] = plan.units.indices.map { $0 == 0 ? nil : "\(stem).\(plan.units[$0].fileStem).wasm" }

        var files = [OutputFile(name: mainFileName, bytes: emitted.main)]
        for index in plan.units.indices.dropFirst() {
            files.append(OutputFile(name: unitFiles[index]!, bytes: emitted.units[index]))
        }

        let modules = plan.moduleLoadOrder.sorted { $0.key < $1.key }
        let forwards = zip(plan.splitPoints, plan.splitPointUnits).map { point, unit in
            LoaderEmitter.Forward(moduleName: point.moduleName, hash: point.hash, unit: unit)
        }
        files += try Self.loaderFiles(
            units: unitFiles,
            modules: modules.map { ($0.key, $0.value) },
            forwards: forwards
        )
        return files
    }

    /// The module unsplit (without its linker sections) and its loader files: forwarders call main's own exports
    /// and `load` resolves immediately. For debug builds: the JavaScript is the same with and without splitting.
    public static func unsplit(wasm bytes: [UInt8], mainFileName: String) throws(WasmSplitError) -> [OutputFile] {
        let module = try WasmModule(bytes: bytes)
        let points = try SplitMarker.find(in: module)
        let names = Array(Set(points.map(\.moduleName))).sorted()
        return [OutputFile(name: mainFileName, bytes: Emitter.withoutLinkerSections(module))]
            + (try loaderFiles(
                units: [nil],
                modules: names.map { ($0, []) },
                forwards: points.map {
                    LoaderEmitter.Forward(moduleName: $0.moduleName, hash: $0.hash, unit: 0)
                }
            ))
    }

    private static func loaderFiles(
        units: [String?],
        modules: [(name: String, loadOrder: [Int])],
        forwards: [LoaderEmitter.Forward]
    ) throws(WasmSplitError) -> [OutputFile] {
        [
            OutputFile(name: LoaderEmitter.loaderFileName, bytes: try LoaderEmitter.loader()),
            OutputFile(
                name: LoaderEmitter.manifestModuleFileName,
                bytes: Array(LoaderEmitter.manifestModule(units: units, modules: modules, forwards: forwards).utf8)
            ),
            OutputFile(
                name: LoaderEmitter.typesFileName,
                bytes: Array(LoaderEmitter.typeScript(moduleNames: modules.map(\.name)).utf8)
            ),
        ]
    }

    private static func stem(of fileName: String) -> String {
        fileName.hasSuffix(".wasm") ? String(fileName.dropLast(5)) : fileName
    }

    // MARK: Diagnostics

    /// Below this much code (before wasm-opt), a split module probably didn't take what it was meant to.
    static let smallModuleThreshold = 1024

    /// Bytes of code (before wasm-opt) that loading `module` brings in: its own unit, its copies, and the shared chunk
    /// files it loads. Code that moved into a chunk still left main.
    func movedCodeSize(of module: String) -> Int {
        (plan.moduleLoadOrder[module] ?? []).reduce(0) { total, index in
            total + self.module.codeSize(of: plan.units[index].functions + plan.units[index].copies)
        }
    }

    /// Split modules that moved (almost) nothing, sorted.
    private var smallModules: [String] {
        plan.moduleLoadOrder.keys.sorted().filter { movedCodeSize(of: $0) < Self.smallModuleThreshold }
    }

    /// Split modules that probably didn't take what they were meant to.
    public func warnings() -> [String] {
        let small = smallModules
        guard !small.isEmpty else { return [] }
        let reach = mainReach()
        return small.map { name in
            if plan.moduleLoadOrder[name]!.isEmpty, let point = plan.splitPoints.first(where: { $0.moduleName == name }) {
                return "module '\(name)' stays entirely in main: its split point \(whyInMain(point.exportFunction, reach))"
            }
            return "module '\(name)' moves only \(movedCodeSize(of: name)) bytes of code: main probably still uses what it "
                + "returns (a concrete type, or a class whose vtable is in main). Erase it, or see why with --explain <function>"
        }
    }

    /// Human-readable summary: where code went and why things were kept in main.
    public func report() -> String {
        func codeSize(_ functions: some Sequence<UInt32>) -> Int { module.codeSize(of: functions) }
        let allDefined = module.definedFunctions.lazy.map { UInt32($0) }
        let totalCode = codeSize(allDefined)
        let copied = Set(plan.units.flatMap(\.copies))
        let movedCode = plan.units.dropFirst().reduce(0) { $0 + codeSize($1.functions) } + codeSize(copied)

        let totalData = module.dataSegments.reduce(0) { $0 + $1.count }
        let movedData = plan.movedData.reduce(0) { $0 + graph.dataBytes[$1 - graph.functionCount].range.count }
        var lines = [
            "code: \(totalCode) bytes total, \(movedCode) bytes moved out of main (\(percent(movedCode, totalCode)))",
            "data: \(totalData) bytes total, \(movedData) bytes moved out of main (\(percent(movedData, totalData)))",
        ]
        for chunk in plan.chunks {
            let place =
                switch chunk.placement {
                case .main: "moved into main"
                case .copied: "copied into each user"
                case .file: "own file"
                }
            lines.append("  shared by \(chunk.modules.joined(separator: ", ")): \(chunk.size) bytes, \(place)")
        }
        for (index, unit) in plan.units.enumerated().dropFirst() {
            let label =
                switch unit.kind {
                case .main: "main"
                case .module(let name): "module \(name)"
                case .chunk(let names): "chunk shared by \(names.joined(separator: ", "))"
                }
            let deps = unit.dependencies.isEmpty ? "" : " (after units \(unit.dependencies.map(String.init).joined(separator: ", ")))"
            let copies = unit.copies.isEmpty ? "" : " + \(unit.copies.count) copied (\(codeSize(unit.copies)) bytes)"
            lines.append(
                "  [\(index)] \(unit.fileStem): \(label), \(unit.functions.count) functions, \(codeSize(unit.functions)) bytes\(copies)\(deps)"
            )
        }
        lines += warnings().map { "  warning: " + $0 }
        // Split points that stayed in main, unless the warnings already covered their whole module.
        let warned = Set(smallModules)
        let stayedInMain = zip(plan.splitPoints, plan.splitPointUnits).filter { $0.1 == 0 && !warned.contains($0.0.moduleName) }.map(\.0)
        if !stayedInMain.isEmpty {
            let reach = mainReach()
            for point in stayedInMain {
                lines.append("  note: split point in '\(point.moduleName)' \(whyInMain(point.exportFunction, reach))")
            }
        }
        var seen = Set<UInt32>()
        let pinned = graph.pinned.filter { seen.insert($0.function).inserted }
        if !pinned.isEmpty {
            lines.append("  \(pinned.count) function(s) pinned to main (cannot be moved):")
            for (function, reason) in pinned.prefix(10) {
                lines.append("    \(module.functionName(function)): \(reason)")
            }
            if pinned.count > 10 { lines.append("    … and \(pinned.count - 10) more") }
        }
        return lines.joined(separator: "\n")
    }

    /// Explains where the function named `name` ended up, and for main, the chain of references that keeps it there.
    public func explain(function name: String) -> String? {
        guard let function = module.function(named: name) ?? module.function(containing: name) else { return nil }
        let unit = plan.unit(of: function)
        if unit == SplitPlan.copiedFunction {
            let units = plan.units.filter { $0.copies.contains(function) }.map(\.fileStem)
            return "\(module.functionName(function)) is copied into \(units.joined(separator: ", "))"
        }
        if unit != 0 { return "\(module.functionName(function)) moved to \(plan.units[unit].fileStem)" }
        return "\(module.functionName(function)) \(whyInMain(function, mainReach()))"
    }

    /// What stays in main by reachability, and its search tree; only computed for explanations.
    private func mainReach() -> (inMain: BitSet, parents: [Int32]) {
        var parents = [Int32](repeating: -1, count: graph.nodeCount)
        let inMain = SplitPlan.mainReach(module: module, graph: graph, splitPoints: plan.splitPoints, parents: &parents)
        return (inMain, parents)
    }

    /// Either the chain of references from a main root, or that it was shared code moved into main.
    private func whyInMain(_ function: UInt32, _ reach: (inMain: BitSet, parents: [Int32])) -> String {
        guard reach.inMain.contains(Int(function)) else {
            return "moved into main: shared by several split modules and small enough for --main-share"
        }
        var chain: [String] = []
        var node = Int(function)
        var steps = 0
        while node >= 0, steps < 64 {
            chain.append(nodeName(node))
            node = Int(reach.parents[node])
            steps += 1
        }
        return "stays in main: " + chain.joined(separator: " <- ") + (node >= 0 ? " <- …" : " (root)")
    }

    private func nodeName(_ node: Int) -> String {
        graph.isFunction(node)
            ? module.functionName(UInt32(node))
            : "data " + (module.symbolName(graph.dataSymbols[node - graph.functionCount]) ?? "?")
    }

    private func percent(_ part: Int, _ whole: Int) -> String {
        whole == 0 ? "0%" : "\((part * 1000 / whole + 5) / 10)%"
    }
}
