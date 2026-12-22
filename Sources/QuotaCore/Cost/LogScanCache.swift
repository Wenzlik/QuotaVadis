import Foundation

/// Per-file scan results keyed by path. Session logs are append-only, so an unchanged file is never opened and a grown
/// one is read from where the last scan stopped. `State` is all the parser needs to go on from there, not only the rows
/// it found: a message or a running total can span two scans.
struct LogScanCache<State: Codable & Sendable>: Codable, Sendable {
    struct Stamp: Codable, Sendable, Hashable { var size: Int; var mtime: TimeInterval; var inode: UInt64 }

    struct Row: Codable, Sendable {
        /// Taken before the read, so what is appended meanwhile makes the next scan look again.
        var stamp: Stamp
        /// Just after the last complete line consumed.
        var offset: UInt64
        /// The bytes before `offset`: still there means the file only grew.
        var fingerprint: Data
        /// The parser at `offset`.
        var state: State
        /// `state` plus an unterminated last line, when there is one. That line may still be being written, so it never
        /// moves `offset` and is read again in full.
        var withTail: State?

        var result: State { withTail ?? state }
    }

    var files: [String: Row] = [:]

    init() {}
    init(from decoder: Decoder) throws { files = try decoder.singleValueContainer().decode([String: Row].self) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(files)
    }

    static func stamp(of url: URL) -> Stamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Stamp(size: (attrs[.size] as? Int) ?? 0, mtime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                     inode: (attrs[.systemFileNumber] as? UInt64) ?? 0)
    }

    /// A missing, damaged or older-format cache is an empty one: one full scan.
    static func load(_ url: URL) -> Self {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save(_ url: URL) {
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: url, options: .atomic) }
    }

    /// One result per readable file in `urls`, reading only what was added since the last scan. Entries for files outside
    /// `urls` (aged out of the scan window or deleted) are dropped, and the cache is rewritten only when something changed.
    static func entries(for urls: [URL], cachedAt cacheURL: URL, initial: State,
                        consume: (inout State, Substring) -> Void) -> [State] {
        let old = load(cacheURL)
        var cache = Self()
        var changed = false
        var entries: [State] = []
        for url in urls {
            guard let stamp = stamp(of: url) else { continue }
            let known = old.files[url.path]
            var latest = known
            if known?.stamp != stamp, let scanned = scan(url, stamp: stamp, after: known, initial: initial, consume: consume) {
                latest = scanned
                changed = true
            }
            // A file that cannot be opened keeps what was known, under its old stamp, and is tried again next time.
            guard let row = latest else { continue }
            cache.files[url.path] = row
            entries.append(row.result)
        }
        // No rescans and the same count means the same key set: every kept key came from `old`.
        if changed || cache.files.count != old.files.count { cache.save(cacheURL) }
        return entries
    }

    /// Goes on from `known` when the file only grew, else reads it from the start; nil when it cannot be opened.
    private static func scan(_ url: URL, stamp: Stamp, after known: Row?, initial: State,
                             consume: (inout State, Substring) -> Void) -> Row? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var state = initial
        var start: UInt64 = 0
        if let known, known.stamp.inode == stamp.inode, UInt64(stamp.size) >= known.offset,
           LogFiles.fingerprint(handle, before: known.offset) == known.fingerprint {
            state = known.state
            start = known.offset
        }
        let (end, tail) = LogFiles.forEachLine(in: handle, from: start) { consume(&state, $0) }
        var withTail: State?
        if let line = LogFiles.text(tail) {
            var copy = state
            consume(&copy, line)
            withTail = copy
        }
        return Row(stamp: stamp, offset: end, fingerprint: LogFiles.fingerprint(handle, before: end) ?? Data(), state: state, withTail: withTail)
    }
}

enum LogFiles {
    /// All `.jsonl` files under `root` modified within the last `days` days.
    static func recentJSONL(under root: URL, days: Int) -> [URL] {
        let cutoff = Date.now.addingTimeInterval(-Double(days + 1) * 86_400)
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]) else { return [] }
        var out: [URL] = []
        for case let url as URL in e where url.pathExtension == "jsonl" {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true, let modified = values?.contentModificationDate, modified > cutoff else { continue }
            out.append(url)
        }
        return out
    }

    /// Calls `body` with every complete line from `start` on, without loading the file whole; 100 MB session logs exist.
    /// Returns the offset after the last of them and the unterminated rest.
    static func forEachLine(in handle: FileHandle, from start: UInt64, chunkSize: Int = 4 << 20,
                            _ body: (Substring) -> Void) -> (end: UInt64, tail: Data) {
        guard (try? handle.seek(toOffset: start)) != nil else { return (start, Data()) }
        var end = start
        var buffer = Data()   // always starts at index 0 with the beginning of a line
        while let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty {
            var searchFrom = buffer.count   // what was carried over holds no newline
            buffer.append(chunk)
            var lineStart = 0
            while let newline = buffer[searchFrom...].firstIndex(of: 0x0A) {
                if let line = text(buffer.subdata(in: lineStart..<newline)) { body(line) }
                lineStart = newline + 1
                searchFrom = lineStart
            }
            // Once per chunk: dropping each line on its own moved the rest of the buffer every time.
            if lineStart > 0 {
                buffer = buffer.subdata(in: lineStart..<buffer.count)
                end += UInt64(lineStart)
            }
        }
        return (end, buffer)
    }

    /// A line as text; nil when it is empty or not UTF-8.
    static func text(_ line: Data) -> Substring? {
        line.isEmpty ? nil : String(data: line, encoding: .utf8).map { Substring($0) }
    }

    /// Up to 64 bytes before `offset`; nil when they cannot be read.
    static func fingerprint(_ handle: FileHandle, before offset: UInt64) -> Data? {
        let length = min(offset, 64)
        guard length > 0 else { return Data() }
        guard (try? handle.seek(toOffset: offset - length)) != nil else { return nil }
        return try? handle.read(upToCount: Int(length))
    }

    /// Reads one file from start to end, an unterminated last line included.
    static func read<State>(_ url: URL, into initial: State, consume: (inout State, Substring) -> Void) -> State {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return initial }
        defer { try? handle.close() }
        var state = initial
        let rest = forEachLine(in: handle, from: 0) { consume(&state, $0) }
        if let line = text(rest.tail) { consume(&state, line) }
        return state
    }
}

/// One usage row extracted from a log; the cached unit per file.
struct UsageRow: Codable, Sendable, Hashable {
    var timestamp: Date
    var model: String
    var project: String?
    var tokens: TokenCounts
    /// Provider-reported cost when the log carries one (Cursor); nil means "price it at list rates".
    var reportedCostUSD: Double?
    /// List-price multiplier: OpenAI priority processing ("fast" mode) bills 2x.
    var priceMultiplier: Double = 1
}

extension CostAccumulator {
    mutating func add(_ rows: [UsageRow], pricing: Pricing, since: Date, applyMultipliers: Bool = true) async {
        for row in rows where row.timestamp >= since {
            let cost: Double
            if let reported = row.reportedCostUSD { cost = reported } else {
                cost = (await pricing.cost(model: row.model, tokens: row.tokens) ?? 0) * (applyMultipliers ? row.priceMultiplier : 1)
            }
            add(date: row.timestamp, model: row.model, project: row.project, tokens: row.tokens, costUSD: cost)
        }
    }
}
