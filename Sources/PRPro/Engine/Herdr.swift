import AppKit

/// Drives the herdr app through its CLI, herdr-app: opens the tab a review runs in, with Claude, and follows it.
struct Herdr: Sendable {
    static let bundleID = "dev.herdr.app"
    let path: String
    /// herdr-core's CLI, hc.
    var core: String?

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// Where a tab goes: the space already at the checkout, if there is one, and the checkout.
    struct Place: Sendable {
        var spaceID: String?
        var cwd: String
    }

    struct Terminal: Sendable {
        /// What Claude reports: working, blocked, idle or done. Nil before it starts and after it exits.
        var status: String?
        var tabID: String
    }

    /// herdr-app on the PATH, or the one inside the app.
    static var defaultPath: String? {
        if let path = Tools.locate("herdr-app") { return path }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let path = app.appendingPathComponent("Contents/MacOS/Herdr").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    static func locate(_ settings: AppSettings) -> Herdr? {
        let path = settings.herdrPath.isEmpty ? defaultPath : Tools.locate("herdr-app", override: settings.herdrPath)
        return path.map { Herdr(path: $0, core: Tools.locate("hc")) }
    }

    /// Whether the app is open to make tabs in.
    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// The pull request branch's own worktree when it has one, otherwise the repository, and the space in that
    /// checkout: the one herdr names after it, because its first terminal is there now.
    func place(repoPath: String, branch: String) async throws -> Place {
        let cwd = await Self.worktree(of: repoPath, branch: branch) ?? repoPath
        let checkout = Self.checkout(containing: cwd)
        for space in try await run(["ls"])["spaces"] as? [[String: Any]] ?? [] where space["machine"] as? String == nil {
            let tabs = space["tabs"] as? [[String: Any]] ?? []
            let first = tabs.lazy.compactMap { ($0["terminals"] as? [[String: Any]])?.first?["terminal"] as? String }.first
            var folder = space["folder"] as? String
            if let first, let now = await liveFolder(of: first) { folder = now }
            if let folder, Self.checkout(containing: folder) == checkout {
                return Place(spaceID: space["id"] as? String, cwd: cwd)
            }
        }
        return Place(spaceID: nil, cwd: cwd)
    }

    /// Where the terminal's program is now. herdr's own folder for a space is where its first terminal started.
    private func liveFolder(of terminal: String) async -> String? {
        guard let core, let result = try? await Shell.run(core, ["get", terminal, "--json"]),
              let info = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8))) as? [String: Any] else {
            return nil
        }
        return (info["foreground"] as? [String: Any])?["cwd"] as? String
    }

    /// Opens a tab titled `name` running `argv` in `folder`, in the place's space or a new one, without showing it.
    /// The program gets `task` as its first message.
    func open(name: String, in place: Place, folder: String, argv: [String], task: String?) async throws -> HerdrTab {
        var args: [String: Any] = ["folder": folder, "argv": argv, "focus": false]
        if let task { args["task"] = task }
        let made: [String: Any]
        if let space = place.spaceID {
            args["space"] = space
            args["name"] = name
            made = try await call("tab.new", args)
        } else {
            args["name"] = URL(fileURLWithPath: place.cwd).lastPathComponent
            args["tab"] = name
            made = try await call("space.new", args)
        }
        guard let space = made["space"] as? String ?? place.spaceID, let tab = made["tab"] as? String,
              let terminal = made["terminal"] as? String else {
            throw Failure(message: "herdr didn't say which tab it made.")
        }
        return HerdrTab(spaceID: space, tabID: tab, terminal: terminal, cwd: folder)
    }

    /// Every terminal in herdr's tabs, by address.
    func terminals() async throws -> [String: Terminal] {
        var found: [String: Terminal] = [:]
        for space in try await run(["ls"])["spaces"] as? [[String: Any]] ?? [] {
            for tab in space["tabs"] as? [[String: Any]] ?? [] {
                for terminal in tab["terminals"] as? [[String: Any]] ?? [] {
                    guard let address = terminal["terminal"] as? String else { continue }
                    found[address] = Terminal(status: terminal["status"] as? String, tabID: tab["id"] as? String ?? "")
                }
            }
        }
        return found
    }

    /// Shows the tab, with Claude focused, and brings the app forward.
    func show(_ tab: HerdrTab) async {
        if (try? await call("agent.focus", ["terminal": tab.terminal])) == nil {
            _ = try? await call("space.select", ["id": tab.spaceID])
            _ = try? await call("tab.select", ["id": tab.tabID])
        }
        await MainActor.run {
            _ = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?.activate()
        }
    }

    /// Closes the tab, which may already be gone.
    func close(_ tab: HerdrTab) async {
        _ = try? await call("tab.close", ["id": tab.tabID, "confirmed": true])
    }

    private static func worktree(of repoPath: String, branch: String) async -> String? {
        guard let git = Git.make(), let list = try? await git.output(["worktree", "list", "--porcelain"], in: repoPath) else {
            return nil
        }
        let entries = list.components(separatedBy: "\n\n").map { $0.split(separator: "\n").map(String.init) }
        let entry = entries.first { $0.contains("branch refs/heads/\(branch)") }
        return entry?.first { $0.hasPrefix("worktree ") }.map { String($0.dropFirst("worktree ".count)) }
    }

    /// The nearest folder at or above `path` with a .git in it.
    private static func checkout(containing path: String) -> String {
        var url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        while url.path != "/" {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url.path }
            url.deleteLastPathComponent()
        }
        return path
    }

    private func call(_ command: String, _ args: [String: Any]) async throws -> [String: Any] {
        let json = try JSONSerialization.data(withJSONObject: args)
        return try await run(["do", command, String(decoding: json, as: UTF8.self)])
    }

    private func run(_ args: [String]) async throws -> [String: Any] {
        let result = try await Shell.run(path, args)
        let reply = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8))) as? [String: Any]
        if let error = reply?["error"] as? String { throw Failure(message: "herdr: \(error)") }
        guard result.status == 0, let reply else {
            let detail = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmed
            throw Failure(message: detail.isEmpty ? "herdr-app exited with status \(result.status)." : String(detail.prefix(300)))
        }
        return reply
    }
}
