import Foundation
import Observation
import SwiftUI
import UserNotifications
import WidgetKit
import QuotaCore

/// Reads every Mac's published payload from the iCloud private database. No fetching of provider APIs on iOS.
@MainActor
@Observable
final class DeviceStore {
    static let shared = DeviceStore()
    enum RefreshResult { case newData, noData, failed }
    private var refreshTask: Task<RefreshResult, Never>?
    /// The last good devices and how the latest iCloud read went: a failed read keeps them, a confirmed empty one
    /// clears them (`CompanionRead`).
    private(set) var read = CompanionRead()
    var devices: [DevicePayload] { read.devices }
    var status: CloudSync.Status = .unknown
    var lastRefresh: Date?
    /// Beside data that did arrive: a Mac record that could not be read, or the widget file that could not be written.
    var note: String?
    /// What the screen says after a refresh: the failure, else the note.
    var lastError: String? { read.failure ?? note }
    var isRefreshing = false
    /// Cards showing every limit ("+N more" opened), by `MainBarPicks` key. Not saved: a view of the list.
    var expanded: Set<String> = []
    /// Samples of what the Macs measured, recorded here as payloads arrive (foreground, push, background refresh).
    /// The Mac's own history is not synced; see `recordHistory`. With revised acceptance (`HistoryFeature`, a local
    /// flag) it lives in its own revisioned file; the old one stays for rollback.
    private(set) var history = UsageHistory()
    private let revisedHistory = HistoryFeature.revisedAcceptance()
    private let historyWriter = UsageHistoryWriter()
    private let historyStore = HistoryStore()
    @ObservationIgnored private var historyRevision = 0
    /// Main bar pick per Mac and provider instance, local to this phone (§5.3). The pre-0.7 `primaryWindowIDs` stay
    /// untouched as the fallback.
    private(set) var picks: MainBarPicks {
        didSet {
            guard picks != oldValue else { return }
            UserDefaults.standard.set(picks.scoped, forKey: MainBarPicks.storageKey)
            // The widgets draw the confirmed Mac's main bars (§3.5): a new pick reaches them at once.
            if let device = selection.confirmed, picks.picks(for: device) != oldValue.picks(for: device) {
                SharedStore.mainPicks = picks.picks(for: device)
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }
    /// The Mac whose readings the alert engine last evaluated; another Mac is seeded first, not announced.
    @ObservationIgnored private var alertedDeviceID: String? {
        didSet { UserDefaults.standard.set(alertedDeviceID, forKey: "alertedDeviceID") }
    }

    // Notifications, evaluated locally whenever new numbers arrive (foreground or silent push).
    var notificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(notificationsEnabled, forKey: "notificationsEnabled")
            // A refusal shows the way to Settings at once, on the screen that asked.
            if notificationsEnabled {
                Task {
                    _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                    await self.checkNotificationPermission()
                }
            }
        }
    }
    var warnAtPercent: Int { didSet { UserDefaults.standard.set(warnAtPercent, forKey: "warnAtPercent"); alerts.warnAtPercent = warnAtPercent } }
    var notifyOnReset: Bool { didSet { UserDefaults.standard.set(notifyOnReset, forKey: "notifyOnReset"); alerts.notifyOnReset = notifyOnReset } }
    var notifyExtraUsage: Bool { didSet { UserDefaults.standard.set(notifyExtraUsage, forKey: "notifyExtraUsage"); alerts.notifyExtraUsage = notifyExtraUsage } }
    /// Likely-full and reached notifications (§3.6): off until the user turns them on.
    var notifyForecast: Bool { didSet { UserDefaults.standard.set(notifyForecast, forKey: "notifyForecast"); alerts.notifyForecast = notifyForecast } }
    /// iOS refused notification permission; Settings offers the app's notification settings.
    var notificationsDenied = false
    private var alerts: QuotaAlertEngine

    /// Remembered device choice; without one the most recently updated Mac. Switching hands the new Mac to the widgets
    /// in the same step (§3.4); its alerts are seeded on the next evaluation.
    var selectedDeviceID: String? {
        didSet {
            guard selectedDeviceID != oldValue else { return }
            UserDefaults.standard.set(selectedDeviceID, forKey: "selectedDeviceID")
            if let device = selectedDevice { picks.migrate(device) }
            updateWidgets()
        }
    }

