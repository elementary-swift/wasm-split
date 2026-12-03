import ElementaryUI
import WasmSplit

/// A page made in a split module: `LazyPage($GuidePage())`.
///
/// Once the module is loaded, the page is made right in `body`, like any view: no task, nothing in between, and it
/// patches in place when its arguments change. Until then, a notice downloads the module (a spinner if that takes a
/// while, a retry button if it fails).
@View
struct LazyPage {
    // Erased here, not in the caller: one `LazyPage` in main instead of one per page type (about 20 KB less).
    let page: any WasmSplitLazy<AnyView>

    init(_ page: some WasmSplitLazy<AnyView>) {
        self.page = page
    }

    enum Phase { case loading, failed, loaded }
    struct Run: Equatable { var module: WasmSplitModule; var attempt: Int }

    // Read in `body` while the module is missing, so setting it renders again (`isLoaded` isn't observable).
    @State var phase = Phase.loading
    @State var attempt = 0

    var body: some View {
        if let view = page.makeIfAvailable() {
            view
        } else {
            notice.task(id: Run(module: page.module, attempt: attempt)) {
                phase = .loading
                do {
                    try await page.module.load()
                    phase = .loaded
                } catch {
                    if !Task.isCancelled { phase = .failed }
                }
            }
        }
    }

    @ContentBuilder var notice: some View {
        switch phase {
        case .failed:
            div(.class("notice error")) {
                p { "Could not download the \(page.module.name) module." }
                button(.class("primary")) { "Retry" }.onClick { _ in attempt += 1 }
            }
        case .loading, .loaded:
            // Faded in after a delay (style.css), so a fast download doesn't flash it.
            div(.class("notice loading")) {
                span(.class("spinner")) {}
                "Downloading the \(page.module.name) module…"
            }
        }
    }
}
