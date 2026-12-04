import Foundation

struct Person: Codable, Hashable, Sendable {
    var login: String
    var avatar: String?
    var isBot = false
}

/// A pull request's conversation: its description, comments, reviews and events.
struct Conversation: Codable, Sendable {
    struct Entry: Codable, Hashable, Sendable {
        enum Kind: String, Codable, Sendable { case comment, review, commit, event }

        var kind: Kind
        var id: String
        var actor: Person?
        var at: Date
        /// A comment's or review's body as GitHub renders it.
        var html: String?
        var url: String?
        /// APPROVED, CHANGES_REQUESTED, COMMENTED or DISMISSED, for reviews.
        var reviewState: String?
        /// What happened, for events; the headline, for commits.
        var text: String?
        /// The abbreviated hash, for commits.
        var commit: String?
    }

    struct Thread: Codable, Hashable, Sendable {
        var path: String
        var line: Int?
        var startLine: Int?
        var isResolved: Bool
        var isOutdated: Bool
        var diffHunk: String?
        /// The review the thread's first comment belongs to.
        var reviewID: String?
        var comments: [ThreadComment]
    }

    struct ThreadComment: Codable, Hashable, Sendable {
        var author: Person?
        var at: Date
        var html: String
        var url: String
    }

    var bodyHTML: String
    var author: Person
    var createdAt: Date
    var assignees: [Person] = []
    var milestone: String?
    var entries: [Entry] = []
    var threads: [Thread] = []
    /// Whether some of the history wasn't loaded.
    var truncated = false
    var fetchedAt = Date()
}
