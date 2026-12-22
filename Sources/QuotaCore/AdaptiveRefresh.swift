import Foundation

/// Picks the next refresh delay from how recently the user looked and whether the tools are busy.
/// Pure: no clock, no ProcessInfo; callers gather the signals. Same table CodexBar documents.
public enum AdaptiveRefreshPolicy {
    public struct Input: Sendable {
        public var now: Date
        public var lastPanelOpen: Date?
        public var lastCodingActivity: Date?
        public var lowPowerOrHot: Bool
        public init(now: Date = .now, lastPanelOpen: Date? = nil, lastCodingActivity: Date? = nil, lowPowerOrHot: Bool = false) {
            self.now = now; self.lastPanelOpen = lastPanelOpen; self.lastCodingActivity = lastCodingActivity; self.lowPowerOrHot = lowPowerOrHot
        }
    }

    public enum Reason: String, Sendable { case constrained, recentInteraction, warm, codingActivity, idle, longIdle }

    public static func next(_ input: Input) -> (delay: TimeInterval, reason: Reason) {
        if input.lowPowerOrHot { return (30 * 60, .constrained) }
        let sinceOpen = input.lastPanelOpen.map { input.now.timeIntervalSince($0) }
        if let sinceOpen, sinceOpen <= 5 * 60 { return (2 * 60, .recentInteraction) }
        if let sinceOpen, sinceOpen <= 60 * 60 { return (5 * 60, .warm) }
        if let activity = input.lastCodingActivity, input.now.timeIntervalSince(activity) < 5 * 60 { return (5 * 60, .codingActivity) }
        if let sinceOpen, sinceOpen <= 4 * 60 * 60 { return (15 * 60, .idle) }
        return (30 * 60, .longIdle)
    }
}

/// Cheap "is anyone coding right now?" signal: newest modification among the tools' session stores.
/// Modification dates only, no file contents: some 30 ms for hundreds of projects, so it is safe to call every tick.
public enum ActivityProbe {
    /// Folders changed longer ago than this are not searched for a newer log.
    /// ponytail: appending to a log in a folder nothing was added to for a week goes unseen; walk every folder if someone
    /// keeps one session open that long.
    static let recentDays = 7

    public static func lastCodingActivity(home: URL = URL(fileURLWithPath: NSHomeDirectory()), now: Date = .now) -> Date? {
        var dates: [Date?] = []
        // Appending to a log changes the file's date, not its folder's: look inside.
        let projects = home.appendingPathComponent(".claude/projects")
        let folders = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let cutoff = now.addingTimeInterval(-Double(recentDays) * 86_400)
        for folder in folders {
            guard let changed = modified(folder) else { continue }
            dates.append(changed)
            if changed > cutoff { dates.append(newestLog(under: folder)) }
        }
        // A Codex session keeps writing to the folder of the day it started.
        let sessions = home.appendingPathComponent(".codex/sessions")
        let calendar = Calendar.current
        for back in 0..<recentDays {
            guard let day = calendar.date(byAdding: .day, value: -back, to: now) else { continue }
            let p = calendar.dateComponents([.year, .month, .day], from: day)
            let folder = sessions.appendingPathComponent(String(format: "%04d/%02d/%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0))
            dates.append(modified(folder))
            dates.append(newestLog(under: folder))
        }
        let single = [
            "Library/Application Support/Cursor/User/globalStorage/state.vscdb",
            // SQLite's write-ahead log: writes reach the database file itself only at a checkpoint.
            "Library/Application Support/Cursor/User/globalStorage/state.vscdb-wal",
            // Cursor Agent CLI and Grok Bot don't touch Cursor.app's database.
            ".cursor/chats",
            ".cursor/projects",
            "Library/Application Support/Grok Bot",
            ".gemini/antigravity/conversations",
        ]
        for path in single { dates.append(modified(home.appendingPathComponent(path))) }
        return dates.compactMap { $0 }.max()
    }

    private static func modified(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// Newest `.jsonl` at any depth: subagent logs sit in subfolders.
    private static func newestLog(under folder: URL) -> Date? {
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        var newest: Date?
        for case let file as URL in files where file.pathExtension == "jsonl" {
            if let date = modified(file), date > newest ?? .distantPast { newest = date }
        }
        return newest
    }
}
