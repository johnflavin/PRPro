import Foundation

struct ClaudeOptions: Sendable {
    var path: String
    var maxBudgetUSD: Double
    var timeoutMinutes: Double
}

struct RunError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// Runs a review in the background with `claude -p`, in a temporary checkout. Claude hands over the draft
/// through the submit_review tool, which writes it to the workspace.
enum ReviewRunner {
    struct Outcome: Sendable {
        var sessionID: String
        var costUSD: Double?
    }

    static func run(_ review: Review, workspace: Workspace, claude: ClaudeOptions,
                    log: @escaping @Sendable (LogEntry) -> Void) async throws -> Outcome {
        let session = UUID().uuidString.lowercased()
        var args = [
            "-p", review.command ?? "",
            "--output-format", "stream-json", "--verbose",
            // Ignore the repository's settings and MCP servers; allow only reading, and the commands the review needs.
            "--restricted", "--strict-mcp-config",
            "--tools", "Read,Grep,Glob,Bash,Skill,Agent,ToolSearch",
            "--permission-mode", "dontAsk",
        ]
        args += ReviewPlugin.claudeArguments(review: review, sessionID: session,
                                             alsoAllowed: ["Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)"])
        if claude.maxBudgetUSD > 0 { args += ["--max-budget-usd", String(format: "%.2f", claude.maxBudgetUSD)] }
        try? FileManager.default.removeItem(atPath: workspace.claudeDraftPath)

        final class State: @unchecked Sendable {
            var result: [String: Any]?
        }
        let state = State()
        let process = try await Shell.stream(claude.path, args, cwd: workspace.worktree,
                                             timeout: claude.timeoutMinutes > 0 ? claude.timeoutMinutes * 60 : nil,
                                             env: [ReviewPlugin.draftPathVariable: workspace.claudeDraftPath]) { line in
            guard let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            switch event["type"] as? String {
            case "system" where event["subtype"] as? String == "init":
                log(.info("Claude started (\(event["model"] as? String ?? "default model"))."))
            case "assistant":
                let message = event["message"] as? [String: Any]
                for block in message?["content"] as? [[String: Any]] ?? [] {
                    switch block["type"] as? String {
                    case "tool_use":
                        let name = block["name"] as? String ?? "?"
                        if name == "ToolSearch" { continue }
                        log(.tool(describe(tool: name, input: block["input"] as? [String: Any] ?? [:], workspace: workspace)))
                    case "text":
                        let text = (block["text"] as? String ?? "").trimmed
                        if !text.isEmpty { log(.text(String(text.prefix(600)))) }
                    default:
                        break
                    }
                }
            case "result":
                state.result = event
            default:
                break
            }
        }

        try Task.checkCancellation()
        if process.timedOut {
            throw RunError(message: "It reached the \(Int(claude.timeoutMinutes))-minute limit.")
        }
        guard let result = state.result else {
            let detail = process.stderr.trimmed
            throw RunError(message: "Claude exited (status \(process.status)) without finishing. \(detail.suffix(800))")
        }
        if let denials = result["permission_denials"] as? [Any], !denials.isEmpty {
            log(.info("\(denials.count) tool call\(denials.count == 1 ? " was" : "s were") refused, as background reviews only read."))
        }
        if result["subtype"] as? String == "error_max_budget_usd" {
            throw RunError(message: "It reached the $\(String(format: "%.2f", claude.maxBudgetUSD)) limit.")
        }
        guard FileManager.default.fileExists(atPath: workspace.claudeDraftPath) else {
            let text = (result["result"] as? String ?? "").prefix(600)
            throw RunError(message: "Claude finished without giving PRPro a draft. \(text)")
        }
        return Outcome(sessionID: result["session_id"] as? String ?? session, costUSD: result["total_cost_usd"] as? Double)
    }

    private static func describe(tool: String, input: [String: Any], workspace: Workspace) -> String {
        func relative(_ value: Any?) -> String {
            guard var path = value as? String else { return "" }
            if path.hasPrefix(workspace.worktree + "/") { path.removeFirst(workspace.worktree.count + 1) }
            return path
        }
        switch tool {
        case "Read":
            return "Read \(relative(input["file_path"]))"
        case "Grep":
            let scope = input["path"] == nil ? "" : " in \(relative(input["path"]))"
            return "Search for “\(input["pattern"] as? String ?? "")”\(scope)"
        case "Glob":
            return "Find files matching \(input["pattern"] as? String ?? "")"
        case "Bash":
            return "Run \(input["command"] as? String ?? "a command")"
        case "Skill":
            return "Run \(input["skill"] as? String ?? "a skill") \(input["args"] as? String ?? "")"
        case "Agent", "Task":
            return "Start a subagent: \(input["description"] as? String ?? "")"
        case ReviewPlugin.submitTool:
            return "Give PRPro the draft"
        default:
            return tool
        }
    }
}
