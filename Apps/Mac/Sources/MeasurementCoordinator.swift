import Foundation
import Observation
import QuotaCore

/// Measurement acceptance, out of `AppModel.refresh()` (Docs/redesign-astra-6.3.md §5.2). Takes each fresh
/// measurement once, at its own time, prunes what no instance reports any more and saves. With revised acceptance
/// (`HistoryFeature`, a local flag) the series live in their own revisioned file, written off the main actor by one
/// `HistoryStore`; without it nothing changes from before. With the proposed assessment (`AssessmentFeature`, a local
/// flag) every new measurement also runs the new estimator and risk policy; the panel, dashboard and widgets draw
/// that frame. Both are on unless set to false (phase E1).
@MainActor
@Observable
final class MeasurementCoordinator {
    private(set) var history: UsageHistory
    /// Set when the revisioned history could not be read or written; estimates continue from memory.
    private(set) var historyDiagnostic: String?
    /// The proposed assessment of the latest measurements; nil while `AssessmentFeature` is off.
    private(set) var frame: AssessmentFrame?
    let revisedAcceptance: Bool
    let assessmentEnabled: Bool
    private let store: HistoryStore?
    @ObservationIgnored private var revision: Int
    /// Confirmation state per limit; only a new measurement advances it.
    @ObservationIgnored private var riskStates: [LimitID: RiskState] = [:]

    init(defaults: UserDefaults = .standard) {
        revisedAcceptance = HistoryFeature.revisedAcceptance(in: defaults)
        // The assessment needs the revised series (cycles split by reset, cap, unit and login): without them another
        // login's or cap's samples could feed it. Both are on by default since phase E1.
        assessmentEnabled = revisedAcceptance && AssessmentFeature.isEnabled(in: defaults)
        if revisedAcceptance {
            let loaded = HistoryStore.load()
            history = loaded.file.history
            revision = loaded.file.revision
            riskStates = loaded.file.riskStates ?? [:]
            historyDiagnostic = loaded.diagnostic
            store = HistoryStore()
        } else {
            history = UsageHistory.load()
            revision = 0
            store = nil
        }
    }

    /// One refresh's results. A cached Claude result or a reused in-flight fetch is a replay and adds nothing; a slow
    /// sibling never moves anyone's sample time. `inputs` (every shown instance with its frozen deadline, and the
    /// shown instances that failed with nothing cached) is read only with the assessment on.
    func accept(_ states: some Sequence<ProviderState>,
                assessing inputs: () -> (measured: [MeasurementInput], unread: [String])) {
        var validKeys: Set<String> = []
        for state in states {
            guard case .fresh(let snapshot) = state else { continue }
            history.recordMeasurement(snapshot, revised: revisedAcceptance)
            validKeys.formUnion(UsageHistory.seriesKeys(for: snapshot))
        }
        history.prune(keeping: validKeys)
        if assessmentEnabled {
            let shown = inputs()
            let next = AssessmentEngine.ingest(shown.measured, unread: shown.unread, deviceID: DeviceIdentity.id,
                                               history: history, previous: riskStates)
            riskStates = next.states
            frame = next
        }
        save()
    }

    private func save() {
        guard let store else { try? history.save(); return }
        revision += 1
        let file = HistoryFile(revision: revision, history: history, riskStates: assessmentEnabled ? riskStates : nil)
        Task {
            do {
                try await store.save(file)
                historyDiagnostic = nil
            } catch HistoryStore.SaveError.newerFormat {
                historyDiagnostic = "History is kept by a newer QuotaVadis. Estimates use this session's readings only."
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
