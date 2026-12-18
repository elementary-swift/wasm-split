import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

@testable import WasmSplitMacros

private let macros: [String: MacroSpec] = [
    "WasmSplit": MacroSpec(type: WasmSplitMacro.self),
    "WasmSplitIgnored": MacroSpec(type: WasmSplitIgnoredMacro.self),
]

private func expect(_ source: String, expandsTo expected: String, sourceLocation: Testing.SourceLocation = #_sourceLocation) {
    assertMacroExpansion(
        source,
        expandedSource: expected,
        macroSpecs: macros,
        failureHandler: { failure in
            Issue.record(Comment(rawValue: failure.message), sourceLocation: sourceLocation)
        }
    )
}

private func hash(_ type: String) -> String {
    SplitPointCode.hash("TestModule/test.swift|\(type).init")
}

@Suite struct WasmSplitTypeTests {
    @Test func expandsDeclaredInitializersAndSkipsIgnored() {
        let h = hash("Settings")
        expect(
            """
            @WasmSplit
            struct Settings {
                init(user: User) {}
                @WasmSplitIgnored init() {}
            }
            """,
            expandsTo: """
                struct Settings {
                    init(user: User) {}
                    init() {}
                }

                #if arch(wasm32)
                @_expose(wasm, "__wasm_split_00Settings00_export_\(h)")
                @_cdecl("__wasm_split_00Settings00_export_\(h)")
                func _wasmSplitExport_Settings(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer) {
                    switch _wsSelector {
                    case 0:
                        let user: User = _wasmSplitTakeArguments(_wsArguments)
                        let _wsValue: Settings = Settings(user: user)
                        _wasmSplitStoreResult(_wsValue, _wsResult)
                    default:
                        fatalError("wasm-split: unknown entry")
                    }
                }

                @_extern(wasm, module: "__wasm_split", name: "__wasm_split_00Settings00_import_\(h)")
                fileprivate func _wasmSplitImport_Settings(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer)
                #endif

                struct $Settings: nonisolated WasmSplitPoint, WasmSplitLazy {
                    nonisolated static var module: WasmSplitModule {
                        WasmSplitModule(_macroName: "Settings")
                    }

                    static func call(user: User) async throws(WasmSplitLoadError) -> Settings {
                        try await Self.module.load()
                        return _wsCall0(user: user)
                    }

                    static func callIfAvailable(user: User) -> Settings? {
                        guard Self.module.isLoaded else {
                            return nil
                        }
                        return _wsCall0(user: user)
                    }

                    private static func _wsCall0(user: User) -> Settings {
                        #if arch(wasm32)
                        return _wasmSplitCall(user) {
                            _wasmSplitImport_Settings(0, $0, $1)
                        } as Settings
                        #else
                        return Settings(user: user)
                        #endif
                    }

                    private enum _WsArguments {
                        case e0(User)
                    }

                    private let _wsArguments: _WsArguments

                    init(user: User) {
                        _wsArguments = .e0(user)
                    }

                    func makeIfAvailable() -> Settings? {
                        switch _wsArguments {
                        case let .e0(user):
                            return Self.callIfAvailable(user: user)
                        }
                    }
                }
                """
        )
    }

    @Test func handlesAccessDefaultsFailableAndAsyncInitializers() {
        let lines = expandedLines(
            """
            @WasmSplit(as: AnyView.self)
            public final class Page {
                public init(seed: UInt64, title: String = "x") {}
                init?(name: String) {}
                init(url: URL) async throws(LoadError) {}
            }
            """
        )
        for line in [
            // Selector cases in declaration order; a failable init maps its optional result.
            "let _wsValue: AnyView = AnyView(Page(seed: seed, title: title))",
            "let _wsValue: AnyView? = (Page(name: name)).map {",
            "AnyView($0)",
            // An async init hands back a thunk that erases in the split module.
            "let _wsBody: () async throws(LoadError) -> AnyView = {",
            "try await AnyView(Page(url: url))",
            // Access follows the initializer; defaults are kept.
            "public struct $Page: nonisolated WasmSplitPoint {",
            "public nonisolated static var module: WasmSplitModule {",
            "public static func call(seed: UInt64, title: String = \"x\") async throws(WasmSplitLoadError) -> AnyView {",
            "public static func callIfAvailable(seed: UInt64, title: String = \"x\") -> AnyView? {",
            "private static func _wsCall0(seed: UInt64, title: String) -> AnyView {",
            "static func callIfAvailable(name: String) -> AnyView?? {",
            "} as AnyView?",
            "_wasmSplitImport_Page(1, $0, $1)",
            "static func call(url: URL) async throws -> AnyView {",
            "static func callIfAvailable(url: URL) async throws(LoadError) -> AnyView? {",
            "let _wsThunk: () async throws(LoadError) -> AnyView = _wasmSplitCall(url) {",
            "return try await _wsThunk()",
            // The initializers differ in effects and result, so there is no bound form.
            "private init() {",
        ] {
            #expect(lines.contains(line), "missing: \(line)")
        }
    }

