import Foundation
import Testing
@testable import QuotaCore

private func tempFile(_ lines: [String]) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
    try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    return url
}

@Test func claudeScanDedupesStreamingUpdates() throws {
    let usage = #"{"input_tokens":2,"cache_creation_input_tokens":100,"cache_read_input_tokens":300,"output_tokens":50}"#
    let line = #"{"type":"assistant","timestamp":"2026-09-05T10:00:00.000Z","cwd":"/p","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-5","usage":\#(usage)}}"#
    let other = #"{"type":"user","timestamp":"2026-09-05T10:00:01.000Z","message":{"role":"user","content":"hi"}}"#
    let url = try tempFile([line, other, line])
    let rows = ClaudeCostScanner.scan(url)
    #expect(rows.count == 1)
    #expect(rows[0].tokens == TokenCounts(input: 2, output: 50, cacheRead: 300, cacheWrite: 100))
    #expect(rows[0].project == "/p")
    // opus-5: 2*5 + 50*25 + 300*0.5 + 100*6.25 per million
    let price = Pricing.bundled["claude-opus-5"]!
    #expect(abs(price.cost(rows[0].tokens) - (10 + 1250 + 150 + 625) / 1_000_000) < 1e-12)
}

@Test func codexScanUsesRunningTotalDeltas() throws {
    func count(_ input: Int, _ cached: Int, _ output: Int) -> String {
        #"{"timestamp":"2026-09-05T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":0,"output_tokens":\#(output),"total_tokens":0}}}}"#
    }
    let ctx = #"{"timestamp":"2026-09-05T09:59:00.000Z","type":"turn_context","payload":{"model":"gpt-6-astra","cwd":"/w"}}"#
    let url = try tempFile([ctx, count(1000, 800, 10), count(1000, 800, 10), count(3000, 2000, 25), count(100, 0, 1)])
    let rows = CodexCostScanner.scan(url)
    #expect(rows.count == 3)
    #expect(rows[0].tokens == TokenCounts(input: 200, output: 10, cacheRead: 800, cacheWrite: 0))
    #expect(rows[1].tokens == TokenCounts(input: 800, output: 15, cacheRead: 1200, cacheWrite: 0))
    #expect(rows[2].tokens == TokenCounts(input: 100, output: 1, cacheRead: 0, cacheWrite: 0))   // after a reset
    #expect(rows.allSatisfy { $0.model == "gpt-6-astra" && $0.project == "/w" })
}

@Test func longContextTierAndFastMode() throws {
    let astra = Pricing.bundled["gpt-6-astra"]!
    let small = TokenCounts(input: 1000, output: 100)
    let big = TokenCounts(input: 300_000, output: 100)
    #expect(abs(astra.cost(small) - (1000 * 10 + 100 * 50) / 1e6) < 1e-12)
    #expect(abs(astra.cost(big) - (300_000 * 20 + 100 * 75) / 1e6) < 1e-12)

    let settings = #"{"timestamp":"2026-09-05T09:58:00.000Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":"{'model': 'gpt-6-astra', 'service_tier': 'priority'}"}}"#
    let count = #"{"timestamp":"2026-09-05T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}}}"#
    let rows = CodexCostScanner.scan(try tempFile([settings, count]))
    #expect(rows.count == 1)
    #expect(rows[0].priceMultiplier == 2)
    #expect(rows[0].model == "gpt-6-astra")
}

@Test func pricingPrefixMatch() async {
    let p = Pricing.shared
    #expect(await p.price(for: "claude-opus-5-20260101") != nil)
    #expect(await p.price(for: "totally-unknown") == nil)
}

@Test func bundledPricesCoverOpus55AndGrok47() async {
    let p = Pricing()   // bundled table only, no live catalog
    let opus55 = await p.price(for: "claude-opus-5-5")
    #expect(opus55 == ModelPrice(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5))
    #expect(opus55 != Pricing.bundled["claude-opus-5"])
    #expect(await p.price(for: "claude-opus-5-5-20260901") == opus55)
    let grok = await p.price(for: "grok-4.7-high")
    #expect(grok?.input == 2 && grok?.output == 6 && grok?.cacheRead == 0.5)
    #expect(grok == Pricing.bundled["grok-4.7"])
}

