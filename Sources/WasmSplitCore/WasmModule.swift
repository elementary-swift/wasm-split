// Parsed, read-only view of a linked wasm module produced with `--emit-relocs`.
//
// WasmKit's parser decodes the standard sections. The linker's custom sections (`linking`, `reloc.*`) and the
// name section are read here. Function bodies and sections are kept as byte ranges into `bytes`, so the emitters
// copy them verbatim and relocation offsets stay valid.

import WasmParser

enum SectionID {
    static let custom: UInt8 = 0
    static let type: UInt8 = 1
    static let `import`: UInt8 = 2
    static let function: UInt8 = 3
    static let export: UInt8 = 7
    static let element: UInt8 = 9
    static let code: UInt8 = 10
    static let data: UInt8 = 11
}

enum ExternalKind: UInt8 {
    case function = 0
    case table = 1
    case memory = 2
    case global = 3
    case tag = 4
}

struct Section {
    var id: UInt8
    /// The whole section including its id byte and size, for verbatim copies.
    var whole: Range<Int>
    /// The section's contents, after its id and size (relocation offsets are relative to this).
    var contents: Range<Int>
    var customName: String?
}

struct Import {
    var module: String
    var name: String
    var kind: ExternalKind
    /// Index within the import's own index space (function, table, memory, global, tag).
    var index: UInt32
}

struct Export {
    var name: String
    var kind: ExternalKind
    var index: UInt32
}

enum SymbolKind: UInt8 {
    case function = 0
    case data = 1
    case global = 2
    case section = 3
    case tag = 4
    case table = 5
}

struct Symbol {
    static let flagUndefined: UInt32 = 0x10
    static let flagExplicitName: UInt32 = 0x40
    static let flagAbsolute: UInt32 = 0x200

    var kind: SymbolKind
    var flags: UInt32
    /// Bytes of the symbol's name in the module, if it has one (decoded on demand).
    var name: Range<Int>?
    /// Function, global, table, tag or section index.
    var index: UInt32
    /// For defined data symbols: (segment, offset, size).
    var dataSegment: UInt32 = 0
    var dataOffset: UInt64 = 0
    var dataSize: UInt64 = 0

    var isUndefined: Bool { flags & Symbol.flagUndefined != 0 }
    var isAbsolute: Bool { flags & Symbol.flagAbsolute != 0 }
}

enum RelocationType: UInt8 {
    case functionIndexLEB = 0
    case tableIndexSLEB = 1
    case tableIndexI32 = 2
    case memoryAddrLEB = 3
    case memoryAddrSLEB = 4
    case memoryAddrI32 = 5
    case typeIndexLEB = 6
    case globalIndexLEB = 7
    case functionOffsetI32 = 8
    case sectionOffsetI32 = 9
    case tagIndexLEB = 10
    case memoryAddrRelSLEB = 11
    case tableIndexRelSLEB = 12
    case globalIndexI32 = 13
    case memoryAddrLEB64 = 14
    case memoryAddrSLEB64 = 15
    case memoryAddrI64 = 16
    case memoryAddrRelSLEB64 = 17
    case tableIndexSLEB64 = 18
    case tableIndexI64 = 19
    case tableNumberLEB = 20
    case memoryAddrTLSSLEB = 21
    case functionOffsetI64 = 22
    case memoryAddrLocRelI32 = 23
    case tableIndexRelSLEB64 = 24
    case memoryAddrTLSSLEB64 = 25
    case functionIndexI32 = 26

    var hasAddend: Bool {
        switch self {
        case .memoryAddrLEB, .memoryAddrSLEB, .memoryAddrI32, .functionOffsetI32, .sectionOffsetI32,
            .memoryAddrRelSLEB, .memoryAddrLEB64, .memoryAddrSLEB64, .memoryAddrI64, .memoryAddrRelSLEB64,
            .memoryAddrTLSSLEB, .functionOffsetI64, .memoryAddrLocRelI32, .memoryAddrTLSSLEB64:
            true
        default:
            false
        }
    }

    /// The relocation refers to a function symbol by index (a direct reference that must be renumbered).
    var isFunctionIndex: Bool { self == .functionIndexLEB || self == .functionIndexI32 }

    /// The relocated field holds a data symbol's address plus the addend (possibly relative to a base).
    var isMemoryAddress: Bool {
        switch self {
        case .memoryAddrLEB, .memoryAddrSLEB, .memoryAddrI32, .memoryAddrRelSLEB, .memoryAddrLEB64, .memoryAddrSLEB64,
            .memoryAddrI64, .memoryAddrRelSLEB64, .memoryAddrTLSSLEB, .memoryAddrLocRelI32, .memoryAddrTLSSLEB64:
            true
        default:
            false
        }
    }
}

