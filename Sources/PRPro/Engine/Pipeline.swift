import Foundation

/// The steps of a review outside the app's state: getting the pull request and repository ready,
/// then running Claude in a herdr tab or in the background.
enum Pipeline {
    struct Prepared: Sendable {
        var pr: PullRequest
        var workspace: Workspace
    }

    /// Fetches the pull request, finds or clones the repository, and writes the diff. Background reviews also get a
    /// temporary checkout of the head; the caller owns the workspace and removes it.
    static func prepare(key: PRKey, settings: AppSettings, locator: RepoLocator, worktree: Bool,
                        log: @escaping @Sendable (LogEntry) -> Void) async throws -> Prepared {
        let credentials = try await GitHubCredentials.resolve(settings)
        guard let git = Git.make(token: credentials.token(for: key.owner)) else {
            throw RunError(message: "Couldn't find git.")
        }
        let (_, pr) = try await GitHub(credentials: credentials).pullRequest(key)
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
        let workspace = try await WorkspaceBuilder.prepare(pr: pr, repoPath: repoPath, git: git, worktree: worktree) {
            log(.info($0))
        }
        return Prepared(pr: pr, workspace: workspace)
    }

    static func claudePath(_ settings: AppSettings) throws -> String {
        guard let claude = Tools.locate("claude", override: settings.claudePath) else {
            throw RunError(message: "Couldn't find the claude CLI. Set its path in Settings → Local Setup.")
        }
        return claude
    }

    /// Opens a tab titled with the pull request's number, starts Claude there and gives it the review command.
    /// When Claude starts up asking something, such as whether to trust the folder, the command isn't sent yet.
    static func startInHerdr(_ review: Review, workspace: Workspace, herdr: Herdr,
                             log: @escaping @Sendable (LogEntry) -> Void) async throws -> (tab: HerdrTab, sessionID: String, prompted: Bool) {
        let place = try await herdr.place(repoPath: workspace.repoPath, branch: review.pr.headRef)
        let opened = try await herdr.openTab(workspaceID: place.workspaceID, cwd: place.cwd, label: "#\(review.pr.key.number)",
                                             env: [ReviewPlugin.draftPathVariable: workspace.claudeDraftPath])
        let tab = HerdrTab(workspaceID: place.workspaceID, tabID: opened.tabID, paneID: opened.paneID, cwd: place.cwd)
        log(.info("Opened a herdr tab in \(Tools.abbreviate(place.cwd))."))
        let session = UUID().uuidString.lowercased()
        do {
            try await herdr.startClaude(name: Herdr.agentName(for: review.pr.key), paneID: tab.paneID,
                                        arguments: ReviewPlugin.claudeArguments(review: review, sessionID: session))
        } catch let error as Herdr.Failure where error.code == "agent_not_ready" {
            log(.info("Claude is waiting for an answer in herdr before it can start the review."))
            return (tab, session, false)
        } catch {
            await herdr.closeTab(tab.tabID)
            throw error
        }
        do {
            try await herdr.prompt(tab.paneID, review.command ?? "")
        } catch {
            await herdr.closeTab(tab.tabID)
            throw error
        }
        log(.info("Started Claude with \(review.command ?? "")."))
        return (tab, session, true)
    }

    /// Opens a tab that continues a background review's Claude session, in the checkout it ran in. The tab stays open
    /// when Claude starts up asking something, such as whether to trust the folder.
    static func discussInHerdr(_ review: Review, workspace: Workspace, sessionID: String, herdr: Herdr) async throws -> HerdrTab {
        let place = try await herdr.place(repoPath: workspace.repoPath, branch: review.pr.headRef)
        let opened = try await herdr.openTab(workspaceID: place.workspaceID, cwd: workspace.worktree, label: "#\(review.pr.key.number)",
                                             env: [ReviewPlugin.draftPathVariable: workspace.claudeDraftPath])
        let tab = HerdrTab(workspaceID: place.workspaceID, tabID: opened.tabID, paneID: opened.paneID, cwd: workspace.worktree)
        do {
            try await herdr.startClaude(name: Herdr.agentName(for: review.pr.key), paneID: tab.paneID,
                                        arguments: ReviewPlugin.claudeArguments(review: review, sessionID: sessionID, resume: true))
        } catch let error as Herdr.Failure where error.code == "agent_not_ready" {
            return tab
        } catch {
            await herdr.closeTab(tab.tabID)
            throw error
        }
        return tab
    }
}
