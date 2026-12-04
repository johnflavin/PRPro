import Foundation

/// The Claude Code plugin PRPro reviews with: a `/prpro:review` skill that runs code-review and hands
/// its findings to PRPro through the submit_review tool, which PRPro itself serves over MCP.
enum ReviewPlugin {
    static let dir = Paths.appSupport + "/claude-plugin"
    static let skillPath = dir + "/skills/review/SKILL.md"
    static let submitTool = "mcp__prpro__submit_review"
    /// Where the submit_review tool writes the draft.
    static let draftPathVariable = "PRPRO_DRAFT"

    /// The part of the skill PRPro needs. The user's instructions follow it.
    static let requiredSkill = """
        ---
        description: Review a pull request with code-review and give PRPro the draft.
        argument-hint: <level> <pull request number> [focus]
        ---
        Run the code-review skill through the Skill tool, passing it exactly these arguments: $ARGUMENTS

        Don't review the pull request yourself: PRPro wants code-review's findings. When code-review returns, call submit_review once:

        - comments: one per finding, at the finding's file and line, with its severity. Write each body to the pull request's author: what's wrong and what it breaks, taken from the finding.
        - summary: a few sentences on the change and what the review found. If code-review found nothing, say so and send no comments.
        - event: REQUEST_CHANGES if any finding is important, otherwise COMMENT.

        If you're asked to change the draft later, call submit_review again with the whole revised draft.
        """

    /// The prompt that starts a review.
    static func command(level: String, number: Int, focus: String) -> String {
        let focus = focus.split(whereSeparator: \.isNewline).joined(separator: " ").trimmed
        return "/prpro:review \(level) \(number)" + (focus.isEmpty ? "" : " " + focus)
    }

    static func skill(instructions: String) -> String {
        let instructions = instructions.trimmed
        return requiredSkill + (instructions.isEmpty ? "" : "\n\n" + instructions) + "\n"
    }

    /// Writes the plugin, with the user's instructions in its skill.
    static func install(instructions: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir + "/.claude-plugin", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: dir + "/skills/review", withIntermediateDirectories: true)
        let manifest: [String: Any] = ["name": "prpro", "description": "Reviews pull requests for PRPro."]
        try write(JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]),
                  to: dir + "/.claude-plugin/plugin.json")
        try write(Data(skill(instructions: instructions).utf8), to: skillPath)
    }

    /// Arguments for claude that every review gets, with submit_review writing to `draftPath`.
    /// With `resume`, continues that session instead of starting one with `sessionID`.
    static func claudeArguments(review: Review, draftPath: String, sessionID: String, resume: Bool = false,
                                alsoAllowed: [String] = []) -> [String] {
        let server: [String: Any] = ["command": Bundle.main.executablePath ?? CommandLine.arguments[0],
                                     "args": [DraftServer.flag], "env": [draftPathVariable: draftPath]]
        let mcp = (try? JSONSerialization.data(withJSONObject: ["mcpServers": ["prpro": server]],
                                               options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        var args = [
            "--plugin-dir", dir,
            "--mcp-config", String(decoding: mcp, as: UTF8.self),
            "--allowedTools", ([submitTool, "Bash(gh pr diff:*)", "Bash(gh pr view:*)"] + alsoAllowed).joined(separator: ","),
        ]
        args += resume ? ["--resume", sessionID] : ["--session-id", sessionID, "--name", "Review \(review.pr.key.id)"]
        if !review.model.isEmpty { args += ["--model", review.model] }
        return args
    }

    private static func write(_ data: Data, to path: String) throws {
        if FileManager.default.contents(atPath: path) == data { return }
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
