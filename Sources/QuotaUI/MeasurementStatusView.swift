import SwiftUI
import QuotaCore

/// Shared wording and age policy for the Mac summary and iOS cards.
public struct MeasurementStatusView: View {
    let status: ProviderSyncStatus
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    public init(status: ProviderSyncStatus) { self.status = status }
    public var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Label(status.label(now: context.date), systemImage: status.freshness(now: context.date) == .fresh ? "checkmark.circle" : "exclamationmark.circle")
                .font(.caption)
                // Stale text in the watch palette: system orange is under 3:1 on light glass.
                .foregroundStyle(status.freshness(now: context.date) == .fresh ? Color.secondary
                                 : warningColor(.watch, theme: theme, increasedContrast: contrast == .increased))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
