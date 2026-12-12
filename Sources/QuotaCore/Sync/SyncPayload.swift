import Foundation

/// Everything one Mac publishes to iCloud: its latest snapshots and cost reports. Usage, costs and account/project metadata,
/// never credentials. One record per device, whole payload replaced on every publish.
public struct DevicePayload: Codable, Sendable, Hashable, Identifiable {
    public static let schemaVersion = 1

    public var schemaVersion: Int
    public var deviceID: String
    public var deviceName: String
    public var snapshots: [UsageSnapshot]
    public var costs: [CostReport]
    public var providerStatuses: [ProviderSyncStatus]?
    /// Time of transfer, not the time of measurement.
    public var updatedAt: Date
    /// Optional compact evidence behind the Mac's estimates (§5.3), versioned on its own. Additive on schema 1: older
    /// readers ignore the key, and a section this build cannot read decodes as nil without touching the snapshots.
    public var limitEvidence: EvidenceEnvelope?

    public var id: String { deviceID }

    public init(deviceID: String, deviceName: String, snapshots: [UsageSnapshot], costs: [CostReport], providerStatuses: [ProviderSyncStatus]? = nil, updatedAt: Date = .now,
                limitEvidence: EvidenceEnvelope? = nil) {
        self.schemaVersion = Self.schemaVersion
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.snapshots = snapshots
        self.costs = costs
        self.providerStatuses = providerStatuses
        self.updatedAt = updatedAt
        self.limitEvidence = limitEvidence
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, deviceID, deviceName, snapshots, costs, providerStatuses, updatedAt, limitEvidence
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        deviceID = try c.decode(String.self, forKey: .deviceID)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        snapshots = try c.decode([UsageSnapshot].self, forKey: .snapshots)
        costs = try c.decode([CostReport].self, forKey: .costs)
        providerStatuses = try c.decodeIfPresent([ProviderSyncStatus].self, forKey: .providerStatuses)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        // Failure stays local to the optional section: the base payload is never lost to it.
        limitEvidence = try? c.decodeIfPresent(EvidenceEnvelope.self, forKey: .limitEvidence)
    }

    public func snapshot(for provider: ProviderID) -> UsageSnapshot? { snapshots.first { $0.provider == provider } }
    public func cost(for provider: ProviderID) -> CostReport? { costs.first { $0.provider == provider } }

    /// Old payloads still use the original measurement date; publication never makes them fresh.
    public func status(for snapshot: UsageSnapshot) -> ProviderSyncStatus {
        providerStatuses?.first { $0.instanceID == snapshot.instanceID } ??
            ProviderSyncStatus(instanceID: snapshot.instanceID, provider: snapshot.provider,
                               state: .fresh(snapshot), lastAttemptAt: nil)
    }

    /// Snapshots worth alerting on: anything actually measured (fresh or merely older), not errors/unavailable.
    public var alertableSnapshots: [UsageSnapshot] {
        snapshots.filter { [.fresh, .stale].contains(status(for: $0).freshness()) }
    }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    public func encoded() throws -> Data { try Self.encoder.encode(self) }
    public static func decode(_ data: Data) throws -> DevicePayload { try decoder.decode(DevicePayload.self, from: data) }
}

/// Stable per-install identifier, kept in UserDefaults so a reinstall on the same Mac keeps its record.
public enum DeviceIdentity {
    static let key = "cz.zmrhal.QuotaVadis.deviceID"
    public static var id: String {
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
}

public enum SyncPrivacy {
    /// The disclosure for what this Mac sends, following the rate-evidence switch.
    public static var summary: String { summary(includingRateEvidence: EvidenceFeature.isEnabled()) }

    public static func summary(includingRateEvidence: Bool) -> String {
        guard includingRateEvidence else {
            return "Optional iCloud sync sends usage limits, reset times, cost estimates, account email, organization and plan, Mac name, and project names and full paths to your private iCloud database. Login credentials and raw logs are not synced."
        }
        return "Optional iCloud sync sends usage limits, reset times, derived recent activity rates and limit estimates, cost estimates, account email, organization and plan, Mac name, and project names and full paths to your private iCloud database. Login credentials, raw logs and raw usage history are not synced."
    }
}

// MARK: - Rate evidence (phase B4)

/// Local switch: attach compact rate evidence to the published payload (§5.3, decision 4). On unless the user keeps
/// rate evidence local (Settings ▸ Sync, stored as false); it only ever applies with sync on. Off, nothing new is
/// sent, the disclosure is the one before 0.7 and the phone falls back to its labelled local estimate.
public enum EvidenceFeature {
    public static let shareKey = "syncRateEvidence"

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: shareKey) as? Bool ?? true
    }
}

