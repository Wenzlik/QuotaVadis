import Foundation
import Testing
@testable import QuotaCore

// The macOS desktop widgets shipped empty because every reason for "no content" ended up looking the same to
// the views: a nil payload, an undecodable file and a payload whose snapshots carried no windows all fell
// through to either a bare "Open QuotaVadis" or to nothing at all. These tests pin the seam that now
// distinguishes them, so an empty widget always has a sentence to show.

private func window(_ percent: Double) -> UsageWindow {
    UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: percent, resetsAt: nil)
}

private func payload(_ snapshots: [UsageSnapshot]) -> DevicePayload {
    DevicePayload(deviceID: "test", deviceName: "Mac", snapshots: snapshots, costs: [])
}

private func tempFile(_ name: String = "payload.json") -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
}

@Test func payloadRoundTripsThroughTheAppGroupFile() throws {
    let url = tempFile()
    defer { try? FileManager.default.removeItem(at: url) }
    let original = payload([UsageSnapshot(provider: .claude, account: nil, plan: "Max", windows: [window(42)])])
    try original.encoded().write(to: url, options: .atomic)

    let result = SharedStore.readResult(at: url)
    let decoded = try result.get()
    #expect(decoded.snapshots.count == 1)
    #expect(decoded.snapshot(for: .claude)?.worstWindow?.usedPercent == 42)
    #expect(WidgetContent.providerState(result, provider: .claude) == .ready)
}

@Test func missingFileIsReportedAsNeverWrittenRatherThanAsNothing() {
    let result = SharedStore.readResult(at: tempFile())
    #expect(result == .failure(.neverWritten))
    #expect(WidgetContent.overviewState(result) == .unavailable(.neverWritten))
    #expect(!WidgetContent.overviewState(result).detail.isEmpty)
}

@Test func undecodablePayloadIsDistinguishedFromAMissingOne() throws {
    let url = tempFile()
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("not json at all".utf8).write(to: url)

    let result = SharedStore.readResult(at: url)
    guard case .failure(.unreadable(let why)) = result else { Issue.record("expected .unreadable, got \(result)"); return }
    #expect(!why.isEmpty)
    #expect(WidgetContent.providerState(result, provider: .claude).headline == "Data unreadable")
}

/// Every test that goes through `SharedStore.write`, which sets the process-wide `lastError`/`lastWriteAt`.
/// Swift Testing runs tests in parallel, so without `.serialized` one test's write resets the other's reading.
/// Tests in other files join through an extension (see `SyncRegressionTests.swift`).
@Suite(.serialized) struct SharedStoreGlobalStateTests {
    @Test func writeRecordsTheFailureInsteadOfThrowingItAway() async {
        let unwritable = URL(fileURLWithPath: "/System/this-path-cannot-be-written/payload.json")
        await SharedStore.write(Data("{}".utf8), to: unwritable)
        #expect(SharedStore.lastError != nil)

        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        await SharedStore.write(Data("{}".utf8), to: url)
        #expect(SharedStore.lastError == nil)
        #expect(SharedStore.lastWriteAt != nil)
    }
}

@Test func emptySnapshotListIsNotTrackedToolsNotAMissingPayload() {
    let result = Result<DevicePayload, SharedStore.ReadFailure>.success(payload([]))
    #expect(WidgetContent.overviewState(result) == .noTrackedTools)
    #expect(WidgetContent.providerState(result, provider: .codex) == .noTrackedTools)
}

@Test func aToolTheAppIsNotTrackingSaysSoInsteadOfGoingBlank() {
    let result = Result<DevicePayload, SharedStore.ReadFailure>.success(
        payload([UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [window(10)])]))
    #expect(WidgetContent.providerState(result, provider: .cursor) == .toolNotTracked(.cursor))
    #expect(WidgetContent.providerState(result, provider: .claude) == .ready)
}

@Test func snapshotsWithoutWindowsAreTheBlankTileCaseAndAreNamed() {
    let windowless = UsageSnapshot(provider: .claude, account: nil, plan: "Max", windows: [])
    let result = Result<DevicePayload, SharedStore.ReadFailure>.success(payload([windowless]))
    // Every view iterates over window lists; with none, the old code drew a title and whitespace.
    #expect(WidgetContent.providerState(result, provider: .claude) == .noLimits(.claude))
    #expect(WidgetContent.overviewState(result) == .noLimits(nil))
    #expect(!WidgetContent.overviewState(result).detail.isEmpty)
}