struct Relocation {
    var type: RelocationType
    /// Absolute file offset of the relocated field.
    var offset: Int
    /// Symbol index (or type index for `typeIndexLEB`).
    var index: UInt32
    /// Added to the symbol's address or offset (0 for types without one).
    var addend: Int64 = 0
}

/// A function's table slot from an active element segment with a constant offset.
struct TableSlot {
    var slot: UInt32
    var function: UInt32
}

public struct WasmModule: ~Copyable {
    let bytes: [UInt8]
    private(set) var sections: [Section] = []
    private(set) var imports: [Import] = []
    private(set) var importedFunctionCount = 0
    /// Type index of every function, imports first.
    private(set) var functionTypes: [UInt32] = []
    private(set) var tables: [WasmParser.TableType] = []
    private(set) var memories: [WasmParser.MemoryType] = []
    private(set) var globals: [WasmParser.GlobalType] = []
    /// Initial value of each global that starts as an `i32.const` (imports: nil).
    private(set) var globalInitialValues: [Int32?] = []
    private(set) var exports: [Export] = []
    private(set) var start: UInt32?
    private(set) var tableSlots: [TableSlot] = []
    /// Functions referenced by element segments we can't map to a fixed slot (passive, declarative, non-constant).
    private(set) var unslottedElementFunctions: [UInt32] = []
    /// Bodies of defined functions as WasmKit decodes them, indexed by `function - importedFunctionCount`.
    private(set) var codes: [Code] = []
    /// Where each body starts, including its size prefix. It ends where its instructions end.
    private var bodyStarts: [Int] = []
    /// Byte ranges of the data segments' contents.
    private(set) var dataSegments: [Range<Int>] = []
    /// Memory address of each data segment: nil unless it is active in memory 0 at a constant offset.
    private(set) var dataSegmentAddresses: [UInt32?] = []
    private(set) var symbols: [Symbol] = []
    /// Code relocations sorted by offset.
    private(set) var codeRelocations: [Relocation] = []
    /// Data relocations sorted by offset.
    private(set) var dataRelocations: [Relocation] = []
    /// Name bytes per function from the name section (empty range: no name).
    private var functionNameRanges: [Range<Int>] = []
    /// Data segment names from the `linking` section's segment info (e.g. `.rodata`, `swift5_protocols`).
    private(set) var dataSegmentNames: [String] = []

    public var functionCount: Int { functionTypes.count }
    public var hasRelocations: Bool { !symbols.isEmpty && !codeRelocations.isEmpty }

    public init(bytes: [UInt8]) throws(WasmSplitError) {
        self.bytes = bytes
        var parser = Parser(bytes: bytes, features: .all)
        var codeSection: Int?
        var dataSection: Int?
        var definedFunctionTypes: [UInt32] = []
        var sectionStart = parser.offset
        while true {
            let next: ParsingPayload?
            do throws(WasmParserError) { next = try parser.parseNext() } catch { throw WasmSplitError("invalid wasm module: \(error)") }
            guard let payload = next else { break }
            let whole = sectionStart..<parser.offset
            sectionStart = parser.offset
            if case .header = payload { continue }
            var section = Section(
                id: bytes[whole.lowerBound],
                whole: whole,
                contents: Self.skipLEB(in: bytes, at: whole.lowerBound + 1)..<whole.upperBound
            )
            switch payload {
            case .customSection(let custom):
                section.customName = custom.name
                sections.append(section)
                var reader = ByteReader(bytes.span.bytes.extracting(custom.bytes.indices), base: custom.bytes.startIndex)
                if custom.name == "linking" {
                    try parseLinking(&reader)
                } else if custom.name.hasPrefix("reloc.") {
                    try parseRelocations(&reader, codeSection: codeSection, dataSection: dataSection)
                } else if custom.name == "name" {
                    try parseNames(&reader)
                }
                continue
            case .importSection(let entries): addImports(entries)
            case .functionSection(let types): definedFunctionTypes = types
            case .tableSection(let entries): tables += entries.map(\.type)
            case .memorySection(let entries): memories += entries.map(\.type)
            case .globalSection(let entries):
                globals += entries.map(\.type)
                globalInitialValues += entries.map {
                    if $0.initializer.count == 2, case .i32Const(let value) = $0.initializer[0] { value } else { nil }
                }
            case .exportSection(let entries): exports = entries.map(Self.export)
            case .startSection(let function): start = function
            case .elementSection(let segments): addElements(segments)
            case .codeSection(let entries):
                codeSection = sections.count
                // Each body starts where the previous one's instructions end (the first right after the count).
                var cursor = Self.skipLEB(in: bytes, at: section.contents.lowerBound)
                codes = entries
                bodyStarts = entries.map { code in
                    defer { cursor = code.expression.endIndex }
                    return cursor
                }
            case .dataSection(let segments):
                dataSection = sections.count
                dataSegments = segments.map {
                    switch $0 {
                    case .active(let active): active.initializer.indices
                    case .passive(let contents): contents.indices
                    }
                }
                dataSegmentAddresses = segments.map {
                    guard case .active(let active) = $0, active.index == 0, active.offset.count == 2,
                        case .i32Const(let address) = active.offset[0]
                    else { return nil }
                    return UInt32(bitPattern: address)
                }
            default: break
            }
            sections.append(section)
        }

        functionTypes += definedFunctionTypes
        guard codes.count == definedFunctionTypes.count else {
            throw WasmSplitError("function and code section counts differ (\(definedFunctionTypes.count) vs \(codes.count))")
        }
        if functionNameRanges.count < functionCount {
            functionNameRanges += repeatElement(0..<0, count: functionCount - functionNameRanges.count)
        }
        codeRelocations.sort { $0.offset < $1.offset }
        dataRelocations.sort { $0.offset < $1.offset }
    }

