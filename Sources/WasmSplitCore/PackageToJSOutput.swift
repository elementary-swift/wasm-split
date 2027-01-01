public import Foundation

/// A JavaScriptKit PackageToJS output directory of an app that uses `WasmSplit`.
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

    /// Checks that PackageToJS added `WasmSplit`'s loader, which it does through instantiate hooks.
    public static func checkLoader(in directory: URL) throws(WasmSplitError) {
        guard FileManager.default.fileExists(atPath: directory.appending(path: Manifest.path).path) else {
            throw WasmSplitError(
                "\(directory.path) has no wasm-split loader: the app must depend on WasmSplit and be built with JavaScriptKit 0.67 or later"
            )
        }
    }

    /// Writes `files` into the package, replacing the ones it has. Those are removed first rather than written to:
    /// SwiftPM makes the files of checked-out dependencies read-only, and their copies (the loader's manifest) still are.
    public static func replace(_ files: [OutputFile], in directory: URL) throws {
        for file in files {
            let url = directory.appending(path: file.name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try Data(file.bytes).write(to: url)
        }
    }
}
