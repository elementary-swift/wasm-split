import Foundation
import Testing

@testable import WasmSplitCore

private func fixture() throws -> [UInt8] {
    let url = try #require(Bundle.module.url(forResource: "App", withExtension: "wasm", subdirectory: "Fixtures"))
    return [UInt8](try Data(contentsOf: url))
}

@Suite struct ReaderTests {
    @Test func parsesLinkedModuleWithRelocations() throws {
        let module = try WasmModule(bytes: fixture())
        // (#expect can't capture noncopyable values, so read properties into locals first.)
        let (hasRelocations, imported, total, bodies) =
            (module.hasRelocations, module.importedFunctionCount, module.functionCount, module.codes.count)
        let (codeRelocations, dataRelocations, tableSlots) = (module.codeRelocations, module.dataRelocations, module.tableSlots)
        #expect(hasRelocations)
        #expect(imported > 0)
        #expect(bodies == total - imported)
        #expect(codeRelocations.contains { $0.type == .functionIndexLEB })
        #expect(dataRelocations.contains { $0.type == .tableIndexI32 })
        #expect(!tableSlots.isEmpty)
    }

    @Test func findsPairedSplitPoints() throws {
        let module = try WasmModule(bytes: fixture())
        let points = try SplitMarker.find(in: module)
        #expect(points.map(\.moduleName) == ["Report", "profile", "settings"])
        #expect(points.allSatisfy { $0.importName.hasPrefix("__wasm_split_00") })
    }

    @Test func parsesMarkerNames() {
        let hash = String(repeating: "ab", count: 16)
        #expect(SplitMarker.parse("__wasm_split_00my_mod00_import_\(hash)", kind: .import)! == ("my_mod", hash))
        #expect(SplitMarker.parse("__wasm_split_00a00b00_export_\(hash)", kind: .export)! == ("a00b", hash))
        #expect(SplitMarker.parse("__wasm_split_00mod00_export_\(hash)", kind: .import) == nil)
        #expect(SplitMarker.parse("__wasm_split_0000_import_\(hash)", kind: .import) == nil)
        #expect(SplitMarker.parse("__wasm_split_00mod00_import_XYZ", kind: .import) == nil)
    }

    @Test func rejectsModulesWithoutRelocations() {
        #expect(throws: WasmSplitError.self) { try Splitter(wasm: [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]) }
    }
}

@Suite struct LEBTests {
    @Test func patchesPaddedLEBInPlace() throws {
        var buffer: [UInt8] = [0x10, 0x84, 0x80, 0x80, 0x80, 0x00, 0x0B]
        try LEB.patchPadded5(&buffer, at: 1, value: 300)
        #expect(buffer == [0x10, 0xAC, 0x82, 0x80, 0x80, 0x00, 0x0B])
        var reader = ByteReader(buffer.span.bytes)
        _ = try reader.byte()
        #expect(try reader.u32() == 300)
    }

    @Test func refusesUnpaddedLEB() {
        var buffer: [UInt8] = [0x10, 0x15, 0x0B, 0x00, 0x00, 0x00]
        #expect(throws: WasmSplitError.self) { try LEB.patchPadded5(&buffer, at: 1, value: 1) }
    }

    @Test func writerRoundTripsSignedLEB() throws {
        for value: Int32 in [0, 1, -1, 63, 64, -64, -65, 4096, .max, .min] {
            var writer = ByteWriter()
            writer.s32(value)
            let bytes = writer.finish()
            var reader = ByteReader(bytes.span.bytes)
            #expect(try reader.sLEB64() == Int64(value))
        }
    }
}