    // MARK: Accessors

    var definedFunctions: Range<Int> { importedFunctionCount..<functionCount }

    /// The body of a defined function, including its size prefix.
    func body(of function: UInt32) -> Range<Int> {
        let i = Int(function) - importedFunctionCount
        return bodyStarts[i]..<codes[i].expression.endIndex
    }

    /// The instructions of a defined function (after its locals); every code relocation of the body lies in here.
    /// Bytes of code (bodies before wasm-opt) of `functions`.
    func codeSize(of functions: some Sequence<UInt32>) -> Int { functions.reduce(0) { $0 + body(of: $1).count } }

    func instructions(of function: UInt32) -> Range<Int> { codes[Int(function) - importedFunctionCount].expression.indices }

    func section(withID id: UInt8) -> Section? { sections.first { $0.id == id } }

    func functionName(_ function: UInt32) -> String {
        let range = Int(function) < functionNameRanges.count ? functionNameRanges[Int(function)] : 0..<0
        return range.isEmpty ? "func[\(function)]" : string(range)
    }

    /// The function with exactly this name, if any.
    func function(named name: String) -> UInt32? {
        let bytes = bytes
        return functionNameRanges.firstIndex { !$0.isEmpty && bytes[$0].elementsEqual(name.utf8) }.map { UInt32($0) }
    }

    /// The first function whose name contains `fragment`.
    func function(containing fragment: String) -> UInt32? {
        for (index, range) in functionNameRanges.enumerated() where !range.isEmpty && string(range).contains(fragment) {
            return UInt32(index)
        }
        return nil
    }

    func symbolName(_ symbol: Int) -> String? {
        guard let range = symbols[symbol].name else { return nil }
        return string(range)
    }

