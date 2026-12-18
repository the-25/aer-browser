#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
import Foundation

enum TabOverviewGesturePreference {
    enum Scope: String {
        case window
        case tabStrip
        case disabled
    }

    static let scopeKey = "aer.tabOverview.pinchScope"
    static let legacyEnabledKey = "aer.tabOverview.pinchEnabled"

    static var defaultScope: Scope { defaultScope(in: .standard) }
    static var scope: Scope { scope(in: .standard) }

    static func scope(in defaults: UserDefaults) -> Scope {
        if let rawValue = defaults.string(forKey: scopeKey), let scope = Scope(rawValue: rawValue) {
            return scope
        }
        return defaultScope(in: defaults)
    }

    private static func defaultScope(in defaults: UserDefaults) -> Scope {
        // Preserve an explicit opt-out from the first preview until a new scope is saved.
        defaults.object(forKey: legacyEnabledKey) as? Bool == false ? .disabled : .window
    }
}
#endif
