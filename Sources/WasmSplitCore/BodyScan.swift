import WasmParser

/// What a function body references directly, found by decoding its instructions with WasmKit.
///
/// This is the safety net for bodies the linker synthesizes without relocations (e.g. `__wasm_call_ctors`),
/// and the cross-check that every function index we rewrite is covered by a relocation.
struct BodyScan: InstructionVisitor {
    struct FunctionReference {
        var function: UInt32
        /// Absolute file offset of the LEB-encoded function index (right after the one-byte opcode).
        var fieldOffset: Int
    }

    typealias VisitorError = Never

    var binaryOffset = 0
    var functionReferences: [FunctionReference] = []
    /// `ref.func` targets (they need a declarative element segment in the unit that defines the instruction).
    var refFuncTargets: [UInt32] = []
    /// `memory.init` / `data.drop` refer to main's data segments by index, so such bodies stay in main.
    var usesDataSegments = false
    /// `table.init` / `elem.drop`: element segments live in main.
    var usesElementSegments = false
    /// Exception-handling instructions referencing tags.
    var usesTags = false

    init(_ code: Code) throws(WasmSplitError) {
        var parser = ExpressionParser(code: code)
        do throws(WasmParserError) {
            while let instruction = try parser.parse() { instruction(visitor: &self) }
        } catch {
            throw WasmSplitError("cannot decode function body: \(error)")
        }
    }

    private mutating func reference(_ function: UInt32) {
        functionReferences.append(FunctionReference(function: function, fieldOffset: binaryOffset + 1))
    }

    mutating func visitCall(functionIndex: UInt32) { reference(functionIndex) }
    mutating func visitReturnCall(functionIndex: UInt32) { reference(functionIndex) }
    mutating func visitRefFunc(functionIndex: UInt32) {
        reference(functionIndex)
        refFuncTargets.append(functionIndex)
    }
    mutating func visitMemoryInit(dataIndex: UInt32, memory: UInt32) { usesDataSegments = true }
    mutating func visitDataDrop(dataIndex: UInt32) { usesDataSegments = true }
    mutating func visitTableInit(elemIndex: UInt32, table: UInt32) { usesElementSegments = true }
    mutating func visitElemDrop(elemIndex: UInt32) { usesElementSegments = true }
    mutating func visitThrow(tagIndex: UInt32) { usesTags = true }
    mutating func visitTryTable(blockType: BlockType, tryCatch: TryCatch) { usesTags = true }
}