    /// Same samples as the Mac app's Settings button.
    func sendTestNotifications() {
        let now = Date(); let soon = now.addingTimeInterval(30 * 60)
        let samples = [
            QuotaAlert(kind: .threshold, key: "test/threshold", title: "Claude Code: Session at 85%", body: "15% left · resets \(soon.resetLabel(now: now))"),
            QuotaAlert(kind: .reset, key: "test/reset", title: "Codex: Weekly reset", body: "Back to 100% available."),
            QuotaAlert(kind: .extraUsageUnexpected, key: "test/extra-unexpected", title: "Claude Code: paying extra usage while limits remain",
                       body: "Extra usage grew by $0.42 to $3.17 although no window is exhausted."),
            QuotaAlert(kind: .extraUsageAtLimit, key: "test/extra-limit", title: "Claude Code: paying extra usage, reset in 30 min",
                       body: "Session is exhausted; further use is billed. Extra usage grew by $0.42 to $3.59. Resets \(soon.resetLabel(now: now))."),
            QuotaAlert(kind: .likely, key: "test/likely", title: "Claude Code · Session: likely full",
                       body: "97% used. The estimate puts full usage at \(now.addingTimeInterval(20 * 60).appFormatted(date: .omitted, time: .shortened)). Resets \(soon.resetLabel(now: now))."),
        ]
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            for alert in samples {
                let content = UNMutableNotificationContent()
                content.title = alert.title; content.body = alert.body
                content.sound = alert.kind == .reset ? nil : .default
                content.categoryIdentifier = Self.alertCategory   // the samples show the Snooze action, as real alerts do
                content.userInfo = ["key": alert.key]
                try? await center.add(UNNotificationRequest(identifier: alert.id + "/" + UUID().uuidString, content: content,
                                                 trigger: UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false)))
            }
        }
    }

    /// Only for the Mac the user chose (or the newest, without a choice): never for one shown in place of a missing
    /// choice. A Mac evaluated for the first time is seeded silently. Evaluated with the switch off too, so turning it
    /// on never replays what happened meanwhile. Predictions come only from the Mac's confirmed decisions.
    private func evaluateAlerts() async {
        guard let device = selection.confirmed else { return }
        var titles: [String: String] = [:]
        for s in device.snapshots { titles[s.instanceID] = s.displayTitle }
        let now = Date.now
        let frame = AssessmentEngine.companion(device, now: now)
        // Snoozes are this Mac's: the same limit on another Mac stays loud (§3.6 per device).
        alerts.snoozeScope = device.deviceID + "|"
        var due: [QuotaAlert] = []
        if CompanionSelection.seedsAlerts(lastAlertedDeviceID: alertedDeviceID, device: device) {
            // Seeding takes every measured limit, stale too, so none of them is announced later. Its frame is built at
            // the instant it seeds at, so a reading from a Mac slightly ahead already carries the Mac's evidence.
            let instant = QuotaAlertEngine.seedInstant(snapshots: device.alertableSnapshots, now: now)
            alerts.seed(snapshots: device.alertableSnapshots, frame: AssessmentEngine.companion(device, now: instant), now: now)
            alertedDeviceID = device.deviceID
        } else {
            // Only current measurements raise alerts (§3.6): a stale reading opened hours later stays silent.
            let current = device.alertableSnapshots.filter { device.status(for: $0).freshness(now: now) == .fresh }
            due = alerts.evaluate(snapshots: current, titles: titles, frame: frame, now: now)
        }
        alerts.save(to: .standard)
        guard notificationsEnabled else { return }
        let center = UNUserNotificationCenter.current()
        for alert in due {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            content.sound = alert.kind == .reset ? nil : .default
            content.threadIdentifier = alert.key.split(separator: "/").first.map(String.init) ?? "quota"
            content.categoryIdentifier = Self.alertCategory
            content.userInfo = ["key": alerts.snoozeKey(for: alert)]
            try? await center.add(UNNotificationRequest(identifier: alert.id + "/" + UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// The widgets follow the confirmed Mac. A confirmed empty read clears them; a failed read or a missing choice
    /// leaves the last handoff, which ages to stale on its own rather than showing another Mac.
    nonisolated static let alertCategory = "quota"
    nonisolated static let snoozeAction = "snooze"

    /// The alert's "Snooze 1 hour": mutes that limit across categories, kept across a relaunch.
    func snooze(key: String) {
        alerts.snooze(key: key)
        alerts.save(to: .standard)
    }

    /// Whether iOS lets the app notify; Settings links to the app's notification settings when it does not.
    func checkNotificationPermission() async {
        notificationsDenied = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    private func updateWidgets() {
        let handoff: Task<HandoffResult, Never>
        if let device = selection.confirmed {
            SharedStore.mainPicks = picks.picks(for: device)
            handoff = SharedStore.enqueue(device)
        }
        else if read.outcome == .confirmedEmpty { handoff = SharedStore.enqueueClear() }
        else { return }
        widgetHandoff = Task {
            guard await handoff.value != .superseded else { return }   // the newer one reloads
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// The latest hand-off, so a background refresh does not end before the file is written.
    @ObservationIgnored private var widgetHandoff: Task<Void, Never>?

    /// Waits for the newest hand-off, also one started meanwhile (another Mac picked): a superseded one ends early.
    private func widgetsWritten() async {
        while let current = widgetHandoff {
            await current.value
            if widgetHandoff == current { widgetHandoff = nil }
        }
    }

    private let cloud = CloudSync()
    private static let cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("devices.json")

    init() {
        let d = UserDefaults.standard
        notificationsEnabled = d.object(forKey: "notificationsEnabled") as? Bool ?? false
        warnAtPercent = d.object(forKey: "warnAtPercent") as? Int ?? 80
        notifyOnReset = d.object(forKey: "notifyOnReset") as? Bool ?? true
        notifyExtraUsage = d.object(forKey: "notifyExtraUsage") as? Bool ?? true
        notifyForecast = d.bool(forKey: "notifyForecast")
        var engine = QuotaAlertEngine(warnAtPercent: d.object(forKey: "warnAtPercent") as? Int ?? 80,
                                      notifyOnReset: d.object(forKey: "notifyOnReset") as? Bool ?? true,
                                      notifyExtraUsage: d.object(forKey: "notifyExtraUsage") as? Bool ?? true,
                                      notifyForecast: d.bool(forKey: "notifyForecast"))
        engine.restore(from: d)
        alerts = engine
        selectedDeviceID = UserDefaults.standard.string(forKey: "selectedDeviceID")
        // The old Observatory toggle becomes the theme picker's choice; the widgets get a copy in the App Group.
        SharedStore.appTheme = AppTheme.migrate(d)
        picks = MainBarPicks(defaults: d)
        alertedDeviceID = d.string(forKey: "alertedDeviceID")
        if revisedHistory {
            let loaded = HistoryStore.load()
            history = loaded.file.history
            historyRevision = loaded.file.revision
        } else {
            history = UsageHistory.load()
        }
        // Last known payloads so the app opens with content offline.
        if let data = try? Data(contentsOf: Self.cacheURL),
           let cached = try? JSONDecoder.iso.decode([DevicePayload].self, from: data) {
            read = CompanionRead(cached: cached)
        }
    }

    var selection: CompanionSelection { CompanionSelection(devices: devices, selectedID: selectedDeviceID) }

    /// For a device Picker: the confirmed Mac, nil ("Choose a Mac…") while the choice is missing; only a Mac the user
    /// picks is written (§3.4).
    var devicePickBinding: Binding<String?> {
        Binding(get: { self.selection.pickedID },
                set: { self.selectedDeviceID = CompanionSelection.choice(afterPicking: $0, saved: self.selectedDeviceID) })
    }

    /// The Mac on screen: the chosen one, or the newest while there is no choice or the choice is missing.
    var selectedDevice: DevicePayload? { selection.shown }

    func start() async {
        // After an app update the widget file is still there; let the new extension draw it before iCloud answers.
        WidgetCenter.shared.reloadAllTimelines()
        await refresh()
        try? await cloud.ensureSubscription()
    }

    @discardableResult
    func refresh() async -> RefreshResult {
        // A push joining an ongoing foreground refresh must wait for its writes as well.
        if let refreshTask { return await refreshTask.value }
        let task = Task { await performRefresh() }
        refreshTask = task
        let result = await task.value
        refreshTask = nil
        return result
    }

    func refreshIfNeeded() async {
        if lastRefresh.map({ Date.now.timeIntervalSince($0) < 60 }) != true { await refresh() }
    }

    private func performRefresh() async -> RefreshResult {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            status = try await withTimeout(seconds: 10) { await self.cloud.accountStatus() }
            guard status == .available else {
                read.fail("iCloud is unavailable. Check your account and connection, then refresh.")
                return .failed
            }
            let fetched = try await withTimeout(seconds: 15) { try await self.cloud.fetchAll() }
            let readWarning = await cloud.lastReadWarning
            // A confirmed empty read clears the cache; a failed one (or one that decoded no record) keeps the last
            // good devices and says so. The screen takes the new devices only once the cache holds them: a failed
            // write keeps app, cache and widgets on the old ones, and the next read tries again.
            var next = read
            let changed = next.apply(fetched: fetched, warning: readWarning)
            if next.isConfirmed, changed { try JSONEncoder.iso.encode(fetched).write(to: Self.cacheURL, options: .atomic) }
            read = next
            guard read.isConfirmed else { return .failed }
            if let device = selectedDevice { picks.migrate(device) }
            await recordHistory()
            updateWidgets()
            await widgetsWritten()
            await evaluateAlerts()
            lastRefresh = .now
            // Data arrived; a widget-file problem or a skipped Mac record is shown as a note, not as a failed refresh.
            note = SharedStore.lastError.map { "Widgets could not be updated: \($0)" } ?? readWarning
            return changed ? .newData : .noData
        } catch {
            read.fail(error.localizedDescription)
            return .failed
        }
    }
}

extension DeviceStore {
    /// Each Mac's snapshots at their measurement time. Saved off the main thread by one writer, newest revision wins;
    /// the refresh waits for the save, so a background refresh reports completion only once it is on disk. The file
    /// is a few hundred KB at most (600 samples per window, pruned to the window's length).
    private func recordHistory() async {
        history.record(payloads: devices, revised: revisedHistory)
        historyRevision += 1
        if revisedHistory { try? await historyStore.save(HistoryFile(revision: historyRevision, history: history)) }
        else { try? await historyWriter.save(history, revision: historyRevision) }
    }

    /// One Mac's limits at a viewing instant: the Mac's own estimate where its evidence matches, a local one
    /// elsewhere (`AssessmentEngine.companion`). Pure, so a view may call it while rendering.
    func frame(of device: DevicePayload, now: Date) -> AssessmentFrame {
        AssessmentEngine.companion(device, now: now)
    }

    /// The shown Mac's summary and badge at `now`; nil without a Mac.
    func display(now: Date) -> DisplayFrame? {
        selectedDevice.map { frame(of: $0, now: now).display(at: now) }
    }

    /// The saved main pick of an instance on a Mac, as saved: it may name a limit this reading lacks.
    func pick(_ snapshot: UsageSnapshot, on device: DevicePayload) -> String? {
        picks.pick(device: device.deviceID, instance: snapshot.instanceID)
    }

    func pickBinding(_ snapshot: UsageSnapshot, on device: DevicePayload) -> Binding<String?> {
        Binding(get: { self.pick(snapshot, on: device) },
                set: { self.picks.set($0, device: device.deviceID, instance: snapshot.instanceID) })
    }

    /// For a Picker: the pick while one of `entries` is it, Automatic otherwise (a Picker with no matching tag would
    /// write its first tag back). A pick this reading lacks stays saved until the user picks again.
    func reportedPickBinding(_ snapshot: UsageSnapshot, on device: DevicePayload, entries: [LimitAssessment]) -> Binding<String?> {
        Binding(get: {
            self.pick(snapshot, on: device).flatMap { LimitSelection.resolve($0, among: entries.map(\.sourceKey)) }
        }, set: { self.picks.set($0, device: device.deviceID, instance: snapshot.instanceID) })
    }
}

extension JSONEncoder { static let iso: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }() }
extension JSONDecoder { static let iso: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }() }
