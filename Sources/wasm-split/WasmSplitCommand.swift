import ArgumentParser
import Foundation
import WasmSplitCore

struct PlacementOptions: ParsableArguments {
    @Option(
        help: ArgumentHelp(
            "Move code shared by k of n split modules into main if it is at most this percentage of main's size × k/n.",
            valueName: "percent"
        )
    )
    var mainShare: Percent = Percent(SplitOptions().mainShare)

    @Option(
        help: ArgumentHelp(
            "Otherwise copy it into each module using it if size × (k − 1) is at most this many bytes of code "
                + "and data (before wasm-opt), e.g. 64K. Larger shared code gets its own file. "
                + "`--main-share 0 --copy-limit 0` keeps every chunk.",
            valueName: "bytes"
        )
    )
    var copyLimit: ByteCount = ByteCount(SplitOptions().copyLimit)

    @Flag(name: .shortAndLong, help: "Print where code went and what is pinned to main.") var verbose = false
    @Option(help: "Explain why a function stays in main (substring match on its name). Repeatable.") var explain: [String] = []

    var splitOptions: SplitOptions { SplitOptions(mainShare: mainShare.fraction, copyLimit: copyLimit.bytes) }

    /// Splits `bytes` and prints the report, warnings and explanations.
    func split(_ bytes: [UInt8], mainFileName: String) throws -> [OutputFile] {
        let splitter = try Splitter(wasm: bytes, options: splitOptions)
        let files = try splitter.split(mainFileName: mainFileName)
        if verbose {
            print(splitter.report())
        } else {
            for warning in splitter.warnings() { print("warning: " + warning) }
        }
        for name in explain { print(splitter.explain(function: name) ?? "no function matching '\(name)'") }
        return files
    }
}

/// Splits a JavaScriptKit PackageToJS package into a drop-in copy whose `init()` loads split modules on demand.
@main
struct WasmSplitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wasm-split",
        abstract: "Split the wasm of a PackageToJS package at its @WasmSplit boundaries.",
        discussion: """
            Copies the package, splits its wasm, runs wasm-opt on every .wasm, and lists the files for the loader, which \
            PackageToJS already added. Build the input with `swift package js --no-optimize` and link with \
            `-Xlinker --emit-relocs`.
            """
    )

    @Argument(help: "The PackageToJS output directory, e.g. .build/plugins/PackageToJS/outputs/Package.") var input: String
    @Argument(help: "Where to write the split package (replaced).") var output: String
    @Flag(help: "Don't run wasm-opt on the outputs.") var noOptimize = false
    @OptionGroup var placement: PlacementOptions

    func run() throws {
        let fileManager = FileManager.default
        let source = URL(filePath: input, directoryHint: .isDirectory)
        let destination = URL(filePath: output, directoryHint: .isDirectory)
        // The output is replaced: it must not be, contain or sit inside the input.
        let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
        let destinationPath = destination.resolvingSymlinksInPath().standardizedFileURL.path
        func isWithin(_ path: String, _ directory: String) -> Bool {
            path == directory || path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
        }
        guard !isWithin(sourcePath, destinationPath), !isWithin(destinationPath, sourcePath) else {
            throw ValidationError("the output directory (replaced) must not be, contain or be inside the input")
        }
        let mainFileName = try PackageToJSOutput.mainWasm(in: source)
        try PackageToJSOutput.checkLoader(in: source)
        let files = try placement.split([UInt8](try Data(contentsOf: source.appending(path: mainFileName))), mainFileName: mainFileName)
        if fileManager.fileExists(atPath: destination.path) { try fileManager.removeItem(at: destination) }
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.copyItem(at: source, to: destination)

        try PackageToJSOutput.replace(files, in: destination)

        let wasmFiles = files.map(\.name).filter { $0.hasSuffix(".wasm") }
        if !noOptimize { try Self.optimize(wasmFiles.map { destination.appending(path: $0) }) }
        for name in wasmFiles {
            let size = (try? fileManager.attributesOfItem(atPath: destination.appending(path: name).path)[.size] as? Int) ?? 0
            print("  \(name): \(size) bytes")
        }
        print("wrote \(destination.path)")
    }

    /// Runs `wasm-opt` on every file, in parallel: the files are independent.
    static func optimize(_ files: [URL]) throws {
        let processes = try files.map { file in
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/env")
            process.arguments = ["wasm-opt", "-Os", "--strip-dwarf", "--strip-producers", file.path, "-o", file.path]
            try process.run()
            return process
        }
        for process in processes { process.waitUntilExit() }
        if processes.contains(where: { $0.terminationStatus == 127 }) {
            print("warning: wasm-opt is not installed; the outputs are not optimized (install binaryen, or pass --no-optimize)")
            return
        }
        if let failed = zip(files, processes).first(where: { $0.1.terminationStatus != 0 }) {
            throw ValidationError("wasm-opt failed on \(failed.0.lastPathComponent)")
        }
    }
}

/// `2` or `2%`.
struct Percent: ExpressibleByArgument {
    var fraction: Double
    init(_ fraction: Double) { self.fraction = fraction }
    init?(argument: String) {
        guard let value = Double(argument.hasSuffix("%") ? String(argument.dropLast()) : argument), value >= 0 else { return nil }
        fraction = value / 100
    }
    var defaultValueDescription: String {
        let percent = fraction * 100
        return percent == percent.rounded() ? "\(Int(percent))%" : "\(percent)%"
    }
}

/// `65536`, `64K` or `1M`.
struct ByteCount: ExpressibleByArgument {
    var bytes: Int
    init(_ bytes: Int) { self.bytes = bytes }
    init?(argument: String) {
        let multiplier =
            switch argument.last?.uppercased() {
            case "K": 1024
            case "M": 1024 * 1024
            default: 1
            }
        guard let value = Int(multiplier == 1 ? argument : String(argument.dropLast())), value >= 0 else { return nil }
        let (product, overflow) = value.multipliedReportingOverflow(by: multiplier)
        guard !overflow else { return nil }
        bytes = product
    }
    var defaultValueDescription: String { bytes % 1024 == 0 ? "\(bytes / 1024)K" : "\(bytes)" }
}