/// Derived numbers behind one limit's estimate, never samples. Enough for a reader to recompute the Mac's two
/// projections exactly (`estimate()`, `scenario()`) once it matched the entry to the snapshot it belongs to.
public struct EvidenceEntry: Codable, Sendable, Hashable {
    public var instanceID: String
    /// `LimitID.sourceID`: a window's history key suffix ("session", "session#2") or "credit:<id>".
    public var sourceID: String
    public var measuredAt: Date
    public var reset: Date?
    public var usedPercent: Double
    public var staleAt: Date
    public var validUntil: Date?
    public var start: Date?
    /// "window" or "budget".
    public var roleCode: String
    /// Unit and cap of the amount behind the percent (§5.3 "unit/cap fingerprint"): "percent" and nil for a window,
    /// the currency and the cap for a budget. nil from a section written before they existed: matches windows only.
    public var unit: String?
    public var cap: Double?
    /// "blended", "windowAverage" or "none".
    public var basisCode: String
    /// `Confidence` case name; nil without a basis.
    public var confidenceCode: String?
    public var sampleCount: Int
    public var recentSeconds: Int
    public var baselineRate: Double?
    public var recentRate: Double?
    public var weight: Double
    /// The recent rise is credible (a scenario exists).
    public var credibleRise: Bool
    /// Rising intervals in the recent slice, so the phone tells one jump from repeated rises as the Mac does. nil from
    /// a Mac before it: the phone infers it from the blend and the scenario.
    public var risingIntervals: Int?
    /// Start of the confirmed run, when a warning is confirmed.
    public var confirmedAt: Date?
    /// `Severity` case name, or "paused".
    public var stateCode: String
    /// `PauseReason` / `WatchCause` raw values, for the reason line and a held Watch.
    public var reasonCode: String?
    public var causeCode: String?

    public init(_ limit: LimitAssessment) {
        let evidence = limit.evidence
        instanceID = limit.id.instanceID
        sourceID = limit.id.sourceID
        measuredAt = limit.reading.measuredAt
        reset = limit.reading.reset
        usedPercent = limit.reading.used
        staleAt = limit.reading.staleAt
        validUntil = evidence?.estimate?.validUntil
        start = limit.reading.start
        roleCode = limit.kind == .budget ? "budget" : "window"
        unit = limit.kind == .budget ? limit.unit : "percent"
        cap = limit.kind == .budget ? limit.cap : nil
        basisCode = evidence?.estimate == nil ? "none" : ((evidence?.recentWeight ?? 0) > 0 ? "blended" : "windowAverage")
        confidenceCode = evidence?.confidence.map { "\($0)" }
        sampleCount = evidence?.sampleCount ?? 0
        recentSeconds = Int((evidence?.recentSpan ?? 0).rounded())
        baselineRate = evidence?.baselinePerHour
        recentRate = evidence?.recentPerHour
        weight = evidence?.recentWeight ?? 0
        credibleRise = evidence?.scenario != nil
        risingIntervals = evidence?.risingIntervals
        confirmedAt = limit.decision.state.confirmed ? limit.decision.state.candidateSince : nil
        stateCode = limit.decision.severity.map { "\($0)" } ?? "paused"
        reasonCode = limit.decision.reason?.rawValue
        causeCode = limit.decision.cause?.rawValue
    }

    public var severity: Severity? { Severity.allCases.first { "\($0)" == stateCode } }
    public var confidence: Confidence? { Confidence.allCases.first { "\($0)" == confidenceCode } }

    /// The Mac's central estimate, recomputed from the numbers (same arithmetic as `RateEstimator`).
    public func estimate(policy: ForecastPolicy = .current) -> Projection? {
        guard let b = baselineRate, let reset, reset > measuredAt else { return nil }
        let v = weight > 0 ? (1 - weight) * b + weight * (recentRate ?? 0) : b
        let central = ProjectionMath.central(used: usedPercent, measuredAt: measuredAt, reset: reset, blended: v, baseline: b, policy: policy)
        let lifetime = weight > 0 ? measuredAt.addingTimeInterval(policy.recentLifetime) : .distantFuture
        return Projection(projectedPercent: central.projected, crossing: central.crossing,
                          validUntil: min(staleAt, reset, central.crossing ?? .distantFuture, lifetime))
    }

