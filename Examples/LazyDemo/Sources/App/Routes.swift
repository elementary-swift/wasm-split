import ElementaryRouter
import WasmSplit

/// Every page has a URL. The router parses the browser's URL into an `AppRoute`, and links write one back.
@Route
enum AppRoute: CaseIterable {
    @Path("/") case home
    @Path("/guide") case guide
    @Path("/analytics") case analytics
    @Path("/spreadsheet") case spreadsheet
    @Path("/board") case board
}

extension AppRoute {
    var title: String {
        switch self {
        case .home: "Overview"
        case .guide: "Guide"
        case .analytics: "Analytics"
        case .spreadsheet: "Spreadsheet"
        case .board: "Board"
        }
    }

    /// The module of the route's page, to prefetch on hover (if enabled) and to list on the overview.
    var module: WasmSplitModule {
        switch self {
        case .home: $HomePage.module
        case .guide: $GuidePage.module
        case .analytics: $AnalyticsPage.module
        case .spreadsheet: $SpreadsheetPage.module
        case .board: $BoardPage.module
        }
    }
}
