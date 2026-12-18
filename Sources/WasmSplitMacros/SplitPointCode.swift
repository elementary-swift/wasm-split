import SwiftSyntax
import SwiftSyntaxMacros

/// What `@WasmSplit` generates the same way for functions and types: the export/import pair and the `$Name` split
/// point, from a list of entries (the function, or each split initializer).
enum SplitPointCode {
    struct Parameter {
        var label: String?  // nil for `_`
        var name: String
        /// Without ownership specifiers or `@escaping`: the type of the argument tuple's element.
        var type: String
        var isEscaping = false
        var defaultValue: String? = nil

        /// The parameter as declared again on a generated function, e.g. `_ count: Int = 1`.
        var declaration: String {
            let labelPrefix = label == nil ? "_ " : label == name ? "" : label! + " "
            return "\(labelPrefix)\(name): \(isEscaping ? "@escaping " : "")\(type)\(defaultValue.map { " = " + $0 } ?? "")"
        }

        /// The argument in a call, e.g. `count` or `user: user`.
        var argument: String { (label.map { $0 + ": " } ?? "") + name }
    }

    /// One declaration behind a split point (the function, or one initializer): its static `call`/`callIfAvailable`, its
    /// lazy-value initializer, and the case of the export that serves it.
    struct Entry {
        var parameters: [Parameter]
        var isAsync: Bool
        /// `throws`, `throws(E)` or empty: what the declaration throws.
        var throwsClause: String
        /// What the caller gets, e.g. `Table` or `AnyView?`.
        var resultType: String
        /// The access modifier of the generated calls and initializer, with a trailing space (empty for internal).
        var access: String
        /// `@discardableResult` copied from the declaration, followed by a space.
        var attributes: String = ""
        /// Builds the result from the arguments, without `try`/`await`, e.g. `f(a: a)`.
        var call: String

        var hasEffects: Bool { isAsync || !throwsClause.isEmpty }
        /// `try await `, `await `, `try ` or empty.
        var effectsPrefix: String { (throwsClause.isEmpty ? "" : "try ") + (isAsync ? "await " : "") }
        /// `async throws(E)`, as written after a parameter list.
        var effects: String { [isAsync ? "async" : "", throwsClause].filter { !$0.isEmpty }.joined(separator: " ") }
        /// What the split module hands back for an effectful entry: `() async throws(E) -> Result`.
        var thunkType: String { "() \(effects) -> \(resultType)" }
        /// The effects of `call`: it loads first, so it is `async`, and throws `WasmSplitLoadError` or, for a
        /// throwing declaration, either error (untyped).
        var callEffects: String { throwsClause.isEmpty ? "async throws(WasmSplitLoadError)" : "async throws" }

    }

