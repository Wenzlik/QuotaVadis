import SwiftUI
import QuotaCore
import QuotaUI

/// Everything about one provider on the selected Mac (§3.4): every limit with its reset, pace and estimate, credits,
/// costs with their provenance, and read-only account details. Actions happen on the Mac; this says where.
struct ProviderDetailView: View {
    let snapshot: UsageSnapshot
    let status: ProviderSyncStatus
    let cost: CostReport?
    let deviceName: String
    /// This instance's limits at `now`.
    let entries: [DisplayFrame.Entry]
    let now: Date
    @Binding var pick: String?
    /// A widget's limit (§3.5): its explanation opens once this detail is shown, then the request is cleared.
    @Binding var focus: LimitID?
    /// The limit whose estimate explanation is open as a sheet.
    @State private var explained: LimitID?
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The saved pick as a key of `entries`: a plain id now shared ("session") is its first window.
    private var pickedKey: String? { pick.flatMap { LimitSelection.resolve($0, among: entries.map(\.limit.sourceKey)) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header

                section("Limits", systemImage: "gauge.with.dots.needle.50percent") {
                    // The main bar first, then every other limit, minor breakdowns included.
                    let layout = LimitSelection.layout(snapshot, entries: entries, pick: pick, expanded: true)
                    if let notice = ProviderSection.unavailablePickNotice(snapshot, layout: layout) {
                        Text(notice).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let main = layout.main { limit(main, style: .main) }
                    if !layout.cards.isEmpty {
                        SecondaryGrid(singleColumn: typeSize >= .stacksLimitCards) { ForEach(layout.cards) { limit($0, style: .card) } }
                    }
                    if entries.isEmpty { Text("No limits reported").font(.footnote).foregroundStyle(.secondary) }
                    // What the Mac's open detail adds: promotions, the week's breakdown, reset grants.
                    let blocks = snapshot.detailBlocks(now: now)
                    if !blocks.isEmpty { DetailBlocks(blocks) }
                }

                if !snapshot.credits.isEmpty || snapshot.resetCreditsAvailable != nil {
                    section("Credits", systemImage: "creditcard") {
                        ForEach(snapshot.credits) { CreditsLine(credits: $0) }
                        if let resets = snapshot.resetCreditsAvailable {
                            DetailLine(title: "Limit resets available", value: "\(resets)")
                            if !snapshot.resetCreditExpiries.isEmpty {
                                DetailLine(
                                    title: "Expire",
                                    value: snapshot.resetCreditExpiries
                                        .map { $0.formatted(.dateTime.day().month(.abbreviated).locale(AppLocale.current)) }
                                        .joined(separator: ", ")
                                )
                            }
                        }
                    }
                }

                if let cost {
                    section("Cost & tokens", systemImage: "chart.bar.fill") {
                        CostSection(report: cost, style: .compact)
                    }
                }

                section("Account", systemImage: "person.crop.circle") {
                    if let plan = snapshot.plan { DetailLine(title: "Plan", value: plan) }
                    if let seat = snapshot.seat { DetailLine(title: "Seat", value: seat) }
                    if let org = snapshot.organization { DetailLine(title: "Organization", value: org) }
                    if let account = snapshot.account { DetailLine(title: "Account", value: account) }
                    DetailLine(title: "Read on", value: deviceName)
                    DetailLine(title: "Measured", value: snapshot.fetchedAt.relativeLabel)
                    if status.freshness(now: now) != .fresh {
                        MeasurementStatusView(status: status)
                    }
                    if let failure = status.errorCode {
                        // Sign-in and permissions live on the Mac that reads the provider.
                        Text("On \(deviceName): \(failure.nextStep)").font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 12) {
                        Link(destination: snapshot.provider.dashboardURL) {
                            Label("Open provider website", systemImage: "arrow.up.right.square")
                        }
                        Link(destination: snapshot.provider.statusURL) {
                            Label("Status", systemImage: "waveform.path.ecg")
                        }
                    }
                    .font(.subheadline)
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(snapshot.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: Binding(get: { explained != nil }, set: { if !$0 { explained = nil } })) {
            if let entry = entries.first(where: { $0.id == explained }) {
                let makeMain: (() -> Void)? = entry.limit.sourceKey == pickedKey ? nil : {
                    pick = entry.limit.sourceKey
                    explained = nil
                }
                NavigationStack {
                    EstimateDetail(entry: entry, makeMain: makeMain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { explained = nil } } }
                }
                .presentationDetents([.medium, .large])
            }
        }
        // `initial`: the tap pushed this detail. After the push, as a summary jump opens its explanation.
        .onChange(of: focus, initial: true) { _, id in
            guard let id else { return }
            focus = nil
            guard entries.contains(where: { $0.id == id }) else { return }
            Task { @MainActor in explained = id }
        }
        // A limit gone from a new reading closes its explanation instead of leaving an empty sheet.
        .onChange(of: entries.map(\.id)) { _, ids in
            if let explained, !ids.contains(explained) { self.explained = nil }
        }
    }

    private func limit(_ entry: DisplayFrame.Entry, style: LimitCard.Style) -> some View {
        LimitCard(entry: entry, style: style, now: now, explain: { explained = entry.id })
            .contextMenu {
                if entry.limit.sourceKey != pickedKey { Button("Make main bar") { pick = entry.limit.sourceKey } }
                Button("Explain estimate") { explained = entry.id }
            }
    }

    private var planSubtitle: String? {
        let parts = [snapshot.plan, snapshot.seat].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var header: some View {
        HStack(spacing: 12) {
            ProviderMark(provider: snapshot.provider, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(snapshot.displayTitle).font(.title3.weight(.semibold))
                if let plan = planSubtitle {
                    Text(plan).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(16)
        .accentCard(snapshot.provider.accent, cornerRadius: 18)
    }

    private func section<Content: View>(_ title: String, systemImage: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .foregroundStyle(snapshot.provider.accent)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        // Untinted: warning text keeps the surface `WarningPalette` is checked on (§3.7).
        .themedCard(snapshot.provider.accent, cornerRadius: 16, tinted: false)
    }
}
