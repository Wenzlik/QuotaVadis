import Foundation
import Testing
@testable import QuotaCore

/// A made-up home folder whose files and folders carry set dates.
@Suite struct ActivityProbeTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let now = Date(timeIntervalSince1970: 1_788_000_000)

    /// A file changed `fileAge` seconds ago in a folder last changed `folderAge` seconds ago.
    private func write(_ path: String, fileAge: TimeInterval, folderAge: TimeInterval) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        try setAge(file, fileAge)
        try setAge(file.deletingLastPathComponent(), folderAge)
    }

    private func setAge(_ url: URL, _ age: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    private func age() -> TimeInterval? {
        ActivityProbe.lastCodingActivity(home: home, now: now).map { now.timeIntervalSince($0).rounded() }
    }

    private func dayFolder(_ daysAgo: Int) throws -> String {
        let day = try #require(Calendar.current.date(byAdding: .day, value: -daysAgo, to: now))
        let p = Calendar.current.dateComponents([.year, .month, .day], from: day)
        return String(format: ".codex/sessions/%04d/%02d/%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0)
    }

    @Test func appendToExistingClaudeLogCounts() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try write(".claude/projects/p/session.jsonl", fileAge: 30, folderAge: 7_200)
        #expect(age() == 30)
    }

    @Test func nestedSubagentLogCounts() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try write(".claude/projects/p/s1/subagents/agent.jsonl", fileAge: 45, folderAge: 7_200)
        try setAge(home.appendingPathComponent(".claude/projects/p/s1"), 7_200)
        try setAge(home.appendingPathComponent(".claude/projects/p"), 7_200)
        #expect(age() == 45)
    }

    @Test func codexSessionFromThreeDaysAgoCounts() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try write(try dayFolder(3) + "/rollout-1.jsonl", fileAge: 60, folderAge: 3 * 86_400)
        #expect(age() == 60)
    }

    @Test func cursorWALCounts() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let storage = "Library/Application Support/Cursor/User/globalStorage"
        try write(storage + "/state.vscdb", fileAge: 7_200, folderAge: 7_200)
        try write(storage + "/state.vscdb-wal", fileAge: 20, folderAge: 7_200)
        #expect(age() == 20)
    }

    /// Active coding now means the 5-minute cadence, where it used to fall to 15 or 30.
    @Test func activeLogKeepsTheFastCadence() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try write(".claude/projects/p/session.jsonl", fileAge: 30, folderAge: 7_200)
        let next = AdaptiveRefreshPolicy.next(.init(now: now, lastCodingActivity: ActivityProbe.lastCodingActivity(home: home, now: now)))
        #expect(next.delay == 300 && next.reason == .codingActivity)
    }
}