@Suite struct PlanTests {
    /// Code that moved into shared chunk files counts as moved: no "moves only N bytes" warning for any placement.
    @Test(arguments: [SplitOptions.separateChunks, SplitOptions()])
    func noSmallModuleWarningsForChunkedCode(options: SplitOptions) throws {
        let splitter = try Splitter(wasm: fixture(), options: options)
        #expect(splitter.warnings() == [])
        // Each module's moved code includes the chunk files it loads, not only its own unit.
        for (name, order) in splitter.plan.moduleLoadOrder {
            let units = order.map { splitter.plan.units[$0] }
            let size = units.flatMap { $0.functions + $0.copies }.reduce(0) { $0 + splitter.module.body(of: $1).count }
            #expect(splitter.movedCodeSize(of: name) == size)
            if options.copyLimit == 0 { #expect(units.count > 1, "\(name) loads a chunk file") }
        }
    }

    private func unitName(of name: String, _ splitter: borrowing Splitter) throws -> String {
        let found = splitter.module.function(named: name)
        let function = try #require(found)
        return splitter.plan.units[splitter.plan.unit(of: function)].fileStem
    }

    @Test func placesFunctionsByReachability() throws {
        let splitter = try Splitter(wasm: fixture(), options: .separateChunks)
        let plan = splitter.plan
        #expect(
            plan.units.map(\.kind) == [
                .main, .module("Report"), .module("profile"), .module("settings"),
                .chunk(["Report", "profile", "settings"]), .chunk(["Report", "settings"]),
            ]
        )
        #expect(try unitName(of: "$e3App12sharedHelperyS2iF", splitter) == "main")  // also called by main
        #expect(try unitName(of: "$e3App11splitSharedyS2iF", splitter) == "chunk0")  // all three splits
        #expect(try unitName(of: "$e3App11profileOnlyyS2iF", splitter) == "profile")
        #expect(try unitName(of: "$e3App4pickyS2icSiF", splitter) == "settings")
        #expect(try unitName(of: "$e3App4pickyS2icSiFS2icfU0_", splitter) == "settings")  // via a GOT global
        // Main dispatches through its vtable, but only settings creates it (metadata `…Mf` and `…N` alias).
        #expect(try unitName(of: "$e3App11SettingsBoxC5valueSiyF", splitter) == "settings")
        #expect(try unitName(of: "$e3App6useBoxySiAA0C0CF", splitter) == "main")
        #expect(try unitName(of: "runMain", splitter) == "main")
        #expect(try unitName(of: "__wasm_call_ctors", splitter) == "main")
        #expect(try unitName(of: "$e3App10reportOnlyyS2iF", splitter) == "Report")
        #expect(plan.moduleLoadOrder == ["Report": [4, 5, 1], "profile": [4, 2], "settings": [4, 5, 3]])
        #expect(plan.splitPointUnits == [1, 2, 3])
        #expect(plan.chunks.map(\.placement) == [.file, .file])
    }

    @Test func movesSmallSharedCodeIntoMain() throws {
        let splitter = try Splitter(wasm: fixture())  // defaults: the tiny shared chunk fits 2% of main
        let plan = splitter.plan
        #expect(plan.chunks.map(\.placement) == [.main, .main])
        #expect(plan.units.map(\.kind) == [.main, .module("Report"), .module("profile"), .module("settings")])
        #expect(try unitName(of: "$e3App11splitSharedyS2iF", splitter) == "main")
        #expect(plan.moduleLoadOrder == ["Report": [1], "profile": [2], "settings": [3]])
    }

