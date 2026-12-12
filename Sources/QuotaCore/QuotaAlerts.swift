import Foundation

/// Platform-neutral alert logic shared by the Mac app (after each refresh) and the iOS app (after each sync).
/// Decides which notifications to raise by comparing the previous and the current snapshots.
public struct QuotaAlert: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable {
        case threshold, reset, extraUsageUnexpected, extraUsageAtLimit
        /// Forecast category (opt-in, §3.6): a confirmed estimate puts full usage within the next two hours.
        case likely
        /// Forecast category: the cap was measured reached; said instead of a prediction.
        case reached
    }
    public var id: String { "\(kind.rawValue)/\(key)" }
    public let kind: Kind
    /// "<instanceID>/<history key>": `UsageHistory.keys`, the window id unless two windows share it.
    public let key: String
    public let title: String
    public let body: String

    public init(kind: Kind, key: String, title: String, body: String) {
        self.kind = kind; self.key = key; self.title = title; self.body = body
    }
}

public struct QuotaAlertEngine: Sendable {
    public var warnAtPercent: Int
    public var notifyOnReset: Bool
    /// Alert when paid extra usage grows — while limits are still available (you are paying although quota is
    /// left, e.g. a model outside your seat) and when it starts after a window hit 100%.
    public var notifyExtraUsage: Bool
    /// Warn when a confirmed estimate puts full usage within `forecastHorizon`, and when a cap is reached. Off by
    /// default (Decisions 6): only an explicit opt-in turns it on.
    public var notifyForecast: Bool
    /// Keys currently above the threshold (already warned). Persist between runs.
    public var warned: Set<String>
    /// Reset of the cycle each warned key was warned in: a reset is confirmed only by a new cycle (§3.6), so a
    /// countdown reaching zero or a correction below the threshold never announces one, nor warns twice per cycle.
    public var warnedCycles: [String: Date] = [:]
    /// Forecast events already handled, "<key>#likely" or "<key>#reached" → cycle reset (`distantPast` if unknown).
    public var forecastHandled: [String: Date] = [:]
    /// Last evaluated measurement per instance: an older one (a replayed payload) is not evaluated again.
    public var measuredAt: [String: Date] = [:]
    /// Account last evaluated per instance: another login under the same instance starts its limits over.
    public var accounts: [String: String] = [:]
    /// Account, unit and cap per credit line: a change starts a new baseline instead of reporting a jump.
    public var creditFingerprints: [String: String] = [:]
    /// Keys snoozed until a date (the user's "Snooze 1 hour": mutes the limit across categories), each prefixed with
    /// the `snoozeScope` it was snoozed under.
    public var snoozed: [String: Date]
    /// Whose limits are evaluated, as a prefix of `snoozed` keys: empty on the Mac, "<deviceID>|" on the phone, so a
    /// limit snoozed for one Mac stays loud for another with the same instance (§3.6 per device). Set by the host.
    public var snoozeScope = ""
    /// Paid lines in their one-hour growth cooldown. Kept apart from `snoozed`, so a growth alert never mutes the
    /// same budget's cap event.
    public var growthCooldown: [String: Date] = [:]
    /// Last seen paid amount per "<instanceID>/credit/<creditID>". Persist between runs.
    public var creditBaseline: [String: Double]
    /// Extra-usage alerts repeat at most once per hour per credit line.
    public static let extraUsageCooldown: TimeInterval = 3600
    /// Decisions 6: a prediction is sent only when its crossing is at most two hours ahead.
    public static let forecastHorizon: TimeInterval = 7_200
    /// §4.1.2: a measurement up to 2 min ahead of this clock is skew; further ahead it is a clock mismatch.
    static let clockSkew: TimeInterval = 120

    public init(warnAtPercent: Int, notifyOnReset: Bool, notifyExtraUsage: Bool = true, notifyForecast: Bool = false,
                warned: Set<String> = [], snoozed: [String: Date] = [:], creditBaseline: [String: Double] = [:]) {
        self.warnAtPercent = warnAtPercent
        self.notifyOnReset = notifyOnReset
        self.notifyExtraUsage = notifyExtraUsage
        self.notifyForecast = notifyForecast
        self.warned = warned
        self.snoozed = snoozed
        self.creditBaseline = creditBaseline
    }

