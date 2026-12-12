import SwiftUI
import QuotaCore

/// The estimate explained (Docs/redesign-astra-6.3.md §3.1 "Open the estimate"): what was measured, the rates it
/// rests on, over which span, how confident, and what the recent burst alone would mean. Content for an anchored
/// popover on Mac or a sheet on iPhone; the host owns the presentation and the actions.
public struct EstimateDetail: View {
    let entry: DisplayFrame.Entry
    let showMeasurements: (() -> Void)?
    let makeMain: (() -> Void)?
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var numberLocale

    public init(entry: DisplayFrame.Entry, showMeasurements: (() -> Void)? = nil, makeMain: (() -> Void)? = nil) {
        self.entry = entry; self.showMeasurements = showMeasurements; self.makeMain = makeMain
    }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let x = EstimateExplanation(entry, now: context.date, calendar: calendar, locale: AppLocale.current, numberLocale: numberLocale)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(x.title).font(.headline)
                        Spacer(minLength: 8)
                        Text(x.measured).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    HStack(alignment: .firstTextBaseline) {
                        Text(x.summary).font(.callout)
                        Spacer(minLength: 8)
                        if let name = x.limitName { Text(name).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .accessibilityElement(children: .combine)
                if !x.rows.isEmpty {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        ForEach(x.rows, id: \.label) { row in
                            GridRow {
                                Text(row.label).foregroundStyle(.secondary)
                                Text(row.value).monospacedDigit().gridColumnAlignment(.trailing)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .font(.callout)
                }
                ForEach(x.notes, id: \.self) { note in
                    Text(note).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if showMeasurements != nil || makeMain != nil {
                    HStack {
                        if let showMeasurements { Button("Show measurements", action: showMeasurements) }
                        Spacer(minLength: 8)
                        if let makeMain { Button("Make main bar", action: makeMain) }
                    }
                    .controlSize(.small)
                }
            }
            .padding(14)
            .frame(idealWidth: 320, maxWidth: 360, alignment: .leading)
        }
    }
}