    /// The recent-only scenario, recomputed.
    public func scenario(policy: ForecastPolicy = .current) -> Projection? {
        guard credibleRise, let r = recentRate, r > 0, let reset, reset > measuredAt else { return nil }
        let alone = ProjectionMath.scenario(used: usedPercent, measuredAt: measuredAt, reset: reset, rate: r, policy: policy)
        return Projection(projectedPercent: alone.projected, crossing: alone.crossing,
                          validUntil: min(staleAt, reset, alone.crossing ?? .distantFuture, measuredAt.addingTimeInterval(policy.recentLifetime)))
    }

    /// Finite, in range and consistent with itself: a reader uses nothing else.
    var isWellFormed: Bool {
        let numbers = [usedPercent, weight] + [baselineRate, recentRate, cap].compactMap { $0 }
        guard numbers.allSatisfy({ $0.isFinite && $0 >= 0 }), usedPercent <= RateEstimator.maxPercent, weight <= 1,
              (risingIntervals ?? 0) >= 0,
              staleAt > measuredAt else { return false }
        if let derived = estimate() {
            // An estimate always travels with its lifetime: a missing one is not "valid forever".
            guard derived.projectedPercent.isFinite, let validUntil,
                  abs(derived.validUntil.timeIntervalSince(validUntil)) <= 1 else { return false }
        }
        if let alone = scenario(), !alone.projectedPercent.isFinite { return false }
        // Likely is a confirmed central crossing (§4.5): without one the reader keeps its local estimate.
        if severity == .likely, confirmedAt == nil || estimate()?.crossing == nil { return false }
        // ... on moderate or strong evidence, confirmed over at least the imminent 2 min span before this reading.
        if severity == .likely, (confidence ?? .low) < .moderate { return false }
        if let confirmedAt, measuredAt.timeIntervalSince(confirmedAt) < (severity == .likely ? 120 : 0) { return false }
        return true
    }

    /// When a reader stops using the entry: its stale deadline and the central estimate's lifetime, recomputed rather
    /// than trusted. Without a central estimate (unknown start, recent-only scenario) the entry lasts no longer than a
    /// recent estimate would (§4.1.4: `t + 15 min`). The recent scenario's own, shorter lifetime ends only the
    /// scenario (readers check its `validUntil`), never the Mac's still valid central prediction.
    func expiry(policy: ForecastPolicy = .current) -> Date {
        min(staleAt, estimate(policy: policy)?.validUntil ?? measuredAt.addingTimeInterval(policy.recentLifetime))
    }

    /// Reached and likely first, then watch, then the rest: what survives the size cap.
    var priority: Int {
        switch severity {
        case .reached?, .likely?: 0
        case .watch?: 1
        default: 2
        }
    }
}

/// The optional evidence section of a payload. Decoding is tolerant: a malformed entry is dropped alone, an unknown
/// format yields no entries, and either leaves the base payload untouched.
public struct EvidenceEnvelope: Codable, Sendable, Hashable {
    public static let currentFormat = 1
    /// Proposed cap on the encoded section (§5.3); overflow is omitted, never the base readings.
    public static let maxEncodedBytes = 32 * 1_024

    public var format: Int
    public var policyVersion: Int
    public var entries: [EvidenceEntry]
    /// Entries left out by the size cap; their limits use the reader's local estimate.
    public var omitted: Int

