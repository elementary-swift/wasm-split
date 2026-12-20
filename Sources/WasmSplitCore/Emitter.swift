// Emits the patched main module and one module per split unit.
//
// "Stable-index" scheme: main keeps every function index, table slot, global, data segment and
// address. Moved bodies become `unreachable` and moved data becomes zeros, and main gains exports
// for everything the split units need. Split units import memory, table and all globals (same
// order => same indices), only need their direct function references renumbered, and write
// their data back to its original addresses when instantiated.

import WasmParser

/// Names shared between the emitted wasm and the generated loader.
enum ExportNames {
    /// Import module used by split units.
    static let importModule = "__ws"
    /// Prefix for exports that split units import (`__ws_` + import field name).
    static let exportPrefix = "__ws_"
    static let table = "table"
    static let memory = "memory"
    static func global(_ i: Int) -> String { "g\(i)" }
    static func function(_ f: UInt32) -> String { "f\(f)" }
}

struct EmittedUnits {
    var main: [UInt8]
    /// Indexed like `SplitPlan.units`; entry 0 is unused (main).
    var units: [[UInt8]]
}

enum Emitter {
    /// What a split unit defines and imports.
    private struct UnitLayout {
        /// The unit's own functions plus its copies (sorted).
        var defined: [UInt32] = []
        /// Foreign functions it imports (sorted).
        var imported: [UInt32] = []
        /// Functions it must export for other units.
        var exported = Set<UInt32>()
    }

    static func emit(module: borrowing WasmModule, plan: SplitPlan, graph: borrowing DependencyGraph) throws(WasmSplitError) -> EmittedUnits
    {
        guard module.tables.count <= 1 else { throw WasmSplitError("modules with more than one table are not supported") }
        guard module.memories.count == 1 else { throw WasmSplitError("expected exactly one memory, found \(module.memories.count)") }
        guard !module.memories[0].shared else {
            throw WasmSplitError("shared memory (threads) is not supported yet: split modules would need to be instantiated per thread")
        }
        if let table = module.tables.first, table.elementType != .funcRef || table.limits.isMemory64 {
            throw WasmSplitError("the function table must be a 32-bit funcref table")
        }
        guard module.section(withID: SectionID.export) != nil else {
            throw WasmSplitError("the module has no export section to add main's exports for split units to")
        }

        var layouts = plan.units.map { UnitLayout(defined: ($0.functions + $0.copies).sorted()) }
        for unitIndex in plan.units.indices.dropFirst() {
            let defined = Set(layouts[unitIndex].defined)
            var needed = Set<UInt32>()
            for function in layouts[unitIndex].defined {
                let targets = graph.directReferences.successors(of: Int(function))
                for i in targets.indices {
                    let target = targets[i]
                    guard !defined.contains(target) else { continue }
                    let provider = plan.unit(of: target)
                    guard provider != SplitPlan.copiedFunction else {
                        throw WasmSplitError(
                            "internal error: \(plan.units[unitIndex].fileStem) calls a copy of \(module.functionName(target)) it doesn't have"
                        )
                    }
                    needed.insert(target)
                    layouts[provider].exported.insert(target)
                }
            }
            layouts[unitIndex].imported = needed.sorted()
        }

        var units: [[UInt8]] = [[]]
        for unitIndex in plan.units.indices.dropFirst() {
            units.append(try emitUnit(unitIndex, layouts[unitIndex], module: module, plan: plan, graph: graph))
        }
        let movedData = plan.movedData.map { graph.dataBytes[$0 - graph.functionCount].range }
        return EmittedUnits(
            main: try emitMain(module: module, plan: plan, exported: layouts[0].exported, movedData: movedData),
            units: units
        )
    }

    // MARK: Main

    /// Custom sections that describe the module for the linker; stale once the module is split or optimized.
    static func isLinkerSection(_ name: String) -> Bool {
        name == "linking" || name.hasPrefix("reloc.")
    }