@Test func reportFillsMissingDays() {
    var acc = CostAccumulator()
    let now = Date(timeIntervalSince1970: 1_788_000_000)
    acc.add(date: now, model: "m", project: nil, tokens: TokenCounts(input: 1), costUSD: 2)
    let r = acc.report(provider: .claude, windowDays: 7, source: "", now: now)
    #expect(r.days.count == 7)
    #expect(r.days.last?.costUSD == 2)
    #expect(r.days.dropLast().allSatisfy { $0.costUSD == 0 })
    #expect(r.byModel.max { $0.costUSD < $1.costUSD }?.id == "m")
}

@Test func scanCachePrunesOutOfWindowAndSavesOnlyOnChange() throws {
    let fm = FileManager.default
    let inWindow = try tempFile(["a"]), aged = try tempFile(["b"])
    let cacheURL = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    var scans = 0
    func entries(_ urls: [URL]) -> [[String]] {
        LogScanCache<[String]>.entries(for: urls, cachedAt: cacheURL, initial: []) { lines, line in
            scans += 1   // one line per file
            lines.append(String(line))
        }
    }

    _ = entries([inWindow, aged])
    #expect(scans == 2)
    // `aged` still exists on disk but has left the window: its entry must go.
    let kept = entries([inWindow])
    #expect(kept == [["a"]] && scans == 2)
    #expect(Set(LogScanCache<[String]>.load(cacheURL).files.keys) == [inWindow.path])

    // Nothing changed: the cache file is not rewritten.
    let old = Date(timeIntervalSince1970: 1_000_000)
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: cacheURL.path)
    _ = entries([inWindow])
    #expect(try fm.attributesOfItem(atPath: cacheURL.path)[.modificationDate] as? Date == old)
}

/// One growing log and its cache. `read` holds the lines the parser was given by the last scan.
private final class GrowingLog {
    let url: URL
    let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    private(set) var read: [String] = []

    init(_ text: String) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        try Data(text.utf8).write(to: url)
    }

    func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// Same file (inode), new contents.
    func rewriteInPlace(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
    }

    func scan() -> [String] {
        var seen: [String] = []
        let result = LogScanCache<[String]>.entries(for: [url], cachedAt: cacheURL, initial: []) { lines, line in
            seen.append(String(line))
            lines.append(String(line))
        }
        read = seen
        return result.first ?? []
    }
}

@Test func appendReadsOnlyNewLines() throws {
    let log = try GrowingLog("one\ntwo\n")
    #expect(log.scan() == ["one", "two"])
    try log.append("three\n")
    #expect(log.scan() == ["one", "two", "three"])
    #expect(log.read == ["three"])
    #expect(log.scan() == ["one", "two", "three"])
    #expect(log.read.isEmpty)
}

@Test func partialLastLineIsReadAgainWhenComplete() throws {
    let log = try GrowingLog("one\ntw")
    #expect(log.scan() == ["one", "tw"])
    try log.append("o\nthree\n")
    #expect(log.scan() == ["one", "two", "three"])   // "tw" is not left behind
    #expect(log.read == ["two", "three"])
}

@Test func truncatedReplacedAndRewrittenFilesRescan() throws {
    let log = try GrowingLog("one\ntwo\n")
    _ = log.scan()
    try log.rewriteInPlace("x\n")
    #expect(log.scan() == ["x"])
    try log.rewriteInPlace("longer\nthan before\n")
    #expect(log.scan() == ["longer", "than before"])
    try Data("longer\nthan before\nreplaced\n".utf8).write(to: log.url, options: .atomic)
    #expect(log.scan() == ["longer", "than before", "replaced"])
    #expect(log.read.count == 3)   // another file under the same name is read whole
}