    func string(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

    /// Code relocations whose field lies inside `range`, using binary search on the sorted list.
    func codeRelocations(in range: Range<Int>) -> ArraySlice<Relocation> {
        let lo = codeRelocations.partitioningIndex { $0.offset >= range.lowerBound }
        let hi = codeRelocations[lo...].partitioningIndex { $0.offset >= range.upperBound }
        return codeRelocations[lo..<hi]
    }

    // MARK: Standard sections (decoded by WasmKit)

    private mutating func addImports(_ entries: [WasmParser.Import]) {
        var counts = (function: UInt32(0), table: UInt32(0), memory: UInt32(0), global: UInt32(0), tag: UInt32(0))
        for entry in entries {
            let kind: ExternalKind
            let index: UInt32
            switch entry.descriptor {
            case .function(let type):
                functionTypes.append(type)
                (kind, index) = (.function, counts.function); counts.function += 1
            case .table(let type):
                tables.append(type)
                (kind, index) = (.table, counts.table); counts.table += 1
            case .memory(let type):
                memories.append(type)
                (kind, index) = (.memory, counts.memory); counts.memory += 1
            case .global(let type):
                globals.append(type)
                globalInitialValues.append(nil)
                (kind, index) = (.global, counts.global); counts.global += 1
            case .tag:
                (kind, index) = (.tag, counts.tag); counts.tag += 1
            }
            imports.append(Import(module: entry.module, name: entry.name, kind: kind, index: index))
        }
        importedFunctionCount = Int(counts.function)
    }

    private static func export(_ entry: WasmParser.Export) -> Export {
        switch entry.descriptor {
        case .function(let i): Export(name: entry.name, kind: .function, index: i)
        case .table(let i): Export(name: entry.name, kind: .table, index: i)
        case .memory(let i): Export(name: entry.name, kind: .memory, index: i)
        case .global(let i): Export(name: entry.name, kind: .global, index: i)
        case .tag(let i): Export(name: entry.name, kind: .tag, index: i)
        }
    }

    private mutating func addElements(_ segments: [ElementSegment]) {
        for segment in segments {
            // Element entries are `ref.func f` (with or without a trailing `end`); anything else names no function.
            let functions = segment.initializer.map { expression -> UInt32? in
                if case .refFunc(let f)? = expression.first, expression.count <= 2 { f } else { nil }
            }
            if case .active(0, let offset) = segment.mode, offset.count == 2, case .i32Const(let start) = offset[0], start >= 0 {
                for (i, function) in functions.enumerated() {
                    if let function { tableSlots.append(TableSlot(slot: UInt32(start) + UInt32(i), function: function)) }
                }
            } else {
                unslottedElementFunctions += functions.compactMap { $0 }
            }
        }
    }

    // MARK: Linker and name sections

    private mutating func parseLinking(_ r: inout ByteReader) throws(WasmSplitError) {
        let version = try r.u32()
        guard version == 2 else { throw WasmSplitError("unsupported linking section version \(version)") }
        while !r.isAtEnd {
            let type = try r.byte()
            let length = Int(try r.u32())
            var sub = try r.subReader(length)
            if type == 5 {  // WASM_SEGMENT_INFO
                for _ in 0..<(try sub.u32()) {
                    dataSegmentNames.append(string(try sub.nameRange()))
                    _ = try sub.u32()  // alignment
                    _ = try sub.u32()  // flags
                }
                continue
            }
            guard type == 8 else { continue }  // WASM_SYMBOL_TABLE
            let count = Int(try sub.u32())
            symbols.reserveCapacity(count)
            for _ in 0..<count {
                guard let kind = SymbolKind(rawValue: try sub.byte()) else { throw WasmSplitError("unknown symbol kind") }
                let flags = try sub.u32()
                var symbol = Symbol(kind: kind, flags: flags, name: nil, index: 0)
                switch kind {
                case .function, .global, .tag, .table:
                    symbol.index = try sub.u32()
                    if !symbol.isUndefined || flags & Symbol.flagExplicitName != 0 { symbol.name = try sub.nameRange() }
                case .data:
                    symbol.name = try sub.nameRange()
                    if !symbol.isUndefined {
                        symbol.dataSegment = try sub.u32()
                        symbol.dataOffset = try sub.uLEB64()
                        symbol.dataSize = try sub.uLEB64()
                    }
                case .section:
                    symbol.index = try sub.u32()
                }
                symbols.append(symbol)
            }
        }
    }

    private mutating func parseRelocations(_ r: inout ByteReader, codeSection: Int?, dataSection: Int?) throws(WasmSplitError) {
        let target = Int(try r.u32())
        let count = Int(try r.u32())
        let isCode = target == codeSection
        guard isCode || target == dataSection else {
            return  // relocations for debug sections are irrelevant: those sections are dropped
        }
        let base = sections[target].contents.lowerBound
        var list: [Relocation] = []
        list.reserveCapacity(count)
        for _ in 0..<count {
            let rawType = try r.byte()
            guard let type = RelocationType(rawValue: rawType) else { throw WasmSplitError("unknown relocation type \(rawType)") }
            let offset = Int(try r.u32())
            let index = try r.u32()
            let addend = type.hasAddend ? try r.sLEB64() : 0
            list.append(Relocation(type: type, offset: base + offset, index: index, addend: addend))
        }
        if isCode { codeRelocations += list } else { dataRelocations += list }
    }

    private mutating func parseNames(_ r: inout ByteReader) throws(WasmSplitError) {
        while !r.isAtEnd {
            let id = try r.byte()
            let length = Int(try r.u32())
            var sub = try r.subReader(length)
            guard id == 1 else { continue }
            for _ in 0..<(try sub.u32()) {
                let index = Int(try sub.u32())
                if index >= functionNameRanges.count {
                    functionNameRanges += repeatElement(0..<0, count: index + 1 - functionNameRanges.count)
                }
                functionNameRanges[index] = try sub.nameRange()
            }
        }
    }
}

extension WasmModule {
    /// The offset right after the LEB128 at `offset` (WasmKit has already validated it).
    fileprivate static func skipLEB(in bytes: [UInt8], at offset: Int) -> Int {
        var i = offset
        while bytes[i] & 0x80 != 0 { i += 1 }
        return i + 1
    }
}

extension Collection {
    /// Index of the first element for which `belongsInSecondPartition` holds (the slice must be partitioned).
    func partitioningIndex(where belongsInSecondPartition: (Element) throws -> Bool) rethrows -> Index {
        var n = count
        var lo = startIndex
        while n > 0 {
            let half = n / 2
            let mid = index(lo, offsetBy: half)
            if try belongsInSecondPartition(self[mid]) {
                n = half
            } else {
                lo = index(after: mid)
                n -= half + 1
            }
        }
        return lo
    }
}
