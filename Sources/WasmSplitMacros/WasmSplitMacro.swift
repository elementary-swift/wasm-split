import SwiftCompilerPlugin
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

@main
struct WasmSplitPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [WasmSplitMacro.self, WasmSplitIgnoredMacro.self]
}

/// `@WasmSplit` on a free function `f`, or `@WasmSplit` / `@WasmSplit(as: E.self)` on a struct or final class `T` (then
/// every initializer declared in its body, except `@WasmSplitIgnored` ones). The declaration is left as it is; the split
/// module is named after it.
///
/// - Peers (file scope):
///   - `_wasmSplitExport_f(selector, arguments, result)`: exported as `__wasm_split_00f00_export_<hash>`. Calls the
///     function (or `T(…)`, or `E(T(…))`, for the initializer `selector`) and stores the result, or for an `async`
///     or `throws` declaration a thunk that does. Only the export references the declaration, so the splitter moves
///     both (and everything only they reach) into the split module.
///   - `_wasmSplitImport_f`: imported as `__wasm_split_00f00_import_<hash>`. `wasm-split.js` forwards it to the split
///     module's export once that is loaded.
///   - `struct $f`: `module`; per entry a static `call(…)` (loads first) and `callIfAvailable(…)` with the declaration's
///     signature, through a private helper that calls the import (on non-wasm platforms, the declaration directly).
///     If every entry is sync, non-throwing and has the same result, `$f` is also a `WasmSplitLazy`: an initializer
///     per entry stores the arguments as an enum case, and `makeIfAvailable()` forwards them. The generated code adds
///     no isolation: it takes the module's default, as the declaration does.
struct WasmSplitMacro: PeerMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        do {
            if declaration.is(FunctionDeclSyntax.self) {
                return try SplitFunction(node: node, declaration: declaration, context: context).peers()
            }
            return try SplitType(node: node, declaration: declaration, context: context).peers()
        } catch {
            context.diagnose(error.diagnostic)
            return []
        }
    }
}

// MARK: - Functions

struct SplitFunction {
    /// Also the split module's name.
    let name: String
    let hash: String
    let access: String
    /// `@available` attributes of the function, for the export and `$f`.
    let availability: String
    let entry: SplitPointCode.Entry

    init(node: AttributeSyntax, declaration: some DeclSyntaxProtocol, context: some MacroExpansionContext) throws(MacroError) {
        guard let function = declaration.as(FunctionDeclSyntax.self), function.body != nil else {
            throw MacroError(declaration, "@WasmSplit can only be applied to a function with a body, a struct or a final class")
        }
        name = function.name.identifier?.name ?? function.name.trimmedDescription.replacing("`", with: "")
        if let arguments = node.arguments {
            throw MacroError(arguments, "@WasmSplit(as:) erases a type's values; a function returns its own result type")
        }

        if let enclosing = context.lexicalContext.first {
            throw MacroError(node, "@WasmSplit requires a free function at file scope", note: (enclosing, "declared inside this"))
        }
        if let generics = function.genericParameterClause {
            throw MacroError(generics, "@WasmSplit does not support generic functions")
        }
        if let whereClause = function.genericWhereClause {
            throw MacroError(whereClause, "@WasmSplit does not support generic functions")
        }

        let signature = function.signature
        if let some = signature.returnClause?.type.as(SomeOrAnyTypeSyntax.self), some.someOrAnySpecifier.tokenKind == .keyword(.some) {
            throw MacroError(some, "@WasmSplit does not support opaque result types; return a concrete or erased type")
        }
        let effects = try SplitPointCode.effects(signature.effectSpecifiers)
        let parameters = try SplitPointCode.parameters(signature.parameterClause)
        guard SplitPointCode.isValidModuleName(name) else {
            throw MacroError(function.name, "@WasmSplit names the module after the function: use only ASCII letters, digits and '_'")
        }

        // `$f` is as visible as `f` (a file-scope `private` is `fileprivate`).
        let access = SplitPointCode.modifier(
            rank: max(SplitPointCode.accessRank(SplitPointCode.access(function.modifiers)?.name.text), 1)
        )
        self.access = access
        let attributes = SplitPointCode.attributes(function.attributes, named: "discardableResult")
        availability = SplitPointCode.attributes(function.attributes, named: "available")
        // Qualified with the module (`App::load(…)`): inside `$load`, a bare `load` would find its members first
        // (`call`, `load`, `module`, …). `::` can't be shadowed by a type named like the module.
        let module = SplitPointCode.moduleName(of: function, in: context)
        let qualifier = module.isEmpty ? "" : module + "::"
        let call = "\(qualifier)\(function.name.trimmedDescription)(\(parameters.map(\.argument).joined(separator: ", ")))"
        entry = SplitPointCode.Entry(
            parameters: parameters,
            isAsync: effects.isAsync,
            throwsClause: effects.throwsClause,
            resultType: signature.returnClause?.type.trimmedDescription ?? "Void",
            access: access,
            attributes: attributes,
            call: call
        )

        let labels = parameters.map { ($0.label ?? "_") + ":" }.joined()
        hash = SplitPointCode.hash("\(SplitPointCode.fileID(of: function, in: context))|\(name)(\(labels))")
    }

    func peers() -> [DeclSyntax] {
        SplitPointCode.peers(name: name, hash: hash, access: access, availability: availability, entries: [entry])
    }
}

// MARK: - Diagnostics

struct MacroError: Error {
    let diagnostic: Diagnostic

    init(_ node: some SyntaxProtocol, _ message: String, note: (node: Syntax, message: String)? = nil) {
        diagnostic = Diagnostic(
            node: node,
            message: Message(message: message, severity: .error, id: "error"),
            notes: note.map { [Note(node: $0.node, message: Message(message: $0.message, severity: .note, id: "note"))] } ?? []
        )
    }

    struct Message: DiagnosticMessage, NoteMessage {
        let message: String
        let severity: DiagnosticSeverity
        let id: String
        var diagnosticID: MessageID { MessageID(domain: "WasmSplitMacros", id: id) }
        var noteMessage: String { message }
        var noteID: MessageID { diagnosticID }
        var fixItID: MessageID { diagnosticID }
    }
}
