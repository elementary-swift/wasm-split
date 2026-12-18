import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

/// `@WasmSplitIgnored` on an initializer of a `@WasmSplit` type keeps it an ordinary initializer.
struct WasmSplitIgnoredMacro: PeerMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        if !declaration.is(InitializerDeclSyntax.self) {
            context.diagnose(MacroError(node, "@WasmSplitIgnored can only be applied to an initializer").diagnostic)
        } else if let enclosing = context.lexicalContext.first?.asProtocol((any WithAttributesSyntax).self),
            enclosing.attributes.contains(where: { SplitPointCode.isAttribute($0, named: "WasmSplit") })
        {
            // Inside a @WasmSplit type: fine.
        } else {
            context.diagnose(MacroError(node, "@WasmSplitIgnored has no effect outside a @WasmSplit type").diagnostic)
        }
        return []
    }
}

/// `@WasmSplit` on a file-scope struct or final class: each initializer declared in its body (except
/// `@WasmSplitIgnored` ones) is an entry of `$T`, returning `T`, or `E` for `@WasmSplit(as: E.self)`.
struct SplitType {
    /// Also the split module's name.
    let typeName: String
    let hash: String
    /// The access of `$T`: that of the most visible split initializer, capped by the type's.
    let access: String
    /// `@available` attributes of the type and its split initializers (which all share theirs), for the export and
    /// `$T`.
    let availability: String
    let entries: [SplitPointCode.Entry]

    init(node: AttributeSyntax, declaration: some SyntaxProtocol, context: some MacroExpansionContext) throws(MacroError) {
        let name: TokenSyntax
        let members: MemberBlockSyntax
        let generics: GenericParameterClauseSyntax?
        let modifiers: DeclModifierListSyntax
        let attributes: AttributeListSyntax
        if let decl = declaration.as(StructDeclSyntax.self) {
            (name, members, generics, modifiers, attributes) =
                (decl.name, decl.memberBlock, decl.genericParameterClause, decl.modifiers, decl.attributes)
        } else if let decl = declaration.as(ClassDeclSyntax.self) {
            guard decl.modifiers.contains(where: { $0.name.tokenKind == .keyword(.final) }) else {
                throw MacroError(decl.name, "@WasmSplit requires a final class")
            }
            (name, members, generics, modifiers, attributes) =
                (decl.name, decl.memberBlock, decl.genericParameterClause, decl.modifiers, decl.attributes)
        } else {
            throw MacroError(node, "@WasmSplit can only be applied to a function with a body, a struct or a final class")
        }
        let typeName = name.identifier?.name ?? name.trimmedDescription.replacing("`", with: "")
        self.typeName = typeName
        // A file-scope `private` type counts as `fileprivate`.
        let typeAccessRank = max(SplitPointCode.accessRank(SplitPointCode.access(modifiers)?.name.text), 1)

        if let enclosing = context.lexicalContext.first {
            throw MacroError(node, "@WasmSplit requires a type at file scope", note: (enclosing, "declared inside this"))
        }
        if let generics { throw MacroError(generics, "@WasmSplit does not support generic types") }
        let erased = try Self.erasedType(node)

        var entries: [SplitPointCode.Entry] = []
        var widestRank = 0
        var seenLabels: Set<String> = []
        // One export serves every initializer and `@available` can't become an `#available` check in general, so the
        // split initializers must share their availability.
        var initializerAvailability: String? = nil
        for member in members.members {
            guard let initializer = member.decl.as(InitializerDeclSyntax.self),
                !initializer.attributes.contains(where: { SplitPointCode.isAttribute($0, named: "WasmSplitIgnored") })
            else { continue }
            if let generics = initializer.genericParameterClause {
                throw MacroError(generics, "@WasmSplit does not support generic initializers; mark it @WasmSplitIgnored")
            }
            let parameters = try SplitPointCode.parameters(initializer.signature.parameterClause)
            guard seenLabels.insert(parameters.map { ($0.label ?? "_") + ":" }.joined()).inserted else {
                throw MacroError(initializer, "@WasmSplit needs distinct argument labels per initializer; mark one @WasmSplitIgnored")
            }
            let access = SplitPointCode.access(initializer.modifiers)
            if let access, access.name.text == "private" {
                // The generated export is a file-scope function, which can't see a private member.
                throw MacroError(access, "@WasmSplit can't split a private initializer; make it fileprivate, or mark it @WasmSplitIgnored")
            }
            // The initializer's own access, but no wider than the type's, since `$T` is at file scope.
            let rank = min(SplitPointCode.accessRank(access?.name.text), typeAccessRank)
            widestRank = max(widestRank, rank)

            let available = SplitPointCode.attributes(initializer.attributes, named: "available")
            if let initializerAvailability, available != initializerAvailability {
                throw MacroError(
                    initializer,
                    "@WasmSplit needs the same @available on every split initializer; mark this one @WasmSplitIgnored, or move the attribute to the type"
                )
            }
            initializerAvailability = available

            let effects = try SplitPointCode.effects(initializer.signature.effectSpecifiers)
            let isFailable = initializer.optionalMark != nil
            let make = "\(typeName)(\(parameters.map(\.argument).joined(separator: ", ")))"
            // The value leaves the split module erased. `try`/`await` go in front of the whole expression.
            let call =
                if let erased { isFailable ? "(\(make)).map { \(erased)($0) }" : "\(erased)(\(make))" } else { make }
            entries.append(
                SplitPointCode.Entry(
                    parameters: parameters,
                    isAsync: effects.isAsync,
                    throwsClause: effects.throwsClause,
                    resultType: (erased ?? typeName) + (isFailable ? "?" : ""),
                    access: SplitPointCode.modifier(rank: rank),
                    call: call
                )
            )
        }
        guard !entries.isEmpty else {
            throw MacroError(name, "@WasmSplit needs an initializer declared in the type's body (memberwise initializers aren't split)")
        }
        self.entries = entries
        availability = SplitPointCode.attributes(attributes, named: "available") + (initializerAvailability ?? "")
        access = SplitPointCode.modifier(rank: widestRank)

        guard SplitPointCode.isValidModuleName(typeName) else {
            throw MacroError(name, "@WasmSplit names the module after the type: use only ASCII letters, digits and '_'")
        }
        hash = SplitPointCode.hash("\(SplitPointCode.fileID(of: declaration, in: context))|\(typeName).init")
    }

    /// `E` of `@WasmSplit(as: E.self)`, or nil for `@WasmSplit`.
    private static func erasedType(_ node: AttributeSyntax) throws(MacroError) -> String? {
        guard let arguments = node.arguments else { return nil }
        guard case .argumentList(let list) = arguments, list.count == 1, let argument = list.first,
            argument.label?.text == "as",
            let member = argument.expression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "self",
            let base = member.base
        else {
            throw MacroError(arguments, "@WasmSplit(as:) takes a type, e.g. @WasmSplit(as: AnyView.self)")
        }
        return base.trimmedDescription
    }

    func peers() -> [DeclSyntax] {
        SplitPointCode.peers(name: typeName, hash: hash, access: access, availability: availability, entries: entries)
    }
}
