/// Moves a function, or a type's initializers, and everything only they reach, into a lazily loaded wasm module named
/// after the declaration. The declaration itself is unchanged: the split point is the generated `$Name`.
///
/// ```swift
/// @WasmSplit
/// func importCSV(_ url: URL) async throws(ImportError) -> Table { ... }
///
/// @WasmSplit(as: AnyView.self)
/// struct SettingsPage: View {
///     init(user: User) { ... }                          // split point
///     @WasmSplitIgnored init(preview: Bool) { ... }      // ordinary initializer
/// }
///
/// // Call now: the declaration's parameters, loading the module first if needed.
/// let table = try await $importCSV.call(url)            // throws WasmSplitLoadError or ImportError
/// $SettingsPage.callIfAvailable(user: user)             // sync: AnyView?, nil until the module is loaded
///
/// // Make later: the arguments stored in a lazy value (no closure), e.g. a route's page.
/// let page = $SettingsPage(user: user)                   // a WasmSplitLazy<AnyView>
/// page.makeIfAvailable()                                 // AnyView(SettingsPage(user: user)), built in the split module
/// try await page.make()
///
/// $SettingsPage.prefetch()                               // download only, e.g. on hover
/// ```
///
/// The plain name loads the module if needed; `…IfAvailable` never waits and is `nil` until it is loaded (as with
/// `Mutex.withLock` / `withLockIfAvailable`). `call` and `callIfAvailable` keep the declaration's parameters,
/// defaults, effects and access; `call` adds the load (`async`, and ``WasmSplitLoadError``, or untyped `throws` for a
/// throwing declaration). Calling the declaration directly keeps it in main: only calls through `$Name` are lazy. The
/// generated code takes the module's default isolation, as the declaration does; a declaration isolated differently
/// isn't supported yet.
///
/// The lazy value `$Name(…)` exists when the declaration (every split initializer) is sync, non-throwing and has one
/// result type: it is a ``WasmSplitLazy``. Effectful declarations are only called through `call`, so the load error
/// and their own errors are never mixed into a stored value.
///
/// Requirements: a free function or a non-generic struct or final class at file scope; named, non-`inout`,
/// non-variadic parameters; no generic parameters; distinct argument labels per initializer. Names must be unique
/// within a Swift module. Inits in extensions and memberwise initializers aren't split points. On non-wasm platforms
/// `$Name` calls the declaration directly.
@attached(peer, names: prefixed(_wasmSplitExport_), prefixed(_wasmSplitImport_), prefixed(`$`))
public macro WasmSplit() = #externalMacro(module: "WasmSplitMacros", type: "WasmSplitMacro")

/// ``WasmSplit()`` for a type whose values leave the split module as `Erased`: `$Name`'s calls return
/// `Erased(Name(…))`, built in the split module.
///
/// Erase a type whose use would pull its code back into main, e.g. views (`AnyView`: main mounts and patches it through
/// its witness class, so none of the view's specialized code stays in main) or classes, whose vtables live in main. In
/// Embedded Swift, naming a type costs nothing, so most structs don't need this: only the code main calls on them stays
/// in main.
@attached(peer, names: prefixed(_wasmSplitExport_), prefixed(_wasmSplitImport_), prefixed(`$`))
public macro WasmSplit<Erased>(as erased: Erased.Type) = #externalMacro(module: "WasmSplitMacros", type: "WasmSplitMacro")

/// Keeps an initializer of a ``WasmSplit()`` type an ordinary, non-split initializer.
@attached(peer)
public macro WasmSplitIgnored() = #externalMacro(module: "WasmSplitMacros", type: "WasmSplitIgnoredMacro")

/// A split point: the `$Name` that ``WasmSplit()`` generates, with static `call(…)` and `callIfAvailable(…)` per
/// declaration.
public protocol WasmSplitPoint {
    /// The module the declaration moved into.
    static var module: WasmSplitModule { get }
}

extension WasmSplitPoint {
    /// Downloads and instantiates the module unless it is loaded already. See ``WasmSplitModule/load()``.
    nonisolated(nonsending) public static func load() async throws(WasmSplitLoadError) { try await module.load() }

    /// Starts downloading and compiling the module without running anything, e.g. on hover. Returns at once.
    public static func prefetch() { module.prefetch() }

    /// Whether the module is loaded. See ``WasmSplitModule/isLoaded``.
    public static var isLoaded: Bool { module.isLoaded }
}

/// A lazily loadable value: `$Name(…)`, a split declaration with its arguments stored, made in its module once that is
/// loaded.
///
/// ```swift
/// let page = $SettingsPage(user: user)
/// page.module.prefetch()                          // download only
/// if let view = page.makeIfAvailable() { view }   // in a view's body: no suspension once loaded
/// let view = try await page.make()               // or: load if needed, then make
/// ```
public protocol WasmSplitLazy<Value>: WasmSplitPoint {
    associatedtype Value

    /// ``WasmSplitPoint/module``, for a value whose type is erased.
    var module: WasmSplitModule { get }

    /// Makes the value in the module if that is loaded (again on each call), `nil` otherwise.
    func makeIfAvailable() -> Value?

    /// Loads the module if needed (see ``WasmSplitModule/load()``), then makes the value.
    nonisolated(nonsending) func make() async throws(WasmSplitLoadError) -> Value
}

extension WasmSplitLazy {
    public var module: WasmSplitModule { Self.module }

