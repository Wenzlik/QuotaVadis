import Foundation
import Testing

private let appsFolder = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Apps")

/// The app targets have no test target, so what must hold in their code alone is checked in the source, as
/// `MenuBarLabelClockGuardTests` does. Skipped when only the package is checked out.
@Suite(.enabled(if: FileManager.default.fileExists(atPath: appsFolder.path), "Apps is not checked out"))
struct AppSourceGuardTests {
    static func source(_ file: String) throws -> String {
        try String(contentsOf: appsFolder.appendingPathComponent(file), encoding: .utf8)
    }

    /// A four-space indented member, from the line holding `declaration` to its closing brace, without `//` comments.
    static func member(_ declaration: String, in file: String) throws -> String {
        let lines = try source(file).components(separatedBy: .newlines)
        let declared = lines.firstIndex { $0.contains(declaration) }
        let start = try #require(declared, "\(declaration) is not in \(file)")
        let closed = lines[start...].firstIndex(of: "    }")
        let end = try #require(closed)
        return lines[start...end].map { $0.components(separatedBy: "//")[0] }.joined(separator: "\n")
    }

    @Test func iPhoneShowsAlertsWhileOpen() throws {
        let body = try Self.member("willPresent notification", in: "iOS/Sources/QuotaVadisApp.swift")
        for option in [".banner", ".list", ".sound"] { #expect(body.contains(option)) }
    }

    /// An observer that corrects the property it observes is what recursed until the stack ran out.
    @Test func launchAtLoginHasNoObserver() throws {
        let lines = try Self.source("Mac/Sources/AppModel.swift").components(separatedBy: .newlines)
        let declared = lines.first { $0.contains("var launchAtLogin") }
        let line = try #require(declared)
        #expect(line.contains("private(set)") && !line.contains("{"))
    }

    /// Bound to the model, the field wrote every keystroke to the Keychain and refreshed Claude with half a key.
    @Test func sessionKeyFieldEditsADraft() throws {
        let settings = try Self.source("Mac/Sources/SettingsView.swift")
        #expect(settings.contains("sessionKey (optional)\", text: $draft)"))
        #expect(!settings.contains("$model.manualClaudeSessionKey"))
        let saved = try Self.member("func saveClaudeSessionKey", in: "Mac/Sources/AppModel.swift")
        #expect(saved.contains("rebuildFetchers()"))
    }

    /// A sleeping `Task` would carry the user's click along and could raise a Keychain prompt minutes later.
    @Test func confirmationReadUsesOneTimer() throws {
        let body = try Self.member("func armConfirmation", in: "Mac/Sources/AppModel.swift")
        #expect(body.contains("confirmationTimer?.invalidate()"))
        #expect(body.contains("Timer.scheduledTimer") && !body.contains("Task.sleep"))
        let refresh = try Self.member("func refresh() async", in: "Mac/Sources/AppModel.swift")
        #expect(refresh.contains("armConfirmation(refreshStarted: started)"))
    }

    /// Opening the panel every half minute used to rescan the logs and Cursor's dashboard each time.
    @Test func onlyTheRefreshButtonForcesACostScan() throws {
        let opened = try Self.member("func panelOpened()", in: "Mac/Sources/AppModel.swift")
        #expect(!opened.contains("refreshNow") && !opened.contains("refreshCosts"))
        let model = try Self.source("Mac/Sources/AppModel.swift")
        #expect(model.components(separatedBy: "refreshCosts(force: true)").count == 2)
        let button = try Self.member("func refreshNow()", in: "Mac/Sources/AppModel.swift")
        #expect(button.contains("refreshCosts(force: true)"))
    }
}
