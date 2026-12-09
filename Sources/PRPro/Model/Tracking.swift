import Foundation

/// How much attention I give a pull request: set by me, or by the settings when it first appears.
enum Attention: String, Codable, CaseIterable, Identifiable, Comparable, Sendable {
    case ignored, other, watching

    var id: String { rawValue }

    var label: String {
        switch self {
        case .watching: "Watching"
        case .other: "Other"
        case .ignored: "Ignored"
        }
    }

    static func < (a: Attention, b: Attention) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// Why a pull request is tracked.
enum TrackReason: String, Codable, Sendable {
    case authored
    /// My review is requested by name.
    case requested
    /// My review is requested only through a team.
    case teamRequested
    case reviewed
    /// It's in an organization or repository I follow.
    case followed
    /// I added it myself.
    case added
}

enum PRState: String, Codable, Sendable {
    case open, closed, merged
}

struct PRLabel: Codable, Hashable, Sendable {
    var name: String
    /// Hex, without the #.
    var color: String
}

/// A reviewer and where their review stands.
struct ReviewerState: Codable, Hashable, Sendable {
    var login: String
    /// APPROVED, CHANGES_REQUESTED, COMMENTED or DISMISSED; REQUESTED when the review is requested and not yet given.
    var state: String
    var isTeam = false
    var avatar: String?
}

/// The latest thing someone did on a pull request.
struct Activity: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case commented, approved, changesRequested, reviewed, pushed, merged, closed, reopened, readyForReview
    }

    var kind: Kind
    var actor: String
    var at: Date
    /// The comment's or review's text, or the commit's headline.
    var excerpt: String?
    /// Commits pushed together.
    var count = 1
    var byBot: Bool?

    /// The unread rule that covers this, if it isn't merging or closing.
    var unreadEvent: UnreadEvent? {
        switch kind {
        case .commented, .reviewed: .commented
        case .approved: .approved
        case .changesRequested: .changesRequested
        case .pushed: .pushed
        case .reopened: .reopened
        case .readyForReview: .readyForReview
        case .merged, .closed: nil
        }
    }

    func summary(viewer: String) -> String {
        let who = actor.caseInsensitiveCompare(viewer) == .orderedSame ? "You" : actor
        let what = switch kind {
        case .commented: "commented"
        case .approved: "approved"
        case .changesRequested: "requested changes"
        case .reviewed: "reviewed"
        case .pushed: count == 1 ? "pushed a commit" : "pushed \(count) commits"
        case .merged: "merged"
        case .closed: "closed"
        case .reopened: "reopened"
        case .readyForReview: "marked ready for review"
        }
        guard let excerpt, !excerpt.isEmpty, [.commented, .reviewed, .changesRequested, .approved].contains(kind) else {
            return "\(who) \(what)"
        }
        return "\(who) \(what): \(excerpt)"
    }
}

/// A pull request's state on GitHub as of the last check.
struct PRStatus: Codable, Hashable, Sendable {
    var state: PRState = .open
    var closedAt: Date?
    var authorAvatar: String?
    /// APPROVED, CHANGES_REQUESTED or REVIEW_REQUIRED; nil when the repository requires no review.
    var reviewDecision: String?
    var reviewers: [ReviewerState] = []
    /// SUCCESS, FAILURE, ERROR, PENDING or EXPECTED; nil without checks.
    var checks: String?
    /// MERGEABLE, CONFLICTING or UNKNOWN.
    var mergeable: String?
    var labels: [PRLabel] = []
    var comments = 0
    /// The latest activity, not counting bots.
    var activity: Activity?
    /// When someone other than me or a bot last did something, not counting merging or closing.
    var othersActivityAt: Date?
    /// What anyone did lately, bots included.
    var events: [Activity]?
    /// When my review was last requested, by name or through a team.
    var lastRequestAt: Date?

    var checksFailing: Bool { checks == "FAILURE" || checks == "ERROR" }
    var conflicting: Bool { mergeable == "CONFLICTING" }
    var checksOK: Bool { checks == nil || checks == "SUCCESS" }
    var awaitingReview: Bool { reviewers.contains { $0.state == "REQUESTED" } }
    /// Approved or needing no review, with checks passing or absent and no conflicts.
    var readyToMerge: Bool {
        (reviewDecision == "APPROVED" || (reviewDecision == nil && !awaitingReview)) && checksOK && !conflicting
    }

    /// When the latest thing happened, by anyone.
    var latestEventAt: Date? {
        ((events ?? []).map(\.at) + [othersActivityAt, closedAt].compactMap { $0 }).max()
    }
}

/// A pull request found on GitHub.
struct FetchedPR: Sendable {
    var pr: PullRequest
    var nodeID: String
    var status: PRStatus
}