    nonisolated(nonsending) public func make() async throws(WasmSplitLoadError) -> Value {
        try await Self.module.load()
        // Loaded now, and modules are never unloaded.
        return makeIfAvailable()!
    }
}

/// A split module: the one a ``WasmSplit()`` function or type moved into. Only the macros create these, as
/// `$Name.module`.
public struct WasmSplitModule: Sendable, Equatable {
    /// Its file name stem, as the loader knows it. A `StaticString`: passed to JS and compared without allocating
    /// (`String` comparison would need the Unicode tables in Embedded Swift).
    let rawName: StaticString

    /// For the macro expansion only.
    public init(_macroName name: StaticString) { rawName = name }

    /// The module's name: the function's or the type's.
    public var name: String { rawName.withUTF8Buffer { String(decoding: $0, as: UTF8.self) } }

    /// Downloads and instantiates the module (and the chunks it depends on) unless it is loaded already. Returns
    /// without suspending once loaded; after a failure, the next call retries.
    nonisolated(nonsending) public func load() async throws(WasmSplitLoadError) {
        #if arch(wasm32)
        if isLoaded { return }
        let ok = await withUnsafeContinuation { (continuation: UnsafeContinuation<Bool, Never>) in
            // A continuation is a single pointer, so it travels through JS as the context value.
            _wasmSplitLoad(
                rawName.utf8Start,
                rawName.utf8CodeUnitCount,
                unsafeBitCast(continuation, to: UnsafeMutableRawPointer.self)
            )
        }
        guard ok else { throw WasmSplitLoadError(module: self) }
        if !isLoaded { Self.loaded.append(self) }
        #endif
    }

    /// Starts downloading and compiling the module without running anything, e.g. on hover. Returns at once.
    public func prefetch() {
        #if arch(wasm32)
        if !isLoaded { _wasmSplitPrefetch(rawName.utf8Start, rawName.utf8CodeUnitCount) }
        #endif
    }

    /// Modules are equal if their names are; compared without allocating (`String` comparison would need the
    /// Unicode tables in Embedded Swift).
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawName.utf8CodeUnitCount == rhs.rawName.utf8CodeUnitCount
            && (lhs.rawName.utf8Start == rhs.rawName.utf8Start || lhs.nameBytes.elementsEqual(rhs.nameBytes))
    }

    private var nameBytes: UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: rawName.utf8Start, count: rawName.utf8CodeUnitCount)
    }

    /// Whether the module is loaded, so its split points can be called. Off wasm, always true. Not
    /// observable: a view that renders differently once a module loads needs its own state to re-render.
    public var isLoaded: Bool {
        #if arch(wasm32)
        Self.loaded.contains(self)
        #else
        true
        #endif
    }

    #if arch(wasm32)
    /// Modules known to be loaded: later loads skip the JS round trip and the suspension.
    nonisolated(unsafe) private static var loaded: [WasmSplitModule] = []
    #endif
}

/// A split module could not be loaded (network error, missing file, ...). Loading again retries.
public struct WasmSplitLoadError: Error, CustomStringConvertible {
    public let module: WasmSplitModule

    public var description: String { "wasm-split: failed to load the module \(module.name)" }
}

#if arch(wasm32)
@_extern(wasm, module: "__wasm_split", name: "load")
private func _wasmSplitLoad(_ name: UnsafePointer<UInt8>, _ length: Int, _ context: UnsafeMutableRawPointer)

@_extern(wasm, module: "__wasm_split", name: "prefetch")
private func _wasmSplitPrefetch(_ name: UnsafePointer<UInt8>, _ length: Int)

/// Called by the loader (`hooks.js`) when a load started by ``WasmSplitModule/load()`` finishes.
@_expose(wasm, "__wasm_split_resume")
@_cdecl("__wasm_split_resume")
public func _wasmSplitResume(_ context: UnsafeMutableRawPointer, _ ok: Int32) {
    unsafeBitCast(context, to: UnsafeContinuation<Bool, Never>.self).resume(returning: ok != 0)
}
#endif

// MARK: Support for the macro expansion (not API)

/// Calls a split point's import: moves `arguments` into the split module and returns what it built (the value, or a
/// thunk for `async` or `throws` declarations).
@inline(__always)
public func _wasmSplitCall<Arguments, Result>(
    _ arguments: consuming Arguments,
    _ entry: (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Void
) -> Result {
    var argumentSlot = Optional(arguments)
    var resultSlot: Result? = nil
    withUnsafeMutablePointer(to: &argumentSlot) { argumentPointer in
        withUnsafeMutablePointer(to: &resultSlot) { resultPointer in
            entry(UnsafeMutableRawPointer(argumentPointer), UnsafeMutableRawPointer(resultPointer))
        }
    }
    return resultSlot.take()!
}

/// Split-module side of ``_wasmSplitCall(_:_:)``: takes ownership of the arguments.
@inline(__always)
public func _wasmSplitTakeArguments<Arguments>(_ pointer: UnsafeMutableRawPointer) -> Arguments {
    pointer.assumingMemoryBound(to: Optional<Arguments>.self).pointee.take()!
}

/// Split-module side of ``_wasmSplitCall(_:_:)``: hands the result back to the caller.
@inline(__always)
public func _wasmSplitStoreResult<Result>(_ result: consuming Result, _ pointer: UnsafeMutableRawPointer) {
    pointer.assumingMemoryBound(to: Optional<Result>.self).pointee = result
}
