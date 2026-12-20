import WasmParser

/// An error produced while reading, analyzing or emitting a module.
public struct WasmSplitError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// A forward-only cursor over a borrowed byte span.
///
/// `offset` is relative to the span; `base` maps it back to an absolute file offset,
/// which is what relocation entries and body ranges are expressed in.
struct ByteReader: ~Escapable {
    let bytes: RawSpan
    let base: Int
    private(set) var offset: Int = 0

    @_lifetime(copy bytes)
    init(_ bytes: RawSpan, base: Int = 0) {
        self.bytes = bytes
        self.base = base
    }

    var isAtEnd: Bool { offset >= bytes.byteCount }
    var absoluteOffset: Int { base + offset }

    mutating func byte() throws(WasmSplitError) -> UInt8 {
        guard offset < bytes.byteCount else { throw WasmSplitError("unexpected end of data at \(absoluteOffset)") }
        defer { offset += 1 }
        return bytes.unsafeLoad(fromByteOffset: offset, as: UInt8.self)
    }

    mutating func skip(_ count: Int) throws(WasmSplitError) {
        guard count >= 0, offset + count <= bytes.byteCount else {
            throw WasmSplitError("cannot skip \(count) bytes at \(absoluteOffset)")
        }
        offset += count
    }

    /// Unsigned LEB128, up to 64 bits.
    mutating func uLEB64() throws(WasmSplitError) -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let b = try byte()
            guard shift < 64 else { throw WasmSplitError("LEB128 too long at \(absoluteOffset)") }
            result |= UInt64(b & 0x7F) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
        }
    }

    /// Signed LEB128, up to 64 bits.
    mutating func sLEB64() throws(WasmSplitError) -> Int64 {
        var result: Int64 = 0
        var shift: Int64 = 0
        var b: UInt8
        repeat {
            b = try byte()
            guard shift < 64 else { throw WasmSplitError("LEB128 too long at \(absoluteOffset)") }
            result |= Int64(b & 0x7F) << shift
            shift += 7
        } while b & 0x80 != 0
        if shift < 64, b & 0x40 != 0 { result |= -1 << shift }
        return result
    }

    mutating func u32() throws(WasmSplitError) -> UInt32 {
        let v = try uLEB64()
        guard v <= UInt64(UInt32.max) else { throw WasmSplitError("u32 out of range at \(absoluteOffset)") }
        return UInt32(truncatingIfNeeded: v)
    }

    /// A length-prefixed name, as absolute byte offsets (decode with `WasmModule.string(_:)`).
    mutating func nameRange() throws(WasmSplitError) -> Range<Int> {
        let length = Int(try u32())
        let start = absoluteOffset
        try skip(length)
        return start..<(start + length)
    }

    /// Carves off the next `count` bytes as an independent reader and advances past them.
    @_lifetime(copy self)
    mutating func subReader(_ count: Int) throws(WasmSplitError) -> ByteReader {
        guard count >= 0, offset + count <= bytes.byteCount else {
            throw WasmSplitError("sub-range of \(count) bytes overruns data at \(absoluteOffset)")
        }
        let start = offset
        offset += count
        return ByteReader(bytes.extracting(start..<(start + count)), base: base + start)
    }
}

// MARK: Type encodings (WasmKit decodes types; split units import them back)

extension ByteWriter {
    mutating func limits(_ limits: Limits) {
        byte((limits.max != nil ? 1 : 0) | (limits.shared ? 2 : 0) | (limits.isMemory64 ? 4 : 0))
        u64(limits.min)
        if let max = limits.max { u64(max) }
    }

    /// Value types are written inline: WasmKit's `ValueType` lives in a module that isn't a product.
    mutating func globalType(_ type: GlobalType) throws(WasmSplitError) {
        switch type.valueType {
        case .i32: byte(0x7F)
        case .i64: byte(0x7E)
        case .f32: byte(0x7D)
        case .f64: byte(0x7C)
        case .v128: byte(0x7B)
        case .ref(.funcRef): byte(0x70)
        case .ref(.externRef): byte(0x6F)
        case .ref: throw WasmSplitError("unsupported global type \(type)")
        }
        byte(type.mutability == .variable ? 1 : 0)
    }
}