@Test func everyEmptyStateCarriesAHeadlineAndASentence() {
    let states: [WidgetContentState] = [
        .unavailable(.noContainer), .unavailable(.neverWritten), .unavailable(.unreadable("boom")),
        .noTrackedTools, .toolNotTracked(.codex), .noLimits(.claude), .noLimits(nil), .selectionUnavailable,
    ]
    for state in states {
        #expect(!state.headline.isEmpty, "\(state) has no headline")
        #expect(!state.detail.isEmpty, "\(state) has no detail")
        #expect(!state.isReady)
    }
    #expect(WidgetContentState.ready.isReady)
}

// MARK: - App → widget hand-off after the fix for widgets that stopped updating (stale or blank tiles)

@Test func payloadWrittenByTheAppIsWhatTheWidgetReads() throws {
    let url = tempFile()
    defer { try? FileManager.default.removeItem(at: url) }
    let measured = Date(timeIntervalSince1970: 1_790_000_000)
    let snapshot = UsageSnapshot(provider: .codex, account: "a@b.c", plan: "Plus", windows: [window(73)], fetchedAt: measured)
    let status = ProviderSyncStatus(instanceID: snapshot.instanceID, provider: .codex, state: .fresh(snapshot),
                                    lastAttemptAt: measured, refreshInterval: 600)
    let written = DevicePayload(deviceID: "mac", deviceName: "Mac mini", snapshots: [snapshot], costs: [],
                                providerStatuses: [status], updatedAt: measured)
    // Same bytes `SharedStore.write` stores, written directly: going through it would reset the process-wide
    // `lastError` while the failure test above, running in parallel, is checking it.
    try written.encoded().write(to: url)

    let read = try SharedStore.readResult(at: url).get()
    #expect(read == written)
    // The measurement time survives the round trip, so a widget can say how old its numbers are.
    #expect(read.status(for: snapshot).lastSuccessAt == measured)
    #expect(read.status(for: snapshot).staleAfter == 1260) // two missed 10-minute refreshes + 1 min
}

@Test func oldDataIsLabelledStaleWithItsAgeNotShownAsCurrent() {
    let measured = Date(timeIntervalSince1970: 1_790_000_000)
    let snapshot = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [window(40)], fetchedAt: measured)
    let payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snapshot], costs: [], updatedAt: measured)
    let status = payload.status(for: snapshot)
    let eightDaysLater = measured.addingTimeInterval(8 * 86400)

    #expect(status.freshness(now: measured.addingTimeInterval(60)) == .fresh)
    #expect(status.freshness(now: eightDaysLater) == .stale)
    #expect(status.label(now: eightDaysLater).hasPrefix("Stale · measured"))
    // Old data is still drawn (with that label); it is not an empty state.
    #expect(WidgetContent.providerState(.success(payload), provider: .claude) == .ready)
}

@Test func timelineFlipsToStaleOnItsOwnBeforeTheNextReload() {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let snapshot = UsageSnapshot(provider: .claude, account: nil, plan: nil,
                                 windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 10,
                                                       resetsAt: now.addingTimeInterval(20 * 60))],
                                 fetchedAt: now.addingTimeInterval(-10 * 60))
    let payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snapshot], costs: [])
    let dates = WidgetContent.entryDates(for: payload, now: now)

    let staleAt = snapshot.fetchedAt.addingTimeInterval(ProviderSyncStatus.minimumStaleAfter)
    #expect(dates == [now, staleAt, now.addingTimeInterval(20 * 60)])
    #expect(dates.allSatisfy { $0 < now.addingTimeInterval(WidgetContent.entryHorizon) })
    #expect(payload.status(for: snapshot).freshness(now: dates[1]) == .stale)
}

@Test func timelineWithoutDataStillHasAnEntry() {
    // WidgetKit draws nothing for an empty timeline; there must always be an entry to carry the empty state.
    let now = Date()
    #expect(WidgetContent.entryDates(for: nil, now: now) == [now])
    let longAgo = DevicePayload(deviceID: "mac", deviceName: "Mac",
                                snapshots: [UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [],
                                                          fetchedAt: now.addingTimeInterval(-8 * 86400))], costs: [])
    #expect(WidgetContent.entryDates(for: longAgo, now: now) == [now])
}

@Test func onlyTheInstalledCopyRepairsWidgetRegistration() {
    let home = URL(fileURLWithPath: "/Users/someone")
    #expect(WidgetRegistration.isInstalled(URL(fileURLWithPath: "/Applications/QuotaVadis.app"), home: home))
    #expect(WidgetRegistration.isInstalled(URL(fileURLWithPath: "/Users/someone/Applications/QuotaVadis.app"), home: home))
    // Build products that merely live in a folder called Applications must not unregister the installed app.
    #expect(!WidgetRegistration.isInstalled(URL(fileURLWithPath:
        "/proj/.build/dd/Build/Intermediates.noindex/ArchiveIntermediates/QuotaVadis/InstallationBuildProductsLocation/Applications/QuotaVadis.app"), home: home))
    #expect(!WidgetRegistration.isInstalled(URL(fileURLWithPath: "/proj/dist/export/QuotaVadis.app"), home: home))
    #expect(!WidgetRegistration.isInstalled(URL(fileURLWithPath: "/Volumes/QuotaVadis/QuotaVadis.app"), home: home))
}