    /// `key` as the notification carried it: `snoozeKey(for:)` of its alert.
    public mutating func snooze(key: String, for interval: TimeInterval = 3600, now: Date = .now) {
        snoozed[key] = now.addingTimeInterval(interval)
    }

    /// The key a notification hands back to `snooze(key:)`: the alert's key under the current scope.
    public func snoozeKey(for alert: QuotaAlert) -> String { snoozeScope + alert.key }

    func isSnoozed(_ key: String) -> Bool { snoozed[snoozeScope + key] != nil }

    /// Starts over from `snapshots` without raising anything: the state another source left (another Mac, an older
    /// build) is dropped, so a limit it had warned about can never come back as a reset or a credit jump. The user's
    /// own snoozes stay until they run out: switching Macs and back never unmutes a limit early.
    public mutating func seed(snapshots: [UsageSnapshot], frame: AssessmentFrame? = nil, now: Date = .now) {
        warned = []; warnedCycles = [:]; snoozed = snoozed.filter { $0.value > now }; creditBaseline = [:]; creditFingerprints = [:]
        forecastHandled = [:]; measuredAt = [:]; growthCooldown = [:]; accounts = [:]
        // Marks what is already likely or reached as handled. A reading within the skew ahead (another Mac's clock) is
        // seeded as of its own time: held back here, it would be announced once this clock caught up. `frame` must be
        // built at `seedInstant(snapshots:now:)` too, or the Mac's evidence for that reading is not in it yet.
        _ = evaluate(snapshots: snapshots, frame: frame, now: Self.seedInstant(snapshots: snapshots, now: now))
    }

    /// The instant `seed` evaluates at: `now`, or the newest reading up to the 2 min skew ahead of it.
    public static func seedInstant(snapshots: [UsageSnapshot], now: Date) -> Date {
        max(now, snapshots.map(\.fetchedAt).filter { $0.timeIntervalSince(now) <= clockSkew }.max() ?? now)
    }

