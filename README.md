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

Build with PackageToJS as usual, then split:

```sh
swift package --swift-sdk $SDK js -c release --no-optimize   # wasm-opt would drop the relocations the splitter needs
swift package wasm-split    # → .build/plugins/WasmSplitPlugin/outputs/Package
```

The output is a drop-in for PackageToJS's: the page loads the app with the same `init()`, and split modules are fetched
on their own.

## Demo

[`Examples/LazyDemo`](Examples/LazyDemo), [live here](https://wasm-split.examples.elementary.codes/): an ElementaryUI app where every page is its own module.

| gzip, after `wasm-opt` | |
| --- | --- |
| unsplit `App.wasm` | 527 KB at startup |
| split `App.wasm` | 179 KB at startup |
| home page | 16 KB at startup on `/` |
| other pages | 108–181 KB on first visit, 2 files in parallel |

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

`swift package wasm-split` copies PackageToJS's output, splits `App.wasm`, runs `wasm-opt -Os` on every file, and wraps
`instantiate.js` with the loader. `--no-split` writes the same JS for an unsplit build (no relocations needed).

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
5. `wasm-split.js` forwards the split-point imports to the loaded module. A module's files download and compile in
   parallel, then instantiate in order.

**Shared code** (reached by `k` of `n` modules) and its data are placed by size:
1. into main if ≤ 2% of main × `k/n` and all its callees are in main (`--main-share`);
2. else copied into each user if `size × (k − 1)` ≤ 64 KB (`--copy-limit`): first visits don't grow;
3. else its own file, downloaded alongside its users and instantiated before them.

## CLI and loader

```sh
wasm-split package <PackageToJS output> <dir> [--no-split] [--no-optimize]   # what the plugin runs
wasm-split split App.wasm out/ [--verbose] [--explain fn] [--main-share 2%] [--copy-limit 64K] [--no-split]
```

`split` writes `App.wasm`, `App.<module>.wasm`, `App.chunk<N>.wasm`, `wasm-split.js`, its manifest and types. Run `wasm-opt`
after splitting, never before (it drops the relocations). Without PackageToJS:

```js
import { split } from "./wasm-split.js";
// instantiate({ ...setup, addToCoreImports: split.addToCoreImports, instrumentInstance: split.instrumentInstance })
await split.load("SettingsPage");
split.prefetch("SettingsPage");
split.files("SettingsPage");          // load order, e.g. for preload hints
split.configure({ fetchModule });     // e.g. to log downloads; before the first load
```

## Limitations

- Embedded Swift only: full Swift's runtime scans `swift5_*` metadata, which the analysis doesn't model.
- No threads (shared memory). At most 64 split modules.
- Data in custom sections (walked through `__start_`/`__stop_`) and data an exported global points to stay in main.
- A load whose constant offset reaches past its symbol into another one isn't seen (undefined behavior in Swift and C).
- Functions with references not covered by relocations stay in main (e.g. `__wasm_call_ctors`), as do those using
  `memory.init`, `table.init` or exception tags.

## Future integrations

**JavaScriptKit / PackageToJS:** target-contributed instantiate hooks (below). The loader ships with the `WasmSplit`
target, so nothing wraps `instantiate.js`, and unsplit builds run without the tool. The pipeline stays
`swift package js --no-optimize` + `swift package wasm-split`; the tool only writes `.wasm` files and the manifest.

<details>
<summary>Target-contributed instantiate hooks</summary>

A target names one JS module with PackageToJS's existing `instantiate()` hooks in its `bridge-js.config.json`:

```json
{ "instantiateHooks": "JavaScript/hooks.js" }
```

```js
// Sources/WasmSplit/JavaScript/hooks.js
export function addToCoreImports(imports, context) { … }
export function instrumentInstance(instance, context) { … }
```

PackageToJS collects these from the product's dependency closure (as it does for BridgeJS skeletons), copies them
into the output, and calls them in `_instantiate` before the caller's own hooks:

```js
import * as hooks0 from "./bridge-js-modules/WasmSplit/JavaScript/hooks.js";
const targetHooks = [hooks0];
// …
for (const h of targetHooks) h.addToCoreImports?.(importObject, importsContext);
options.addToCoreImports?.(importObject, importsContext);
// … instantiate …
for (const h of targetHooks) instance = h.instrumentInstance?.(instance, { _swift: swift }) ?? instance;
instance = options.instrumentInstance?.(instance, { _swift: swift }) ?? instance;
```

Same hook types and contexts as `InstantiateOptions`; `instantiateForThread` gets them too.

For wasm-split:
- `wasm-split.js` is `WasmSplit`'s hooks module, next to a stub `wasm-split-manifest.js` (`export default null`).
- `__wasm_split` is a `Proxy` that makes forwarders on demand, so no import list is needed up front.
- Stub manifest: the build is unsplit, every import forwards to main, `load` resolves at once. Plain
  `swift package js` builds and tests run as they are.
- Split build: the tool writes the `.wasm` files and overwrites the stub with the real manifest, whose
  `new URL("../…/App.X.wasm", import.meta.url)` literals let bundlers find the split files.

**Alternative considered:** the manifest as a custom section in main, read via `WebAssembly.Module.customSections`.
Bundlers only find assets through `new URL(…, import.meta.url)` literals in JS, so the file names must be in JS
anyway; a section would duplicate them.

</details>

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
