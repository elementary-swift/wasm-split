import Foundation
import PackagePlugin

/// `swift package wasm-split`: splits the package `swift package js` built into a drop-in copy.
///
/// Reads `.build/plugins/PackageToJS/outputs/Package` and writes `.build/plugins/WasmSplitPlugin/outputs/Package`,
/// the plugin's own work directory, which the plugin sandbox lets it write without extra permissions. `--input` and
/// `--output` override them; an output elsewhere needs `swift package --allow-writing-to-package-directory wasm-split`.
/// Everything else is passed to `wasm-split package`; see `wasm-split package --help`.
@main
struct WasmSplitPlugin: CommandPlugin {
    func performCommand(context: PluginContext, arguments: [String]) async throws {
        var extractor = ArgumentExtractor(arguments)
        // The work directory is .build/plugins/<plugin>/outputs, like PackageToJS's.
        let workDirectory = context.pluginWorkDirectoryURL
        let plugins = workDirectory.deletingLastPathComponent().deletingLastPathComponent()
        let input =
            extractor.extractOption(named: "input").last
            .map { URL(filePath: $0, relativeTo: context.package.directoryURL) }
            ?? plugins.appending(path: "PackageToJS/outputs/Package")
        let output =
            extractor.extractOption(named: "output").last
            .map { URL(filePath: $0, relativeTo: context.package.directoryURL) }
            ?? workDirectory.appending(path: "Package")

        guard FileManager.default.fileExists(atPath: input.appending(path: "package.json").path) else {
            Diagnostics.error(
                """
                no PackageToJS package at \(input.path); build one first with \
                `swift package --swift-sdk <sdk> js -c release --no-optimize`, or pass --input
                """
            )
            return
        }

        // Outside the work directory the sandbox only allows writing with the user's permission. Check up front, so
        // the error says how to grant it instead of failing halfway through the copy.
        if !output.standardizedFileURL.path.hasPrefix(workDirectory.standardizedFileURL.path + "/"),
            !Self.canWrite(next: output)
        {
            Diagnostics.error(
                """
                can't write \(output.path): run `swift package --allow-writing-to-package-directory wasm-split ...`, \
                or leave out --output and use \(workDirectory.appending(path: "Package").path)
                """
            )
            return
        }

        let tool = try context.tool(named: "wasm-split")
        let process = Process()
        process.executableURL = tool.url
        process.arguments = ["package", input.path, output.path] + extractor.remainingArguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            Diagnostics.error("wasm-split failed (exit \(process.terminationStatus))")
            return
        }
        print("Split package: \(output.path)")
    }

    /// Whether a file can be created next to `url` (in its parent directory, created if needed).
    private static func canWrite(next url: URL) -> Bool {
        let parent = url.deletingLastPathComponent()
        let probe = parent.appending(path: ".wasm-split-write-check-\(ProcessInfo.processInfo.processIdentifier)")
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try Data().write(to: probe)
            try? FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }
}
