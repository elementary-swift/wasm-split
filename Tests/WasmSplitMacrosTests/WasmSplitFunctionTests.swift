import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

@testable import WasmSplitMacros

private let macros: [String: MacroSpec] = ["WasmSplit": MacroSpec(type: WasmSplitMacro.self)]

private func expect(
    _ source: String,
    expandsTo expected: String,
    diagnostics: [DiagnosticSpec] = [],
    sourceLocation: Testing.SourceLocation = #_sourceLocation
) {
    assertMacroExpansion(
        source,
        expandedSource: expected,
        diagnostics: diagnostics,
        macroSpecs: macros,
        failureHandler: { failure in
            Issue.record(Comment(rawValue: failure.message), sourceLocation: sourceLocation)
        }
    )
}

private func hash(_ name: String, _ labels: String) -> String {
    SplitPointCode.hash("TestModule/test.swift|\(name)(\(labels))")
}

@Suite struct WasmSplitFunctionTests {
    @Test func expandsSyncFunction() {
        let h = hash("settingsPage", "user:_:")
        expect(
            """
            @WasmSplit
            func settingsPage(user: User, _ count: borrowing Int = 1) -> Page {
                Page(user, count)
            }
            """,
            expandsTo: """
                func settingsPage(user: User, _ count: borrowing Int = 1) -> Page {
                    Page(user, count)
                }

                #if arch(wasm32)
                @_expose(wasm, "__wasm_split_00settingsPage00_export_\(h)")
                @_cdecl("__wasm_split_00settingsPage00_export_\(h)")
                func _wasmSplitExport_settingsPage(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer) {
                    switch _wsSelector {
                    case 0:
                        let (user, count): (User, Int) = _wasmSplitTakeArguments(_wsArguments)
                        let _wsValue: Page = TestModule::settingsPage(user: user, count)
                        _wasmSplitStoreResult(_wsValue, _wsResult)
                    default:
                        fatalError("wasm-split: unknown entry")
                    }
                }

                @_extern(wasm, module: "__wasm_split", name: "__wasm_split_00settingsPage00_import_\(h)")
                fileprivate func _wasmSplitImport_settingsPage(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer)
                #endif

                struct $settingsPage: nonisolated WasmSplitPoint, WasmSplitLazy {
                    nonisolated static var module: WasmSplitModule {
                        WasmSplitModule(_macroName: "settingsPage")
                    }

                    static func call(user: User, _ count: Int = 1) async throws(WasmSplitLoadError) -> Page {
                        try await Self.module.load()
                        return _wsCall0(user: user, count)
                    }

                    static func callIfAvailable(user: User, _ count: Int = 1) -> Page? {
                        guard Self.module.isLoaded else {
                            return nil
                        }
                        return _wsCall0(user: user, count)
                    }

                    private static func _wsCall0(user: User, _ count: Int) -> Page {
                        #if arch(wasm32)
                        return _wasmSplitCall((user, count)) {
                            _wasmSplitImport_settingsPage(0, $0, $1)
                        } as Page
                        #else
                        return TestModule::settingsPage(user: user, count)
                        #endif
                    }

                    private enum _WsArguments {
                        case e0(User, Int)
                    }

                    private let _wsArguments: _WsArguments

                    init(user: User, _ count: Int = 1) {
                        _wsArguments = .e0(user, count)
                    }

                    func makeIfAvailable() -> Page? {
                        switch _wsArguments {
                        case let .e0(user, count):
                            return Self.callIfAvailable(user: user, count)
                        }
                    }
                }
                """
        )
    }

