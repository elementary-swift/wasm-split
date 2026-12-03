# swift-wasm-split

Lazy-loaded wasm modules for Embedded Swift web apps, in the style of Leptos `#[lazy]`. Mark a declaration; after
linking, it and all code only it reaches move into a separate `.wasm` that is downloaded on first use.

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

```sh
swift package --swift-sdk $SDK js -c release --no-optimize
swift package wasm-split    # → .build/plugins/WasmSplitPlugin/outputs/Package, a drop-in for PackageToJS's output
```

The page keeps calling the package's usual `init()`.

## Setup

```swift
.product(name: "WasmSplit", package: "swift-wasm-split"),
swiftSettings: [.enableExperimentalFeature("Extern")],
linkerSettings: [.unsafeFlags(["-Xlinker", "--emit-relocs"])],
```

`swift package wasm-split` copies PackageToJS's output, splits `App.wasm`, runs `wasm-opt -Os` on every file, and wraps
`instantiate.js` with the loader. `--no-split` writes the same JS for an unsplit build (no relocations needed).

## API

`@WasmSplit` generates a peer `$Name` for a free function, or for every init of a file-scope, non-generic struct or
final class (`@WasmSplitIgnored` opts an init out).

| `$Name` member | |
| --- | --- |
| `static call(…)` | declaration's signature + load: `async throws(WasmSplitLoadError)` (untyped `throws` if the declaration throws) |
| `static callIfAvailable(…)` | declaration's exact signature, `Result?`; `nil` until loaded |
| `init(…)` → `WasmSplitLazy<Value>` | stores the arguments (enum case, no closure); only for sync, non-throwing declarations |
| `makeIfAvailable()` / `make()` | build the stored value: `nil` until loaded / load first |
| `static module`, `load()`, `prefetch()`, `isLoaded` | the `WasmSplitModule` |

- **Naming rule:** the plain verb loads if needed; `…IfAvailable` never waits and returns `nil` (like
  `Mutex.withLock` / `withLockIfAvailable`).
- **Erasure:** `@WasmSplit(as: AnyView.self)` hands values out as `AnyView(value)`, built in the split module. Views need
  it, or main names the view and keeps its specialized code. Plain structs usually don't. Any `E` with `init(_:)` works.
- **Mirrors the declaration:** labels, defaults, effects, access, `@discardableResult`, `@available`; no isolation is
  added (the module's default applies).
- Only calls through `$Name` are lazy; calling the declaration directly keeps it in main. Off wasm, `$Name` calls it
  directly.
- **Restrictions:** named, non-`inout`, non-variadic parameters; no generics or opaque results; distinct init labels;
  names unique per Swift module; default values are copied as written (qualify type members).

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
3. **Stable-index split:** main keeps every function index, table slot, global and data segment. Moved bodies become
   `unreachable`; main exports its table, memory and globals.
4. Split modules import all of that from main, and their element segments refill the original table slots, so function
   pointers in main's data become valid once loaded.
5. `wasm-split.js` forwards the split-point imports to the loaded module. A module's files download and compile in
   parallel, then instantiate in order.

**Shared code** (reached by `k` of `n` modules) is placed by size:
1. into main if ≤ 2% of main × `k/n` and all its callees are in main (`--main-share`);
2. else copied into each user if `size × (k − 1)` ≤ 64 KB (`--copy-limit`): first visits don't grow;
3. else its own file, loaded before its users.

## Demo

[`Examples/LazyDemo`](Examples/LazyDemo): an ElementaryUI app where every page is its own module.

| gzip, after `wasm-opt` | |
| --- | --- |
| unsplit `App.wasm` | 527 KB at startup |
| split `App.wasm` | 232 KB at startup |
| home page | 14 KB at startup on `/` |
| other pages | 75–139 KB on first visit, 2 files in parallel |

```sh
cd Examples/LazyDemo && npm install && ./build.sh && node test.mjs && npm run serve   # :8765, or /?nosplit
```

## CLI and loader

```sh
wasm-split package <PackageToJS output> <dir> [--no-split] [--no-optimize]   # what the plugin runs
wasm-split split App.wasm out/ [--verbose] [--explain fn] [--main-share 2%] [--copy-limit 64K] [--no-split]
```

`split` writes `App.wasm`, `App.<module>.wasm`, `App.chunk<N>.wasm`, `wasm-split.js` and its manifest. Run `wasm-opt`
after splitting, never before (it drops the relocations). Without PackageToJS:

```js
import { split } from "./wasm-split.js";
// instantiate({ ...setup, addToCoreImports: split.addToCoreImports, instrumentInstance: split.instrumentInstance })
await split.load("SettingsPage");
split.prefetch("SettingsPage");
split.files("SettingsPage");          // load order, e.g. for preload hints
```

## Limitations

- Embedded Swift only: full Swift's runtime scans `swift5_*` metadata, which the analysis doesn't model.
- No threads (shared memory). At most 64 split modules.
- Data stays in main.
- Functions with references not covered by relocations stay in main (e.g. `__wasm_call_ctors`), as do those using
  `memory.init`, `table.init` or exception tags.

## Future integrations

**JavaScriptKit / PackageToJS** (removes the wrapping):
1. `init()` forwards `addToCoreImports` / `instrumentInstance`.
2. Targets contribute instantiate hooks as JS snippets; the hook context gets `module` and `resolveAsset(file)`. The
   loader ships with the `WasmSplit` target; the tool writes only the manifest.
3. The manifest becomes a `wasm-split` custom section in main, so unsplit builds need no tool and `--no-split` goes.
4. `swift package js --split` adds `--emit-relocs` and splits before `wasm-opt`, replacing `swift package wasm-split`.
5. Vite plugin: `split: true`.

**ElementaryUI:** an async-content view (placeholder, content, failure with retry) in core, replacing the demo's
`LazyPage`.

## Open design questions

- **Where loading UI goes:** in place (`LazyPage`), from an ancestor (`Suspense`-style), or published to the layout.
- **Load observability:** `isLoaded` isn't observable, so views keep their own state to re-render.
- **Other isolation:** a declaration isolated differently from its module (e.g. explicit `@MainActor` in a nonisolated
  module) fails at the generated call.
- **`inout` / `borrowing` parameters:** arguments are passed at call time, so pointers through the argument slot could
  add them without API change.
- **Data splitting:** move data used by one module into it (zero-filled in main).
- **Content-hashed file names** and preload hints from the manifest (a cached old main breaks new split files).
- **Naming** of the package, products and CLI.

## Development

```sh
swift test                    # macro + splitter tests, node end-to-end (split and unsplit results must match)
Fixtures/build-fixtures.sh    # rebuild the test fixture (needs the Embedded wasm Swift SDK)
```
