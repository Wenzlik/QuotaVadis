import Foundation

/// The locale every date, clock and relative time is formatted with on the Mac, iOS, the widgets and
/// qv-render-preview: the app's language with the system's region, 12/24-hour cycle and calendar (§3.7 "Localize
/// relative spans and clock formats"). The system locale alone would put "před 30 sekundami" into an English UI.
public enum AppLocale {
    /// Languages the whole UI is written in. The Mac's cs.lproj covers only a few Settings labels, so a Czech system
    /// still gets English dates beside the English text; add a language here once the UI is translated into it.
    static let uiLanguages: Set<String> = ["en"]

    public static var current: Locale {
        resolve(localizations: Bundle.main.preferredLocalizations, system: .autoupdatingCurrent)
    }

    /// The first of the bundle's `localizations` the UI is written in (English otherwise), with `system`'s region,
    /// hour cycle, calendar and first weekday.
    public static func resolve(localizations: [String], system: Locale) -> Locale {
        let language = localizations
            .compactMap { Locale.Language(identifier: $0).languageCode?.identifier }
            .first { uiLanguages.contains($0) } ?? "en"
        var components = Locale.Components(locale: system)
        // The region is named in the language too: a bare "en" lets newer Foundation take the language's default
        // region (US: "Wednesday 1:32 PM") over the system's.
        components.languageComponents = Locale.Language.Components(languageCode: Locale.LanguageCode(language), script: nil,
                                                                   region: system.region)
        return Locale(components: components)
    }
}

extension Date {
    /// "30 seconds ago", "yesterday" in the app's language.
    public var relativeLabel: String { formatted(.relative(presentation: .named).locale(AppLocale.current)) }

    /// `relativeLabel` against the caller's clock instead of the system's. A date just after `now` (a reading newer than
    /// the panel's minute) reads "now", never "in 5 seconds".
    public func relativeLabel(now: Date, locale: Locale = AppLocale.current) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        formatter.locale = locale
        return formatter.localizedString(for: min(self, now), relativeTo: now)
    }

    /// `formatted(date:time:)` in the app's language.
    public func appFormatted(date: Date.FormatStyle.DateStyle, time: Date.FormatStyle.TimeStyle) -> String {
        formatted(Date.FormatStyle(date: date, time: time, locale: AppLocale.current))
    }
}