    @Test func asyncThrowingFunctionHandsBackAThunk() {
        let h = hash("refresh", "")
        expect(
            """
            @WasmSplit
            public func refresh() async throws {
                try await work()
            }
            """,
            expandsTo: """
                public func refresh() async throws {
                    try await work()
                }

                #if arch(wasm32)
                @_expose(wasm, "__wasm_split_00refresh00_export_\(h)")
                @_cdecl("__wasm_split_00refresh00_export_\(h)")
                func _wasmSplitExport_refresh(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer) {
                    switch _wsSelector {
                    case 0:
                        _ = _wsArguments
                        let _wsBody: () async throws -> Void = {
                            try await TestModule::refresh()
                        }
                        _wasmSplitStoreResult(_wsBody, _wsResult)
                    default:
                        fatalError("wasm-split: unknown entry")
                    }
                }

                @_extern(wasm, module: "__wasm_split", name: "__wasm_split_00refresh00_import_\(h)")
                fileprivate func _wasmSplitImport_refresh(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer)
                #endif

                public struct $refresh: nonisolated WasmSplitPoint {
                    public nonisolated static var module: WasmSplitModule {
                        WasmSplitModule(_macroName: "refresh")
                    }

                    public static func call() async throws -> Void {
                        try await Self.module.load()
                        return try await _wsCall0()
                    }

                    public static func callIfAvailable() async throws -> Void? {
                        guard Self.module.isLoaded else {
                            return nil
                        }
                        return try await _wsCall0()
                    }

                    private static func _wsCall0() async throws -> Void {
                        #if arch(wasm32)
                        let _wsThunk: () async throws -> Void = _wasmSplitCall(()) {
                            _wasmSplitImport_refresh(0, $0, $1)
                        }
                        return try await _wsThunk()
                        #else
                        return try await TestModule::refresh()
                        #endif
                    }

                    private init() {
                    }
                }
                """
        )
    }

    /// Attributes carry over, and a sync typed-throwing function hands back a sync thunk.
    @Test func copiesAttributesAndKeepsTypedThrows() {
        let lines = expandedLines(
            """
            @WasmSplit @discardableResult
            func parse(text: String) throws(ParseError) -> [Int] { [] }
            """
        )
        for line in [
            "let _wsBody: () throws(ParseError) -> [Int] = {",
            "try TestModule::parse(text: text)",
            "@discardableResult static func call(text: String) async throws -> [Int] {",
            "@discardableResult static func callIfAvailable(text: String) throws(ParseError) -> [Int]? {",
            "@discardableResult private static func _wsCall0(text: String) throws(ParseError) -> [Int] {",
            "let _wsThunk: () throws(ParseError) -> [Int] = _wasmSplitCall(text) {",
            "return try _wsThunk()",
            "return try TestModule::parse(text: text)",
            // An effectful declaration has no lazy value, only the static calls.
            "struct $parse: nonisolated WasmSplitPoint {",
            "private init() {",
        ] {
            #expect(lines.contains(line), "missing: \(line)")
        }
        #expect(!lines.contains { $0.contains("makeIfAvailable") || $0.contains("_WsArguments") })
    }

    @Test(arguments: [
        ("func f() -> some View { V() }", "@WasmSplit does not support opaque result types; return a concrete or erased type", 2, 13),
        ("func f<T>(_ x: T) async {}", "@WasmSplit does not support generic functions", 2, 7),
        ("func f(_: Int) async {}", "@WasmSplit requires named parameters; the arguments are forwarded to the split module", 2, 8),
        ("func f(x: inout Int) async {}", "@WasmSplit does not support 'inout' parameters", 2, 11),
        ("func f(x: Int...) async {}", "@WasmSplit does not support variadic parameters", 2, 14),
        ("func f(x: some P) async {}", "@WasmSplit does not support 'some' parameters (they are generic)", 2, 11),
        ("func f(x: () -> Int) async rethrows {}", "@WasmSplit does not support 'rethrows'", 2, 28),
    ])
    func rejectsUnsupportedSignatures(source: String, message: String, line: Int, column: Int) {
        let result = diagnose("@WasmSplit\n" + source)
        #expect(result == [Diag(message: message, line: line, column: column)])
    }