    /// Entries ranked by urgency and cut to `maxBytes` encoded.
    public init(entries: [EvidenceEntry], policyVersion: Int = ForecastPolicy.current.version, maxBytes: Int = EvidenceEnvelope.maxEncodedBytes) {
        format = Self.currentFormat
        self.policyVersion = policyVersion
        self.entries = []
        omitted = 0
        let ranked = entries.enumerated().sorted { ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset) }.map(\.element)
        // ponytail: re-encodes once per entry (quadratic); fine for tens of limits, batch by size estimate if it grows.
        for entry in ranked {
            self.entries.append(entry)
            if encodedSize > maxBytes { self.entries.removeLast(); omitted += 1 }
        }
        while encodedSize > maxBytes, !self.entries.isEmpty { self.entries.removeLast(); omitted += 1 }
    }

    /// Bytes as the payload encoder writes this section.
    public var encodedSize: Int { (try? DevicePayload.encoder.encode(self).count) ?? .max }

    /// What a Mac attaches to `payload`: nothing unless sync is on, the evidence switch is on and there is a frame,
    /// and only entries for the very measurements the payload carries (same instance and `fetchedAt`). A provider
    /// switched off since the frame, or an instance no longer shown, sends nothing.
    public static func publishable(frame: AssessmentFrame?, for payload: DevicePayload, shareEvidence: Bool,
                                   syncEnabled: Bool) -> EvidenceEnvelope? {
        guard syncEnabled, shareEvidence, let frame else { return nil }
        let published = Set(payload.snapshots.map { "\($0.instanceID)@\($0.fetchedAt.timeIntervalSince1970)" })
        return EvidenceEnvelope(entries: frame.limits
            .filter { published.contains("\($0.id.instanceID)@\($0.reading.measuredAt.timeIntervalSince1970)") }
            .map { EvidenceEntry($0) })
    }

    enum CodingKeys: String, CodingKey { case format, policyVersion, entries, omitted }

    /// Always decodes, so every array element is consumed exactly once whether or not it is a valid entry; the
    /// loop never depends on how a failed element decode moves the container.
    private struct Tolerant: Decodable {
        let entry: EvidenceEntry?
        init(from decoder: Decoder) throws { entry = try? EvidenceEntry(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(Int.self, forKey: .format)
        policyVersion = try c.decode(Int.self, forKey: .policyVersion)
        omitted = (try? c.decodeIfPresent(Int.self, forKey: .omitted)) ?? 0
        entries = []
        guard format == Self.currentFormat else { return }       // a newer section: ignored, local fallback
        entries = try c.decode([Tolerant].self, forKey: .entries).compactMap(\.entry)
    }
}

public extension DevicePayload {
    /// The Mac's evidence for one window of one of its snapshots, when it can be used at `now`. nil means: use the
    /// local estimate. See `evidence(instanceID:sourceID:measuredAt:reset:usedPercent:unit:cap:now:policy:)`.
    func evidence(for window: UsageWindow, in snapshot: UsageSnapshot, now: Date, policy: ForecastPolicy = .current) -> EvidenceEntry? {
        guard snapshot.windows.contains(window) else { return nil }
        let key = UsageHistory.key(for: window, in: snapshot)
        let sourceID = String(key.dropFirst(snapshot.instanceID.count + 1))
        return evidence(instanceID: snapshot.instanceID, sourceID: sourceID, measuredAt: snapshot.fetchedAt,
                        reset: window.resetsAt, usedPercent: window.usedPercent, unit: "percent", cap: nil, now: now, policy: policy)
    }

    /// The Mac's evidence for a capped budget line of one of its snapshots; the same rules, matched on its currency
    /// and cap as well.
    func evidence(for line: UsageCredits, in snapshot: UsageSnapshot, now: Date, policy: ForecastPolicy = .current) -> EvidenceEntry? {
        guard snapshot.credits.contains(line), let percent = line.usedPercent else { return nil }
        return evidence(instanceID: snapshot.instanceID, sourceID: "credit:\(line.id)", measuredAt: snapshot.fetchedAt,
                        reset: line.resetsAt, usedPercent: percent, unit: line.currency, cap: line.limit, now: now, policy: policy)
    }

    /// Usable evidence: a supported format and policy; the same instance, limit, measurement time (at the transport's
    /// whole seconds), reset, reading, unit and cap; the snapshot's own status without a failure and before its
    /// deadline; a measurement not from the future (beyond the 2 min skew it is a clock mismatch, within it predictions
    /// wait, §4.1.2); well-formed numbers; and neither stale nor expired (`EvidenceEntry.expiry`).
    func evidence(instanceID: String, sourceID: String, measuredAt: Date, reset: Date?, usedPercent: Double,
                  unit: String, cap: Double?, now: Date, policy: ForecastPolicy = .current) -> EvidenceEntry? {
        guard let envelope = limitEvidence, envelope.format == EvidenceEnvelope.currentFormat,
              envelope.policyVersion == policy.version,
              let snapshot = snapshots.first(where: { $0.instanceID == instanceID }) else { return nil }
        let health = self.status(for: snapshot)
        guard health.errorCode == nil, let deadline = health.staleAt, now < deadline, now >= measuredAt else { return nil }
        func second(_ date: Date?) -> Double? { date.map { $0.timeIntervalSince1970.rounded(.down) } }
        guard let entry = envelope.entries.first(where: { $0.instanceID == instanceID && $0.sourceID == sourceID }),
              second(entry.measuredAt) == second(measuredAt), second(entry.reset) == second(reset),
              second(snapshot.fetchedAt) == second(measuredAt),
              abs(entry.usedPercent - usedPercent) < 1e-9, (entry.unit ?? "percent") == unit, entry.cap == cap,
              (entry.roleCode == "budget") == (sourceID.hasPrefix("credit:")),
              entry.isWellFormed,
              now < entry.expiry(policy: policy) else { return nil }
        return entry
    }
}
