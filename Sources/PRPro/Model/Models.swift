import Foundation

struct PRKey: Hashable, Codable, Sendable {
    var owner: String
    var repo: String
    var number: Int

    var slug: String { "\(owner)/\(repo)" }
    var id: String { "\(owner)/\(repo)#\(number)" }
    var webURL: URL { URL(string: "https://github.com/\(owner)/\(repo)/pull/\(number)")! }

    init(owner: String, repo: String, number: Int) {
        self.owner = owner
        self.repo = repo
        self.number = number
    }

    /// Accepts `owner/repo#123` or a github.com pull request URL.
    init?(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://github.com/", "http://github.com/", "github.com/"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        let parts = s.split(whereSeparator: { $0 == "/" || $0 == "#" }).map(String.init)
        guard parts.count >= 3 else { return nil }
        let numberPart = parts[2] == "pull" && parts.count >= 4 ? parts[3] : parts[2]
        guard let number = Int(numberPart) else { return nil }
        self.init(owner: parts[0], repo: parts[1], number: number)
    }
}

struct PullRequest: Codable, Hashable, Sendable, Identifiable {
    var key: PRKey
    var title: String
    var author: String
    var url: String
    var isDraft: Bool
    var updatedAt: Date
    var headSha: String
    var headRef: String
    var baseRef: String
    var baseSha: String
    var additions: Int
    var deletions: Int
    var changedFiles: Int
    var body: String
    /// Whether the viewer was requested by name, rather than only through a team.
    var requestedDirectly: Bool
    var requestedTeams: [String]
    /// The description as GitHub renders it.
    var bodyHTML: String? = nil
    var createdAt: Date? = nil
    /// "open", "closed" or "merged".
    var state: String? = nil
    /// The owner/repo the head branch is in, when known; another repository's for a pull request from a fork.
    var headRepo: String? = nil

    var id: String { key.id }
    var isOpen: Bool { state == nil || state == "open" }
}

enum ReviewStatus: String, Codable, Sendable {
    /// `pending` is on GitHub but not yet submitted; `posted` is submitted.
    case queued, preparing, running, drafted, posting, pending, posted, failed, dismissed

    var isActive: Bool { [.queued, .preparing, .running, .posting].contains(self) }
    /// Drafted here or pending on GitHub, waiting for me to post or submit it.
    var isUnsent: Bool { self == .drafted || self == .pending }

    var label: String {
        switch self {
        case .queued: "Queued"
        case .preparing: "Preparing"
        case .running: "Reviewing"
        case .drafted: "Draft ready"
        case .posting: "Posting"
        case .pending: "Pending on GitHub"
        case .posted: "Posted"
        case .failed: "Failed"
        case .dismissed: "Discarded"
        }
    }
}

enum Severity: String, Codable, CaseIterable, Sendable {
    case important
    case preExisting = "pre_existing"
    case nit

    /// Also reads the severities older versions used.
    init(agentValue raw: String) {
        switch raw.lowercased() {
        case "pre_existing", "pre-existing", "preexisting": self = .preExisting
        case "nit", "suggestion", "question": self = .nit
        default: self = .important
        }
    }

    init(from decoder: Decoder) throws {
        self.init(agentValue: try decoder.singleValueContainer().decode(String.self))
    }

    var rank: Int { Severity.allCases.firstIndex(of: self) ?? 0 }

    var label: String {
        switch self {
        case .important: "Important"
        case .preExisting: "Pre-existing"
        case .nit: "Nit"
        }
    }
}