    /// The export (in the split module), the import (its marker in main) and `struct $Name`: a ``WasmSplitPoint``, and a
    /// ``WasmSplitLazy`` when the declaration is sync and non-throwing.
    ///
    /// The export is internal: a private `@_cdecl` symbol gets local binding when the module is emitted as one object
    /// file, and wasm-ld never exports local symbols (`@used` doesn't change the binding). Peer macros can't introduce
    /// arbitrary names at file scope, so the name can't carry the hash. `@_cdecl` functions can't be overloaded, so one
    /// export serves every entry, picked by `_wsSelector`.
    ///
    /// `availability` is the declaration's `@available` attributes, each followed by a space: the export and `$Name`
    /// reference the declaration, so they carry it, and `$Name`'s members inherit it.
    static func peers(name: String, hash: String, access: String, availability: String, entries: [Entry]) -> [DeclSyntax] {
        let exportSymbol = symbol(module: name, kind: "export", hash: hash)
        let importSymbol = symbol(module: name, kind: "import", hash: hash)
        let importName = "_wasmSplitImport_" + name
        // A plain entry stores its result; an effectful one stores a thunk that main runs. Either is bound to a typed
        // `let` first: passing a capturing `throws(E)` closure literal straight into the generic
        // `_wasmSplitStoreResult` crashes Swift 6.4's SIL ownership verifier.
        let cases = entries.enumerated().map { index, entry in
            let store =
                entry.hasEffects
                ? "let _wsBody: \(entry.thunkType) = { \(entry.effectsPrefix)\(entry.call) }\n    _wasmSplitStoreResult(_wsBody, _wsResult)"
                : "let _wsValue: \(entry.resultType) = \(entry.call)\n    _wasmSplitStoreResult(_wsValue, _wsResult)"
            return "case \(index):\n    \(takeArguments(entry.parameters))\n    \(store)"
        }
        let split: DeclSyntax = """
            #if arch(wasm32)
            @_expose(wasm, "\(raw: exportSymbol)")
            @_cdecl("\(raw: exportSymbol)")
            \(raw: availability)func _wasmSplitExport_\(raw: name)(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer) {
                switch _wsSelector {
                \(raw: continuationIndented(cases.joined(separator: "\n"), by: 4))
                default:
                    fatalError("wasm-split: unknown entry")
                }
            }

            @_extern(wasm, module: "__wasm_split", name: "\(raw: importSymbol)")
            fileprivate func \(raw: importName)(_ _wsSelector: Int32, _ _wsArguments: UnsafeMutableRawPointer, _ _wsResult: UnsafeMutableRawPointer)
            #endif
            """

        // A `private` member of a file-scope `private` struct would be hidden from the rest of the file, so members of
        // a file-private struct take no modifier (the struct already limits them to the file).
        let isFilePrivate = access == "private " || access == "fileprivate "
        func memberAccess(_ memberAccess: String) -> String { isFilePrivate ? "" : memberAccess }

        // A sync, non-throwing declaration has a lazy value: `$Name(args)` stores the arguments (an enum case, no
        // closure) and makes the result later, as a `WasmSplitLazy<Result>`.
        let first = entries[0]
        let isLazy = entries.allSatisfy { !$0.hasEffects && $0.resultType == first.resultType }

        // No isolation of its own: like code written next to the declaration, everything takes the module's default
        // isolation, as the declaration does. Only `module` is explicitly nonisolated, so the statics work anywhere.
        var members = ["\(memberAccess(access))nonisolated static var module: WasmSplitModule { WasmSplitModule(_macroName: \"\(name)\") }"]
        for (index, entry) in entries.enumerated() {
            let parameters = entry.parameters.map(\.declaration).joined(separator: ", ")
            let forwarded = entry.parameters.map(\.argument).joined(separator: ", ")
            let attributes = entry.attributes
            let callIfAvailableEffects = entry.effects.isEmpty ? "" : entry.effects + " "
            members.append(
                """
                \(attributes)\(memberAccess(entry.access))static func call(\(parameters)) \(entry.callEffects) -> \(entry.resultType) {
                    try await Self.module.load()
                    return \(entry.effectsPrefix)_wsCall\(index)(\(forwarded))
                }
                """
            )
            members.append(
                """
                \(attributes)\(memberAccess(entry.access))static func callIfAvailable(\(parameters)) \(callIfAvailableEffects)-> \(entry.resultType)? {
                    guard Self.module.isLoaded else { return nil }
                    return \(entry.effectsPrefix)_wsCall\(index)(\(forwarded))
                }
                """
            )
            let callImport = "_wasmSplitCall(\(argumentTuple(entry.parameters))) { \(importName)(\(index), $0, $1) }"
            let wasmCall =
                entry.hasEffects
                ? "let _wsThunk: \(entry.thunkType) = \(callImport)\n    return \(entry.effectsPrefix)_wsThunk()"
                : "return \(callImport) as \(entry.resultType)"
            let helperParameters = entry.parameters.map { p in
                var p = p; p.defaultValue = nil; return p.declaration
            }
            .joined(separator: ", ")
            members.append(
                """
                \(attributes)private static func _wsCall\(index)(\(helperParameters)) \(callIfAvailableEffects)-> \(entry.resultType) {
                    #if arch(wasm32)
                    \(wasmCall)
                    #else
                    return \(entry.effectsPrefix)\(entry.call)
                    #endif
                }
                """
            )
        }

        if isLazy {
            let cases = entries.enumerated().map { index, entry in
                entry.parameters.isEmpty ? "case e\(index)" : "case e\(index)(\(entry.parameters.map(\.type).joined(separator: ", ")))"
            }
            members.append("private enum _WsArguments {\n    \(cases.joined(separator: "\n    "))\n}")
            members.append("private let _wsArguments: _WsArguments")
            for (index, entry) in entries.enumerated() {
                let names = entry.parameters.map(\.name).joined(separator: ", ")
                let value = entry.parameters.isEmpty ? ".e\(index)" : ".e\(index)(\(names))"
                members.append(
                    """
                    \(memberAccess(entry.access))init(\(entry.parameters.map(\.declaration).joined(separator: ", "))) {
                        _wsArguments = \(value)
                    }
                    """
                )
            }
            // The stored arguments, forwarded to the static `callIfAvailable` for their case.
            let makeCases = entries.enumerated().map { index, entry in
                let names = entry.parameters.map(\.name).joined(separator: ", ")
                let pattern = entry.parameters.isEmpty ? ".e\(index)" : "let .e\(index)(\(names))"
                let arguments = entry.parameters.map(\.argument).joined(separator: ", ")
                return "case \(pattern):\n    return Self.callIfAvailable(\(arguments))"
            }
            members.append(
                """
                \(first.attributes)\(memberAccess(access))func makeIfAvailable() -> \(first.resultType)? {
                    \(continuationIndented("switch _wsArguments {\n\(makeCases.joined(separator: "\n"))\n}", by: 4))
                }
                """
            )
        } else {
            // Effectful, or results differ: no lazy value, only the static calls.
            members.append("private init() {}")
        }

        let body = continuationIndented(members.joined(separator: "\n\n"), by: 4)
        // `WasmSplitPoint` is explicitly nonisolated: with a default actor isolation, the conformance would be inferred
        // as isolated, and `prefetch()` etc. couldn't be used off that actor.
        let conformance = isLazy ? "nonisolated WasmSplitPoint, WasmSplitLazy" : "nonisolated WasmSplitPoint"
        let point: DeclSyntax = "\(raw: availability)\(raw: access)struct $\(raw: name): \(raw: conformance) {\n    \(raw: body)\n}"
        return [split, point]
    }