@Test func ghostRegistrationsAreReadFromTheLaunchServicesDump() {
    // `lsregister -dump Bundle | grep -E '^(path|identifier):'`, as captured on a Mac whose widgets had stopped:
    // the archive and the DMG mount no longer exist on disk, NSWorkspace does not list them, LaunchServices still does.
    let dump = """
    path:                       /Applications/QuotaVadis.app (0x663c)
    identifier:                 cz.zmrhal.QuotaVadis
    path:                       /Applications/Notion.app (0x1234)
    identifier:                 notion.id
    path:                       /Volumes/T5 500GB/QuotaVadis/dist/QuotaVadis.xcarchive/Products/Applications/QuotaVadis.app (0x562c)
    identifier:                 cz.zmrhal.QuotaVadis
    path:                       /Volumes/QuotaVadis/QuotaVadis.app (0x45a8)
    identifier:                 cz.zmrhal.QuotaVadis
    path:                       /Applications/QuotaVadis.app/Contents/PlugIns/QuotaWidgets-Mac.appex (0x7000)
    identifier:                 cz.zmrhal.QuotaVadis.widgets
    identifier:                 cz.zmrhal.QuotaVadis
    path:                       /Applications/QuotaVadis.app (0x663c)
    identifier:                 cz.zmrhal.QuotaVadis
    """
    #expect(WidgetRegistration.registeredPaths(bundleID: "cz.zmrhal.QuotaVadis", dump: dump) == [
        "/Applications/QuotaVadis.app",
        "/Volumes/T5 500GB/QuotaVadis/dist/QuotaVadis.xcarchive/Products/Applications/QuotaVadis.app",
        "/Volumes/QuotaVadis/QuotaVadis.app",
    ])
    #expect(WidgetRegistration.registeredPaths(bundleID: "cz.zmrhal.QuotaVadis", dump: "").isEmpty)
}

@Test func everyOtherRegisteredCopyIsDroppedButNeverTheRunningOne() {
    let home = URL(fileURLWithPath: "/Users/someone")
    let onDisk: Set = ["/Applications/QuotaVadis.app", "/Users/someone/Applications/QuotaVadis.app", "/Volumes/QuotaVadis/QuotaVadis.app"]
    let registered = [
        "/Applications/QuotaVadis.app/",
        "/Users/someone/Applications/QuotaVadis.app",
        "/Volumes/QuotaVadis/QuotaVadis.app",
        "/proj/dist/QuotaVadis.xcarchive/Products/Applications/QuotaVadis.app",  // ghost
        "/Users/someone/Library/Caches/cz.zmrhal.QuotaVadis/org.sparkle-project.Sparkle/Installation/x/QuotaVadis.app",  // ghost
    ]
    let drop = { (running: String) in
        WidgetRegistration.copiesToUnregister(running: URL(fileURLWithPath: running), bundleID: "cz.zmrhal.QuotaVadis",
                                              registered: registered, exists: onDisk.contains,
                                              identifier: { _ in "cz.zmrhal.QuotaVadis" }, home: home)
    }
    // The other install stays registered whichever one runs, so the two never unregister each other in turn.
    #expect(drop("/Applications/QuotaVadis.app") == Array(registered[2...]))
    #expect(drop("/Users/someone/Applications/QuotaVadis.app") == Array(registered[2...]))
    // An install whose files are gone is just another ghost.
    #expect(WidgetRegistration.copiesToUnregister(running: URL(fileURLWithPath: "/Applications/QuotaVadis.app"),
                                                  bundleID: "cz.zmrhal.QuotaVadis",
                                                  registered: ["/Users/someone/Applications/QuotaVadis.app"],
                                                  exists: { _ in false }, home: home) == ["/Users/someone/Applications/QuotaVadis.app"])
    #expect(WidgetRegistration.copiesToUnregister(running: URL(fileURLWithPath: "/Applications/QuotaVadis.app"),
                                                  bundleID: "cz.zmrhal.QuotaVadis",
                                                  registered: ["/Applications/QuotaVadis.app"], home: home).isEmpty)
}

