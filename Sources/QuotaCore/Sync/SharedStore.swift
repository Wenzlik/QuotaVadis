import Foundation

/// App Group hand-off between the app and its widgets: the app writes the payload it is showing,
/// widgets read it. Same file on macOS (this Mac's own numbers) and iOS (the selected Mac's numbers).
public enum SharedStore {
    public static let appGroup = "group.cz.zmrhal.QuotaVadis"

    /// Why a read came back without a payload. Widgets turn this into a sentence instead of a blank tile.
    public enum ReadFailure: Error, Equatable, Sendable {
        /// No App Group container at all — missing entitlement, or a profile that does not carry the group.
        case noContainer
        /// The container is there but the app has not written a payload yet.
        case neverWritten
        /// The file is there but could not be read or decoded (permissions, truncated write, older shape).
        case unreadable(String)

        public var headline: String {
            switch self {
            case .noContainer: "Widgets not linked"
            case .neverWritten: "No data yet"
            case .unreadable: "Data unreadable"
            }
        }

        public var detail: String {
            switch self {
            case .noContainer: "QuotaVadis and its widgets don't share an App Group container."
            case .neverWritten: "Open QuotaVadis and let it refresh once."
            case .unreadable(let why): why
            }
        }
    }

    /// Defaults shared by the app and the widget extension, so the widget can report what the app's write
    /// failed on. Falls back to the process's own defaults when the suite is unavailable (no entitlement).
    static var sharedDefaults: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }

    /// The Settings theme choice (Auto included, not resolved), mirrored by the app for its widgets. Each widget
    /// resolves Auto from the payload it already reads, so the app and its widgets agree without another write.
    public static var appTheme: AppTheme {
        get { AppTheme.stored(in: sharedDefaults) }
        set { sharedDefaults.set(newValue.rawValue, forKey: AppTheme.storageKey) }
    }

    static let errorKey = "sharedStoreError"
    static let writtenAtKey = "sharedStoreWrittenAt"

    static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?.appendingPathComponent("payload.json")
    }

    /// The last payload a widget decoded, kept by the extension beside the file: shown, with its measurement dates,
    /// while the file is missing or unreadable (§3.5 "no blank tile"). `enqueueClear()` removes it with the file.
    static var lastKnownURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?.appendingPathComponent("payload.last-known.json")
    }

    static let mainPicksKey = "widgetMainPicks"

    /// The host's main bar picks for the payload in the file, instance id → source key (§5.2): what the panel or the
    /// iPhone shows as each provider's main bar. Local to this device beside the file, never synced. The host writes it
    /// on every hand-off and on every pick change.
    public static var mainPicks: [String: String] {
        get { sharedDefaults.dictionary(forKey: mainPicksKey) as? [String: String] ?? [:] }
        set { sharedDefaults.set(newValue, forKey: mainPicksKey) }
    }

    static let widgetAccountsKey = "widgetAccounts"

    /// The account each fixed tool widget shows, provider raw value → instance id, chosen in the host's Settings
    /// (§3.5). No entry, or one the reading lacks: the most urgent account, named by its alias.
    public static var widgetAccounts: [String: String] {
        get { sharedDefaults.dictionary(forKey: widgetAccountsKey) as? [String: String] ?? [:] }
        set { sharedDefaults.set(newValue, forKey: widgetAccountsKey) }
    }

    /// A widget's read: the file, or the last payload decoded before when the file is missing or unreadable.
    public struct WidgetRead: Sendable, Equatable {
        public var result: Result<DevicePayload, ReadFailure>
        /// Why the file could not be used, when `result` is the last known payload.
        public var lastKnown: ReadFailure?

        public init(result: Result<DevicePayload, ReadFailure>, lastKnown: ReadFailure? = nil) {
            self.result = result; self.lastKnown = lastKnown
        }
    }

    public static func widgetRead() -> WidgetRead {
        guard let url, let lastKnownURL else { return WidgetRead(result: .failure(.noContainer)) }
        return widgetRead(at: url, lastKnown: lastKnownURL)
    }

    /// A good read refreshes the last known copy (only when it changed); a failed one falls back to that copy. A
    /// confirmed empty read (`clear`) removes both, so it shows "No data yet" rather than an old Mac's numbers.
    static func widgetRead(at url: URL, lastKnown: URL) -> WidgetRead {
        let current = readResult(at: url)
        switch current {
        case .success:
            if let data = try? Data(contentsOf: url), (try? Data(contentsOf: lastKnown)) != data {
                try? data.write(to: lastKnown, options: .atomic)
                // The host's `clear` between that read and this write removed the file (it removes the file before the
                // copy): the copy must not bring a removed Mac back. Checked after the write, so every order ends empty.
                if !FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: lastKnown) }
            }
            return WidgetRead(result: current)
        case .failure(let failure):
            guard case .success(let previous) = readResult(at: lastKnown) else { return WidgetRead(result: current) }
            return WidgetRead(result: .success(previous), lastKnown: failure)
        }
    }

    /// Last failure reason, for Settings and `defaults read`. nil after a successful write. Kept in the shared
    /// suite so the widget sees it too, and mirrored into the process's own defaults so
    /// `defaults read cz.zmrhal.QuotaVadis sharedStoreError` keeps working as a diagnostic.
    public private(set) static var lastError: String? {
        get { sharedDefaults.string(forKey: errorKey) ?? UserDefaults.standard.string(forKey: errorKey) }
        set {
            sharedDefaults.set(newValue, forKey: errorKey)
            UserDefaults.standard.set(newValue, forKey: errorKey)
        }
    }

    /// When the app last wrote a payload successfully; nil when it never has.
    public private(set) static var lastWriteAt: Date? {
        get { sharedDefaults.object(forKey: writtenAtKey) as? Date ?? UserDefaults.standard.object(forKey: writtenAtKey) as? Date }
        set {
            sharedDefaults.set(newValue, forKey: writtenAtKey)
            UserDefaults.standard.set(newValue, forKey: writtenAtKey)
        }
    }

    /// Writing into the App Group container is an ordinary file write, but it goes through containermanagerd
    /// and can block in `open`/`rename` when that path is wedged — reproduced on macOS 26. After this long a hand-off is
    /// reported as failed; the write itself keeps its place in the queue.
    public static let writeTimeout: TimeInterval = 5

    /// Every write and removal of the widget file goes through here (`SharedStoreWriter`), off the caller's thread.
    static let writer = SharedStoreWriter(timeout: writeTimeout, io: { await perform($0) }, record: { record($0, failure: $1) })

    /// Hands a payload to the widgets. Returns at once; the task ends when the file is written, a newer hand-off took
    /// over, or `writeTimeout` passed. `lastError` and `lastWriteAt` are set by then.
    public static func enqueue(_ payload: DevicePayload) -> Task<HandoffResult, Never> { writer.enqueue(.write(payload)) }

    /// Removes the payload, in the same queue: a write asked for earlier cannot bring it back.
    public static func enqueueClear() -> Task<HandoffResult, Never> { writer.enqueue(.clear) }

    /// For tests: a real path through the shared writer.
    @discardableResult
    static func write(_ data: Data, to url: URL) async -> HandoffResult { await writer.enqueue(.writeData(data, url)).value }

    /// On a dispatch thread: a wedged container then blocks neither the writer nor one of the few cooperative threads.
    private static func perform(_ operation: SharedStoreWriter.Operation) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: failure(of: operation)) }
        }
    }

    /// Does the work, the container lookup and the encoding included; nil = success.
    private static func failure(of operation: SharedStoreWriter.Operation) -> String? {
        let noContainer = "No App Group container for \(appGroup) (missing entitlement or profile)"
        switch operation {
        case .write(let payload):
            guard let url else { return noContainer }
            let data: Data
            do { data = try payload.encoded() }
            catch { return "Could not encode the widget payload: \(error.localizedDescription)" }
            return failure(of: .writeData(data, url))
        case .writeData(let data, let url):
            do { try data.write(to: url, options: .atomic) }
            catch { return "\(url.path): \(error.localizedDescription)" }
            return nil
        case .clear:
            guard let url, let lastKnownURL else { return noContainer }
            do {
                try clear(at: url)
                try clear(at: lastKnownURL)
            } catch { return error.localizedDescription }
            return nil
        }
    }

    /// Called by the writer alone, in the order the operations ended.
    private static func record(_ operation: SharedStoreWriter.Operation, failure: String?) {
        lastError = failure
        guard failure == nil else { return }
        if case .clear = operation { lastWriteAt = nil } else { lastWriteAt = .now }
    }

    static func clear(at url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile {} // Already empty is a successful clear.
    }

    public static func read() -> DevicePayload? { try? readResult().get() }

    /// Reading with the reason attached, so a widget can say why it has nothing instead of drawing a blank tile.
    public static func readResult() -> Result<DevicePayload, ReadFailure> {
        guard let url else { return .failure(.noContainer) }
        return readResult(at: url)
    }

    static func readResult(at url: URL) -> Result<DevicePayload, ReadFailure> {
        let data: Data
        do { data = try Data(contentsOf: url) }
        // `Data(contentsOf:)` reports a missing file as .fileReadNoSuchFile, not .fileNoSuchFile; treating only
        // the latter as "not written yet" would have shown "Data unreadable" for the ordinary first-run case.
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .failure(.neverWritten)
        }
        catch { return .failure(.unreadable(error.localizedDescription)) }
        do { return .success(try DevicePayload.decode(data)) }
        catch { return .failure(.unreadable("The payload couldn't be decoded (\(error.localizedDescription)).")) }
    }
}