enum ReviewEvent: String, Codable, CaseIterable, Identifiable, Sendable {
    case comment = "COMMENT"
    case approve = "APPROVE"
    case requestChanges = "REQUEST_CHANGES"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .comment: "Comment"
        case .approve: "Approve"
        case .requestChanges: "Request Changes"
        }
    }

    /// From a submitted review's GitHub state; nil for a dismissed review.
    init?(reviewState: String) {
        switch reviewState {
        case "APPROVED": self = .approve
        case "CHANGES_REQUESTED": self = .requestChanges
        case "COMMENTED": self = .comment
        default: return nil
        }
    }

    init(agentValue: String) {
        switch agentValue.lowercased() {
        case "approve": self = .approve
        case "request_changes": self = .requestChanges
        default: self = .comment
        }
    }

    var agentValue: String {
        switch self {
        case .comment: "comment"
        case .approve: "approve"
        case .requestChanges: "request_changes"
        }
    }
}

struct DraftComment: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var path: String
    var line: Int
    var startLine: Int?
    var severity: Severity
    /// The severity Claude gave, which the user may have changed. Nil for comments saved before it was kept.
    var claudeSeverity: Severity?
    /// Claude's text.
    var body: String
    /// Claude's suggested fix, posted below its text.
    @DefaultEmpty var suggestion = ""
    /// The user's own words, posted above Claude's text.
    @DefaultEmpty var words = ""
    /// Posts Claude's text as it is rather than as a quote.
    var unquoted: Bool?
    var include = true
    /// False when the line isn't part of the diff; such comments are posted in the review body.
    var inDiff = true

    var location: String {
        if let startLine { return "\(path):\(startLine)-\(line)" }
        return "\(path):\(line)"
    }

    /// Claude's text with its suggested fix, as posted.
    var claudeText: String { Self.claudeText(body: body, suggestion: suggestion) }

    /// The comment as posted, labeled with its severity.
    var text: String { Quoting.compose(words: words, claude: claudeText, quoted: unquoted != true, label: "**\(severity.label):**") }

    static func claudeText(body: String, suggestion: String) -> String {
        let suggestion = suggestion.trimmed
        return suggestion.isEmpty ? body : body.trimmed + "\n\nClaude suggests:\n\n" + suggestion
    }

    /// Takes out the severity label and suggested fix that Claude was once asked to write into its text.
    static func separate(body: String, suggestion: String) -> (body: String, suggestion: String) {
        var body = body.trimmed
        if let label = body.range(of: #"^\*\*(important|pre-existing|nit)(:\*\*|\*\*:?)\s*"#,
                                  options: [.regularExpression, .caseInsensitive]) {
            body.removeSubrange(label)
        }
        guard suggestion.trimmed.isEmpty,
              let marker = body.range(of: #"\n\s*(\*\*)?Claude suggests:(\*\*)?[ \t]*\n"#, options: .regularExpression)
        else { return (body, suggestion.trimmed) }
        return (String(body[..<marker.lowerBound]).trimmed, String(body[marker.upperBound...]).trimmed)
    }

    /// Separates the label and suggested fix in a comment saved before Claude gave them apart.
    mutating func upgrade() {
        guard claudeSeverity == nil else { return }
        claudeSeverity = severity
        (body, suggestion) = Self.separate(body: body, suggestion: suggestion)
    }

    var hasWords: Bool { !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func blobURL(_ pr: PullRequest) -> URL {
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let anchor = startLine.map { "#L\($0)-L\(line)" } ?? "#L\(line)"
        return URL(string: "https://github.com/\(pr.key.slug)/blob/\(pr.headSha)/\(encodedPath)\(anchor)")
            ?? pr.key.webURL
    }

    func sameSpot(as other: DraftComment) -> Bool {
        path == other.path && line == other.line && startLine == other.startLine
    }
}

/// Puts the user's words above Claude's, which are quoted unless the user chose otherwise, after an optional label.
enum Quoting {
    static func compose(words: String, claude: String, quoted: Bool, label: String? = nil) -> String {
        let mine = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let theirs = claude.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = [mine, quoted ? quote(theirs) : theirs].filter { !$0.isEmpty }
        if let label {
            // The label starts the first line, unless that's a quote of Claude's text.
            if parts.isEmpty || (mine.isEmpty && quoted) {
                parts.insert(label, at: 0)
            } else {
                parts[0] = label + " " + parts[0]
            }
        }
        return parts.joined(separator: "\n\n")
    }

    static func quote(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> " + $0 }
            .joined(separator: "\n")
    }
}

/// A review as it is on GitHub, where it may have been edited or submitted.
struct PostedReview: Codable, Hashable, Sendable {
    struct Comment: Codable, Hashable, Sendable {
        var path: String
        /// Nil for a comment on the whole file.
        var line: Int?
        var startLine: Int?
        var body: String
        var url: String

        var location: String {
            guard let line else { return path }
            if let startLine { return "\(path):\(startLine)-\(line)" }
            return "\(path):\(line)"
        }
    }

    /// PENDING, COMMENTED, APPROVED, CHANGES_REQUESTED or DISMISSED.
    var state: String
    var body: String
    var url: String
    var comments: [Comment]
}

struct LogEntry: Codable, Hashable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable { case info, tool, text, error }

    var id = UUID()
    var at = Date()
    var kind: Kind
    var text: String

    static func info(_ text: String) -> LogEntry { LogEntry(kind: .info, text: text) }
    static func tool(_ text: String) -> LogEntry { LogEntry(kind: .tool, text: text) }
    static func text(_ text: String) -> LogEntry { LogEntry(kind: .text, text: text) }
    static func error(_ text: String) -> LogEntry { LogEntry(kind: .error, text: text) }
}

