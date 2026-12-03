public import Foundation

/// A JavaScriptKit PackageToJS output directory, adapted so its usual `init()` loads split modules on demand.
public enum PackageToJSOutput {
    /// The package's main wasm: package.json's "./wasm" export, else its only .wasm file.
    public static func mainWasm(in directory: URL) throws(WasmSplitError) -> String {
        if let data = try? Data(contentsOf: directory.appending(path: "package.json")),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let exports = json["exports"] as? [String: Any],
            let wasm = exports["./wasm"] as? String
        {
            return URL(filePath: wasm).lastPathComponent
        }
        let wasm = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.filter { $0.hasSuffix(".wasm") } ?? []
        guard wasm.count == 1 else {
            throw WasmSplitError("can't tell the main module of \(directory.path): expected a PackageToJS package")
        }
        return wasm[0]
    }

    /// Renames `instantiate.js` to `instantiate.unsplit.js` and puts a wrapper that adds the loader's hooks in its
    /// place. Every `init()` variant goes through `instantiate()`. Running it again only rewrites the wrapper.
    /// TODO: unnecessary once PackageToJS lets a package contribute instantiate hooks (see "Future integrations" in the README).
    public static func wrapInstantiate(in directory: URL) throws(WasmSplitError) {
        let fileManager = FileManager.default
        let original = directory.appending(path: LoaderEmitter.instantiateFileName)
        let renamed = directory.appending(path: LoaderEmitter.unsplitInstantiateFileName)
        guard fileManager.fileExists(atPath: original.path) else {
            throw WasmSplitError("\(directory.path) has no instantiate.js: expected a PackageToJS package")
        }
        do {
            if !fileManager.fileExists(atPath: renamed.path) {
                try fileManager.moveItem(at: original, to: renamed)
                let types = directory.appending(path: "instantiate.d.ts")
                if fileManager.fileExists(atPath: types.path) {
                    try fileManager.copyItem(at: types, to: directory.appending(path: "instantiate.unsplit.d.ts"))
                }
            }
            try Data(LoaderEmitter.instantiateWrapper().utf8).write(to: original)
        } catch {
            throw WasmSplitError("could not wrap instantiate.js: \(error)")
        }
    }
}
