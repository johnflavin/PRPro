import Foundation

/// The steps of a review outside the app's state: getting the pull request and repository ready,
/// then running Claude in a herdr tab or in the background.
enum Pipeline {
    struct Prepared: Sendable {
        var pr: PullRequest
        var workspace: Workspace
        var git: Git
    }

    /// Fetches the pull request and its discussion, finds or clones the repository, and writes the diff. `checkOut`
    /// adds the checkout; the caller owns the workspace and removes it.
    static func prepare(key: PRKey, settings: AppSettings, locator: RepoLocator,
                        log: @escaping @Sendable (LogEntry) -> Void) async throws -> Prepared {
        let credentials = try await GitHubCredentials.resolve(settings)
        guard let git = Git.make(token: credentials.token(for: key.owner)) else {
            throw RunError(message: "Couldn't find git.")
        }
        let github = GitHub(credentials: credentials)
        let (_, pr) = try await github.pullRequest(key)
        log(.info("Head is \(pr.headSha.prefix(7)), +\(pr.additions) -\(pr.deletions) in \(pr.changedFiles) file\(pr.changedFiles == 1 ? "" : "s")."))

        let roots = settings.repoRoots + [settings.cloneDir]
        let repoPath: String
        if let local = await locator.path(for: key.slug, roots: roots) {
            repoPath = local
            log(.info("Using the local clone at \(Tools.abbreviate(local))."))
        } else {
            log(.info("No local clone of \(key.slug) found; cloning it into \(settings.cloneDir)…"))
            repoPath = try await locator.clone(slug: key.slug, into: settings.cloneDir, git: git)
        }
        let workspace = try await WorkspaceBuilder.prepare(pr: pr, repoPath: repoPath, git: git) { log(.info($0)) }
        await saveDiscussion(key, to: workspace, github: github, log: log)
        return Prepared(pr: pr, workspace: workspace, git: git)
    }

    /// Checks out the pull request's branch for Claude to run in.
    static func checkOut(_ prepared: Prepared, log: @escaping @Sendable (LogEntry) -> Void) async throws -> Workspace {
        try await WorkspaceBuilder.checkOut(pr: prepared.pr, workspace: prepared.workspace, git: prepared.git) { log(.info($0)) }
    }

    /// Saves the pull request's discussion for the get_discussion tool.
    static func saveDiscussion(_ key: PRKey, to workspace: Workspace, github: GitHub,
                               log: (@Sendable (LogEntry) -> Void)? = nil) async {
        do {
            try await github.discussion(key).write(toFile: workspace.discussionPath, atomically: true, encoding: .utf8)
        } catch {
            log?(.info("Couldn't load the discussion for Claude: \(error.localizedDescription)"))
        }
    }

    static func claudePath(_ settings: AppSettings) throws -> String {
        guard let claude = Tools.locate("claude", override: settings.claudePath) else {
            throw RunError(message: "Couldn't find the claude CLI. Set its path in Settings → Local Setup.")
        }
        return claude
    }

    /// Opens a herdr tab titled with the pull request's number, with Claude starting the review in it.
    static func startInHerdr(_ review: Review, workspace: Workspace, herdr: Herdr, claude: String,
                             log: @escaping @Sendable (LogEntry) -> Void) async throws -> (tab: HerdrTab, sessionID: String) {
        let place = try await herdr.place(checkout: workspace.worktree)
        let session = UUID().uuidString.lowercased()
        let args = ReviewPlugin.claudeArguments(review: review, workspace: workspace, sessionID: session)
        let tab = try await herdr.open(name: "#\(review.pr.key.number)", in: place, folder: workspace.worktree,
                                       argv: [claude] + args, task: review.command)
        log(.info("Started Claude in a herdr tab in \(Tools.abbreviate(tab.cwd)) with \(review.command ?? "")."))
        return (tab, session)
    }

    /// Opens a herdr tab that continues a background review's Claude session, in the checkout it ran in.
    static func discussInHerdr(_ review: Review, workspace: Workspace, sessionID: String, herdr: Herdr,
                               claude: String) async throws -> HerdrTab {
        let place = try await herdr.place(checkout: workspace.worktree)
        let args = ReviewPlugin.claudeArguments(review: review, workspace: workspace, sessionID: sessionID, resume: true)
        return try await herdr.open(name: "#\(review.pr.key.number)", in: place, folder: workspace.worktree,
                                    argv: [claude] + args, task: nil)
    }
}