/// A review's working files (the pull request's diff, its discussion and Claude's draft) and the checkout of the pull
/// request's branch that Claude runs in.
struct Workspace: Codable, Hashable, Sendable {
    var repoPath: String
    var runDir: String
    var mergeBase = ""
    /// Set by versions that kept background reviews' checkouts in `runDir/src`.
    var hasWorktree: Bool?
    var checkout: String?
    /// Whether PRPro added the checkout's worktree, and so removes it with the review.
    var madeWorktree: Bool?
    /// The branch PRPro created for the checkout, and the commit it created it at. PRPro deletes the branch with the
    /// review if it's still there.
    var madeBranch: String?
    var madeBranchAt: String?

    var worktree: String { checkout ?? runDir + "/src" }
    var hasCheckout: Bool { checkout != nil || hasWorktree == true }
    var rawDiffPath: String { runDir + "/raw.diff" }
    /// The pull request's description, reviews and comments, for the get_discussion tool.
    var discussionPath: String { runDir + "/discussion.md" }
    /// Where Claude's submit_review tool writes the draft.
    var claudeDraftPath: String { runDir + "/claude-draft.json" }
}

/// Decodes a missing key as an empty collection, so files saved by older versions still load.
@propertyWrapper
struct DefaultEmpty<T: Codable & RangeReplaceableCollection>: Codable {
    var wrappedValue: T

    init(wrappedValue: T) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try T(from: decoder) }
    func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }
}

extension DefaultEmpty: Sendable where T: Sendable {}
extension DefaultEmpty: Equatable where T: Equatable {}
extension DefaultEmpty: Hashable where T: Hashable {}

extension KeyedDecodingContainer {
    func decode<T>(_ type: DefaultEmpty<T>.Type, forKey key: Key) throws -> DefaultEmpty<T> {
        try decodeIfPresent(type, forKey: key) ?? DefaultEmpty(wrappedValue: T())
    }
}

/// Where Claude does a review.
enum ReviewPlace: String, Codable, CaseIterable, Identifiable, Sendable {
    /// In a herdr tab the user can watch and talk to.
    case herdr
    case background

    var id: String { rawValue }

    var label: String {
        switch self {
        case .herdr: "A herdr tab"
        case .background: "The background"
        }
    }
}

/// The herdr tab a review runs in.
struct HerdrTab: Codable, Hashable, Sendable {
    @DefaultEmpty var spaceID = ""
    var tabID: String
    /// Claude's terminal, such as t1k.
    @DefaultEmpty var terminal = ""
    var cwd: String
}