    /// `module` unchanged except for its linker sections. Debug info is kept: unlike in a split main (see
    /// `emitMain`), every body is still where the DWARF says.
    static func withoutLinkerSections(_ module: borrowing WasmModule) -> [UInt8] {
        let bytes = module.bytes
        var out = ByteWriter(capacity: bytes.count)
        out.append(bytes, range: 0..<8)
        for section in module.sections where section.id != SectionID.custom || !isLinkerSection(section.customName ?? "") {
            out.append(bytes, range: section.whole)
        }
        return out.finish()
    }

    private static func emitMain(
        module: borrowing WasmModule,
        plan: SplitPlan,
        exported: Set<UInt32>,
        movedData: [Range<Int>]
    ) throws(WasmSplitError) -> [UInt8] {
        let bytes = module.bytes
        var out = ByteWriter(capacity: bytes.count)
        out.append(bytes, range: 0..<8)

        let movedMarkerExports = Set(zip(plan.splitPoints, plan.splitPointUnits).compactMap { $1 != 0 ? $0.exportName : nil })
        let unreachableBody: [UInt8] = [0x03, 0x00, 0x00, 0x0B]

        for section in module.sections {
            switch section.id {
            case SectionID.custom:
                let name = section.customName ?? ""
                // Debug info describes the bodies that moved out of main; it would point at `unreachable` stubs.
                let dropped =
                    isLinkerSection(name) || name.hasPrefix(".debug")
                    || name == "sourceMappingURL" || name == "external_debug_info"
                if !dropped { out.append(bytes, range: section.whole) }

            case SectionID.export:
                var kept = module.exports.filter { !movedMarkerExports.contains($0.name) }
                let existing = Set(kept.map(\.name))
                func add(_ name: String, _ kind: ExternalKind, _ index: UInt32) throws(WasmSplitError) {
                    let full = ExportNames.exportPrefix + name
                    guard !existing.contains(full) else { throw WasmSplitError("export name \(full) already exists") }
                    kept.append(Export(name: full, kind: kind, index: index))
                }
                if !module.tables.isEmpty { try add(ExportNames.table, .table, 0) }
                try add(ExportNames.memory, .memory, 0)
                for i in module.globals.indices { try add(ExportNames.global(i), .global, UInt32(i)) }
                for function in exported.sorted() { try add(ExportNames.function(function), .function, function) }
                out.section(SectionID.export) { w in
                    w.u32(UInt32(kept.count))
                    for export in kept {
                        w.name(export.name)
                        w.byte(export.kind.rawValue)
                        w.u32(export.index)
                    }
                }

            case SectionID.code:
                out.section(SectionID.code) { w in
                    w.u32(UInt32(module.codes.count))
                    for function in module.definedFunctions.lazy.map({ UInt32($0) }) {
                        if plan.unit(of: function) == 0 {
                            w.append(bytes, range: module.body(of: function))
                        } else {
                            w.append(unreachableBody)
                        }
                    }
                }

            case SectionID.data:
                // Zeros, so wasm-opt's memory packing drops them. The segments and their addresses stay.
                let base = out.count - section.whole.lowerBound
                out.append(bytes, range: section.whole)
                for range in movedData { out.zero((range.lowerBound + base)..<(range.upperBound + base)) }

            default:
                out.append(bytes, range: section.whole)
            }
        }
        return out.finish()
    }

    // MARK: Split units

