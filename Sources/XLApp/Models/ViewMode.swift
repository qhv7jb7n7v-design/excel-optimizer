/// How much the window shows: one interface with two levels of detail (design 6.1, section 1). Kept for the app in
/// `UserDefaults`, not for a workbook.
public enum ViewMode: String, Sendable, CaseIterable {
    case simple, advanced

    /// The key in `UserDefaults`; without a value there (the first launch, an update) the view is `initial`.
    static let key = "viewMode"
    static let initial = ViewMode.simple

    var title: UIKey {
        switch self {
        case .simple: .viewSimple
        case .advanced: .viewAdvanced
        }
    }
}
