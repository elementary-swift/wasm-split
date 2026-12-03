import ElementaryRouter
import ElementaryUI
import WasmSplit

/// The app: the page for the current URL, in the main layout. Each page is a `@WasmSplit(as: AnyView.self)` view, made in
/// its own module; main never names a page's type, so the page's code stays out of main. A normal view works in a case
/// just as well, e.g. `NotFoundPage()`.
@View
struct AppView {
    var body: some View {
        MainLayout {
            RouteReader(AppRoute.self) { route in
                switch route {
                case .home: LazyPage($HomePage())
                case .guide: LazyPage($GuidePage())
                case .analytics: LazyPage($AnalyticsPage(orderCount: 8_000, seed: 2026))
                case .spreadsheet: LazyPage($SpreadsheetPage())
                case .board: LazyPage($BoardPage())
                }
            } notFound: {
                NotFoundPage()
            }
        }
    }
}

@View
struct NotFoundPage {
    var body: some View {
        div(.class("notice error")) {
            p { "There is no page here." }
            RouterAnchor(to: AppRoute.home) { "Back to the overview" }
        }
    }
}