@Test func existingCopiesAreCheckedAsTheyAreNowNotAsLaunchServicesRemembersThem() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    func app(_ path: String, id: String?) throws -> String {
        let contents = root.appendingPathComponent(path).appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        if let id {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
        }
        return root.appendingPathComponent(path).path
    }
    let home = root.appendingPathComponent("home")
    let otherInstall = try app("home/Applications/QuotaVadis.app", id: "cz.zmrhal.QuotaVadis")
    let build = try app("dist/QuotaVadis.app", id: "cz.zmrhal.QuotaVadis")
    let replaced = try app("Downloads/QuotaVadis.app", id: "com.example.Other")
    let unreadable = try app("old/QuotaVadis.app", id: nil)
    let alias = root.appendingPathComponent("alias/QuotaVadis.app").path
    try fm.createDirectory(atPath: root.appendingPathComponent("alias").path, withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: alias, withDestinationPath: otherInstall)
    let ghost = root.appendingPathComponent("gone/QuotaVadis.app").path

    let drop = WidgetRegistration.copiesToUnregister(running: URL(fileURLWithPath: "/Applications/QuotaVadis.app"),
                                                     bundleID: "cz.zmrhal.QuotaVadis",
                                                     registered: [otherInstall, build, replaced, unreadable, alias, ghost],
                                                     home: home)
    // Another app now at a remembered path, an unreadable bundle and an alias of the other install all stay.
    #expect(drop == [build, ghost])
}

@Test func iOSBackgroundRefreshIsPermittedByItsInfoPlist() throws {
    // A submit with an identifier missing from BGTaskSchedulerPermittedIdentifiers fails, and the widgets age silently.
    let plistURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Apps/iOS/Info.plist")
    let plist = try #require(NSDictionary(contentsOf: plistURL) as? [String: Any])
    #expect((plist["BGTaskSchedulerPermittedIdentifiers"] as? [String])?.contains(WidgetContent.backgroundRefreshID) == true)
    #expect((plist["UIBackgroundModes"] as? [String])?.contains("fetch") == true)
}

// MARK: - Large widget duplicate regression (the "double-load Claude" bug)

@Test func duplicateSnapshotsForSameProviderShowInOverviewWidget() {
    // Regression test for the "Claude appears twice then one disappears" bug in the large widget.
    // The bug occurred when updateWidgets() was called BEFORE deduplication of claude-web entries
    // that shared an organization with a Claude Code entry. This test documents that the payload
    // structure itself can have duplicates (the deduplication happens in the Mac app before writing,
    // not in the widget reader), so the widget correctly shows whatever is in the payload.
    let org = "Anthropic"
    let claudeCode = UsageSnapshot(provider: .claude, instanceID: "claude", account: "user@example.com",
                                    organization: org, plan: "Max", windows: [window(50)])
    let claudeWeb = UsageSnapshot(provider: .claude, instanceID: "claude-web:abc123", account: "user@example.com",
                                  organization: org, plan: "Max", windows: [window(50)])
    let duplicatePayload = payload([claudeCode, claudeWeb])
    
    // The overview state is ready because there are snapshots to show — even if they happen to be
    // for the same organization. Deduplication must happen before the payload reaches the widget.
    let state = WidgetContent.overviewState(.success(duplicatePayload))
    #expect(state == .ready)
    #expect(duplicatePayload.snapshots.count == 2)
    
    // After proper deduplication (done in AppModel.refresh BEFORE updateWidgets), only one remains.
    // This simulates what the Mac app should write to SharedStore:
    let deduplicatedPayload = payload([claudeCode])
    #expect(deduplicatedPayload.snapshots.count == 1)
    #expect(WidgetContent.overviewState(.success(deduplicatedPayload)) == .ready)
}

// MARK: - Widgets on the shared assessment (phase D2, Docs/redesign-astra-6.3.md §3.5)

@Suite struct WidgetAssessmentTests {
    private let now = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 00:00 UTC

    private func payload(_ snapshots: [UsageSnapshot], deviceID: String = "mac") -> DevicePayload {
        DevicePayload(deviceID: deviceID, deviceName: "Mac", snapshots: snapshots, costs: [], updatedAt: now)
    }