    @Test func rejectsUnsupportedDeclarations() {
        #expect(diagnose("@WasmSplit struct S { init(a: Int) async throws {} }").isEmpty)
        #expect(
            diagnose("@WasmSplit struct S { init(a: Int) rethrows {} }").map(\.message) == [
                "@WasmSplit does not support 'rethrows'"
            ]
        )
        #expect(
            diagnose("@WasmSplit struct S {}").map(\.message) == [
                "@WasmSplit needs an initializer declared in the type's body (memberwise initializers aren't split)"
            ]
        )
        #expect(diagnose("@WasmSplit class C { init() {} }").map(\.message) == ["@WasmSplit requires a final class"])
        #expect(
            diagnose("@WasmSplit enum E { case a }").map(\.message) == [
                "@WasmSplit can only be applied to a function with a body, a struct or a final class"
            ]
        )
        #expect(
            diagnose("@WasmSplit struct S<T> { init() {} }").map(\.message) == [
                "@WasmSplit does not support generic types"
            ]
        )
        #expect(
            diagnose("enum Outer {\n  @WasmSplit struct S { init() {} }\n}").map(\.message) == [
                "@WasmSplit requires a type at file scope"
            ]
        )
        #expect(
            diagnose("@WasmSplit struct S { init(a: Int) {}\n init(a b: String) {} }").map(\.message) == [
                "@WasmSplit needs distinct argument labels per initializer; mark one @WasmSplitIgnored"
            ]
        )
        #expect(
            diagnose("@WasmSplit struct S { init(_: Int) {} }").map(\.message) == [
                "@WasmSplit requires named parameters; the arguments are forwarded to the split module"
            ]
        )
        #expect(
            diagnose("@WasmSplit struct S { init<T>(a: T) {} }").map(\.message) == [
                "@WasmSplit does not support generic initializers; mark it @WasmSplitIgnored"
            ]
        )
        #expect(
            diagnose("@WasmSplit(as: AnyView) struct S { init(a: Int) {} }").map(\.message) == [
                "@WasmSplit(as:) takes a type, e.g. @WasmSplit(as: AnyView.self)"
            ]
        )
        #expect(
            diagnose("@WasmSplit struct S { private init(a: Int) {} }").map(\.message) == [
                "@WasmSplit can't split a private initializer; make it fileprivate, or mark it @WasmSplitIgnored"
            ]
        )
    }

    /// `$S` is as visible as the most visible split init; one without a modifier counts as internal.
    @Test func splitPointTakesTheWidestInitializerAccess() {
        let lines = expandedLines("@WasmSplit struct S {\n  init() {}\n  fileprivate init(a: Int) {}\n}")
        #expect(lines.contains("struct $S: nonisolated WasmSplitPoint, WasmSplitLazy {"))
        #expect(lines.contains("nonisolated static var module: WasmSplitModule {"))
        #expect(lines.contains("fileprivate static func callIfAvailable(a: Int) -> S? {"))
        #expect(lines.contains("fileprivate init(a: Int) {"))
        #expect(lines.contains("func makeIfAvailable() -> S? {"))
        #expect(lines.contains("case let .e1(a):"))
    }

    /// `$S` is at file scope, so its access (and each generated call's) is capped by the type's. Members of a
    /// file-private `$S` take no modifier.
    @Test func splitPointIsCappedByTheTypeAccess() {
        let internalType = expandedLines("@WasmSplit struct S {\n  public init(a: Int) {}\n}")
        #expect(internalType.contains("struct $S: nonisolated WasmSplitPoint, WasmSplitLazy {"))
        #expect(internalType.contains("static func callIfAvailable(a: Int) -> S? {"))
        let fileprivateType = expandedLines("@WasmSplit private struct S {\n  init(a: Int) {}\n}")
        #expect(fileprivateType.contains("fileprivate struct $S: nonisolated WasmSplitPoint, WasmSplitLazy {"))
        #expect(fileprivateType.contains("nonisolated static var module: WasmSplitModule {"))
        #expect(fileprivateType.contains("static func callIfAvailable(a: Int) -> S? {"))
        #expect(fileprivateType.contains("init(a: Int) {"))
    }

    /// The export and `$S` reference the type and every initializer, so they carry the type's `@available` and the
    /// initializers' (which must match); the members inherit it from `$S`.
    @Test func carriesTheTypeAndInitializerAvailability() {
        let lines = expandedLines(
            "@available(macOS 26, *) @WasmSplit struct S {\n  @available(macOS 27, *) init(a: Int) {}\n  @available(macOS 27, *) init(b: Int) {}\n}"
        )
        #expect(
            lines.contains(
                "@available(macOS 26, *) @available(macOS 27, *) func _wasmSplitExport_S(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer) {"
            )
        )
        #expect(lines.contains("@available(macOS 26, *) @available(macOS 27, *) struct $S: nonisolated WasmSplitPoint, WasmSplitLazy {"))
        #expect(lines.contains("static func callIfAvailable(b: Int) -> S? {"))
        #expect(
            diagnose("@WasmSplit struct S {\n  init(a: Int) {}\n  @available(macOS 27, *) init(b: Int) {}\n}").map(\.message) == [
                "@WasmSplit needs the same @available on every split initializer; mark this one @WasmSplitIgnored, or move the attribute to the type"
            ]
        )
        #expect(
            diagnose("@WasmSplit struct S {\n  init(a: Int) {}\n  @available(macOS 27, *) @WasmSplitIgnored init(b: Int) {}\n}").isEmpty
        )
    }

    @Test func ignoredMarkerOutsideWasmSplitIsDiagnosed() {
        #expect(
            diagnose("struct S {\n  @WasmSplitIgnored init() {}\n}").map(\.message) == [
                "@WasmSplitIgnored has no effect outside a @WasmSplit type"
            ]
        )
        #expect(
            diagnose("@WasmSplit struct S {\n  init(a: Int) {}\n  @WasmSplitIgnored func f() {}\n}").map(\.message) == [
                "@WasmSplitIgnored can only be applied to an initializer"
            ]
        )
        #expect(diagnose("@WasmSplit struct S {\n  init(a: Int) {}\n  @WasmSplitIgnored init() {}\n}").isEmpty)
    }

    // MARK: Helpers

    private func expandAndDiagnose(_ source: String) -> (String, [String]) {
        let file = Parser.parse(source: source)
        let context = BasicMacroExpansionContext(
            sourceFiles: [file: .init(moduleName: "TestModule", fullFilePath: "test.swift")])
        let expanded = file.expand(
            macroSpecs: macros,
            contextGenerator: { BasicMacroExpansionContext(sharingWith: context, lexicalContext: $0.allMacroLexicalContexts()) },
            indentationWidth: .spaces(4)
        )
        return (expanded.description, context.diagnostics.map(\.message))
    }

    private func expandedLines(_ source: String) -> [String] {
        expand(source).split(separator: "\n").map { String($0.drop { $0 == " " }) }
    }

    private func expand(_ source: String) -> String {
        let (expanded, diagnostics) = expandAndDiagnose(source)
        #expect(diagnostics.isEmpty)
        return expanded
    }

    private struct Message: Equatable { var message: String }

    private func diagnose(_ source: String) -> [Message] { expandAndDiagnose(source).1.map(Message.init) }
}
