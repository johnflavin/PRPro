import Foundation

extension GitHub {
    /// The pull request's description, reviews, comments and review threads, for Claude to read.
    func discussion(_ key: PRKey) async throws -> String {
        guard let token = credentials.token(for: key.owner) ?? credentials.allTokens.first else {
            throw GitHubError(message: "No GitHub token is set up.")
        }
        let (data, errors) = try await graphQL(Self.discussionQuery,
                                               variables: ["owner": key.owner, "repo": key.repo, "number": key.number],
                                               token: token, as: DiscussionQuery.self)
        guard let pr = data?.repository?.pullRequest else {
            throw GitHubError(message: errors.first ?? "Couldn't find \(key.id).")
        }
        return pr.text(key: key, at: Date())
    }

    private static let discussionQuery = """
        query($owner: String!, $repo: String!, $number: Int!) {
          repository(owner: $owner, name: $repo) { pullRequest(number: $number) {
            author { login } body
            reviews(last: 100) { totalCount nodes { author { login } state submittedAt body } }
            comments(last: 100) { totalCount nodes { author { login } createdAt body } }
            reviewThreads(first: 100) { totalCount nodes {
              path line startLine originalLine isResolved isOutdated
              comments(first: 50) { nodes { author { login } createdAt body } }
            } }
          } }
        }
        """
}

private struct DiscussionQuery: Decodable {
    struct Repository: Decodable { let pullRequest: PR? }
    let repository: Repository?

    struct Author: Decodable { let login: String }

    struct Page<T: Decodable>: Decodable {
        let totalCount: Int?
        let nodes: [T?]?
        var items: [T] { nodes?.compactMap { $0 } ?? [] }
    }

    struct Review: Decodable {
        let author: Author?
        let state: String
        let submittedAt: Date?
        let body: String?
    }

    struct Comment: Decodable {
        let author: Author?
        let createdAt: Date?
        let body: String?
    }

    struct Thread: Decodable {
        let path: String
        let line: Int?
        let startLine: Int?
        let originalLine: Int?
        let isResolved: Bool
        let isOutdated: Bool
        let comments: Page<Comment>?
    }

    struct PR: Decodable {
        let author: Author?
        let body: String?
        let reviews: Page<Review>?
        let comments: Page<Comment>?
        let reviewThreads: Page<Thread>?

        /// Plain text with separators of its own, since the bodies have Markdown headings.
        func text(key: PRKey, at now: Date) -> String {
            func who(_ author: Author?) -> String { "@" + (author?.login ?? "ghost") }
            func day(_ date: Date?) -> String { date.map { " (\(GitHub.day($0)))" } ?? "" }
            func body(_ text: String?) -> String {
                let text = (text ?? "").trimmed
                return text.isEmpty ? "(no text)" : text
            }
            func section(_ title: String) -> String { "==== \(title) ====" }
            func entry(_ title: String) -> String { "---- \(title) ----" }
            func shown<T>(_ page: Page<T>?, _ noun: String) -> [String] {
                let count = page?.items.count ?? 0, total = page?.totalCount ?? count
                return total > count ? ["(Only the latest \(count) of \(total) \(noun) are shown.)"] : []
            }

            var parts = ["Discussion on \(key.id), as of \(now.formatted(date: .abbreviated, time: .shortened))"]
            parts += [section("Description by \(who(author))"), body(self.body)]

            // Reviews with only comments in threads say nothing here.
            let reviews = (reviews?.items ?? []).filter { $0.state != "COMMENTED" || !($0.body ?? "").trimmed.isEmpty }
            parts.append(section("Reviews"))
            parts += reviews.isEmpty ? ["None."] : reviews.flatMap { review in
                let state = review.state.lowercased().replacingOccurrences(of: "_", with: " ")
                let title = entry("\(who(review.author)): \(state)\(day(review.submittedAt))")
                return (review.body ?? "").trimmed.isEmpty ? [title] : [title, body(review.body)]
            }
            parts += shown(self.reviews, "reviews")

            let comments = comments?.items ?? []
            parts.append(section("Comments"))
            parts += comments.isEmpty ? ["None."] : comments.flatMap { [entry("\(who($0.author))\(day($0.createdAt))"), body($0.body)] }
            parts += shown(self.comments, "comments")

            let threads = reviewThreads?.items ?? []
            parts.append(section("Review threads on lines of the diff"))
            parts += threads.isEmpty ? ["None."] : threads.flatMap { thread -> [String] in
                let line = thread.line ?? thread.originalLine
                let range = line.map { line in thread.startLine.flatMap { $0 < line ? "\($0)-\(line)" : nil } ?? "\(line)" }
                let flags = [thread.isResolved ? "resolved" : nil, thread.isOutdated ? "outdated" : nil].compactMap { $0 }
                let title = entry(thread.path + (range.map { ":\($0)" } ?? "") + (flags.isEmpty ? "" : " (\(flags.joined(separator: ", ")))"))
                return [title] + (thread.comments?.items ?? []).map { "\(who($0.author))\(day($0.createdAt)):\n\(body($0.body))" }
            }
            parts += shown(reviewThreads, "threads")

            return parts.joined(separator: "\n\n") + "\n"
        }
    }
}