struct TrackedPR: Codable, Identifiable, Sendable {
    var pr: PullRequest
    var nodeID: String
    var status: PRStatus
    var reasons: Set<TrackReason>
    var attention: Attention
    /// Whether I set the attention myself, rather than the settings.
    var attentionChosen = false
    var unread = false
    /// Activity up to this time has been seen.
    var seenAt: Date?
    /// The latest review request when I ignored it, so a later request brings it back.
    var ignoredRequestAt: Date?
    /// The latest thing I did on GitHub as of the last check.
    var ownActivityAt: Date?
    var firstSeen = Date()
    var refreshedAt = Date()

    var id: String { pr.id }
    var isOpen: Bool { status.state == .open }
    var isMine: Bool { reasons.contains(.authored) }
    var isReviewing: Bool { !reasons.isDisjoint(with: [.requested, .teamRequested, .reviewed]) }

    /// The kind used by review settings, for pull requests reviewed automatically.
    var kind: PRKind? {
        if reasons.contains(.requested) { return .direct }
        if reasons.contains(.teamRequested) { return .team }
        if reasons.contains(.followed) { return .other }
        return nil
    }

    /// When something last happened, for sorting.
    var lastActivityAt: Date { max(status.activity?.at ?? pr.updatedAt, status.closedAt ?? .distantPast) }

    /// A time no earlier than anything that has happened, for marking it all seen.
    var seenThrough: Date { max(Date(), status.latestEventAt ?? .distantPast) }

    private var mergeReady: Bool { isOpen && !pr.isDraft && status.readyToMerge }

    /// Returns the changes of status that can make a pull request unread.
    @discardableResult
    mutating func update(_ fetched: FetchedPR) -> Set<UnreadEvent> {
        let before = (open: isOpen, failing: status.checksFailing, conflicting: status.conflicting, ready: mergeReady)
        let known = status.mergeable
        pr = fetched.pr
        nodeID = fetched.nodeID
        status = fetched.status
        // GitHub doesn't know for a while after each push to either branch.
        if isOpen, status.mergeable ?? "UNKNOWN" == "UNKNOWN", let known { status.mergeable = known }
        refreshedAt = Date()
        guard before.open, isOpen else { return [] }
        var changes: Set<UnreadEvent> = []
        if status.checksFailing && !before.failing { changes.insert(.checksFailed) }
        if status.conflicting && !before.conflicting { changes.insert(.conflicts) }
        if mergeReady && !before.ready { changes.insert(.readyToMerge) }
        return changes
    }
}

/// A list of pull requests in the sidebar.
enum Mailbox: Hashable, Sendable {
    case watching, other, ignored, archive, all
    /// Pull requests with a review by Claude that's running, waiting for the user, or ready to post.
    case claudeReviews
    case repo(String)

    static let fixed: [Mailbox] = [.watching, .other, .ignored, .archive, .all]

    /// Whether every pull request in the list is in one repository.
    var isRepo: Bool {
        if case .repo = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .watching: "Watching"
        case .other: "Other"
        case .ignored: "Ignored"
        case .archive: "Archive"
        case .all: "All"
        case .claudeReviews: "Claude Reviews"
        case .repo(let slug): slug
        }
    }

    var systemImage: String {
        switch self {
        case .watching: "star"
        case .other: "tray"
        case .ignored: "eye.slash"
        case .archive: "archivebox"
        case .all: "square.stack.3d.up"
        case .claudeReviews: "sparkles"
        case .repo: "book.closed"
        }
    }

    func contains(_ item: TrackedPR) -> Bool {
        switch self {
        case .watching: item.isOpen && item.attention == .watching
        case .other: item.isOpen && item.attention == .other
        case .ignored: item.isOpen && item.attention == .ignored
        case .archive: !item.isOpen
        case .all: true
        case .claudeReviews: false
        case .repo(let slug): item.pr.key.slug.caseInsensitiveCompare(slug) == .orderedSame
        }
    }

    var rawValue: String {
        switch self {
        case .repo(let slug): "repo:" + slug
        default: title.lowercased()
        }
    }

    init?(rawValue: String) {
        if rawValue.hasPrefix("repo:") {
            self = .repo(String(rawValue.dropFirst(5)))
        } else if let box = (Mailbox.fixed + [.claudeReviews]).first(where: { $0.rawValue == rawValue }) {
            self = box
        } else {
            return nil
        }
    }
}

enum ListFilter: String, CaseIterable, Identifiable, Sendable {
    case all, mine, reviewing

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All"
        case .mine: "Opened by Me"
        case .reviewing: "Reviewing"
        }
    }

    func contains(_ item: TrackedPR) -> Bool {
        switch self {
        case .all: true
        case .mine: item.isMine
        case .reviewing: item.isReviewing
        }
    }
}

/// How a list is ordered.
enum ListSort: String, CaseIterable, Identifiable, Sendable {
    /// Most recently active first.
    case activity
    /// Newest first, grouped by repository when the list spans several.
    case number

    var id: String { rawValue }

    var label: String {
        switch self {
        case .activity: "Recent Activity"
        case .number: "Number"
        }
    }
}

/// Everything tracked, as saved between launches.
struct TrackedFile: Codable {
    var viewer = ""
    var checkedAt: Date?
    var prs: [TrackedPR] = []
}