    @Test func rejectsMethodsAndNonASCIINames() {
        // Positions of nested declarations aren't meaningful in this harness; check the message only.
        #expect(
            diagnose("struct S {\n  @WasmSplit func f() {}\n}").map(\.message) == [
                "@WasmSplit requires a free function at file scope"
            ]
        )
        #expect(
            diagnose("@WasmSplit(as: AnyView.self) func f() {}").map(\.message) == [
                "@WasmSplit(as:) erases a type's values; a function returns its own result type"
            ]
        )
        #expect(
            diagnose("@WasmSplit func café() {}") == [
                Diag(message: "@WasmSplit names the module after the function: use only ASCII letters, digits and '_'", line: 1, column: 17)
            ]
        )
    }

    /// A `private` function's `$f` is file-private; its members take no modifier, so the rest of the file sees them.
    @Test func privateFunctionKeepsMembersVisible() {
        let lines = expandedLines("@WasmSplit\nprivate func f() {}")
        #expect(lines.contains("fileprivate struct $f: nonisolated WasmSplitPoint, WasmSplitLazy {"))
        #expect(lines.contains("nonisolated static var module: WasmSplitModule {"))
        #expect(lines.contains("static func callIfAvailable() -> Void? {"))
        #expect(lines.contains("init() {"))
        #expect(lines.contains("func makeIfAvailable() -> Void? {"))
    }

    /// The generated code adds no isolation: it takes the module's default, like the declaration. Only
    /// `@discardableResult` and `@available` are copied: `@available` onto the export and `$f`, whose members inherit it.
    @Test func mirrorsIsolationAndCopiesOnlyAvailability() {
        let lines = expandedLines("@WasmSplit @MainActor @available(macOS 27, *)\nfunc f() -> Int { 1 }")
        #expect(
            lines.contains(
                "@available(macOS 27, *) func _wasmSplitExport_f(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer) {"
            )
        )
        #expect(lines.contains("@available(macOS 27, *) struct $f: nonisolated WasmSplitPoint, WasmSplitLazy {"))
        #expect(lines.contains("static func call() async throws(WasmSplitLoadError) -> Int {"))
        #expect(lines.contains("static func callIfAvailable() -> Int? {"))
        // Only the declaration itself keeps `@MainActor`.
        #expect(lines.filter { $0.contains("MainActor") || $0.contains("nonsending") } == ["@MainActor @available(macOS 27, *)"])
    }

    /// The declaration is called module-qualified: inside `$call`, a bare `call` would find its own members.
    @Test func callsTheDeclarationModuleQualified() {
        let lines = expandedLines("@WasmSplit\nfunc call(n: Int) -> Int { n }")
        #expect(lines.contains("let _wsValue: Int = TestModule::call(n: n)"))
        #expect(lines.contains("return TestModule::call(n: n)"))
    }

    @Test func hashIsStableAndDistinct() {
        #expect(SplitPointCode.hash("") == "cbf29ce4842223256c62272e07bb0142")
        #expect(hash("f", "x:").count == 32)
        #expect(hash("f", "x:") != hash("f", "y:"))
    }

    struct Diag: Equatable, CustomStringConvertible {
        var message: String
        var line: Int
        var column: Int
        var description: String { "\(line):\(column) \(message)" }
    }

    /// Expands `source` and returns its lines, without indentation.
    private func expandedLines(_ source: String) -> [String] {
        let file = Parser.parse(source: source)
        let context = BasicMacroExpansionContext(
            sourceFiles: [file: .init(moduleName: "TestModule", fullFilePath: "test.swift")])
        return file.expand(
            macroSpecs: macros,
            contextGenerator: { BasicMacroExpansionContext(sharingWith: context, lexicalContext: $0.allMacroLexicalContexts()) },
            indentationWidth: .spaces(4)
        ).description.split(separator: "\n").map { String($0.drop { $0 == " " }) }
    }

    /// Expands `source` and returns its diagnostics.
    private func diagnose(_ source: String) -> [Diag] {
        let file = Parser.parse(source: source)
        let context = BasicMacroExpansionContext(
            sourceFiles: [file: .init(moduleName: "TestModule", fullFilePath: "test.swift")])
        _ = file.expand(
            macroSpecs: macros,
            contextGenerator: { BasicMacroExpansionContext(sharingWith: context, lexicalContext: $0.allMacroLexicalContexts()) },
            indentationWidth: .spaces(4)
        )
        let converter = SourceLocationConverter(fileName: "test.swift", tree: file)
        return context.diagnostics.map {
            let location = $0.location(converter: converter)
            return Diag(message: $0.message, line: location.line, column: location.column)
        }
    }
}
