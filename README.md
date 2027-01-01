# wasm-split

> [!WARNING]
> Experimental. The API, CLI and output format may change in any release.

Code splitting for Embedded Swift web apps. Mark a function or view with `@WasmSplit`, and its code moves into a
separate `.wasm` file that is downloaded the first time it's used.

**Live demo: [wasm-split.examples.elementary.codes](https://wasm-split.examples.elementary.codes/)**

```swift
import WasmSplit

@WasmSplit
func importCSV(_ url: URL) async throws(ImportError) -> Table { ... }

@WasmSplit(as: AnyView.self)
@View struct SettingsPage {
    init(user: User) { ... }
    var body: some View { ... }
}

// Call now
let table = try await $importCSV.call(url)            // downloads App.importCSV.wasm once, then calls it
$SettingsPage.callIfAvailable(user: user)             // AnyView?, nil until loaded, never waits

// Make later: a stored value, e.g. a route's page
let page = $SettingsPage(user: user)                  // WasmSplitLazy<AnyView>
page.makeIfAvailable()                                // AnyView?
try await page.make()                                 // load if needed, then make

$SettingsPage.prefetch()                              // download + compile only, e.g. on hover
```

Build with JavaScriptKit's PackageToJS as usual, then split:

```sh
swift package --swift-sdk $SDK js -c release --no-optimize   # wasm-opt would drop the relocations the splitter needs
swift package wasm-split    # → .build/plugins/WasmSplitPlugin/outputs/Package
```

The output is a drop-in for PackageToJS's: the page loads the app with the same `init()`, and split modules are fetched
on their own. Without the second step the app runs too, unsplit, e.g. in debug builds.

## Demo

[`Examples/LazyDemo`](Examples/LazyDemo), [live here](https://wasm-split.examples.elementary.codes/): an ElementaryUI app where every page is its own module.

| gzip, after `wasm-opt` | |
| --- | --- |
| unsplit `App.wasm` | 516 KB at startup |
| split `App.wasm` | 169 KB at startup |
| home page | 15 KB at startup on `/` |
| other pages | 106–179 KB on first visit, 2 files in parallel |

```sh
cd Examples/LazyDemo && npm install && npm run build && npm run preview
```

## Setup

```swift
.executableTarget(
    name: "App",
    dependencies: [.product(name: "WasmSplit", package: "wasm-split")],
    swiftSettings: [.enableExperimentalFeature("Extern")],                // the macro emits @_extern(wasm) imports
    linkerSettings: [.unsafeFlags(["-Xlinker", "--emit-relocs"])]          // keep the relocations for the splitter
)
```

Needs JavaScriptKit 0.67 or later: its PackageToJS adds the loader that comes with `WasmSplit`. `swift package wasm-split`
copies the package, splits `App.wasm` and runs `wasm-opt -Os` on every file. Leave out `--emit-relocs` if you ship an
unsplit build: `wasm-opt` keeps the relocation sections.

## API

```swift
// @WasmSplit on a free function, or on a file-scope, non-generic struct or final class,
// generates a peer `$Name`. Each split declaration is its own module, App.<Name>.wasm.
// Parameters must be named, non-inout, non-variadic; no generics or opaque results;
// names are unique per Swift module.
@WasmSplit
func importCSV(_ url: URL, delimiter: Character = ",") async throws(ImportError) -> Table { ... }

// as: erases values to AnyView(value), built inside the split module. Views need it,
// or main names the view and keeps its specialized code. Any E with init(_:) works.
@WasmSplit(as: AnyView.self)
@View struct SettingsPage {
    init(user: User) { ... }          // every init gets a $SettingsPage counterpart (labels must differ)
    @WasmSplitIgnored
    init() { ... }                    // ...unless opted out
    var body: some View { ... }
}

// $Name mirrors the declaration: labels, defaults (copied as written, so qualify type members),
// effects, access, @discardableResult, @available. No isolation is added.

// call: the declaration's signature, plus loading. Adds async throws(WasmSplitLoadError),
// or untyped throws if the declaration already throws.
let table = try await $importCSV.call(url)

// callIfAvailable: the exact signature, but returns Result?; nil until loaded.
let view: AnyView? = $SettingsPage.callIfAvailable(user: user)

// init: stores the arguments (an enum case, no closure) to build later.
// Only for sync, non-throwing declarations.
let page = $SettingsPage(user: user)  // some WasmSplitLazy<AnyView>
page.makeIfAvailable()                // AnyView?, nil until loaded
try await page.make()                 // load first, then build

// The module itself (WasmSplitModule), also on $Name directly.
$SettingsPage.module
try await $SettingsPage.load()
$SettingsPage.prefetch()              // download + compile only
$SettingsPage.isLoaded

// Only calls through $Name are lazy: calling importCSV directly keeps it in main.
// Off wasm, $Name calls the declaration directly.
```

Loading UI is the app's job. The demo's [`LazyPage`](Examples/LazyDemo/Sources/App/LazyPage.swift) (~50 lines) shows
`page.makeIfAvailable()` directly in `body` once loaded, and until then a notice that loads the module in `.task(id:)`
with retry:

```swift
switch route {
case .guide: LazyPage($GuidePage())
case .analytics: LazyPage($AnalyticsPage(orderCount: 8_000, seed: 2026))
}
```

## How it works

1. The macro emits a linked pair per split point: an export `__wasm_split_00<module>00_export_<hash>` that calls the
   declaration, and an import `…_import_<hash>` that `$Name` calls through. One export per declaration, an `Int32`
   selector per init.
2. Linked with `--emit-relocs`, the binary keeps symbols and code/data relocations. The splitter builds a dependency
   graph from them (plus GOT accesses, cross-checked against decoded calls). A function moves out only if nothing left
   in main reaches it.
3. **Stable-index split:** main keeps every function index, table slot, global and data address. Moved bodies become
   `unreachable`, moved data becomes zeros; main exports its table, memory and globals.
4. Split modules import all of that from main. Their element segments refill the original table slots and their data
   segments write the moved data back to its addresses, so pointers in main stay valid once loaded.
5. The loader, [`hooks.js`](Sources/WasmSplit/JavaScript/hooks.js), is a PackageToJS instantiate hook of the `WasmSplit`
   target. It forwards the split-point imports to the loaded module, or to main in an unsplit build. A module's files
   download and compile in parallel, then instantiate in order. The splitter lists them in the loader's `manifest.js`.

**Shared code** (reached by `k` of `n` modules) and its data are placed by size:
1. into main if ≤ 2% of main × `k/n` and all its callees are in main (`--main-share`);
2. else copied into each user if `size × (k − 1)` ≤ 64 KB (`--copy-limit`): first visits don't grow;
3. else its own file, downloaded alongside its users and instantiated before them.

## CLI

```sh
swift package wasm-split [--input <PackageToJS output>] [--output <dir>] [--no-optimize] \
  [--verbose] [--explain fn] [--main-share 2%] [--copy-limit 64K]
```

It writes `App.wasm`, `App.<module>.wasm` and `App.chunk<N>.wasm`. Run `wasm-opt` after splitting, never before (the
relocations would no longer match).

## Limitations

- Embedded Swift only: full Swift's runtime scans `swift5_*` metadata, which the analysis doesn't model.
- No threads (shared memory).
- Data in custom sections (walked through `__start_`/`__stop_`) and data an exported global points to stay in main.
- A load whose constant offset reaches past its symbol into another one isn't seen (undefined behavior in Swift and C).
- Functions with references not covered by relocations stay in main (e.g. `__wasm_call_ctors`), as do those using
  `memory.init`, `table.init` or exception tags.

## Future integrations

**ElementaryUI:** an async-content view (placeholder, content, failure with retry) in core, replacing the demo's
`LazyPage`.

## Open design questions

- **Where loading UI goes:** in place (`LazyPage`), from an ancestor that covers everything below it, or published to the layout.
- **Load observability:** `isLoaded` isn't observable, so views keep their own state to re-render.
- **Other isolation:** a declaration isolated differently from its module (e.g. explicit `@MainActor` in a nonisolated
  module) fails at the generated call.
- **`inout` / `borrowing` parameters:** arguments are passed at call time, so pointers through the argument slot could
  add them without API change.
- **Content-hashed file names** and preload hints from the manifest (a cached old main breaks new split files).

## Development

```sh
swift test                    # macro + splitter tests, node end-to-end (split and unsplit results must match)
Fixtures/build-fixtures.sh    # rebuild the test fixture (needs the Embedded wasm Swift SDK)
```

## Related work

The approach builds on prior work in Rust: [Dioxus's `wasm-split`](https://github.com/DioxusLabs/dioxus/tree/main/packages/wasm-split)
and Leptos's [`#[lazy]`](https://docs.rs/leptos/latest/leptos/attr.lazy.html) showed that a linked binary with
relocations can be split at marked functions. Binaryen's [`wasm-split`](https://github.com/WebAssembly/binaryen/blob/main/src/tools/wasm-split/wasm-split.cpp)
splits by profile instead.