/// A draft as Claude gave it through the submit_review tool.
struct ClaudeDraft: Codable, Equatable, Sendable {
    struct Comment: Codable, Equatable, Sendable {
        var path: String
        var line: Int
        var startLine: Int?
        var severity: String
        var body: String
        var suggestion: String?

        enum CodingKeys: String, CodingKey {
            case path, line, startLine = "start_line", severity, body, suggestion
        }

        /// The body and suggested fix as PRPro keeps them.
        var parts: (body: String, suggestion: String) {
            DraftComment.separate(body: body, suggestion: suggestion ?? "")
        }
    }

    var summary: String
    var event: String?
    var comments: [Comment]
}

/// The editable parts of a draft, kept to undo a revision from Claude.
struct DraftSnapshot: Codable, Equatable, Sendable {
    var summary: String
    var summaryWords: String
    var summaryUnquoted: Bool?
    var event: ReviewEvent
    var comments: [DraftComment]
}

struct Review: Codable, Identifiable, Sendable {
    var id = UUID()
    var pr: PullRequest
    var status: ReviewStatus = .queued
    var createdAt = Date()
    var startedAt: Date?
    var finishedAt: Date?
    var automatic = false
    /// Nil for reviews from before herdr, which ran in the background.
    var place: ReviewPlace?
    /// What Claude was asked, such as `/prpro:review high 1302`.
    var command: String?
    var model: String
    /// The review's level, from low to max.
    var effort: String
    /// Claude's summary.
    var summary = ""
    /// The user's own words, posted above Claude's summary.
    @DefaultEmpty var summaryWords = ""
    var summaryUnquoted: Bool?
    var event: ReviewEvent = .comment
    var comments: [DraftComment] = []
    var costUSD: Double?
    var sessionID: String?
    var workspace: Workspace?
    var herdr: HerdrTab?
    /// What Claude in herdr last reported doing: working, blocked, idle or done.
    var agentStatus: String?
    var log: [LogEntry] = []
    var error: String?
    var postedURL: String?
    /// GitHub's node ID for the review.
    var postedReviewID: String?
    var postedBody: String?
    var postedEvent: ReviewEvent?
    var postedNote: String?
    /// The review as last seen on GitHub, for reviews sent as pending.
    var onGitHub: PostedReview?
    /// Claude's latest draft, as it gave it.
    var claudeDraft: ClaudeDraft?
    /// A draft from Claude that came after the user changed Claude's text here, waiting for them to choose.
    var incomingDraft: ClaudeDraft?
    /// The draft before Claude's last revision, for undo.
    var undoDraft: DraftSnapshot?
    /// What Claude's last revision changed.
    var revisionNote: String?
    var budget: Limit?
    var timeLimit: Limit?
    var completion: Completion?
    var verdict: VerdictRules?
    /// Whether Claude's text starts out quoted. Nil for reviews from before it could be chosen, which quote it.
    var quoteClaude: Bool?

    init(pr: PullRequest, options: ReviewOptions, command: String, place: ReviewPlace, automatic: Bool = false) {
        self.pr = pr
        self.automatic = automatic
        self.place = place
        self.command = command
        model = options.model
        effort = options.effort
        budget = options.budget
        timeLimit = options.timeLimit
        completion = options.completion
        verdict = options.verdict
        quoteClaude = options.quoteClaude
        summaryUnquoted = options.quoteClaude ? nil : true
    }

    var runsIn: ReviewPlace { place ?? .background }

    /// Whether the review waits its turn among the reviews at once, rather than starting when asked.
    var waitsForPlace: Bool { automatic || runsIn == .background }

    var summaryText: String { Quoting.compose(words: summaryWords, claude: summary, quoted: summaryUnquoted != true) }

    var snapshot: DraftSnapshot {
        DraftSnapshot(summary: summary, summaryWords: summaryWords, summaryUnquoted: summaryUnquoted, event: event, comments: comments)
    }

    mutating func restore(_ snapshot: DraftSnapshot) {
        summary = snapshot.summary
        summaryWords = snapshot.summaryWords
        summaryUnquoted = snapshot.summaryUnquoted
        event = snapshot.event
        comments = snapshot.comments
    }

