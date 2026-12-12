import Foundation

/// Local switch for revised sample acceptance (Docs/redesign-astra-6.3.md §4.3, phase B1). On unless set to false
/// (phase E1 turned it on together with the new assessment); `false` is the rollback switch back to the old store,
/// which builds before 0.7 read as their default. Never synced.
public enum HistoryFeature {
    public static let revisedAcceptanceKey = "historyRevisedAcceptance"

    public static func revisedAcceptance(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: revisedAcceptanceKey) as? Bool ?? true
    }
}

/// The revisioned history file used with revised acceptance (§5.3: a separate file for richer series). Dates keep
/// full precision, so "strictly newer" is exact; the old `usage-history.json` stays untouched for rollback.
public struct HistoryFile: Codable, Sendable, Hashable {
    public static let currentFormat = 2

    public var format: Int
    /// Increases with every save of one host; a save not newer than what is on disk is skipped.
    public var revision: Int
    public var history: UsageHistory
    /// Risk confirmation per limit, by cycle (§4.5 "Persist confirmation state by cycle on Mac"). Optional: absent
    /// when the assessment is off, and never imported from the old store.
    public var riskStates: [LimitID: RiskState]?

    public init(revision: Int, history: UsageHistory, riskStates: [LimitID: RiskState]? = nil) {
        format = Self.currentFormat
        self.revision = revision
        self.history = history
        self.riskStates = riskStates
    }
}

/// One serialized writer per host for `HistoryFile` (§5.2). Saves run off the main actor, atomically, and never put
/// back an older revision — neither one this store wrote earlier nor one another writer (a second process, an older
/// build) already replaced. Loading is synchronous so an app can start with its history: `load`, `defaultURL` and the
/// coders are `nonisolated` statics, callable from any context without `await`.
public actor HistoryStore {
    public enum Outcome: Sendable, Equatable {
        /// The revisioned file was read.
        case loaded
        /// No file yet and nothing to import: a fresh start.
        case missing
        /// No file yet; the old store exists and is kept for rollback, but its points are not imported: it records no
        /// login, so no series is unambiguous (§5.3 "otherwise warm up anew"). Only its replay marks carry over.
        case migrated
        /// The file exists but cannot be used. Estimates continue from memory; the next save replaces it.
        case unreadable(String)
    }

    public struct Loaded: Sendable {
        public var file: HistoryFile
        public var outcome: Outcome

        /// Safe text for Settings when the history could not be read; nil otherwise.
        public var diagnostic: String? {
            if case .unreadable = outcome { return "History unavailable. Estimates use this session's readings only." }
            return nil
        }
    }

    public nonisolated static var defaultURL: URL {
        UsageHistory.defaultURL.deletingLastPathComponent().appendingPathComponent("usage-history-v2.json")
    }

    public enum SaveError: Error, Equatable {
        /// The file on disk was written by a newer format; it is never overwritten.
        case newerFormat
    }

    public let url: URL
    private var writtenRevision = 0

    public init(url: URL = HistoryStore.defaultURL) {
        self.url = url
    }

    // A fresh coder per call: nothing shared between stores, tasks or processes. Default date strategy: seconds with
    // fractions, so exact instants.
    nonisolated static var encoder: JSONEncoder { JSONEncoder() }
    nonisolated static var decoder: JSONDecoder { JSONDecoder() }

    /// Reads the revisioned file. Without one the old store is left in place and nothing of its series is imported:
    /// it never recorded the login, so its points cannot be matched to an account (§5.3). Its replay marks are kept,
    /// so a measurement already counted is not taken again. No risk confirmation exists to import.
    public nonisolated static func load(from url: URL = defaultURL, legacyURL: URL? = UsageHistory.defaultURL) -> Loaded {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            guard let legacyURL, FileManager.default.fileExists(atPath: legacyURL.path) else {
                return Loaded(file: HistoryFile(revision: 0, history: UsageHistory()), outcome: .missing)
            }
            let legacy = UsageHistory.load(from: legacyURL)
            return Loaded(file: HistoryFile(revision: 0, history: legacy.replayMarksOnly()),
                          outcome: legacy.samples.isEmpty ? .missing : .migrated)
        } catch {
            return Loaded(file: HistoryFile(revision: 0, history: UsageHistory()), outcome: .unreadable(error.localizedDescription))
        }
        do {
            let file = try decoder.decode(HistoryFile.self, from: data)
            guard file.format <= HistoryFile.currentFormat else {
                return Loaded(file: HistoryFile(revision: file.revision, history: UsageHistory()),
                              outcome: .unreadable("Written by a newer QuotaVadis"))
            }
            return Loaded(file: file, outcome: .loaded)
        } catch {
            return Loaded(file: HistoryFile(revision: 0, history: UsageHistory()), outcome: .unreadable(error.localizedDescription))
        }
    }

    /// Writes `file` unless its revision is not newer than the last one written here or found on disk, and never
    /// over a newer format. Check and write happen under an exclusive lock on a sibling lock file, so two writers
    /// (two stores, two processes) cannot both pass the check and land out of order. Returns whether it was written.
    @discardableResult
    public func save(_ file: HistoryFile) throws -> Bool {
        guard file.revision > writtenRevision else { return false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = open(url.path + ".lock", O_CREAT | O_RDWR, 0o644)
        guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lock) }                       // closing releases the lock
        guard flock(lock, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        if let onDisk = Self.header(at: url) {
            if onDisk.format ?? 0 > HistoryFile.currentFormat { throw SaveError.newerFormat }
            if onDisk.revision >= file.revision {
                writtenRevision = max(writtenRevision, onDisk.revision)
                return false
            }
        }
        try Self.encoder.encode(file).write(to: url, options: .atomic)
        writtenRevision = file.revision
        return true
    }

    struct Header: Decodable { var revision: Int; var format: Int? }

    /// Header of the file on disk; nil when there is none or it cannot be read (then it is replaced).
    nonisolated static func header(at url: URL) -> Header? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(Header.self, from: data)
    }
}
