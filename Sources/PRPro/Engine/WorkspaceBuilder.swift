import Foundation

/// Creates and removes reviews' working files, and the checkouts of pull requests' branches that Claude runs in.
enum WorkspaceBuilder {
    /// Writes the pull request's diff, fetching its commits if the clone lacks them. `checkOut` adds the checkout.
    static func prepare(pr: PullRequest, repoPath: String, git: Git,
                        log: @escaping @Sendable (String) -> Void) async throws -> Workspace {
        let key = pr.key
        let name = "\(key.owner)-\(key.repo)-\(key.number)-\(pr.headSha.prefix(7))-\(UUID().uuidString.prefix(4).lowercased())"
        var workspace = Workspace(repoPath: repoPath, runDir: Paths.runs + "/" + name)

        var missing: [String] = []
        for sha in [pr.headSha, pr.baseSha] where !missing.contains(sha) {
            if !(await git.succeeds(["cat-file", "-e", "\(sha)^{commit}"], in: repoPath)) { missing.append(sha) }
        }
        if !missing.isEmpty {
            log("Fetching \(missing.count) commit\(missing.count == 1 ? "" : "s") from GitHub…")
            try await git.run(["fetch", "--no-tags", "--no-write-fetch-head", "--quiet",
                               "https://github.com/\(key.slug).git"] + missing, in: repoPath)
        }

        try FileManager.default.createDirectory(atPath: workspace.runDir, withIntermediateDirectories: true)
        do {
            workspace.mergeBase = try await git.run(["merge-base", pr.baseSha, pr.headSha], in: repoPath)
            try record(workspace)
            let diff = try await git.output(["diff", "--no-color", "--no-ext-diff", "--no-textconv", "-M", workspace.mergeBase,
                                             pr.headSha], in: repoPath)
            try diff.write(toFile: workspace.rawDiffPath, atomically: true, encoding: .utf8)
            return workspace
        } catch {
            try? FileManager.default.removeItem(atPath: workspace.runDir)
            throw error
        }
    }

    /// Checks out the pull request's branch: where it's already checked out, or else in a new worktree in the
    /// repository's .worktrees folder.
    static func checkOut(pr: PullRequest, workspace: Workspace, git: Git,
                         log: @escaping @Sendable (String) -> Void) async throws -> Workspace {
        var workspace = workspace
        let repo = workspace.repoPath
        let branch = branchName(for: pr)
        _ = await git.succeeds(["worktree", "prune"], in: repo)
        if let existing = await worktree(of: repo, branch: branch, git: git) {
            workspace.checkout = existing
            try record(workspace)
            let head = try? await git.run(["rev-parse", "HEAD"], in: existing)
            log("Using \(branch), checked out at \(Tools.abbreviate(existing))"
                + (head == pr.headSha ? "." : ", which isn't at the pull request's head, \(pr.headSha.prefix(7))."))
            return workspace
        }

        let folder = folderName(for: pr)
        await ignoreWorktrees(repo: repo, folder: folder, git: git)
        let path = freePath(repo + "/.worktrees/" + folder, number: pr.key.number)
        workspace.checkout = path
        workspace.madeWorktree = true
        do {
            if let tip = try? await git.run(["rev-parse", "--verify", "--quiet", "refs/heads/" + branch], in: repo), !tip.isEmpty {
                // A branch of that name already: move it up to the pull request's head if that only moves it forward.
                if await git.succeeds(["merge-base", "--is-ancestor", tip, pr.headSha], in: repo) {
                    try await git.run(["update-ref", "refs/heads/" + branch, pr.headSha, tip], in: repo)
                    try await git.run(["worktree", "add", "--quiet", path, branch], in: repo)
                    log("Checked out \(branch) at \(Tools.abbreviate(path)).")
                } else {
                    try await git.run(["worktree", "add", "--quiet", "--detach", path, pr.headSha], in: repo)
                    log("Your branch \(branch) has commits the pull request doesn't, so \(Tools.abbreviate(path)) has the "
                        + "pull request's head checked out without a branch.")
                }
            } else {
                try await git.run(["worktree", "add", "--quiet", "-b", branch, path, pr.headSha], in: repo)
                workspace.madeBranch = branch
                workspace.madeBranchAt = pr.headSha
                // Track the pull request's branch, as gh pr checkout does.
                if let head = pr.headRepo {
                    let remote = await remoteName(for: head, repo: repo, git: git) ?? "https://github.com/\(head).git"
                    _ = await git.succeeds(["config", "branch.\(branch).remote", remote], in: repo)
                    _ = await git.succeeds(["config", "branch.\(branch).merge", "refs/heads/" + pr.headRef], in: repo)
                }
                log("Checked out \(branch) at \(Tools.abbreviate(path)).")
            }
            try record(workspace)
            return workspace
        } catch {
            await removeCheckout(workspace, git: git)
            throw error
        }
    }

    /// Removes the workspace's files, and the worktree and branch PRPro made for it unless that would lose something:
    /// a worktree with changes, or a branch with commits since, stays.
    static func remove(_ workspace: Workspace) async {
        if let git = Git.make() { await removeCheckout(workspace, git: git) }
        try? FileManager.default.removeItem(atPath: workspace.runDir)
    }