    /// A Mac's Session rising 11.7% → 97% over the last hour of a 5-hour window that resets 36 min later, assessed as a
    /// running Mac does and handed over with its evidence (as `IOSParityTests.workMac`).
    private func workMac() -> DevicePayload {
        let reset = now.addingTimeInterval(36 * 60)
        func reading(_ used: Double, at date: Date) -> UsageSnapshot {
            UsageSnapshot(provider: .claude, account: "a", plan: nil, windows: [
                UsageWindow(id: "five_hour", kind: .session, title: "Session", usedPercent: used, resetsAt: reset,
                            windowSeconds: 5 * 3_600),
            ], fetchedAt: date, deviceName: "Work Mac")
        }
        var history = UsageHistory()
        var states: [LimitID: RiskState] = [:]
        var frame = AssessmentFrame(limits: [], states: [:])
        var last = reading(0, at: now)
        for i in 0...12 {
            let date = now.addingTimeInterval(Double(i - 12) * 300)
            last = reading(11.7 + (97 - 11.7) * Double(i) / 12, at: date)
            history.recordMeasurement(last, revised: true)
            guard i >= 11 else { continue }
            let input = MeasurementInput(snapshot: last, name: "Claude Code", failed: false,
                                         staleAt: MeasurementPolicy.staleAt(measuredAt: date, interval: 300))
            frame = AssessmentEngine.ingest([input], deviceID: "work", history: history, previous: states)
            states = frame.states
        }
        var payload = DevicePayload(deviceID: "work", deviceName: "Work Mac", snapshots: [last], costs: [],
                                    providerStatuses: [ProviderSyncStatus(instanceID: "claude", provider: .claude, state: .fresh(last),
                                                                          lastAttemptAt: now, refreshInterval: 300)],
                                    updatedAt: now)
        payload.limitEvidence = EvidenceEnvelope.publishable(frame: frame, for: payload, shareEvidence: true, syncEnabled: true)
        return payload
    }

    private func cursor(_ windows: [UsageWindow], credits: [UsageCredits] = [], fetchedAt: Date? = nil) -> UsageSnapshot {
        UsageSnapshot(provider: .cursor, account: nil, plan: "Pro", windows: windows, credits: credits,
                      fetchedAt: fetchedAt ?? now, deviceName: "Mac")
    }

    private func tile(_ payload: DevicePayload, _ provider: ProviderID, pin: WidgetPin = WidgetPin(),
                      picks: [String: String] = [:], size: WidgetSize = .medium, at date: Date? = nil) throws -> WidgetTile {
        try WidgetContent.tile(payload, provider: provider, pin: pin, picks: picks, size: size, now: date ?? now).get()
    }

    // MARK: Entry dates

    @Test func noTileKeepsAnEstimatedTimePastItsLifetime() throws {
        let mac = workMac()
        let main = try #require(try tile(mac, .claude).main)
        let crossing = try #require(main.crossing)
        let validUntil = try #require(main.limit.evidence?.estimate?.validUntil)
        let dates = WidgetContent.entryDates(for: mac, now: now)
        // The timeline has an entry at the moment the Mac's time stops being true, and at its stale deadline.
        #expect(dates.contains(crossing))
        #expect(dates.contains(validUntil))
        #expect(dates.contains(main.limit.reading.staleAt))
        #expect(dates.first == now)
        #expect(dates == dates.sorted())
        // Whatever time a later entry shows (a local estimate once the Mac's expired) has an entry of its own where it
        // ends, so no entry outlives its estimate.
        let end = now.addingTimeInterval(WidgetContent.reloadInterval)
        for date in dates {
            guard let shown = try tile(mac, .claude, at: date).main, shown.crossing != nil else { continue }
            let until = try #require(shown.limit.evidence?.estimate?.validUntil)
            #expect(until > date)
            #expect(dates.contains(until) || until >= end)
        }
        // At the end of the Mac's estimate its confirmed time is gone: never "Likely full" from it any more.
        let later = try #require(try tile(mac, .claude, at: validUntil).main)
        #expect(later.crossing != crossing)
        let text = LimitPresentation(later, now: validUntil, locale: Locale(identifier: "en_US_POSIX"))
        #expect(text.status?.hasPrefix("Likely full") != true)
        // A predicted time on a widget says where it comes from, as the card's note does.
        let warning = LimitPresentation(main, now: now, locale: Locale(identifier: "en_US_POSIX"))
        #expect(warning.statusSource != nil)
        #expect(warning.statusNotes.first?.hasSuffix(warning.statusSource ?? "-") == true)
    }

