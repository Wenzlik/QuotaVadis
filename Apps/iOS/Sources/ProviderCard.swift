import SwiftUI
import QuotaCore
import QuotaUI

/// One provider on the Limits tab, the Mac panel's `ProviderSection` (§3.4): the chosen limit as the main bar, the
/// others as two-up cards with reset, pace and estimate, "+N more", paid spend, the Main menu and the detail chevron.
/// Drawn from the frame's entries only; an info button or VoiceOver action opens the estimate as a sheet.
struct ProviderCard: View {
    let snapshot: UsageSnapshot
    /// The health the Mac reported with this reading.
    let status: ProviderSyncStatus
    /// This instance's limits at `now`, in provider order.
    let entries: [DisplayFrame.Entry]
    /// The saved main pick on this Mac; it may name a limit this reading lacks.
    @Binding var pick: String?
    @Binding var detail: LimitID?
    let isExpanded: Bool
    let now: Date
    let showsAge: Bool
    /// The provider shown in the detail pane beside the list.
    let isSelected: Bool
    let showDetails: (String?) -> Void
    let toggle: () -> Void

    var body: some View {
        ProviderSection(provider: snapshot.provider, title: snapshot.displayTitle, state: .fresh(snapshot), entries: entries,
                        pick: $pick, detail: $detail, isExpanded: isExpanded, now: now, showsAge: showsAge,
                        syncStatus: status, showDetails: showDetails, toggle: toggle)
            .padding(16)
            // Untinted, as on the Mac: warning text keeps the surface `WarningPalette` is checked on (§3.7).
            .themedCard(snapshot.provider.accent, cornerRadius: 22, tinted: false)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(snapshot.provider.accent, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            // A container with no label of its own: the header already names the tool, and a label here could
            // collapse the card into one element that hides the limits, the Main menu and the chevron.
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