    @Test func copiesSharedCodeIntoEachUser() throws {
        let splitter = try Splitter(wasm: fixture(), options: SplitOptions(mainShare: 0))
        let plan = splitter.plan
        #expect(plan.chunks.map(\.placement) == [.copied, .copied])
        #expect(plan.units.map(\.kind) == [.main, .module("Report"), .module("profile"), .module("settings")])
        let sharedIndex = splitter.module.function(named: "$e3App11splitSharedyS2iF")
        let shared = try #require(sharedIndex)
        #expect(plan.units[1...3].allSatisfy { $0.copies.contains(shared) })
        #expect(plan.unit(of: shared) == SplitPlan.copiedFunction)
        #expect(plan.moduleLoadOrder == ["Report": [1], "profile": [2], "settings": [3]])
        let files = try splitter.split(mainFileName: "App.wasm")
        #expect(
            files.map(\.name) == [
                "App.wasm", "App.Report.wasm", "App.profile.wasm", "App.settings.wasm",
                Manifest.path,
            ]
        )
    }

    /// Memory after instantiating `module`'s active data segments.
    private func memoryImage(_ module: borrowing WasmModule, onto image: inout [UInt8]) {
        for (segment, address) in zip(module.dataSegments, module.dataSegmentAddresses) {
            let address = Int(try! #require(address))
            if image.count < address + segment.count { image += repeatElement(0, count: address + segment.count - image.count) }
            image.replaceSubrange(address..<(address + segment.count), with: module.bytes[segment])
        }
    }

    @Test(arguments: [SplitOptions.separateChunks, SplitOptions(mainShare: 0), SplitOptions()])
    func movesDataWithTheCodeThatUsesIt(options: SplitOptions) throws {
        let splitter = try Splitter(wasm: fixture(), options: options)
        let plan = splitter.plan
        let files = try splitter.split(mainFileName: "App.wasm")

        // Only settings creates a SettingsBox, so its metadata (the vtable main dispatches through) moves there.
        let symbol = try #require(splitter.module.symbols.indices.first { splitter.module.symbolName($0) == "$e3App11SettingsBoxCMf" })
        let node = try #require(splitter.graph.dataSymbols.firstIndex(of: symbol)) + splitter.graph.functionCount
        let settings = try #require(plan.units.firstIndex { $0.kind == .module("settings") })
        #expect(plan.units[settings].data.contains(node))
        // A copy writes its data again when instantiated, so copies are read-only.
        let readOnly = splitter.module.dataSegmentNames.indices.filter { splitter.module.dataSegmentNames[$0].hasPrefix(".rodata") }
        #expect(
            plan.units.allSatisfy {
                $0.dataCopies.allSatisfy { readOnly.contains(splitter.graph.dataBytes[$0 - splitter.graph.functionCount].segment) }
            }
        )

        // Main has zeros where moved data was; with every unit loaded, memory is as before the split.
        var original: [UInt8] = []
        memoryImage(splitter.module, onto: &original)
        var memory: [UInt8] = []
        let main = try WasmModule(bytes: files[0].bytes)
        memoryImage(main, onto: &memory)
        let moved = plan.movedData.map { splitter.graph.dataBytes[$0 - splitter.graph.functionCount] }
        #expect(!moved.isEmpty)
        for (range, segment) in moved {
            let address =
                Int(splitter.module.dataSegmentAddresses[segment]!) + range.lowerBound
                - splitter.module.dataSegments[segment].lowerBound
            #expect(memory[address..<(address + range.count)].allSatisfy { $0 == 0 })
        }
        for file in files[1...] where file.name.hasSuffix(".wasm") {
            let unit = try WasmModule(bytes: file.bytes)
            memoryImage(unit, onto: &memory)
        }
        #expect(memory == original)
    }

    /// Data that main reaches without a relocation to it, named only by settings code (see TestHooks.c):
    /// in a custom section, where `ws_pair_lo + 4` lands, behind an exported global.
    @Test(arguments: [
        ("ws_registry_split", "ws_registry_split_value"),
        ("ws_pair_hi", "ws_pair_hi_value"),
        ("ws_exported_table", "ws_exported_table_value"),
    ])
    func keepsDataMainReachesWithoutARelocation(symbolName: String, accessor: String) throws {
        let splitter = try Splitter(wasm: fixture())
        #expect(try unitName(of: accessor, splitter) == "settings")
        let symbol = try #require(splitter.module.symbols.indices.first { splitter.module.symbolName($0) == symbolName })
        let node = try #require(splitter.graph.dataSymbols.firstIndex(of: symbol)) + splitter.graph.functionCount
        #expect(!splitter.plan.movedData.contains(node))
    }

    @Test func pinsLinkerSynthesizedBodies() throws {
        let splitter = try Splitter(wasm: fixture())
        let names = splitter.graph.pinned.map { splitter.module.functionName($0.function) }
        #expect(names.contains("__wasm_call_ctors"))
    }

    @Test func emittedUnitsAreSelfConsistent() throws {
        let splitter = try Splitter(wasm: fixture(), options: .separateChunks)
        let files = try splitter.split(mainFileName: "App.wasm")
        #expect(
            files.map(\.name) == [
                "App.wasm", "App.Report.wasm", "App.profile.wasm", "App.settings.wasm", "App.chunk0.wasm", "App.chunk1.wasm",
                Manifest.path,
            ]
        )
        // Every emitted wasm must parse back; main keeps all function indices.
        let original = try WasmModule(bytes: fixture())
        let (originalFunctions, originalGlobals) = (original.functionCount, original.globals.count)
        let main = try WasmModule(bytes: files[0].bytes)
        let (mainFunctions, mainHasRelocations, mainExports) = (main.functionCount, main.hasRelocations, main.exports)
        #expect(mainFunctions == originalFunctions)
        #expect(!mainHasRelocations)
        #expect(mainExports.contains { $0.name == "__ws_table" })
        #expect(!mainExports.contains { $0.name.hasPrefix("__wasm_split_00") })
        for file in files[1...5] {
            let unit = try WasmModule(bytes: file.bytes)
            let (imports, memories, globals) = (unit.imports, unit.memories.count, unit.globals.count)
            #expect(imports.allSatisfy { $0.module == "__ws" })
            #expect(memories == 1 && globals == originalGlobals)
        }
    }
}