    @Test func aBoundaryPastThePostponableReloadStillHasItsEntry() {
        // A 30-minute cadence goes stale after 61 min; WidgetKit may ask for the next timeline later than requested.
        let snapshot = cursor([UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 31,
                                           resetsAt: now.addingTimeInterval(10 * 86_400))])
        var p = payload([snapshot])
        p.providerStatuses = [ProviderSyncStatus(instanceID: snapshot.instanceID, provider: .cursor, state: .fresh(snapshot),
                                                 lastAttemptAt: now, refreshInterval: 1_800)]
        let staleAt = snapshot.fetchedAt.addingTimeInterval(p.status(for: snapshot).staleAfter)
        #expect(staleAt > now.addingTimeInterval(WidgetContent.reloadInterval))
        #expect(WidgetContent.entryDates(for: p, now: now).contains(staleAt))
    }

    @Test func entryDatesIncludeACappedBudgetsReset() {
        let reset = now.addingTimeInterval(20 * 60)
        let snapshot = cursor([], credits: [UsageCredits(id: "od", title: "On-demand", used: 4, limit: 20, resetsAt: reset,
                                                         role: .cappedBudget)])
        #expect(WidgetContent.entryDates(for: payload([snapshot]), now: now).contains(reset))
    }

    // MARK: Missing or malformed file

    @Test func aMissingOrMalformedFileShowsTheLastKnownPayloadWithItsDates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("payload.json"), lastKnown = dir.appendingPathComponent("payload.last-known.json")

        // Nothing ever written: the placeholder sentence, no invented numbers.
        #expect(SharedStore.widgetRead(at: file, lastKnown: lastKnown) == SharedStore.WidgetRead(result: .failure(.neverWritten)))

        let measured = now.addingTimeInterval(-600)
        let good = payload([cursor([UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 31,
                                                resetsAt: now.addingTimeInterval(86_400))], fetchedAt: measured)])
        try good.encoded().write(to: file)
        let fresh = SharedStore.widgetRead(at: file, lastKnown: lastKnown)
        #expect(fresh == SharedStore.WidgetRead(result: .success(good)))

        // Truncated or of an unknown shape: the last known payload, its measurement time intact, and why.
        try Data("{\"schemaVersion\":".utf8).write(to: file)
        let malformed = SharedStore.widgetRead(at: file, lastKnown: lastKnown)
        #expect(try malformed.result.get() == good)
        #expect(try malformed.result.get().snapshots.first?.fetchedAt == measured)
        guard case .unreadable? = malformed.lastKnown else { Issue.record("expected unreadable, got \(malformed)"); return }

        // Gone: the same.
        try FileManager.default.removeItem(at: file)
        let missing = SharedStore.widgetRead(at: file, lastKnown: lastKnown)
        #expect(try missing.result.get() == good)
        #expect(missing.lastKnown == .neverWritten)
        // The last known payload is drawn as data, so it ages to stale on its own like any other.
        #expect(WidgetContent.providerState(missing.result, provider: .cursor) == .ready)

        // A confirmed empty read clears both: no old numbers after that.
        try SharedStore.clear(at: lastKnown)
        #expect(SharedStore.widgetRead(at: file, lastKnown: lastKnown).result == .failure(.neverWritten))
    }

    // MARK: Credits only

    @Test func aCreditsOnlySnapshotIsDrawnNotAnEmptyTile() throws {
        let budget = cursor([], credits: [UsageCredits(id: "od", title: "On-demand", used: 4, limit: 20,
                                                       resetsAt: now.addingTimeInterval(86_400), role: .cappedBudget)])
        #expect(WidgetContent.providerState(.success(payload([budget])), provider: .cursor) == .ready)
        #expect(WidgetContent.overviewState(.success(payload([budget]))) == .ready)
        let main = try #require(try tile(payload([budget]), .cursor).main)
        #expect(main.limit.sourceKey == "credit:od")
        #expect(main.limit.kind == .budget)

        // A balance is no limit: no bar, but the line itself, never a blank tile.
        let balance = cursor([], credits: [UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: 500,
                                                        currency: UsageCredits.creditUnit, role: .balance)])
        #expect(WidgetContent.providerState(.success(payload([balance])), provider: .cursor) == .ready)
        let line = try tile(payload([balance]), .cursor)
        #expect(line.main == nil)
        let lines: [String] = line.credits.map { $0.id }
        #expect(lines == ["balance"] as [String])
        #expect(WidgetContent.rows(payload([balance]), picks: [:], limit: 4, now: now).rows.count == 1)
    }

    // MARK: Routes

    @Test func routesAreOpaqueStableAndExpireToTheOverview() throws {
        let limit = LimitID(deviceID: "mac", instanceID: "claude-web:org-uuid", sourceID: "five_hour")
        // FNV-1a: the same id in the widget extension and the app, launch after launch.
        #expect(WidgetRoute.id(limit) == "3f3bfbd1066d235c")
        let url = WidgetRoute.url(for: limit)
        #expect(url.absoluteString == "quotavadis://limit/3f3bfbd1066d235c")
        let route = url.absoluteString.replacingOccurrences(of: "quotavadis://limit/", with: "")
        for secret in ["claude", "org", "uuid", "five", "mac"] { #expect(!route.contains(secret)) }

        #expect(WidgetRoute.resolve(url, among: [limit]) == .limit(limit))
        // The limit left the handoff (account removed, another Mac chosen): the overview with "Selection unavailable".
        #expect(WidgetRoute.resolve(url, among: []) == .unavailable)
        #expect(WidgetRoute.resolve(url, among: [LimitID(deviceID: "other", instanceID: "claude-web:org-uuid", sourceID: "five_hour")])
                == .unavailable)
        #expect(WidgetRoute.resolve(WidgetRoute.url(for: nil), among: [limit]) == .overview)
        #expect(WidgetRoute.resolve(try #require(URL(string: "quotavadis://something")), among: [limit]) == .unavailable)
        #expect(WidgetRoute.resolve(try #require(URL(string: "https://example.com/limit/3f3bfbd1066d235c")), among: [limit]) == nil)
        #expect(WidgetContentState.selectionUnavailable.headline == "Selection unavailable")
    }

    // MARK: Multiple accounts

    @Test func severalAccountsShowTheMostUrgentByItsAliasAndAPinIsKept() throws {
        let reset = now.addingTimeInterval(3 * 3_600)
        let personal = UsageSnapshot(provider: .claude, account: "me", plan: "Pro", windows: [
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 10, resetsAt: reset),
        ], fetchedAt: now, deviceName: "Mac")
        let work = UsageSnapshot(provider: .claude, instanceID: "claude:work", account: "me", organization: "Work", plan: "Max",
                                 windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 100, resetsAt: reset)],
                                 fetchedAt: now, deviceName: "Mac")
        let both = payload([personal, work])

        let urgent = try tile(both, .claude)
        #expect(urgent.snapshot.instanceID == "claude:work")
        #expect(urgent.name == "Claude Code · Work")
        #expect(urgent.main?.severity == .reached)
        // Pinned: that account, whatever the other one does; a pinned account that is gone is never swapped.
        #expect(try tile(both, .claude, pin: WidgetPin(instanceID: "claude")).name == "Claude Code")
        #expect(WidgetContent.tile(both, provider: .claude, pin: WidgetPin(instanceID: "claude:gone"), picks: [:], size: .small, now: now)
                == .failure(.selectionUnavailable))

        // A pin made on another Mac: its "claude" is another account, so unavailable, never that one.
        #expect(WidgetContent.tile(both, provider: .claude, pin: WidgetPin(deviceID: "other", instanceID: "claude"), picks: [:],
                                   size: .small, now: now) == .failure(.selectionUnavailable))
        #expect(try tile(both, .claude, pin: WidgetPin(deviceID: "mac", instanceID: "claude")).name == "Claude Code")
        // A fixed widget: the account chosen in the host's Settings, the most urgent one while that is not in the reading.
        let chosen = try WidgetContent.tile(both, provider: .claude, accounts: ["claude": "claude"], picks: [:], size: .small, now: now).get()
        #expect(chosen.snapshot.instanceID == "claude")
        let missing = try WidgetContent.tile(both, provider: .claude, accounts: ["claude": "claude:gone"], picks: [:], size: .small, now: now).get()
        #expect(missing.snapshot.instanceID == "claude:work")

        // An account with nothing to draw never hides another one's credit balance.
        let empty = UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [], fetchedAt: now, deviceName: "Mac")
        let credited = UsageSnapshot(provider: .cursor, instanceID: "cursor:team", account: nil, organization: "Team", plan: nil,
                                     windows: [], credits: [UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: 500,
                                                                         currency: UsageCredits.creditUnit, role: .balance)],
                                     fetchedAt: now, deviceName: "Mac")
        let balance = try tile(payload([empty, credited]), .cursor)
        #expect(balance.snapshot.instanceID == "cursor:team")
        #expect(balance.credits.count == 1)

        // The overview: one row per account, the reached one first, each under its own name.
        let rows = WidgetContent.rows(both, picks: [:], limit: WidgetSize.medium.overviewRows, now: now)
        let names: [String] = rows.rows.map { $0.name }
        #expect(names == ["Claude Code · Work", "Claude Code"] as [String])
        #expect(rows.overflow == 0)
        // Six accounts in four rows: an accurate count of the rest.
        let many = payload((0..<6).map { i in
            UsageSnapshot(provider: .codex, instanceID: "codex:\(i)", account: nil, organization: "Team \(i)", plan: nil,
                          windows: [UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: Double(i), resetsAt: reset)],
                          fetchedAt: now, deviceName: "Mac")
        })
        let truncated = WidgetContent.rows(many, picks: [:], limit: WidgetSize.large.overviewRows, now: now)
        #expect(truncated.rows.count == 4)
        #expect(truncated.overflow == 2)
        let distinct = Set(truncated.rows.map { $0.id })
        #expect(distinct.count == 4)
    }

    // MARK: Binding priority

    @Test func theMainLimitIsThePinThenTheHostsPickThenAutomatic() throws {
        let reset = now.addingTimeInterval(10 * 86_400)
        let snapshot = cursor([
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 32, resetsAt: reset),
            UsageWindow(id: "grok", kind: .model, title: "Grok Bot", usedPercent: 31, resetsAt: reset),
            UsageWindow(id: "auto", kind: .model, title: "Auto", usedPercent: 30, resetsAt: reset, prominent: false),
        ])
        let p = payload([snapshot])
        #expect(try tile(p, .cursor).main?.limit.sourceKey == "plan")
        // The panel's main bar choice, handed over by the host.
        #expect(try tile(p, .cursor, picks: ["cursor": "grok"]).main?.limit.sourceKey == "grok")
        #expect(WidgetContent.rows(p, picks: ["cursor": "grok"], limit: 4, now: now).rows.first?.main?.limit.sourceKey == "grok")
        // The widget's own pin wins over it.
        #expect(try tile(p, .cursor, pin: WidgetPin(sourceKey: "auto"), picks: ["cursor": "grok"]).main?.limit.sourceKey == "auto")
        // A pinned limit that is gone: "Selection unavailable", never another limit.
        #expect(WidgetContent.tile(p, provider: .cursor, pin: WidgetPin(sourceKey: "gone"), picks: [:], size: .medium, now: now)
                == .failure(.selectionUnavailable))
        // A host pick that is gone: Automatic, saying which pick is missing, as the panel does.
        let fallback = try tile(p, .cursor, picks: ["cursor": "gone"])
        #expect(fallback.main?.limit.sourceKey == "plan")
        #expect(fallback.unavailablePick == "gone")
    }

    // MARK: Sizes

    @Test func everySizeKeepsItsShareOfTheTile() throws {
        let tool: [WidgetSize: Int] = [.small: 0, .medium: 2, .large: 2, .extraLarge: 2, .circular: 0, .rectangular: 0, .inline: 0]
        let pace: [WidgetSize: Int] = [.small: 1, .medium: 1, .large: 2, .extraLarge: 4, .circular: 1, .rectangular: 1, .inline: 1]
        let forecast: Set<WidgetSize> = [.medium, .large, .extraLarge]
        let siblings = Dictionary(uniqueKeysWithValues: WidgetSize.allCases.map { ($0, $0.toolSiblings) })
        let comparisons = Dictionary(uniqueKeysWithValues: WidgetSize.allCases.map { ($0, $0.paceComparisons) })
        let forecasting = Set(WidgetSize.allCases.filter { $0.showsForecast })
        let leastRows = WidgetSize.allCases.map { $0.overviewRows }.min() ?? 0
        #expect(siblings == tool)
        #expect(comparisons == pace)
        #expect(forecasting == forecast)
        #expect(leastRows >= 1)

        // Small keeps one line for a sibling more urgent than the main bar; medium lists two siblings.
        let reset = now.addingTimeInterval(3 * 86_400)
        let codex = UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 20, resetsAt: now.addingTimeInterval(3_600)),
            UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: 100, resetsAt: reset),
            UsageWindow(id: "spark", kind: .model, title: "Spark", usedPercent: 50, resetsAt: reset),
        ], fetchedAt: now, deviceName: "Mac")
        let small = try tile(payload([codex]), .codex, size: .small)
        #expect(small.main?.limit.sourceKey == "session")
        #expect(small.siblings.isEmpty)
        #expect(small.urgent?.limit.sourceKey == "weekly")
        #expect(small.more == 1)
        let medium = try tile(payload([codex]), .codex, size: .medium)
        let mediumKeys: [String] = medium.siblings.map { $0.limit.sourceKey }
        #expect(mediumKeys == ["weekly", "spark"] as [String])
        #expect(medium.urgent == nil)
        #expect(medium.more == 0)
    }

    // MARK: Tinted rendering

    @Test func stateNeverRestsOnColourAloneAndAStaleNumberIsNotShown() throws {
        let symbols: [LimitPresentation.State: String?] = [
            .reached: "xmark.octagon.fill", .likely: "exclamationmark.triangle.fill", .watch: "diamond.fill",
            .unavailable: "clock", .within: nil, .uncertain: nil,
        ]
        for (state, symbol) in symbols { #expect(state.symbol == symbol, "\(state)") }

        let window = UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 31,
                                 resetsAt: now.addingTimeInterval(10 * 86_400))
        let current = try #require(try tile(payload([cursor([window])]), .cursor).main)
        #expect(WidgetContent.glancePercent(LimitPresentation(current, now: now)) == "31%")
        // Measured a day ago: an accessory shows no number (and never 0) rather than an old one.
        let old = try #require(try tile(payload([cursor([window], fetchedAt: now.addingTimeInterval(-86_400))]), .cursor).main)
        let dated = LimitPresentation(old, now: now)
        #expect(dated.state == .unavailable)
        #expect(WidgetContent.glancePercent(dated) == nil)
    }
}