    /// `titles` maps instance id → display title ("Claude Code · GoodData"). `frame` (the host's assessment at `now`)
    /// feeds the forecast category; without it only measured events are raised. Hosts evaluate even while delivery is
    /// off, so turning notifications on never replays what happened meanwhile.
    public mutating func evaluate(snapshots: [UsageSnapshot], titles: [String: String] = [:], frame: AssessmentFrame? = nil,
                                  now: Date = .now) -> [QuotaAlert] {
        var alerts: [QuotaAlert] = []
        snoozed = snoozed.filter { $0.value > now }
        growthCooldown = growthCooldown.filter { $0.value > now }
        // A time saved from a clock running ahead (an older build) would hold back every correct reading after it.
        measuredAt = measuredAt.filter { $0.value.timeIntervalSince(now) <= Self.clockSkew }
        var current: Set<String> = []
        for snapshot in snapshots {
            // Measured ahead of this clock: beyond 2 min a clock mismatch, within it an approximate time whose new
            // alerts wait for the clock, as the card's predictions do (§4.1.2). No event, and its time is not kept,
            // so the same reading is still new once the clock catches up.
            if snapshot.fetchedAt > now { continue }
            // A repeated or older measurement is not a new reading (§3.6 "distinct, current measurements only"): the
            // same payload loaded again later must not move a prediction into the horizon.
            if let last = measuredAt[snapshot.instanceID], snapshot.fetchedAt <= last { continue }
            measuredAt[snapshot.instanceID] = snapshot.fetchedAt
            // Another account under this instance: the previous one's warnings and handled events are not its own.
            let account = snapshot.account ?? "-"
            if let previous = accounts[snapshot.instanceID], previous != account {
                let prefix = snapshot.instanceID + "/"
                warned = warned.filter { !$0.hasPrefix(prefix) }
                warnedCycles = warnedCycles.filter { !$0.key.hasPrefix(prefix) }
                forecastHandled = forecastHandled.filter { !$0.key.hasPrefix(prefix) }
            }
            accounts[snapshot.instanceID] = account
            current.insert(snapshot.instanceID)
            let title = titles[snapshot.instanceID] ?? snapshot.provider.displayName
            // The history key (as in the assessment frame): two windows sharing an id (Codex primary and secondary
            // without a length) get distinct keys, and a forecast for one coalesces with and is snoozed with its threshold.
            let alertWindows = snapshot.alertWindows
            // A window already past its reset is no current reading (§4.1.3 "Waiting for new reading"): the card waits
            // for the new cycle, and so do its events.
            for (window, key) in zip(snapshot.windows, UsageHistory.keys(for: snapshot))
            where alertWindows.contains(window) && Self.isCurrent(window, at: now) {
                // "Never" (above 100) sends no threshold alert but still tracks a reached cycle, so the reset switch
                // stands on its own (§3.6).
                let above = window.usedPercent >= Double(min(warnAtPercent, 100))
                // A pre-0.7 key (no cycle saved) still above: it was warned in the current cycle.
                if above, warned.contains(key), warnedCycles[key] == nil { warnedCycles[key] = window.resetsAt }
                // A warned cycle ends only when the provider reports a later reset (2 min tolerance, as in RiskPolicy)
                // and the old one has passed, or usage fell to near empty (an early reset). A sliding reset is no cycle.
                if warned.contains(key), let old = warnedCycles[key], let reset = window.resetsAt {
                    if reset.timeIntervalSince(old) > 120, now >= old.addingTimeInterval(-120) || window.usedPercent < 15 {
                        warned.remove(key); warnedCycles[key] = nil
                        if !above, notifyOnReset, !isSnoozed(key) {
                            alerts.append(QuotaAlert(kind: .reset, key: key,
                                                     title: "\(title): \(window.title) reset",
                                                     body: "Back to \(100 - LimitPresentation.wholePercent(window.usedPercent))% available."))
                        }
                    } else {
                        continue                    // same cycle: one event per threshold, a dip is a correction
                    }
                }
                if above {
                    if !warned.contains(key) {
                        warned.insert(key)
                        warnedCycles[key] = window.resetsAt
                        if warnAtPercent <= 100, !isSnoozed(key) {
                            let reset = window.resetsAt.map { " · resets \($0.relativeLabel)" } ?? ""
                            alerts.append(QuotaAlert(kind: .threshold, key: key,
                                                     title: "\(title): \(window.title) at \(LimitPresentation.percent(window.usedPercent))",
                                                     body: "\(LimitPresentation.left(window.usedPercent))\(reset)" +
                                                        (snapshot.provider == .codex && window.kind == .model ? ". Applies to this model limit only." : "")))
                        }
                    }
                } else if warned.contains(key), window.resetsAt != nil || window.usedPercent < 15 {
                    // Without a known cycle: today's rule, a fall to near empty is the reset; a dip above that is a
                    // correction and keeps the warning. (A reset date here without a saved cycle is a pre-0.7 key first
                    // read below the threshold: cleared as before.)
                    warned.remove(key); warnedCycles[key] = nil
                    if notifyOnReset, window.usedPercent < 15, !isSnoozed(key) {
                        alerts.append(QuotaAlert(kind: .reset, key: key,
                                                 title: "\(title): \(window.title) reset",
                                                 body: "Back to \(100 - LimitPresentation.wholePercent(window.usedPercent))% available."))
                    }
                }
            }
            alerts += extraUsageAlerts(for: snapshot, title: title, now: now)
        }
        // Evaluated even with the forecast switch off (§3.6), so turning it on never replays a likely or reached
        // limit the card already shows.
        if let frame {
            let forecasts = forecastAlerts(frame: frame, instances: current, now: now)
            if notifyForecast {
                // One notification per limit: reached, then likely, then threshold or paid growth; the rest are handled
                // with it (the growth cooldown is already set).
                let covered = Set(forecasts.map(\.key))
                let merged: Set<QuotaAlert.Kind> = [.threshold, .extraUsageUnexpected, .extraUsageAtLimit]
                alerts.removeAll { merged.contains($0.kind) && covered.contains($0.key) }
                alerts += forecasts
            }
        }
        return Self.private(alerts, organizations: snapshots.compactMap(\.organization))
    }

    /// Previews show on a locked screen: no organization name of an account (§3.6 "Omit private account details"), so
    /// "Claude Code · Acme: Session at 80%" says "Claude Code: Session at 80%".
    /// ponytail: strips the " · <organization>" the hosts' titles add; a host title in another shape would need its own.
    static func `private`(_ alerts: [QuotaAlert], organizations: [String]) -> [QuotaAlert] {
        let marks = organizations.filter { !$0.isEmpty }.map { " · " + $0 }
        guard !marks.isEmpty else { return alerts }
        func clean(_ text: String) -> String { marks.reduce(text) { $0.replacingOccurrences(of: $1, with: "") } }
        return alerts.map { QuotaAlert(kind: $0.kind, key: $0.key, title: clean($0.title), body: clean($0.body)) }
    }