    private static func removeCheckout(_ workspace: Workspace, git: Git) async {
        let fm = FileManager.default
        let repo = workspace.repoPath
        if workspace.checkout == nil, workspace.hasWorktree == true {
            // A temporary checkout made by an earlier version.
            if fm.fileExists(atPath: workspace.worktree) {
                _ = await git.succeeds(["worktree", "remove", "--force", workspace.worktree], in: repo)
            }
        } else if workspace.madeWorktree == true, let path = workspace.checkout {
            if fm.fileExists(atPath: path) {
                _ = await git.succeeds(["worktree", "remove", path], in: repo)
            } else {
                _ = await git.succeeds(["worktree", "prune"], in: repo)
            }
        }
        if let branch = workspace.madeBranch, let made = workspace.madeBranchAt,
           (try? await git.run(["rev-parse", "--verify", "--quiet", "refs/heads/" + branch], in: repo)) == made {
            // Refused while the branch is still checked out.
            _ = await git.succeeds(["branch", "-D", branch], in: repo)
        }
    }

    /// Removes run directories left behind by reviews that are no longer kept, and their checkouts unless a kept review
    /// uses them.
    static func cleanOrphans(keeping keep: Set<String>, checkouts: Set<String>) async {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: Paths.runs) else { return }
        for name in names {
            let dir = Paths.runs + "/" + name
            if keep.contains(dir) { continue }
            if let data = FileManager.default.contents(atPath: dir + "/run.json"),
               var workspace = try? JSONDecoder().decode(Workspace.self, from: data) {
                if checkouts.contains(workspace.worktree) {
                    workspace.madeWorktree = nil
                    workspace.madeBranch = nil
                }
                await remove(workspace)
            } else {
                try? FileManager.default.removeItem(atPath: dir)
            }
        }
    }

    /// Where the branch is checked out, if it is.
    static func worktree(of repoPath: String, branch: String, git: Git) async -> String? {
        guard let list = try? await git.output(["worktree", "list", "--porcelain"], in: repoPath) else { return nil }
        let entries = list.components(separatedBy: "\n\n").map { $0.split(separator: "\n").map(String.init) }
        let entry = entries.first { $0.contains("branch refs/heads/\(branch)") && !$0.contains { $0.hasPrefix("prunable") } }
        return entry?.first { $0.hasPrefix("worktree ") }.map { String($0.dropFirst("worktree ".count)) }
    }

    /// The pull request's branch name, after its owner for a pull request from a fork.
    static func branchName(for pr: PullRequest) -> String {
        guard let head = pr.headRepo else { return "pr-\(pr.key.number)" }
        if head.caseInsensitiveCompare(pr.key.slug) == .orderedSame { return pr.headRef }
        return "\(AppSettings.owner(of: head))/\(pr.headRef)"
    }

    /// The last part of the branch's name, as in `.worktrees/name` for `feature/name`.
    private static func folderName(for pr: PullRequest) -> String {
        let last = pr.headRef.split(separator: "/").last.map(String.init) ?? "pr-\(pr.key.number)"
        guard let head = pr.headRepo, head.caseInsensitiveCompare(pr.key.slug) != .orderedSame else { return last }
        return "\(AppSettings.owner(of: head))-\(last)"
    }

    private static func freePath(_ base: String, number: Int) -> String {
        let fm = FileManager.default
        for candidate in [base, "\(base)-\(number)"] where !fm.fileExists(atPath: candidate) { return candidate }
        return "\(base)-\(number)-\(UUID().uuidString.prefix(4).lowercased())"
    }

    /// Adds .worktrees to the clone's own exclude file if the repository doesn't ignore it, so the worktrees don't show
    /// as untracked files.
    private static func ignoreWorktrees(repo: String, folder: String, git: Git) async {
        if await git.succeeds(["check-ignore", "-q", ".worktrees/" + folder], in: repo) { return }
        guard let common = try? await git.run(["rev-parse", "--git-common-dir"], in: repo) else { return }
        let gitDir = URL(fileURLWithPath: common, relativeTo: URL(fileURLWithPath: repo + "/")).standardizedFileURL.path
        let exclude = gitDir + "/info/exclude"
        try? FileManager.default.createDirectory(atPath: gitDir + "/info", withIntermediateDirectories: true)
        let existing = (try? String(contentsOfFile: exclude, encoding: .utf8)) ?? ""
        let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
        try? (existing + separator + "/.worktrees/\n").write(toFile: exclude, atomically: true, encoding: .utf8)
    }

    /// The clone's remote for a GitHub repository.
    private static func remoteName(for slug: String, repo: String, git: Git) async -> String? {
        guard let config = try? await git.output(["config", "--get-regexp", "^remote\\..*\\.url$"], in: repo) else { return nil }
        for line in config.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, RepoLocator.githubSlug(parts[1]) == slug.lowercased() else { continue }
            return String(parts[0].dropFirst("remote.".count).dropLast(".url".count))
        }
        return nil
    }

    private static func record(_ workspace: Workspace) throws {
        try JSONEncoder().encode(workspace).write(to: URL(fileURLWithPath: workspace.runDir + "/run.json"))
    }
}