@Test func unreadableFileKeepsWhatWasKnown() throws {
    let log = try GrowingLog("one\n")
    _ = log.scan()
    try log.append("two\n")
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: log.url.path)
    #expect(log.scan() == ["one"])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.url.path)
    #expect(log.scan() == ["one", "two"])
}

@Test func linesAcrossChunkBoundaries() throws {
    let log = try GrowingLog("a\n\nlonger than one chunk\nb\ntail")
    let handle = try FileHandle(forReadingFrom: log.url)
    defer { try? handle.close() }
    for chunkSize in [1, 2, 7, 1_000] {
        var lines: [String] = []
        let rest = LogFiles.forEachLine(in: handle, from: 0, chunkSize: chunkSize) { lines.append(String($0)) }
        #expect(lines == ["a", "longer than one chunk", "b"])
        #expect(rest.end == 27)
        #expect(rest.tail == Data("tail".utf8))
    }
}

/// The last update of a streamed message arrives after a scan: it replaces the row, as within one scan.
@Test func claudeDedupeSpansTwoScans() throws {
    func line(_ id: String, output: Int) -> String {
        #"{"type":"assistant","timestamp":"2026-09-05T10:00:00.000Z","requestId":"r","message":{"id":"\#(id)","model":"claude-opus-5","usage":{"input_tokens":1,"output_tokens":\#(output)}}}"# + "\n"
    }
    let log = try GrowingLog(line("m1", output: 5))
    func scan() -> [UsageRow] {
        LogScanCache<ClaudeScan>.entries(for: [log.url], cachedAt: log.cacheURL, initial: ClaudeScan()) { $0.consume($1) }.flatMap(\.rows)
    }
    #expect(scan().map(\.tokens.output) == [5])
    try log.append(line("m2", output: 7) + line("m1", output: 50))
    #expect(scan().map(\.tokens.output) == [50, 7])
    #expect(scan() == ClaudeCostScanner.scan(log.url))
}

/// The running total, model, project and Fast mode set before a scan still hold for what comes after it.
@Test func codexStateSpansTwoScans() throws {
    func count(_ input: Int) -> String {
        #"{"timestamp":"2026-09-05T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(input),"cached_input_tokens":0,"output_tokens":0}}}}"# + "\n"
    }
    let context = #"{"type":"turn_context","payload":{"model":"gpt-6-astra","cwd":"/w"}}"# + "\n"
    let fast = #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"service_tier":"priority"}}}"# + "\n"
    let log = try GrowingLog(context + fast + count(1_000))
    func scan() -> [UsageRow] {
        LogScanCache<CodexScan>.entries(for: [log.url], cachedAt: log.cacheURL, initial: CodexScan()) { $0.consume($1) }.flatMap(\.rows)
    }
    #expect(scan().map(\.tokens.input) == [1_000])
    try log.append(count(1_200))
    let rows = scan()
    #expect(rows.map(\.tokens.input) == [1_000, 200])   // not 1,200 again
    #expect(rows.allSatisfy { $0.model == "gpt-6-astra" && $0.project == "/w" && $0.priceMultiplier == 2 })
    #expect(rows == CodexCostScanner.scan(log.url))
}

@Test func costScanDueRule() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let noon = Date(timeIntervalSince1970: 1_788_004_800)   // 2026-08-29 12:00 UTC
    func isDue(last: Date?, now: Date) -> Bool { CostService.isDue(last: last, now: now, calendar: calendar) }
    #expect(isDue(last: nil, now: noon))
    #expect(!isDue(last: noon, now: noon.addingTimeInterval(31)))   // the panel opened again
    #expect(!isDue(last: noon, now: noon.addingTimeInterval(900)))
    #expect(isDue(last: noon, now: noon.addingTimeInterval(901)))
    let midnight = noon.addingTimeInterval(43_200)
    #expect(isDue(last: midnight.addingTimeInterval(-60), now: midnight.addingTimeInterval(60)))
}