    /// The alert key of an assessed limit: a window's "<instance>/<window>", a budget's "<instance>/credit/<id>", so a
    /// snooze mutes the limit across categories.
    static func key(of limit: LimitAssessment) -> String {
        let source = limit.kind == .budget && limit.sourceKey.hasPrefix("credit:")
            ? "credit/" + limit.sourceKey.dropFirst("credit:".count) : limit.sourceKey
        return "\(limit.id.instanceID)/\(source)"
    }

    /// §3.6 forecast category, from limits of `instances` measured anew. Reached is said instead of a prediction;
    /// likely only once confirmed (`RiskPolicy`), current, and full within the horizon. Once per cycle each.
    private mutating func forecastAlerts(frame: AssessmentFrame, instances: Set<String>, now: Date) -> [QuotaAlert] {
        var alerts: [QuotaAlert] = []
        for limit in frame.limits where instances.contains(limit.id.instanceID) {
            let entry = DisplayFrame.Entry(limit, at: now)
            let key = Self.key(of: limit)
            let cycle = limit.reading.reset ?? .distantPast
            // No known cycle (a budget without a reset date): a fall to near empty starts a new one, as for windows.
            if limit.reading.reset == nil, limit.used < 15 {
                forecastHandled["\(key)#reached"] = nil; forecastHandled["\(key)#likely"] = nil
            }
            func handled(_ tag: String) -> Bool { forecastHandled["\(key)#\(tag)"].map { abs($0.timeIntervalSince(cycle)) <= 120 } ?? false }
            func mark(_ tag: String) { forecastHandled["\(key)#\(tag)"] = cycle }
            let resets = limit.reading.reset.map { " Resets \($0.resetLabel(now: now))." } ?? ""
            let measured = " Measured \(limit.reading.measuredAt.appFormatted(date: .omitted, time: .shortened))."
            switch entry.severity {
            case .reached?:
                guard !handled("reached") else { continue }
                mark("reached"); mark("likely")
                guard !isSnoozed(key) else { continue }
                alerts.append(QuotaAlert(kind: .reached, key: key, title: "\(limit.title): reached",
                                         body: "\(LimitPresentation.percent(limit.used)) used.\(resets)\(measured)"))
            case .likely?:
                guard !handled("likely"), !handled("reached"), limit.evidence?.isLocal != true,
                      let crossing = entry.crossing, crossing > now,
                      crossing.timeIntervalSince(now) <= Self.forecastHorizon else { continue }
                mark("likely")
                guard !isSnoozed(key) else { continue }
                let at = crossing.appFormatted(date: .omitted, time: .shortened)
                alerts.append(QuotaAlert(kind: .likely, key: key, title: "\(limit.title): likely full",
                                         body: "\(LimitPresentation.percent(limit.used)) used. The estimate puts full usage at \(at).\(resets)\(measured)"))
            default:
                continue
            }
        }
        // Old cycles' marks are dropped once their reset has passed by a day.
        forecastHandled = forecastHandled.filter { $0.value == .distantPast || $0.value > now.addingTimeInterval(-86_400) }
        return alerts
    }

    /// Before its reset (or without one): a measured window still describes the cycle it was read in.
    static func isCurrent(_ window: UsageWindow, at now: Date) -> Bool { window.resetsAt.map { now < $0 } ?? true }