    /// Whether the user changed Claude's own text, which a new draft from Claude would replace.
    var changedClaudeText: Bool {
        guard let draft = claudeDraft else { return false }
        if summary != draft.summary.trimmed { return true }
        return comments.count != draft.comments.count
            || zip(comments, draft.comments).contains { mine, claude in
                let parts = claude.parts
                return mine.body != parts.body || mine.suggestion != parts.suggestion
            }
    }

    /// Makes Claude's draft the current one. The user's words, severities, include choices and quoting carry over to
    /// comments on the same lines. Returns what changed from Claude's previous draft, if there was one.
    @discardableResult
    mutating func take(_ draft: ClaudeDraft, index: DiffIndex) -> String? {
        var unused = comments
        let incoming = draft.comments.map { source -> DraftComment in
            let severity = Severity(agentValue: source.severity)
            let parts = source.parts
            var comment = DraftComment(path: Self.relative(source.path, workspace: workspace), line: source.line,
                                       startLine: source.startLine.flatMap { $0 < source.line ? $0 : nil },
                                       severity: severity, claudeSeverity: severity, body: parts.body,
                                       suggestion: parts.suggestion, unquoted: quoteClaude == false ? true : nil)
            if let i = unused.firstIndex(where: { $0.sameSpot(as: comment) }) {
                let old = unused.remove(at: i)
                comment.id = old.id
                comment.words = old.words
                comment.unquoted = old.unquoted
                comment.include = old.include
                if let claude = old.claudeSeverity, old.severity != claude { comment.severity = old.severity }
            }
            index.place(&comment)
            return comment
        }
        let changes = claudeDraft.flatMap { Self.changes(from: $0, to: draft) }
        summary = draft.summary.trimmed
        event = ReviewEvent(agentValue: draft.event ?? "comment")
        comments = incoming
        claudeDraft = draft
        incomingDraft = nil
        return changes
    }

    /// A short description of how Claude's new draft differs from its last, or nil if it doesn't.
    static func changes(from old: ClaudeDraft, to new: ClaudeDraft) -> String? {
        func spot(_ c: ClaudeDraft.Comment) -> String { "\(c.path):\(c.startLine ?? 0)-\(c.line)" }
        let oldBySpot = Dictionary(old.comments.map { (spot($0), $0) }, uniquingKeysWith: { first, _ in first })
        let newSpots = Set(new.comments.map(spot))
        let added = new.comments.filter { oldBySpot[spot($0)] == nil }.count
        let removed = old.comments.filter { !newSpots.contains(spot($0)) }.count
        let reworded = new.comments.filter { c in
            oldBySpot[spot(c)].map { $0.body != c.body || $0.suggestion != c.suggestion || $0.severity != c.severity } ?? false
        }.count
        var parts: [String] = []
        if old.summary.trimmed != new.summary.trimmed { parts.append("rewrote the summary") }
        for (count, verb) in [(added, "added"), (removed, "removed"), (reworded, "reworded")] where count > 0 {
            parts.append("\(verb) \(count) comment\(count == 1 ? "" : "s")")
        }
        guard !parts.isEmpty else { return nil }
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private static func relative(_ path: String, workspace: Workspace?) -> String {
        var path = path
        for prefix in [workspace?.worktree, workspace?.repoPath].compactMap({ $0 }).map({ $0 + "/" }) + ["./"]
            where path.hasPrefix(prefix) {
            path.removeFirst(prefix.count)
        }
        return path
    }

    /// Updates a pending review from GitHub, where it may have been edited, submitted or deleted.
    mutating func sync(_ posted: PostedReview?) {
        guard let posted else {
            status = .dismissed
            postedNote = "The pending review was deleted on GitHub."
            return
        }
        onGitHub = posted
        postedURL = posted.url
        if posted.state != "PENDING" {
            status = .posted
            postedEvent = ReviewEvent(reviewState: posted.state)
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
