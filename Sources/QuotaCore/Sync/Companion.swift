import Foundation

// The iPhone companion (Docs/redesign-astra-6.3.md §3.4, §5.2–5.3, phase D1): the same assessment, selection and
// summary as the Mac, built from one Mac's published payload at a viewing instant. Pure, so the app only renders.

public extension UsageSnapshot {
    /// "Claude Code", or "Claude Code · Work" for a second instance.
    var displayTitle: String {
        instanceID == provider.rawValue ? provider.displayName : "\(provider.displayName) · \(organization ?? instanceID)"
    }
}

public extension AssessmentEngine {
    /// One Mac's payload assessed at `now`. A limit whose reading the Mac's evidence matches (B4, still valid) takes
    /// the Mac's estimate and decision, so both devices agree on risk. Any other limit gets a local, window-average
    /// estimate from the reading alone, marked `Evidence.isLocal`: with no previous state it is never confirmed, so
    /// never predictive red (§5.3 "New reader, old Mac"). Measured reached stays reached. Rebuilt at every viewing
    /// instant, never persisted; the phone's own history is kept for inspection only.
    static func companion(_ device: DevicePayload, now: Date, policy: ForecastPolicy = .current,
                          calendar: Calendar = .current) -> AssessmentFrame {
        let inputs = device.snapshots.map { snapshot in
            let status = device.status(for: snapshot)
            return MeasurementInput(snapshot: snapshot, name: snapshot.displayTitle, failed: status.errorCode != nil,
                                    staleAt: status.staleAt ?? MeasurementPolicy.staleAt(measuredAt: snapshot.fetchedAt,
                                                                                         interval: status.refreshInterval))
        }
        var frame = assess(inputs, unread: device.unreadInstances(now: now), deviceID: device.deviceID, previous: [:],
                           policy: policy, calendar: calendar) { _, _, rate in
            var local = RateEstimator.evidence(for: rate, history: [], policy: policy)
            local?.isLocal = true
            return local
        }
        for i in frame.limits.indices {
            let limit = frame.limits[i]
            let budget = limit.kind == .budget
            guard let entry = device.evidence(instanceID: limit.id.instanceID, sourceID: limit.id.sourceID,
                                              measuredAt: limit.reading.measuredAt, reset: limit.reading.reset,
                                              usedPercent: limit.reading.used, unit: budget ? limit.unit ?? "" : "percent",
                                              cap: budget ? limit.cap : nil, now: now, policy: policy) else { continue }
            frame.limits[i].evidence = Evidence(mac: entry, policy: policy)
            frame.limits[i].decision = RiskDecision(mac: entry)
            frame.states[limit.id] = frame.limits[i].decision.state
        }
        return frame
    }
}

public extension DevicePayload {
    /// Instances the Mac tracks but could not read, with nothing cached: never "all clear" while one is unread. A tool
    /// that is not installed on the Mac is not the phone's problem.
    func unreadInstances(now: Date) -> [String] {
        (providerStatuses ?? []).filter { status in
            !snapshots.contains { $0.instanceID == status.instanceID } && status.freshness(now: now) == .error
        }.map(\.instanceID)
    }
}

extension Evidence {
    /// The Mac's evidence as the estimator would have returned it, both projections recomputed (§5.3). The count of
    /// rising intervals is the Mac's; from a Mac that does not send it: two when the blend qualified (which needs two),
    /// one for any other credible rise, so the phone may understate a rise ("Recent jump") but never overstate one.
    init(mac entry: EvidenceEntry, policy: ForecastPolicy) {
        self.init(baselinePerHour: entry.baselineRate, recentPerHour: entry.recentRate,
                  recentSpan: TimeInterval(entry.recentSeconds), sampleCount: entry.sampleCount, recentWeight: entry.weight,
                  confidence: entry.confidence, reason: entry.reasonCode.flatMap(PauseReason.init(rawValue:)),
                  risingIntervals: entry.risingIntervals ?? (entry.weight > 0 ? 2 : entry.credibleRise ? 1 : 0),
                  estimate: entry.estimate(policy: policy), scenario: entry.scenario(policy: policy),
                  baselineCrossing: nil, jumpCapsSeverity: false)
    }
}

extension RiskDecision {
    /// The Mac's decision for the very reading the entry matched; the clock still applies through `effective`.
    init(mac entry: EvidenceEntry) {
        var state = RiskState()
        state.cycleReset = entry.reset
        state.decidedAt = entry.measuredAt
        state.decidedUsed = entry.usedPercent
        state.severity = entry.severity
        state.reason = entry.reasonCode.flatMap(PauseReason.init(rawValue:))
        state.cause = entry.causeCode.flatMap(WatchCause.init(rawValue:))
        state.confirmed = entry.confirmedAt != nil
        state.candidateSince = entry.confirmedAt
        self.init(severity: state.severity, reason: state.reason, cause: state.cause, state: state)
    }
}

// MARK: - Which Mac

/// The Mac the phone shows, and the one it may notify and hand to the widgets (§3.4). Without a choice: the most
/// recently updated Mac. A deliberate choice that is missing from the read still lets the screen show another Mac,
/// with an explicit offer to switch, but nothing is sent or handed over for that other Mac until the user picks it.
public struct CompanionSelection: Sendable, Hashable {
    public var shown: DevicePayload?
    /// The Mac notifications and widgets follow; nil while a deliberate choice is missing.
    public var confirmed: DevicePayload?
    /// The deliberately chosen Mac is not in the read.
    public var selectionMissing: Bool

    /// `devices` newest first, as `CloudSync.fetchAll` returns them.
    public init(devices: [DevicePayload], selectedID: String?) {
        let chosen = selectedID.flatMap { id in devices.first { $0.deviceID == id } }
        shown = chosen ?? devices.first
        selectionMissing = selectedID != nil && chosen == nil
        confirmed = selectionMissing ? nil : shown
    }