    static func parameter(_ parameter: FunctionParameterSyntax) throws(MacroError) -> Parameter {
        let internalName = parameter.secondName ?? parameter.firstName
        guard internalName.tokenKind != .wildcard else {
            throw MacroError(parameter, "@WasmSplit requires named parameters; the arguments are forwarded to the split module")
        }
        if let ellipsis = parameter.ellipsis {
            throw MacroError(ellipsis, "@WasmSplit does not support variadic parameters")
        }
        var type = parameter.type
        var isEscaping = false
        // Ownership specifiers and `@escaping` don't apply to a tuple element; the arguments are copied into one.
        if let attributed = type.as(AttributedTypeSyntax.self) {
            for specifier in attributed.specifiers {
                let text = specifier.trimmedDescription
                if text == "inout" || text.hasPrefix("isolated") {
                    throw MacroError(specifier, "@WasmSplit does not support '\(text)' parameters")
                }
            }
            var kept: [String] = []
            for attribute in attributed.attributes {
                let text = attribute.trimmedDescription
                if text == "@autoclosure" { throw MacroError(attribute, "@WasmSplit does not support '@autoclosure' parameters") }
                if text == "@escaping" { isEscaping = true } else { kept.append(text) }
            }
            type =
                kept.isEmpty
                ? attributed.baseType : TypeSyntax(stringLiteral: (kept + [attributed.baseType.trimmedDescription]).joined(separator: " "))
        }
        if let some = type.as(SomeOrAnyTypeSyntax.self), some.someOrAnySpecifier.tokenKind == .keyword(.some) {
            throw MacroError(some, "@WasmSplit does not support 'some' parameters (they are generic)")
        }
        let label = parameter.firstName.tokenKind == .wildcard ? nil : parameter.firstName.text
        return Parameter(
            label: label,
            name: internalName.text,
            type: type.trimmedDescription,
            isEscaping: isEscaping,
            defaultValue: parameter.defaultValue?.value.trimmedDescription
        )
    }

    static func parameters(_ clause: FunctionParameterClauseSyntax) throws(MacroError) -> [Parameter] {
        var parameters: [Parameter] = []
        for parameter in clause.parameters { parameters.append(try Self.parameter(parameter)) }
        return parameters
    }

    /// The `async` and throws clause of a declaration, as an entry stores them.
    static func effects(_ specifiers: FunctionEffectSpecifiersSyntax?) throws(MacroError) -> (isAsync: Bool, throwsClause: String) {
        if let clause = specifiers?.throwsClause, clause.throwsSpecifier.tokenKind == .keyword(.rethrows) {
            throw MacroError(clause, "@WasmSplit does not support 'rethrows'")
        }
        return (specifiers?.asyncSpecifier != nil, specifiers?.throwsClause?.trimmedDescription ?? "")
    }

    /// The arguments as the value `_wasmSplitCall` moves into the split module: `()`, `a`, or `(a, b)`.
    static func argumentTuple(_ parameters: [Parameter]) -> String {
        parameters.count == 1 ? parameters[0].name : "(" + parameters.map(\.name).joined(separator: ", ") + ")"
    }

