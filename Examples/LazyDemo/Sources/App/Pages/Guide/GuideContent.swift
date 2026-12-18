enum GuideContent {
    static let chapters: [(title: String, markdown: String)] = [
        (
            "Introduction",
            """
            # Introduction

            `wasm-split` splits a **linked** WebAssembly binary into a main module and modules that are downloaded on demand.

            You mark a split point with a macro. Everything that only that function reaches moves into its own file, named after it:

            ```swift
            @WasmSplit
            func settingsPage(user: User) -> Page {
                Page(user: user, sections: loadSections())
            }

            let page = try await $settingsPage.call(user: user)
            ```

            `call` downloads `App.settingsPage.wasm` the first time, instantiates it against main's memory and table, and calls the function there with the same arguments. Later calls don't suspend before running it.

            > The split happens after linking, so it sees exactly the code the linker kept, including specialized generics from other packages.

            This page is itself a split module: its Markdown parser, highlighter and search were downloaded when you opened it.
            """
        ),
        (
            "How it works",
            """
            # How it works

            1. The macro adds a pair of symbols for each split point: an export that calls the function, and an import that `$settingsPage` calls.
            2. The app is linked with `--emit-relocs`, so the final binary keeps its symbol table and relocations.
            3. `wasm-split` builds a dependency graph from the relocations and moves every function that main can't reach.
            4. Main keeps every function index, table slot and data segment. Moved bodies become `unreachable`.
            5. `wasm-split.js` downloads and instantiates modules, and forwards the split imports to them.

            ## Stable indices

            Nothing in main is renumbered. That keeps function pointers in data valid: when a module loads, its element segment writes each moved function back into its **original** table slot.

            | Kept in main | Moved |
            | --- | --- |
            | function indices | function bodies |
            | table slots | element entries |
            | data and globals | – |

            ## Chunks

            Code reached by several split modules goes into main if it is small, is copied into each of them if that costs little, and otherwise into a shared chunk: downloaded alongside them, instantiated before them. On this site, the components shared by the pages (search field, stat cards, formatting) live in such a chunk.
            """
        ),
        (
            "Split views",
            """
            # Split views

            An ElementaryUI page is a concrete view type, and mounting it specializes a lot of framework code for that type. To move that code out of main, main must never name the page's type.

            Mark the view `@WasmSplit(as: AnyView.self)`. Every init it declares becomes a split point, unless marked `@WasmSplitIgnored`:

            ```swift
            @WasmSplit(as: AnyView.self)
            @View struct GuidePage {
                let chapters: [Chapter]
                init() { chapters = GuideContent.chapters.map(Chapter.init) }
                var body: some View { ... }
            }
            ```

            `$GuidePage()` is a lazy value: it stores the init's arguments without running anything, a `WasmSplitLazy<AnyView>`. Once the module is loaded, its `makeIfAvailable()` runs the init there, synchronously, and returns the view as an `AnyView`; `make()` loads first. `AnyView` mounts through a witness class's methods, and only the split module names that class, so the analysis moves the view's code and everything it reaches.

            The app maps each route to its page:

            ```swift
            RouteReader(AppRoute.self) { route in
                switch route {
                case .guide: LazyPage($GuidePage())
                ...
                }
            }
            ```

            Once the module is loaded, `LazyPage` makes the page right in `body`, like any other view: no task and nothing in between. Until then it shows a spinner and loads the module in `.task(id:)`, with a retry button if that fails.
            """
        ),
        (
            "Build pipeline",
            """
            # Build pipeline

            The order of the tools matters:

            1. `swift package js -c release --no-optimize`: `wasm-opt` would drop the relocations.
            2. `swift package wasm-split`: splits the wasm, runs `wasm-opt -Os` on **every** output, and wraps `instantiate.js`.

            The page keeps calling the package's usual `init()`. This site is built with Vite: vite-plugin-swift-wasm runs step 1 (with its `wasm-opt` turned off), a small plugin runs step 2, and Vite emits every split file as a hashed asset.

            ```swift
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "--emit-relocs"]),
            ]
            ```

            For debug builds, `swift package wasm-split --no-split` writes the same JavaScript for an unsplit module, so nothing changes between configurations. The Vite dev server uses it for its full Swift debug builds.
            """
        ),
        (
            "Loading and errors",
            """
            # Loading and errors

            The loader downloads a module and its chunks in parallel, then instantiates the chunks first. Concurrent calls share one download, and a failed download can be retried.

            - `make()` and `call` throw a failed download as `WasmSplitLoadError` (`call` on a throwing declaration: either error). `callIfAvailable` keeps the declaration's own signature.
            - `makeIfAvailable()` and `callIfAvailable` return `nil` until the module is loaded, so there is no way to call into a missing module.
            - On platforms other than wasm, `$GuidePage` calls the declaration directly.

            Call `split.configure({ fetchModule })` from `wasm-split.js` to log downloads or add caching. `$GuidePage.prefetch()` (or `route.module.prefetch()`) downloads and compiles a module without running it, e.g. on hover.

            | Event | What happens |
            | --- | --- |
            | first load | download, instantiate |
            | concurrent loads | wait for the same download |
            | later loads | return without suspending |
            | failed download | error, next load retries |
            """
        ),
        (
            "Limitations",
            """
            # Limitations

            - Embedded Swift only for now: the full runtime finds metadata through sections the analysis doesn't model yet.
            - No threads (shared memory).
            - Data stays in main. The text of this guide, for example, is in `App.wasm`, even though only this page reads it.
            - A function whose references aren't all covered by relocations stays in main, such as `__wasm_call_ctors`.

            ---

            See the [README](https://github.com/elementary-swift/wasm-split) for the CLI options and `--explain`, which prints why a function stayed in main.
            """
        ),
    ]
}
