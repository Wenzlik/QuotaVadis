import Foundation
import Observation
import QuotaCore

/// Measurement acceptance, out of `AppModel.refresh()` (Docs/redesign-astra-6.3.md §5.2). Takes each fresh
/// measurement once, at its own time, prunes what no instance reports any more and saves. With revised acceptance
/// (`HistoryFeature`, a local flag) the series live in their own revisioned file, written off the main actor by one
/// `HistoryStore`; without it nothing changes from before.
@MainActor
@Observable
final class MeasurementCoordinator {
    private(set) var history: UsageHistory
    /// Set when the revisioned history could not be read or written; estimates continue from memory.
    private(set) var historyDiagnostic: String?
    let revisedAcceptance: Bool
    private let store: HistoryStore?
    @ObservationIgnored private var revision: Int

    init(defaults: UserDefaults = .standard) {
        revisedAcceptance = HistoryFeature.revisedAcceptance(in: defaults)
        if revisedAcceptance {
            let loaded = HistoryStore.load()
            history = loaded.file.history
            revision = loaded.file.revision
            historyDiagnostic = loaded.diagnostic
            store = HistoryStore()
        } else {
            history = UsageHistory.load()
            revision = 0
            store = nil
        }
    }

    /// One refresh's results. A cached Claude result or a reused in-flight fetch is a replay and adds nothing; a slow
    /// sibling never moves anyone's sample time.
    func accept(_ states: some Sequence<ProviderState>) {
        var validKeys: Set<String> = []
        for state in states {
            guard case .fresh(let snapshot) = state else { continue }
            history.recordMeasurement(snapshot, revised: revisedAcceptance)
            validKeys.formUnion(UsageHistory.seriesKeys(for: snapshot))
        }
        history.prune(keeping: validKeys)
        save()
    }

    private func save() {
        guard let store else { try? history.save(); return }
        revision += 1
        let file = HistoryFile(revision: revision, history: history)
        Task {
            do {
                try await store.save(file)
                historyDiagnostic = nil
            } catch {
                historyDiagnostic = "History unavailable. Estimates use this session's readings only."
            }
        }
    }

    /// Forecast of one window of `snapshot` from its own series; without a snapshot, by window id.
    func forecast(for window: UsageWindow, in snapshot: UsageSnapshot?, instanceID: String, now: Date,
                  staleAfter: TimeInterval) -> UsageForecast? {
        guard let snapshot else {
            return history.forecast(for: window, instanceID: instanceID, now: now, staleAfter: staleAfter)
        }
        return history.forecast(for: window, in: snapshot, now: now, staleAfter: staleAfter)
    }
}
