import Foundation

/// Talks to `codex app-server` over stdio JSON-RPC. Used only to make the Codex CLI refresh its own
/// credentials: the CLI owns `auth.json` and OpenAI rotates refresh tokens, so redeeming the refresh
/// token ourselves would strand the CLI with a dead token.
public enum CodexCLI {
    static let systemDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    /// Standard install locations, then PATH, then every Node version nvm installed (newest first): a GUI app has
    /// neither the shell's PATH nor nvm's setup. Volta, fnm and asdf are not searched.
    public static func binaryURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                 home: String = NSHomeDirectory()) -> URL? {
        binaryURL(environment: environment, home: home, systemDirectories: systemDirectories)
    }

    /// `systemDirectories` is a parameter so a test does not depend on what the Mac running it has installed.
    static func binaryURL(environment: [String: String], home: String, systemDirectories: [String]) -> URL? {
        var directories = systemDirectories
        directories.append("\(home)/.local/bin")
        directories.append("\(home)/.npm-global/bin")
        for directory in (environment["PATH"] ?? "").split(separator: ":") { directories.append(String(directory)) }
        directories.append(contentsOf: nvmDirectories(environment: environment, home: home))
        let found = directories.first { FileManager.default.isExecutableFile(atPath: "\($0)/codex") }
        return found.map { URL(fileURLWithPath: "\($0)/codex") }
    }

    /// `bin` of every Node version under nvm, newest version first (v22 before v9).
    static func nvmDirectories(environment: [String: String], home: String) -> [String] {
        let root = environment["NVM_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.nvm"
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: root + "/versions/node")) ?? []
        return versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map { "\(root)/versions/node/\($0)/bin" }
    }

    /// The npm build of Codex starts with `#!/usr/bin/env node`, and `node` sits beside the `codex` link (not beside what
    /// the link points to) with both nvm and Homebrew. nvm comes last: it only fills in a missing `node`.
    static func childEnvironment(binary: URL, base: [String: String], home: String = NSHomeDirectory()) -> [String: String] {
        var environment = base
        environment["NO_COLOR"] = "1"
        var directories = [binary.deletingLastPathComponent().path]
        directories.append(contentsOf: systemDirectories)
        for directory in (base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":") { directories.append(String(directory)) }
        directories.append(contentsOf: nvmDirectories(environment: base, home: home))
        var seen: Set<String> = []
        environment["PATH"] = directories.filter { seen.insert($0).inserted }.joined(separator: ":")
        return environment
    }

    /// Runs one `account/rateLimits/read` round trip. Returns the raw result JSON, or nil when the CLI is missing.
    @discardableResult
    public static func readRateLimits(timeout: TimeInterval = 25) async throws -> Data? {
        guard let binary = binaryURL() else { return nil }
        return try await readRateLimits(binary: binary, timeout: timeout)
    }

    /// Injectable executable for lifecycle regression tests; never touches real credentials in tests.
    static func readRateLimits(binary: URL, timeout: TimeInterval) async throws -> Data? {
        #if os(macOS)
        let process = Process()
        process.executableURL = binary
        process.arguments = ["app-server"]
        process.environment = childEnvironment(binary: binary, base: ProcessInfo.processInfo.environment)
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer {
            try? stdin.fileHandleForWriting.close()
            // The helper must not survive a deadline, including helpers that ignore SIGTERM.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            try? stdout.fileHandleForReading.close()
        }
        let messages = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"quotavadis","title":"QuotaVadis","version":"0.1"}}}"#,
            #"{"jsonrpc":"2.0","method":"initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read","params":{}}"#,
        ]
        try stdin.fileHandleForWriting.write(contentsOf: Data((messages.joined(separator: "\n") + "\n").utf8))
        let fd = stdout.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw ProviderError.network("Cannot read codex app-server") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var buffer = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw TimeoutError() }
            let count = read(fd, &bytes, bytes.count)
            if count > 0 {
                buffer.append(contentsOf: bytes.prefix(count))
                guard buffer.count <= 4 * 1024 * 1024 else { throw ProviderError.decoding("Oversized app-server response") }
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[..<newline]
                    defer { buffer.removeSubrange(...newline) }
                    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], obj["id"] as? Int == 2 else { continue }
                    if let error = obj["error"] as? [String: Any] {
                        throw ProviderError.network(error["message"] as? String ?? "codex app-server error")
                    }
                    guard let result = obj["result"] else { throw ProviderError.decoding("Missing app-server result") }
                    return try JSONSerialization.data(withJSONObject: result)
                }
            } else if count == 0 {
                throw ProviderError.network("codex app-server closed before responding")
            } else if errno != EAGAIN && errno != EINTR {
                throw ProviderError.network("Cannot read codex app-server")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #else
        return nil
        #endif
    }
}