    private static func emitUnit(
        _ unitIndex: Int,
        _ layout: UnitLayout,
        module: borrowing WasmModule,
        plan: SplitPlan,
        graph: borrowing DependencyGraph
    ) throws(WasmSplitError) -> [UInt8] {
        let bytes = module.bytes
        let unit = plan.units[unitIndex]
        let imported = layout.imported
        let defined = layout.defined
        let local = imported + defined  // original function index of each local index

        // Local index space: imported functions first, then the unit's own functions.
        let none = UInt32.max
        var localIndex = [UInt32](repeating: none, count: module.functionCount)
        for (i, f) in imported.enumerated() { localIndex[Int(f)] = UInt32(i) }
        for (i, f) in defined.enumerated() { localIndex[Int(f)] = UInt32(imported.count + i) }

        var out = ByteWriter()
        out.append(bytes, range: 0..<8)

        if let typeSection = module.section(withID: SectionID.type) {
            out.append(bytes, range: typeSection.whole)
        }

        try out.section(SectionID.import) { w throws(WasmSplitError) in
            let tableCount = module.tables.isEmpty ? 0 : 1
            w.u32(UInt32(imported.count + tableCount + 1 + module.globals.count))
            for function in imported {
                w.name(ExportNames.importModule)
                w.name(ExportNames.function(function))
                w.byte(ExternalKind.function.rawValue)
                w.u32(module.functionTypes[Int(function)])
            }
            if let table = module.tables.first {
                w.name(ExportNames.importModule)
                w.name(ExportNames.table)
                w.byte(ExternalKind.table.rawValue)
                w.byte(0x70)
                w.byte(0x00)  // no maximum: compatible with whatever main declared
                w.u64(table.limits.min)
            }
            w.name(ExportNames.importModule)
            w.name(ExportNames.memory)
            w.byte(ExternalKind.memory.rawValue)
            w.limits(module.memories[0])
            for (i, global) in module.globals.enumerated() {
                w.name(ExportNames.importModule)
                w.name(ExportNames.global(i))
                w.byte(ExternalKind.global.rawValue)
                try w.globalType(global)
            }
        }

        out.section(SectionID.function) { w in
            w.u32(UInt32(defined.count))
            for function in defined { w.u32(module.functionTypes[Int(function)]) }
        }

        // Exports: split entry points defined here, plus functions other units import from us.
        var exports: [(String, UInt32)] = []
        for (point, pointUnit) in zip(plan.splitPoints, plan.splitPointUnits) where pointUnit == unitIndex {
            exports.append((point.exportName, localIndex[Int(point.exportFunction)]))
        }
        for function in layout.exported.sorted() {
            exports.append((ExportNames.exportPrefix + ExportNames.function(function), localIndex[Int(function)]))
        }
        if !exports.isEmpty {
            out.section(SectionID.export) { w in
                w.u32(UInt32(exports.count))
                for (name, index) in exports {
                    w.name(name)
                    w.byte(ExternalKind.function.rawValue)
                    w.u32(index)
                }
            }
        }

        // Element segments: moved functions go back into their original table slots (each copy of a function
        // writes the same slot; any of them will do). `ref.func` targets need a declarative segment; declaring
        // one the unit doesn't use is harmless.
        let ownSlots = module.tableSlots
            .compactMap { slot in
                let index = localIndex[Int(slot.function)]
                return index != none && index >= imported.count ? (slot: slot.slot, local: index) : nil
            }
            .sorted { $0.slot < $1.slot }
        var runs: [(start: UInt32, functions: [UInt32])] = []
        for entry in ownSlots {
            if let last = runs.last, last.start + UInt32(last.functions.count) == entry.slot {
                runs[runs.count - 1].functions.append(entry.local)
            } else {
                runs.append((entry.slot, [entry.local]))
            }
        }
        let refFuncTargets = local.indices.filter { graph.refFuncTargets.contains(Int(local[$0])) }
        if !runs.isEmpty || !refFuncTargets.isEmpty {
            out.section(SectionID.element) { w in
                w.u32(UInt32(runs.count + (refFuncTargets.isEmpty ? 0 : 1)))
                for run in runs {
                    w.u32(0)  // active, table 0, funcref
                    w.byte(0x41)
                    w.s32(Int32(bitPattern: run.start))
                    w.byte(0x0B)
                    w.u32(UInt32(run.functions.count))
                    for f in run.functions { w.u32(f) }
                }
                if !refFuncTargets.isEmpty {
                    w.u32(3)  // declarative
                    w.byte(0x00)
                    w.u32(UInt32(refFuncTargets.count))
                    for local in refFuncTargets { w.u32(UInt32(local)) }
                }
            }
        }

        // Code, with direct function references renumbered in place.
        try out.section(SectionID.code) { w throws(WasmSplitError) in
            w.u32(UInt32(defined.count))
            for function in defined {
                let body = module.body(of: function)
                let base = w.count - body.lowerBound
                w.append(bytes, range: body)
                for reloc in module.codeRelocations(in: module.instructions(of: function)) {
                    switch reloc.type {
                    case .functionIndexLEB, .functionIndexI32:
                        let target = module.symbols[Int(reloc.index)].index
                        let index = localIndex[Int(target)]
                        guard index != none else {
                            throw WasmSplitError(
                                "internal error: no local index for \(module.functionName(target)) in unit \(unit.fileStem)"
                            )
                        }
                        if reloc.type == .functionIndexLEB {
                            try w.patchPadded5(at: base + reloc.offset, value: index)
                        } else {
                            try w.patchUInt32LE(at: base + reloc.offset, value: index)
                        }
                    // Index spaces, the table layout and data are identical in split units.
                    case .typeIndexLEB, .globalIndexLEB, .globalIndexI32, .tableNumberLEB,
                        .tableIndexSLEB, .tableIndexI32, .tableIndexRelSLEB, .tableIndexSLEB64, .tableIndexI64, .tableIndexRelSLEB64,
                        .memoryAddrLEB, .memoryAddrSLEB, .memoryAddrI32, .memoryAddrRelSLEB, .memoryAddrLEB64, .memoryAddrSLEB64,
                        .memoryAddrI64, .memoryAddrRelSLEB64, .memoryAddrTLSSLEB, .memoryAddrLocRelI32, .memoryAddrTLSSLEB64:
                        break
                    case .functionOffsetI32, .functionOffsetI64, .sectionOffsetI32, .tagIndexLEB:
                        throw WasmSplitError("unsupported relocation \(reloc.type) in moved function \(module.functionName(function))")
                    }
                }
            }
        }

        // Data, at its original addresses. Zero runs are left out: main has zeros there, and nothing else wrote
        // there before this unit (only its code knows the addresses).
        let segments = dataSegments(of: unit.data + unit.dataCopies, module: module, graph: graph)
        if !segments.isEmpty {
            out.section(SectionID.data) { w in
                w.u32(UInt32(segments.count))
                for segment in segments {
                    w.u32(0)  // active, memory 0
                    w.byte(0x41)
                    w.s32(Int32(bitPattern: segment.address))
                    w.byte(0x0B)
                    w.u32(UInt32(segment.bytes.count))
                    w.append(bytes, range: segment.bytes)
                }
            }
        }

        // Function names, for stack traces and profiling.
        out.section(SectionID.custom) { w in
            w.name("name")
            w.byte(1)
            w.sized { names in
                names.u32(UInt32(local.count))
                for (i, function) in local.enumerated() {
                    names.u32(UInt32(i))
                    names.name(module.functionName(function))
                }
            }
        }
        for section in module.sections where section.customName == "target_features" {
            out.append(bytes, range: section.whole)
        }
        return out.finish()
    }

