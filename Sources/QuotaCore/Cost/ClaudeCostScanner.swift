import Foundation

/// Sums Claude Code's per-request usage from `~/.claude/projects/**/*.jsonl`.
/// Each assistant line carries `message.usage`; the same message can appear on several lines
/// (streaming updates), so rows are deduplicated by message id + request id, keeping the last.
public struct ClaudeCostScanner: Sendable {
    public static let windowDays = 30
    public init() {}

    static var projectsRoot: URL {
        let root = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.userHome.appendingPathComponent(".claude")
        return root.appendingPathComponent("projects")
    }

    private static let cacheURL = Pricing.cacheURL.deletingLastPathComponent().appendingPathComponent("claude-scan.json")

    public func report(now: Date = .now) async -> CostReport? {
        let root = Self.projectsRoot
        guard FileManager.default.fileExists(atPath: root.path) else { return nil }
        let rows = LogScanCache<ClaudeScan>.entries(for: LogFiles.recentJSONL(under: root, days: Self.windowDays), cachedAt: Self.cacheURL,
                                                    initial: ClaudeScan(), consume: { $0.consume($1) }).flatMap(\.rows)

        let pricing = Pricing.shared
        await pricing.prepare()
        var acc = CostAccumulator()
        let since = Calendar.current.startOfDay(for: now).addingTimeInterval(-Double(Self.windowDays - 1) * 86_400)
        await acc.add(rows, pricing: pricing, since: since)
        return acc.report(provider: .claude, windowDays: Self.windowDays,
                          source: "Estimated from local Claude Code logs at API list prices; subscription usage is not billed per token.")
    }

    /// Parses one session file. Kept static and pure for tests.
    static func scan(_ url: URL) -> [UsageRow] {
        LogFiles.read(url, into: ClaudeScan(), consume: { $0.consume($1) }).rows
    }

    static func projectName(_ cwd: String?) -> String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        return cwd
    }
}

/// One session file's rows so far and where each message's row is, so an update that arrives after a scan replaces it.
struct ClaudeScan: Codable, Sendable {
    private(set) var rows: [UsageRow] = []
    private var index: [String: Int] = [:]

    init() {}

    mutating func consume(_ line: Substring) {
        // Cheap prefilter before JSON parsing: only assistant lines carry usage.
        guard line.contains("\"usage\""), line.contains("\"assistant\""),
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["type"] as? String == "assistant",
              let message = obj["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let model = message["model"] as? String, !model.isEmpty, model != "<synthetic>",
              let ts = ISO8601DateFormatter.parseAny(obj["timestamp"] as? String) else { return }
        let tokens = TokenCounts(input: usage["input_tokens"] as? Int ?? 0,
                                 output: usage["output_tokens"] as? Int ?? 0,
                                 cacheRead: usage["cache_read_input_tokens"] as? Int ?? 0,
                                 cacheWrite: usage["cache_creation_input_tokens"] as? Int ?? 0)
        let row = UsageRow(timestamp: ts, model: model, project: ClaudeCostScanner.projectName(obj["cwd"] as? String), tokens: tokens)
        let key = "\(message["id"] as? String ?? UUID().uuidString)/\(obj["requestId"] as? String ?? "")"
        if let known = index[key] {
            rows[known] = row
        } else {
            index[key] = rows.count
            rows.append(row)
        }
    }
}