/// An append-only, uniquely owned output buffer.
struct ByteWriter: ~Copyable {
    private(set) var bytes: [UInt8]

    init(capacity: Int = 0) {
        bytes = []
        bytes.reserveCapacity(capacity)
    }

    var count: Int { bytes.count }

    mutating func byte(_ value: UInt8) { bytes.append(value) }

    mutating func append(_ other: [UInt8]) { bytes.append(contentsOf: other) }

    mutating func append(_ source: [UInt8], range: Range<Int>) {
        bytes.append(contentsOf: source[range])
    }

    mutating func u32(_ value: UInt32) { u64(UInt64(value)) }

    mutating func s32(_ value: Int32) {
        var v = Int64(value)
        while true {
            let b = UInt8(truncatingIfNeeded: v & 0x7F)
            v >>= 7
            let done = (v == 0 && b & 0x40 == 0) || (v == -1 && b & 0x40 != 0)
            bytes.append(done ? b : b | 0x80)
            if done { return }
        }
    }

    mutating func name(_ value: String) {
        u32(UInt32(value.utf8.count))
        bytes.append(contentsOf: value.utf8)
    }

    mutating func u64(_ value: UInt64) {
        var v = value
        repeat {
            var b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { b |= 0x80 }
            bytes.append(b)
        } while v != 0
    }

    /// Writes `build`'s output prefixed with its byte length, as a padded 5-byte LEB patched in afterwards
    /// (valid wasm; `wasm-opt` rewrites it minimally). Avoids building the contents in a separate buffer.
    mutating func sized<E: Error>(_ build: (inout ByteWriter) throws(E) -> Void) throws(E) {
        let sizeField = bytes.count
        bytes += [0x80, 0x80, 0x80, 0x80, 0x00]
        try build(&self)
        LEB.writePadded5(&bytes, at: sizeField, value: UInt32(bytes.count - sizeField - 5))
    }

    /// Emits a section with the given id, skipping it entirely when `build` writes nothing.
    mutating func section<E: Error>(_ id: UInt8, _ build: (inout ByteWriter) throws(E) -> Void) throws(E) {
        let start = bytes.count
        byte(id)
        try sized(build)
        if bytes.count == start + 6 { bytes.removeLast(6) }
    }

    mutating func patchPadded5(at offset: Int, value: UInt32) throws(WasmSplitError) {
        try LEB.patchPadded5(&bytes, at: offset, value: value)
    }

    mutating func patchUInt32LE(at offset: Int, value: UInt32) throws(WasmSplitError) {
        try LEB.patchUInt32LE(&bytes, at: offset, value: value)
    }

    mutating func zero(_ range: Range<Int>) {
        for i in range { bytes[i] = 0 }
    }

    consuming func finish() -> [UInt8] { bytes }
}

enum LEB {
    /// Overwrites a 5-byte padded unsigned LEB128 in place (the form wasm-ld uses for relocatable fields).
    static func patchPadded5(_ buffer: inout [UInt8], at offset: Int, value: UInt32) throws(WasmSplitError) {
        guard offset + 5 <= buffer.count else { throw WasmSplitError("relocation at \(offset) overruns buffer") }
        for i in 0..<4 where buffer[offset + i] & 0x80 == 0 {
            throw WasmSplitError("relocation at \(offset) is not a padded 5-byte LEB (byte \(i) ends it)")
        }
        guard buffer[offset + 4] & 0x80 == 0 else { throw WasmSplitError("relocation at \(offset) is longer than 5 bytes") }
        writePadded5(&buffer, at: offset, value: value)
    }

    static func writePadded5(_ buffer: inout [UInt8], at offset: Int, value: UInt32) {
        for i in 0..<5 {
            buffer[offset + i] = UInt8(truncatingIfNeeded: value >> (7 * UInt32(i))) & 0x7F | (i < 4 ? 0x80 : 0)
        }
    }

    static func patchUInt32LE(_ buffer: inout [UInt8], at offset: Int, value: UInt32) throws(WasmSplitError) {
        guard offset + 4 <= buffer.count else { throw WasmSplitError("relocation at \(offset) overruns buffer") }
        for i in 0..<4 { buffer[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(i))) }
    }
}