    /// Splitting at a zero run shorter than this costs more in segment headers than it saves.
    static let minZeroRun = 16

    /// Active segments for `nodes`' bytes: overlapping and adjacent symbols merged, split at zero runs.
    static func dataSegments(
        of nodes: [Int],
        module: borrowing WasmModule,
        graph: borrowing DependencyGraph
    ) -> [(address: UInt32, bytes: Range<Int>)] {
        let ranges = nodes.map { graph.dataBytes[$0 - graph.functionCount] }.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var merged: [(range: Range<Int>, segment: Int)] = []
        for entry in ranges {
            // Ranges of different segments never touch: each segment's contents follow its own header.
            if let last = merged.last, entry.range.lowerBound <= last.range.upperBound {
                merged[merged.count - 1].range = last.range.lowerBound..<max(last.range.upperBound, entry.range.upperBound)
            } else {
                merged.append(entry)
            }
        }
        let bytes = module.bytes
        var segments: [(address: UInt32, bytes: Range<Int>)] = []
        for (range, segment) in merged {
            let base = module.dataSegmentAddresses[segment]!
            let segmentStart = module.dataSegments[segment].lowerBound
            var i = range.lowerBound
            while i < range.upperBound {
                while i < range.upperBound, bytes[i] == 0 { i += 1 }
                guard i < range.upperBound else { break }
                let start = i
                var end = i  // after the last nonzero byte so far
                while i < range.upperBound, i - end < minZeroRun {
                    if bytes[i] != 0 { end = i + 1 }
                    i += 1
                }
                segments.append((base + UInt32(start - segmentStart), start..<end))
                i = end
            }
        }
        return segments
    }
}
