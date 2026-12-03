import ElementaryRouter
import ElementaryUI
import WasmSplit

/// A tab bar with a link to every page, above the page content.
///
/// With "Prefetch on hover" on, hovering a tab downloads its module without running it, so opening the page is
/// instant.
@View
struct MainLayout<Content: View> {
    @ContentBuilder let content: Content
    @State var prefetchOnHover = false

    var body: some View {
        header(.class("topbar")) {
            span(.class("brand")) { "@WasmSplit" }
            nav {
                ForEach(AppRoute.allCases, id: { $0 }) { route in
                    RouterAnchor(to: route, activeMatch: .exact) { route.title }
                        .attributes(.class("tab"))
                        // ElementaryUI has no mouseenter yet; prefetching a module again is a no-op.
                        .onMouseMove { _ in
                            if prefetchOnHover { route.module.prefetch() }
                        }
                }
            }
            label(.class("check prefetch")) {
                input(.type(.checkbox)).bindChecked($prefetchOnHover)
                "Prefetch on hover"
            }
        }
        main(.class("page")) {
            content
        }
    }
}
