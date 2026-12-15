import Foundation

/// The Claude Code plugin PRPro reviews with: a `/prpro:review` skill that reviews the pull request and hands the draft
/// to PRPro through the submit_review tool, which PRPro itself serves over MCP.
enum ReviewPlugin {
    static let dir = Paths.appSupport + "/claude-plugin"
    static let skillPath = dir + "/skills/review/SKILL.md"
    static let submitTool = "mcp__prpro__submit_review"
    static let discussionTool = "mcp__prpro__get_discussion"
    /// Where the submit_review tool writes the draft.
    static let draftPathVariable = "PRPRO_DRAFT"
    /// Where get_discussion reads the discussion.
    static let discussionPathVariable = "PRPRO_DISCUSSION"

    /// The part of the skill PRPro needs: its arguments and how to hand back the draft. The user's instructions follow.
    static let requiredSkill = """
        ---
        description: Review a pull request and give PRPro the draft.
        argument-hint: <level> <pull request number> [focus]
        ---
        Arguments: $ARGUMENTS (the review level, the pull request number, and an optional focus)

        To read the pull request's description, reviews, comments and review threads, use the get_discussion tool.

        Give PRPro the draft by calling submit_review once, with the whole draft: a summary, the review event, and a comment for each finding at its file and line, with its severity. The user edits and posts the draft from PRPro, so don't post to GitHub yourself. If you're asked to change the draft later, call submit_review again with the whole revised draft.

        PRPro labels each comment with its severity, so don't write the severity into the comment's body. If you have a fix to suggest, put it in the comment's suggestion, not its body. You won't always have one, and that's fine.
        """

    /// The instructions a review gets until the user changes them.
    static let defaultInstructions = """
        Run the code-review skill through the Skill tool, passing it exactly this skill's arguments.

        Don't review the pull request yourself: PRPro wants code-review's findings. When code-review returns, give PRPro the draft:

        - comments: one per finding. Write each body to the pull request's author: what's wrong and what it breaks, taken from the finding.
        - summary: a few sentences on the change and what the review found. If code-review found nothing, say so and send no comments.
        - event: REQUEST_CHANGES if any finding is important, otherwise COMMENT.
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

    /// Arguments for claude that every review gets, with PRPro's tools using the workspace's files. With `resume`,
    /// continues that session instead of starting one with `sessionID`.
    ///
    /// Claude runs in a checkout of the pull request, so only the user's own settings and PRPro's MCP server load: the
    /// pull request's could add hooks or servers. `restricted` sessions load no settings and run nothing but reads.
    static func claudeArguments(review: Review, workspace: Workspace, sessionID: String, resume: Bool = false,
                                restricted: Bool = false) -> [String] {
        let env = [draftPathVariable: workspace.claudeDraftPath, discussionPathVariable: workspace.discussionPath]
        let server: [String: Any] = ["command": Bundle.main.executablePath ?? CommandLine.arguments[0],
                                     "args": [DraftServer.flag], "env": env]
        let mcp = (try? JSONSerialization.data(withJSONObject: ["mcpServers": ["prpro": server]],
                                               options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        let allowed = [submitTool, discussionTool, "Bash(gh pr diff:*)", "Bash(gh pr view:*)",
                       "Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)"]
        var args = restricted ? ["--restricted"] : ["--setting-sources", "user"]
        args += [
            "--plugin-dir", dir,
            "--mcp-config", String(decoding: mcp, as: UTF8.self), "--strict-mcp-config",
            "--allowedTools", allowed.joined(separator: ","),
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