// MARK: End to end (requires node)

private let nodeExecutable: String? = {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = ["which", "node"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    let path = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return process.terminationStatus == 0 && !path.isEmpty ? path : nil
}()

@Suite(.enabled(if: nodeExecutable != nil, "node is not installed"))
struct EndToEndTests {
    struct Result: Decodable, Equatable {
        enum Value: Decodable, Equatable {
            case number(Int32)
            case failed
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                self = (try? container.decode(Int32.self)).map(Value.number) ?? .failed
            }
        }
        var main: [Int32]
        var exportedTable: [Int32]
        var settings: [Value]
        var profileAfterFailedFetch: Value
        var concurrentLoads: [Int]
        var profile: [Value]
        var report: [Value]
        var reportFactory: [Value]
        var fetched: [String]
        var failedPrefetchReads: [Int]
        var loadsInheritedName: Int
        var reportFiles: [String]
    }

    /// Runs the harness on `files`, laid out like PackageToJS's output: the loader is WasmSplit's, with its own
    /// (unsplit) manifest unless `files` replaces it.
    private func run(_ files: [OutputFile]) throws -> Result {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appending(path: "wasm-split-e2e-\(UUID().uuidString)")
        let loader = directory.appending(path: Manifest.path).deletingLastPathComponent()
        try fileManager.createDirectory(at: loader.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try fileManager.copyItem(at: package.appending(path: "Sources/WasmSplit/JavaScript"), to: loader)
        try Data(#"{ "type": "module" }"#.utf8).write(to: directory.appending(path: "package.json"))
        for file in files { try Data(file.bytes).write(to: directory.appending(path: file.name)) }

        let harness = try #require(Bundle.module.url(forResource: "e2e", withExtension: "mjs", subdirectory: "Fixtures"))
        let process = Process()
        process.executableURL = URL(filePath: nodeExecutable!)
        process.arguments = [harness.path, directory.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return try JSONDecoder().decode(Result.self, from: data)
    }

    @Test(arguments: [
        (
            SplitOptions.separateChunks,
            [
                "App.chunk0.wasm", "App.chunk1.wasm", "App.settings.wasm", "!App.profile.wasm", "App.profile.wasm", "App.Report.wasm",
            ]
        ),
        (SplitOptions(mainShare: 0), ["App.settings.wasm", "!App.profile.wasm", "App.profile.wasm", "App.Report.wasm"]),  // copied
        (SplitOptions(), ["App.settings.wasm", "!App.profile.wasm", "App.profile.wasm", "App.Report.wasm"]),  // moved into main
    ])
    func splitBuildBehavesLikeUnsplitBuild(options: SplitOptions, expectedFetches: [String]) throws {
        let bytes = try fixture()
        let unsplit = try run([OutputFile(name: "App.wasm", bytes: bytes)])
        let split = try run(Splitter(wasm: bytes, options: options).split(mainFileName: "App.wasm"))

        #expect(unsplit.fetched.isEmpty)
        #expect(!unsplit.settings.contains(.failed) && !unsplit.profile.contains(.failed))
        #expect(split.main == unsplit.main)
        #expect(split.exportedTable == unsplit.exportedTable && unsplit.exportedTable == [3, 1, 4, 1])
        #expect(split.settings == unsplit.settings)
        #expect(split.profile == unsplit.profile)
        #expect(split.report == unsplit.report && !split.report.contains(.failed))
        #expect(split.reportFactory == unsplit.reportFactory && split.reportFactory.first == .number(-1))
        #expect(unsplit.concurrentLoads == [1, 1] && split.concurrentLoads == [1, 1])
        #expect(unsplit.failedPrefetchReads == [0, 0] && split.failedPrefetchReads == [split.reportFiles.count, 0])
        #expect(unsplit.loadsInheritedName == 1)
        #expect(unsplit.reportFiles.isEmpty && split.reportFiles.last == "App.Report.wasm")
        if options.copyLimit == 0 { #expect(split.reportFiles == ["App.chunk0.wasm", "App.chunk1.wasm", "App.Report.wasm"]) }
        // A failed fetch surfaces as WasmSplitLoadError in Swift; the next load retries.
        #expect(unsplit.profileAfterFailedFetch != .failed)
        #expect(split.profileAfterFailedFetch == .failed)
        // Each unit is fetched once (the shared chunk first), despite concurrent loads.
        #expect(split.fetched == expectedFetches)
    }
}

@Suite struct PackageTests {
    @Test func writesManifest() {
        let manifest = Manifest.source(
            files: ["App.A.wasm", "App.chunk0.wasm"],
            modules: [("A", [1, 0]), ("InMain", [])]
        )
        #expect(
            manifest == """
                // Generated by wasm-split. Do not edit.
                const file0 = new URL("../../../App.A.wasm", import.meta.url);
                const file1 = new URL("../../../App.chunk0.wasm", import.meta.url);

                /** The files each split module loads, in order. */
                export default {
                  "A": [file1, file0],
                  "InMain": [],
                };

                """
        )
    }

    @Test func escapesManifestStrings() {
        #expect(Manifest.literal("a\"\\\n\u{2028}é") == #""a\"\\\u000a\u2028é""#)
    }

    /// JavaScriptKit before 0.67 ignores `instantiateHooks`, so its packages have no loader.
    @Test func requiresTheLoader() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "wasm-split-package-\(UUID().uuidString)")
        let manifest = directory.appending(path: Manifest.path)
        try FileManager.default.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: WasmSplitError.self) { try PackageToJSOutput.checkLoader(in: directory) }
        try Data("export default {};".utf8).write(to: manifest)
        try PackageToJSOutput.checkLoader(in: directory)
    }

    /// As when the app depends on WasmSplit by URL: SwiftPM makes checked-out files read-only, and copies stay so.
    @Test func replacesReadOnlyManifest() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "wasm-split-package-\(UUID().uuidString)")
        let manifest = directory.appending(path: Manifest.path)
        try FileManager.default.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("export default {};".utf8).write(to: manifest)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: manifest.path)
        try PackageToJSOutput.replace([OutputFile(name: Manifest.path, bytes: Array("split".utf8))], in: directory)
        #expect(try String(contentsOf: manifest, encoding: .utf8) == "split")
        #expect(FileManager.default.isWritableFile(atPath: manifest.path))
    }
}

@Suite struct GuardTests {
    @Test func readsSegmentNames() throws {
        let module = try WasmModule(bytes: fixture())
        let names = module.dataSegmentNames
        #expect(names.contains(".data"))
        #expect(!names.contains { $0.hasPrefix("swift5_") })
    }
}
