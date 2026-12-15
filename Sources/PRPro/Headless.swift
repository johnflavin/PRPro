import Foundation

/// Command-line entry points for scripting and testing without the UI. Nothing here posts to GitHub.
enum Headless {
    static let commands: Set<String> = ["--list", "--scan", "--review", "--help"]

    static func run(_ args: [String]) async -> Int32 {
        let settings = AppSettings.load()

        func value(after flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }

        do {
            switch args[0] {
            case "--list":
                let github = GitHub(credentials: try await GitHubCredentials.resolve(settings))
                let result = try await github.search(follow: settings.followedScopes, days: settings.watchDays)
                print("Open pull requests for @\(result.viewer):")
                for (id, found) in result.found.sorted(by: { $0.key < $1.key }) {
                    let reasons = found.reasons.map(\.rawValue).sorted().joined(separator: ",")
                    print("  \(id)\t\(reasons)\t\(found.fetched.pr.title)")
                }
                for warning in result.warnings { FileHandle.standardError.write(Data("warning: \(warning)\n".utf8)) }

            case "--scan":
                let found = await RepoLocator().scan(roots: settings.repoRoots + [settings.cloneDir])
                for (slug, path) in found.sorted(by: { $0.key < $1.key }) { print("\(slug)\t\(Tools.abbreviate(path))") }

            case "--review":
                guard args.count >= 2, let key = PRKey(args[1]) else { printUsage(); return 2 }
                let policy = settings.policy(for: key.slug)
                var options = policy.options(automatic: false)
                if let model = value(after: "--model") { options.model = model }
                if let level = value(after: "--level") { options.effort = level }
                if let budget = value(after: "--budget").flatMap(Double.init) { options.budget = Limit(on: budget > 0, value: budget) }
                if let focus = value(after: "--focus") { options.focus = focus }
                try ReviewPlugin.install(instructions: settings.reviewInstructionsText)
                let log: @Sendable (LogEntry) -> Void = { entry in
                    FileHandle.standardError.write(Data("[\(entry.kind.rawValue)] \(entry.text)\n".utf8))
                }

                let prepared = try await Pipeline.prepare(key: key, settings: settings, locator: RepoLocator(), log: log)
                let workspace: Workspace
                do {
                    workspace = try await Pipeline.checkOut(prepared, log: log)
                } catch {
                    await WorkspaceBuilder.remove(prepared.workspace)
                    throw error
                }
                var review = Review(pr: prepared.pr, options: options,
                                    command: ReviewPlugin.command(level: options.effort, number: key.number, focus: options.focus),
                                    place: .background)
                review.workspace = workspace
                let outcome = try await ReviewRunner.run(
                    review, workspace: workspace,
                    claude: ClaudeOptions(path: try Pipeline.claudePath(settings), maxBudgetUSD: options.budget.effective,
                                          timeoutMinutes: options.timeLimit.effective),
                    log: log)
                review.sessionID = outcome.sessionID
                review.costUSD = outcome.costUSD
                let data = try Data(contentsOf: URL(fileURLWithPath: workspace.claudeDraftPath))
                review.take(try JSONDecoder().decode(ClaudeDraft.self, from: data), index: DiffIndex(path: workspace.rawDiffPath))

                print("== Summary (\(review.event.label)) ==\n\(review.summary)\n")
                for comment in review.comments {
                    print("== [\(comment.severity.label)] \(comment.location)\(comment.inDiff ? "" : "  (not in diff)") ==\n\(comment.claudeText)\n")
                }
                let payload = Poster.payload(for: review, event: review.event, footer: policy[\.footer])
                let json = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
                print("== Payload that would be posted (not posted) ==\n\(String(decoding: json, as: UTF8.self))")
                if let cost = review.costUSD { print("\nAPI-equivalent cost: $\(String(format: "%.2f", cost))") }

                if args.contains("--save") {
                    review.status = .drafted
                    review.finishedAt = Date()
                    review.workspace = nil
                    Store.save([review] + Store.load("reviews.json", default: [Review]()), "reviews.json")
                    print("Saved as a draft in PRPro.")
                }
                if args.contains("--keep") {
                    print("Checkout kept. Continue with: cd '\(workspace.worktree)' && claude --resume \(outcome.sessionID)")
                } else {
                    await WorkspaceBuilder.remove(workspace)
                }

            default:
                printUsage()
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func printUsage() {
        print("""
            Usage:
              PRPro --list                     List the open PRs PRPro would track
              PRPro --scan                     List local clones found in the configured folders
              PRPro --review <owner/repo#N|URL> [--level low|medium|high|xhigh|max] [--focus TEXT]
                                  [--model M] [--budget USD] [--keep] [--save]
                                                    Review a PR in the background and print the draft. Never posts.
                                                    --keep leaves the checkout for `claude --resume`.
                                                    --save adds the draft to the app (quit the app first).

            Set PRPRO_TOKEN to use that GitHub token instead of the one configured in Settings.
            """)
    }
}
