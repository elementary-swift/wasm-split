/// A `@WasmSplit` boundary: an exported function holding the real body, paired by name
/// with an imported placeholder that callers in the main module invoke.
///
/// Names follow `__wasm_split_00<module>00_{import|export}_<32 hex>` (the format used by
/// the Rust wasm-split tooling), so the two halves can be matched after linking. The import comes from the
/// `__wasm_split` module.
public struct SplitPoint: Sendable {
    public let moduleName: String
    public let hash: String
    public let importName: String
    public let importFunction: UInt32
    public let exportName: String
    public let exportFunction: UInt32
}

enum SplitMarker {
    static let prefix = "__wasm_split_00"
    /// The import module of split-point imports; `wasm-split.js` provides them under it.
    static let importModule = "__wasm_split"
    static let hashLength = 32

    enum Kind: String { case `import`, export }

    /// Parses `__wasm_split_00<module>00_<kind>_<hash>` into (module, hash).
    static func parse(_ name: String, kind: Kind) -> (module: String, hash: String)? {
        let suffixMarker = "00_\(kind.rawValue)_"
        let utf8 = name.utf8
        let minimum = prefix.utf8.count + 1 + suffixMarker.utf8.count + hashLength
        guard utf8.count >= minimum, name.hasPrefix(prefix) else { return nil }
        let hashStart = utf8.index(utf8.endIndex, offsetBy: -hashLength)
        let markerStart = utf8.index(hashStart, offsetBy: -suffixMarker.utf8.count)
        guard name[markerStart..<hashStart] == suffixMarker else { return nil }
        let hash = name[hashStart...]
        guard hash.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else { return nil }
        let moduleStart = utf8.index(utf8.startIndex, offsetBy: prefix.utf8.count)
        guard moduleStart < markerStart else { return nil }
        return (String(name[moduleStart..<markerStart]), String(hash))
    }

    static func find(in module: borrowing WasmModule) throws(WasmSplitError) -> [SplitPoint] {
        struct Key: Hashable { var module: String; var hash: String }
        var imports: [Key: (Import, UInt32)] = [:]
        for imp in module.imports where imp.kind == .function && imp.module == importModule {
            guard let parsed = parse(imp.name, kind: .import) else { continue }
            imports[Key(module: parsed.module, hash: parsed.hash)] = (imp, imp.index)
        }
        var points: [SplitPoint] = []
        for exp in module.exports where exp.kind == .function {
            guard let parsed = parse(exp.name, kind: .export) else { continue }
            let key = Key(module: parsed.module, hash: parsed.hash)
            guard let (imp, importFunction) = imports.removeValue(forKey: key) else {
                throw WasmSplitError("split export \(exp.name) has no matching import")
            }
            points.append(
                SplitPoint(
                    moduleName: parsed.module,
                    hash: parsed.hash,
                    importName: imp.name,
                    importFunction: importFunction,
                    exportName: exp.name,
                    exportFunction: exp.index
                )
            )
        }
        if let (key, _) = imports.first {
            throw WasmSplitError("split import for module '\(key.module)' (\(key.hash)) has no matching export")
        }
        return points.sorted { ($0.moduleName, $0.hash) < ($1.moduleName, $1.hash) }
    }
}