    /// The export's first statement: takes ownership of the arguments `_wasmSplitCall` passed.
    static func takeArguments(_ parameters: [Parameter]) -> String {
        switch parameters.count {
        case 0: "_ = _wsArguments"
        case 1: "let \(parameters[0].name): \(parameters[0].type) = _wasmSplitTakeArguments(_wsArguments)"
        default:
            "let (\(parameters.map(\.name).joined(separator: ", "))): (\(parameters.map(\.type).joined(separator: ", "))) = _wasmSplitTakeArguments(_wsArguments)"
        }
    }

    /// Module names become file names, so they are limited to portable characters.
    static func isValidModuleName(_ value: String) -> Bool {
        !value.isEmpty
            && value.unicodeScalars.allSatisfy {
                switch $0 {
                case "a"..."z", "A"..."Z", "0"..."9", "_": true
                default: false
                }
            }
    }

    /// The declaration's attributes named `names`, each followed by a space. Only `@discardableResult` (on the calls)
    /// and `@available` (on the export and `$Name`) are copied: isolation comes from the module's default, as the
    /// declaration's.
    static func attributes(_ attributes: AttributeListSyntax, named names: String...) -> String {
        attributes.filter { element in names.contains { isAttribute(element, named: $0) } }
            .map { $0.trimmedDescription + " " }.joined()
    }

    /// Whether `element` is the attribute `name`, written plain or qualified with the `WasmSplit` module.
    static func isAttribute(_ element: AttributeListSyntax.Element, named name: String) -> Bool {
        guard case .attribute(let attribute) = element else { return false }
        let text = attribute.attributeName.trimmedDescription
        return text == name || text == "WasmSplit." + name
    }

    /// The marker name the splitter pairs: `__wasm_split_00<module>00_<kind>_<hash>`.
    static func symbol(module: String, kind: String, hash: String) -> String { "__wasm_split_00\(module)00_\(kind)_\(hash)" }

    /// 128-bit FNV-1a (two 64-bit lanes) as 32 lowercase hex digits. Only needs to be stable within one build.
    static func hash(_ input: String) -> String {
        var lanes: (UInt64, UInt64) = (0xcbf2_9ce4_8422_2325, 0x6c62_272e_07bb_0142)
        for byte in input.utf8 {
            lanes.0 = (lanes.0 ^ UInt64(byte)) &* 0x100_0000_01b3
            lanes.1 = (lanes.1 ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        func hex(_ value: UInt64) -> String {
            let digits = String(value, radix: 16)
            return String(repeating: "0", count: 16 - digits.count) + digits
        }
        return hex(lanes.0) + hex(lanes.1)
    }

    /// `text` with every line after the first indented by `spaces`, for interpolating multi-line code at an indented
    /// position.
    static func continuationIndented(_ text: String, by spaces: Int) -> String {
        let indent = String(repeating: " ", count: spaces)
        return text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .map { $0.offset == 0 || $0.element.isEmpty ? String($0.element) : indent + $0.element }
            .joined(separator: "\n")
    }

    /// The Swift module of `node`'s file (the start of its `fileID`), or empty if unknown.
    static func moduleName(of node: some SyntaxProtocol, in context: some MacroExpansionContext) -> String {
        let fileID = fileID(of: node, in: context)
        guard let slash = fileID.firstIndex(of: "/") else { return "" }
        return String(fileID[..<slash])
    }

    /// `fileID` of `node`'s file, for the hash.
    static func fileID(of node: some SyntaxProtocol, in context: some MacroExpansionContext) -> String {
        context.location(of: node, at: .afterLeadingTrivia, filePathMode: .fileID)?
            .file.as(StringLiteralExprSyntax.self)?.representedLiteralValue ?? ""
    }

    /// The access modifier keyword of a declaration, if it has one (ignoring `private(set)`-style setters).
    static func access(_ modifiers: DeclModifierListSyntax) -> DeclModifierSyntax? {
        let keywords: Set<String> = ["open", "public", "package", "internal", "fileprivate", "private"]
        return modifiers.first { keywords.contains($0.name.text) && $0.detail == nil }
    }

    static func accessRank(_ access: String?) -> Int {
        ["private": 0, "fileprivate": 1, "internal": 2, "package": 3, "public": 4, "open": 4][access ?? "internal", default: 2]
    }

    /// The modifier for an access rank, with a trailing space (empty for internal).
    static func modifier(rank: Int) -> String {
        switch rank {
        case 0: "private "
        case 1: "fileprivate "
        case 3: "package "
        case 4: "public "
        default: ""
        }
    }
}
