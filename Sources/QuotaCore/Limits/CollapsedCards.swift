import Foundation

/// Provider cards the user collapsed to one line in the panel, by stable instance id ("claude", "claude:work",
/// "claude-web:<org>"), never by display name. Presentation only: a collapsed card still counts in Most at risk,
/// alerts, the menu bar and widgets, none of which read this. Default (missing, empty or unreadable value) = expanded.
/// An id with no visible account is kept and simply never matches, so an account that comes back stays collapsed.
public enum CollapsedCards {
    public static let storageKey = "collapsedProviderCards"

    public static func load(from defaults: UserDefaults) -> Set<String> {
        // `stringArray` is nil for a missing value, a non-array or an array with non-strings: all read as expanded.
        Set((defaults.stringArray(forKey: storageKey) ?? []).filter { !$0.isEmpty })
    }

    public static func save(_ ids: Set<String>, to defaults: UserDefaults) {
        defaults.set(ids.sorted(), forKey: storageKey)
    }

    /// Collapses an expanded card or expands a collapsed one; other accounts are untouched.
    public static func toggle(_ id: String, in ids: inout Set<String>) {
        if ids.remove(id) == nil { ids.insert(id) }
    }

    /// The short status a collapsed card shows instead of its main limit: nil when there is a reading to show.
    public static func status(for state: ProviderState?, loading: Bool) -> String? {
        if state?.snapshot != nil { return nil }
        if loading { return "Reading limits…" }
        guard case .failed(let error, _)? = state else { return "No reading yet" }
        switch ProviderFailureCode(error) {
        case .loginRequired: return "Sign-in required"
        case .keychainDenied: return "Keychain access needed"
        case .rateLimited: return "Rate limited, retrying later"
        case .offline: return "Offline"
        case .invalidResponse: return "Unrecognized response"
        case .unavailable: return "Not available on this Mac"
        }
    }
}