    private mutating func extraUsageAlerts(for snapshot: UsageSnapshot, title: String, now: Date) -> [QuotaAlert] {
        var alerts: [QuotaAlert] = []
        for credit in snapshot.credits {
            let key = "\(snapshot.instanceID)/credit/\(credit.id)"
            // Only paid spend grows into an alert: an included mirror or a balance never does (§3.6). Without a role
            // (older payloads) a line sharing a window's id is that window's mirror (Cursor's "plan"), as in
            // `UsageHistory.creditSeries`.
            let paid = credit.role.map { $0 == .cappedBudget || $0 == .paidMeter }
                ?? !snapshot.windows.contains { $0.id == credit.id }
            guard paid else {
                creditBaseline[key] = nil; creditFingerprints[key] = nil
                continue
            }
            // A new account, unit or cap starts a new baseline. So does a saved baseline without a fingerprint (pre-0.7):
            // its account is unknown, so the migration seeds it silently (§5.3) instead of reporting a jump.
            let fingerprint = "\(snapshot.account ?? "-")|\(credit.currency)|\(credit.limit.map { "\($0)" } ?? "-")"
            let changed = creditFingerprints[key].map { $0 != fingerprint } ?? true
            creditFingerprints[key] = fingerprint
            let previous = changed ? nil : creditBaseline[key]
            creditBaseline[key] = credit.used
            // First sighting only sets the baseline; a decrease is a new billing period. Growth is one provider minor
            // unit where it is known, else the old 0.005 tolerance.
            let tolerance = credit.minorUnit.map { $0 / 2 } ?? 0.005
            guard notifyExtraUsage, let previous, credit.used > previous + tolerance else { continue }
            guard !isSnoozed(key), growthCooldown[key] == nil else { continue }
            let delta = credit.used - previous
            let amount = { (v: Double) in credit.describe(v) }
            let exhausted = snapshot.alertWindows.filter { $0.usedPercent >= 100 && Self.isCurrent($0, at: now) }
            if exhausted.isEmpty {
                alerts.append(QuotaAlert(kind: .extraUsageUnexpected, key: key,
                                         title: "\(title): paying extra usage while limits remain",
                                         body: "\(credit.title) grew by \(amount(delta)) to \(amount(credit.used)) although no window is exhausted."))
            } else {
                let names = exhausted.map(\.title).joined(separator: ", ")
                // The cheapest advice: if the exhausted window resets soon, waiting beats paying.
                let soonest = exhausted.compactMap(\.resetsAt).min()
                var body = "\(names) is exhausted; further use is billed. \(credit.title) grew by \(amount(delta)) to \(amount(credit.used))."
                var heading = "\(title): extra usage started"
                if let soonest, soonest > now {
                    let minutes = Int(soonest.timeIntervalSince(now) / 60)
                    body += " Resets \(soonest.resetLabel(now: now))."
                    if minutes <= 90 { heading = "\(title): paying extra usage, reset in \(minutes) min" }
                }
                alerts.append(QuotaAlert(kind: .extraUsageAtLimit, key: key, title: heading, body: body))
            }
            growthCooldown[key] = now.addingTimeInterval(Self.extraUsageCooldown)
        }
        return alerts
    }
}

// MARK: - Persistence

extension QuotaAlertEngine {
    /// Everything the engine remembers between runs, one JSON value per device (§3.6: snoozes and event state survive
    /// a restart). The pre-0.7 keys `warnedKeys` and `creditBaseline` are still written for a rollback and read once
    /// when this value is missing.
    struct Stored: Codable {
        var warned: Set<String>
        var warnedCycles: [String: Date]
        var snoozed: [String: Date]
        var creditBaseline: [String: Double]
        var creditFingerprints: [String: String]
        var forecastHandled: [String: Date]
        var measuredAt: [String: Date]
        /// Optional: state saved before the cooldown had its own map still decodes.
        var growthCooldown: [String: Date]?
        /// Optional: state saved before accounts were kept still decodes (and is taken as the same account).
        var accounts: [String: String]?
    }

    public static let stateKey = "alertState"

    public mutating func restore(from defaults: UserDefaults) {
        if let data = defaults.data(forKey: Self.stateKey), let s = try? JSONDecoder().decode(Stored.self, from: data) {
            warned = s.warned; warnedCycles = s.warnedCycles; snoozed = s.snoozed; creditBaseline = s.creditBaseline
            creditFingerprints = s.creditFingerprints; forecastHandled = s.forecastHandled; measuredAt = s.measuredAt
            growthCooldown = s.growthCooldown ?? [:]; accounts = s.accounts ?? [:]
        } else {
            warned = Set(defaults.stringArray(forKey: "warnedKeys") ?? [])
            creditBaseline = defaults.dictionary(forKey: "creditBaseline") as? [String: Double] ?? [:]
        }
    }

    public func save(to defaults: UserDefaults) {
        let s = Stored(warned: warned, warnedCycles: warnedCycles, snoozed: snoozed, creditBaseline: creditBaseline,
                       creditFingerprints: creditFingerprints, forecastHandled: forecastHandled, measuredAt: measuredAt,
                       growthCooldown: growthCooldown, accounts: accounts)
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: Self.stateKey) }
        defaults.set(warned.sorted(), forKey: "warnedKeys")
        defaults.set(creditBaseline, forKey: "creditBaseline")
    }
}
