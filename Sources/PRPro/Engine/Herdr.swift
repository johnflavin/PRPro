import AppKit

/// Drives herdr through its CLI: opens the tab a review runs in, starts Claude there, and follows it.
struct Herdr: Sendable {
    let path: String
    /// A named herdr session to use instead of the default one.
    var session: String?

    struct Failure: LocalizedError {
        var code: String?
        var message: String
        var errorDescription: String? { message }
    }

    struct Agent: Sendable {
        /// idle, working, blocked, done or unknown.
        var status: String
        var paneID: String
        var tabID: String
        var sessionID: String?
    }

    static func locate(_ settings: AppSettings) -> Herdr? {
        guard let path = Tools.locate("herdr", override: settings.herdrPath) else { return nil }
        return Herdr(path: path, session: ProcessInfo.processInfo.environment["PRPRO_HERDR_SESSION"])
    }

    /// Whether a herdr server is running to open tabs in.
    func isRunning() async -> Bool {
        (try? await call(["workspace", "list"])) != nil
    }

    /// The workspace for a review's tab and the directory to start in: the pull request branch's own worktree
    /// when it has one, otherwise the repository.
    func place(repoPath: String, branch: String) async throws -> (workspaceID: String, cwd: String) {
        var cwd = repoPath
        if let list = try? await call(["worktree", "list", "--cwd", repoPath]) {
            let worktrees = list["worktrees"] as? [[String: Any]] ?? []
            let source = list["source"] as? [String: Any]
            if let linked = worktrees.first(where: { $0["is_linked_worktree"] as? Bool == true && $0["branch"] as? String == branch }),
               let path = linked["path"] as? String {
                cwd = path
            } else if let checkout = source?["source_checkout_path"] as? String {
                cwd = checkout
            }
            if let opened = try? await call(["worktree", "open", "--cwd", repoPath, "--path", cwd, "--no-focus"]),
               let id = Self.workspaceID(opened) {
                return (id, cwd)
            }
        }
        let created = try await call(["workspace", "create", "--cwd", cwd,
                                      "--label", URL(fileURLWithPath: cwd).lastPathComponent, "--no-focus"])
        guard let id = Self.workspaceID(created) else { throw Failure(message: "herdr didn't say which workspace it created.") }
        return (id, cwd)
    }

    func openTab(workspaceID: String, cwd: String, label: String, env: [String: String]) async throws -> (tabID: String, paneID: String) {
        var args = ["tab", "create", "--workspace", workspaceID, "--cwd", cwd, "--label", label, "--no-focus"]
        for (key, value) in env.sorted(by: { $0.key < $1.key }) { args += ["--env", "\(key)=\(value)"] }
        let result = try await call(args)
        guard let tab = (result["tab"] as? [String: Any])?["tab_id"] as? String,
              let pane = (result["root_pane"] as? [String: Any])?["pane_id"] as? String else {
            throw Failure(message: "herdr didn't say which tab it opened.")
        }
        return (tab, pane)
    }

    /// Starts Claude in the tab's shell, waiting until it's ready for a prompt.
    func startClaude(name: String, paneID: String, arguments: [String]) async throws {
        let args = ["agent", "start", name, "--kind", "claude", "--pane", paneID, "--timeout", "90000", "--"] + arguments
        // A new tab's shell can take a moment to reach its prompt.
        for _ in 0..<20 {
            do {
                _ = try await call(args)
                return
            } catch let error as Failure where error.message.contains("not an available shell") {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        _ = try await call(args)
    }

    func prompt(_ target: String, _ text: String) async throws {
        _ = try await call(["agent", "prompt", target, text])
    }

    /// Every agent herdr knows, by pane.
    func agents() async throws -> [String: Agent] {
        let result = try await call(["agent", "list"])
        var found: [String: Agent] = [:]
        for agent in result["agents"] as? [[String: Any]] ?? [] {
            guard let pane = agent["pane_id"] as? String else { continue }
            found[pane] = Agent(status: agent["agent_status"] as? String ?? "unknown", paneID: pane,
                                tabID: agent["tab_id"] as? String ?? "",
                                sessionID: (agent["agent_session"] as? [String: Any])?["value"] as? String)
        }
        return found
    }

    /// Nil when herdr can't say.
    func tabExists(_ tabID: String) async -> Bool? {
        do {
            _ = try await call(["tab", "get", tabID])
            return true
        } catch let error as Failure where error.code == "tab_not_found" {
            return false
        } catch {
            return nil
        }
    }

    /// Shows the tab, with Claude's pane focused, and brings the Herdr app forward if it's running.
    func show(_ tab: HerdrTab) async {
        if (try? await call(["agent", "focus", tab.paneID])) == nil {
            _ = try? await call(["workspace", "focus", tab.workspaceID])
            _ = try? await call(["tab", "focus", tab.tabID])
        }
        await MainActor.run {
            _ = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.herdr.app").first?.activate()
        }
    }

    /// Closes the tab, which may already be gone.
    func closeTab(_ tabID: String) async {
        _ = try? await call(["tab", "close", tabID])
    }

    /// A name for a review's agent, unique among those running.
    static func agentName(for key: PRKey) -> String {
        "pr\(key.number)-" + UUID().uuidString.prefix(4).lowercased()
    }

    private static func workspaceID(_ result: [String: Any]) -> String? {
        (result["workspace"] as? [String: Any])?["workspace_id"] as? String
    }

    private func call(_ args: [String]) async throws -> [String: Any] {
        let result = try await Shell.run(path, (session.map { ["--session", $0] } ?? []) + args)
        func json(_ text: String) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        }
        let reply = json(result.stdout) ?? json(result.stderr)
        if let error = reply?["error"] as? [String: Any] {
            throw Failure(code: error["code"] as? String, message: error["message"] as? String ?? "herdr failed.")
        }
        guard result.status == 0, let value = reply?["result"] as? [String: Any] else {
            let detail = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmed
            throw Failure(message: detail.isEmpty ? "herdr exited with status \(result.status)." : String(detail.prefix(300)))
        }
        return value
    }
}