    /// The Mac a picker marks as chosen: the confirmed one. While a choice is missing none is marked, so choosing the
    /// Mac already on screen still writes the choice and confirms it.
    public var pickedID: String? { confirmed?.deviceID }

    /// The saved choice after a Mac picker is set to `tag`: a Mac the user picked, or the saved choice unchanged for
    /// the "Choose a Mac…" placeholder (nil), so a picker never writes a Mac on its own (§3.4).
    public static func choice(afterPicking tag: String?, saved: String?) -> String? { tag ?? saved }

    /// "Work Mac is not sharing right now. Showing Home Mac." while a deliberate choice is missing.
    public func missingNotice(selectedName: String?) -> String? {
        guard selectionMissing, let shown else { return nil }
        return "\(selectedName ?? "The chosen Mac") is not sharing right now. Showing \(shown.deviceName)."
    }

    /// Alerts are seeded, not sent, for the first evaluation of a Mac (first run after an update, a device switch):
    /// thresholds that another Mac or an older build already crossed are not announced again (§3.6).
    public static func seedsAlerts(lastAlertedDeviceID: String?, device: DevicePayload) -> Bool {
        lastAlertedDeviceID != device.deviceID
    }
}

// MARK: - Reading iCloud

/// What the phone holds after each iCloud read. A failed read keeps the last good devices and says so; so does a read
/// that reached iCloud but could not decode any record. Only a read that confirmed there is no record clears them
/// (and with them the cache and the widgets).
public struct CompanionRead: Sendable, Hashable {
    public enum Outcome: Sendable, Hashable {
        /// Nothing read yet in this run; `devices` may be the cache.
        case notYet
        case loaded
        /// iCloud answered: no Mac publishes.
        case confirmedEmpty
        /// The read failed; `devices` are the last good ones.
        case failed(String)
    }

    public var devices: [DevicePayload]
    public var outcome: Outcome

    public init(cached: [DevicePayload] = []) {
        devices = cached
        outcome = .notYet
    }

    /// A completed read: `fetched` newest first, `warning` naming the records that could not be read. Returns whether
    /// the devices changed, so the caller writes its cache and widgets only then and reports new data.
    @discardableResult
    public mutating func apply(fetched: [DevicePayload], warning: String?) -> Bool {
        if fetched.isEmpty, let warning {
            outcome = .failed(warning)
            return false
        }
        outcome = fetched.isEmpty ? .confirmedEmpty : .loaded
        let changed = devices != fetched
        devices = fetched
        return changed
    }

    public mutating func fail(_ message: String) {
        outcome = .failed(message)
    }

    /// The failure to show beside the last good devices or on the empty screen.
    public var failure: String? {
        if case .failed(let message) = outcome { return message }
        return nil
    }

    /// Whether the cache and widgets should follow `devices` now: never after a failure.
    public var isConfirmed: Bool { outcome == .loaded || outcome == .confirmedEmpty }
}

// MARK: - Main bar picks per Mac

/// The main bar pick per Mac and provider instance (§5.3): local to the phone, never synced. Picks saved before
/// 0.7 were keyed by instance alone (`primaryWindowIDs`); they are copied to a Mac on first use of a matching
/// instance there, and stay as the fallback for any Mac that has no pick of its own until the user picks there.
public struct MainBarPicks: Sendable, Hashable {
    public static let storageKey = "mainBarPicks"
    public static let legacyKey = "primaryWindowIDs"
    /// Stored for an explicit Automatic, so a legacy pick no longer applies on that Mac.
    static let automatic = ""

    /// "<deviceID>|<instanceID>" → source key, or `automatic`.
    public private(set) var scoped: [String: String]
    public let legacy: [String: String]

    public init(scoped: [String: String] = [:], legacy: [String: String] = [:]) {
        self.scoped = scoped; self.legacy = legacy
    }

    public init(defaults: UserDefaults) {
        self.init(scoped: defaults.dictionary(forKey: Self.storageKey) as? [String: String] ?? [:],
                  legacy: defaults.dictionary(forKey: Self.legacyKey) as? [String: String] ?? [:])
    }

    static func key(device: String, instance: String) -> String { "\(device)|\(instance)" }

    /// The saved pick (nil = Automatic); it may name a limit the reading lacks, and then stays saved for its return.
    public func pick(device: String, instance: String) -> String? {
        let value = scoped[Self.key(device: device, instance: instance)] ?? legacy[instance]
        return value == Self.automatic ? nil : value
    }

    /// The picks of `device`'s instances, instance id → source key, for the widgets' hand-off (Automatic left out).
    public func picks(for device: DevicePayload) -> [String: String] {
        var out: [String: String] = [:]
        for snapshot in device.snapshots {
            if let pick = pick(device: device.deviceID, instance: snapshot.instanceID) { out[snapshot.instanceID] = pick }
        }
        return out
    }

    public mutating func set(_ pick: String?, device: String, instance: String) {
        scoped[Self.key(device: device, instance: instance)] = pick ?? Self.automatic
    }

    /// Copies legacy picks to `device` for the instances it reports and has no pick for. Returns whether anything
    /// was copied, so the caller saves only then.
    @discardableResult
    public mutating func migrate(_ device: DevicePayload) -> Bool {
        var changed = false
        for snapshot in device.snapshots {
            let key = Self.key(device: device.deviceID, instance: snapshot.instanceID)
            guard scoped[key] == nil, let old = legacy[snapshot.instanceID] else { continue }
            scoped[key] = old
            changed = true
        }
        return changed
    }
}
