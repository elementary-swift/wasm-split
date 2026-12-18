# LazyDemo

An [ElementaryUI](https://github.com/elementary-swift/elementary-ui) app (Embedded Swift) with a page per URL. Every
page is lazily loaded: each is its own wasm module, downloaded the first time you open it. Main holds only the app
frame: the tab bar, the router and the loading UI.

```sh
npm install
./build.sh         # needs the Embedded wasm Swift SDK (SWIFT_SDK_ID) and wasm-opt
node test.mjs      # validates the outputs and load orders, prints download sizes
npm run serve      # http://localhost:8765, or /?nosplit for the unsplit build
```

The list at the bottom of the page shows each download.

## How the pieces fit

Three pieces, each in its own place:

- **Routing** ([`Routes.swift`](Sources/App/Routes.swift)): `@Route enum AppRoute` gives every page a URL.
  [ElementaryRouter](https://github.com/elementary-swift/elementary-ui) parses the URL; `RouterAnchor` links write one.
- **Split pages** ([`Pages/`](Sources/App/Pages)): each page's root view is `@WasmSplit(as: AnyView.self)`. The macro
  generates `$GuidePage`: `$GuidePage()` is a lazy value, a `WasmSplitLazy<AnyView>`, storing the init's arguments
  without running anything. Its `makeIfAvailable()` makes the view in the page's module, synchronously, as an
  `AnyView` (`nil` until the module is loaded); `$GuidePage.prefetch()` only downloads.
- **Lazy pages** ([`LazyPage.swift`](Sources/App/LazyPage.swift)): `LazyPage($GuidePage())` shows the page. Once the
  module is loaded, it makes the page right in `body`, like any view: no task, nothing in between, and it patches in
  place. Until then it shows a notice and loads the module in `.task(id:)`, with a retry button if that fails. The
  spinner fades in after 100 ms with CSS, so fast loads don't flash it.

[`AppView.swift`](Sources/App/AppView.swift) puts them together, inside a [`MainLayout`](Sources/App/MainLayout.swift) with the tab bar:

```swift
MainLayout {
    RouteReader(AppRoute.self) { route in
        switch route {
        case .home: LazyPage($HomePage())
        case .guide: LazyPage($GuidePage())
        case .analytics: LazyPage($AnalyticsPage(orderCount: 8_000, seed: 2026))
        ...
        }
    } notFound: {
        NotFoundPage()
    }
}
```

Main never names a page's own type, only `$GuidePage`, the macro's generated split point. So nothing in main reaches
the page's code, and `wasm-split` moves it out, together with everything ElementaryUI specializes for it. Requiring
`AnyView` makes a missing erasure a type error. A normal view works in a case just as well. With "Prefetch on hover"
checked, the tab bar prefetches with `route.module.prefetch()` (`AppRoute.module`, next to the tab titles).

## Files

```
Sources/App/                  everything outside Pages/ and Shared/ stays in App.wasm, loaded at startup
├── LazyDemo.swift            @main: mounts AppView
├── AppView.swift             MainLayout + RouteReader: route → LazyPage($Page(…))
├── MainLayout.swift          tab bar (RouterAnchor tabs, optional prefetch on hover) above the page
├── Routes.swift              the URLs, tab titles and each page's module
├── LazyPage.swift            a page from a split module: made in body once loaded, else a spinner or retry
├── Pages/                    one split module per folder, named after its @WasmSplit view
│   ├── Home/                 HomePage: the overview
│   ├── Guide/                GuidePage: Markdown, Swift highlighting, search
│   ├── Analytics/            AnalyticsPage: generated orders, charts, a sortable table
│   ├── Spreadsheet/          SpreadsheetPage: formula parser and evaluator, undo
│   └── Board/                BoardPage: kanban board with animations
└── Shared/                   shared components and helpers
    ├── Components.swift      PageHeader, StatCard, SearchField, Segmented, Badge
    └── Helpers.swift         number formatting, search matching, a seeded RNG
```

Each page folder starts with its `@WasmSplit` view (`GuidePage.swift`, …); the other files are what that view
uses. Folders don't decide what goes where: `wasm-split` follows the calls from each split point. `Shared/` code ends
up copied into each page or in one shared chunk, depending on its size (see `./build.sh` output), so most pages
download 2 files, in parallel.

## Build

`build.sh` runs `swift package js --no-optimize --wasi-runtime uwasi`, then `swift package wasm-split` (and again with `--no-split` for
`dist-nosplit/`). `main.js` calls the package's usual `init()`; an import map points its `uwasi` import at `node_modules`. `npm run serve` ([`serve.json`](serve.json)) answers page URLs like `/guide` with
`index.html`, so deep links survive a reload. That's why `index.html` and `main.js` use root-absolute URLs
(`/main.js`, `/dist/`): relative ones would resolve against `/guide/` and 404. Vite and most SPA setups do the same
(a `/` base path plus an `index.html` fallback).
