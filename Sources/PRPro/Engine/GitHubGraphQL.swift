import Foundation

/// Finding and loading pull requests with GitHub's GraphQL API.
extension GitHub {
    struct Found: Sendable {
        var fetched: FetchedPR
        var reasons: Set<TrackReason>
    }

    struct SearchResult: Sendable {
        var viewer = ""
        /// Open pull requests by ID.
        var found: [String: Found] = [:]
        /// Searches that failed.
        var warnings: [String] = []
    }

    /// My open pull requests, those requesting or reviewed by me, and those in the `follow` owners and
    /// repositories. Pull requests I've reviewed and those I follow must have been updated within `days` days.
    func search(follow: [String], days: Int) async throws -> SearchResult {
        let tokens = credentials.allTokens
        guard let first = tokens.first else { throw GitHubError(message: "No GitHub token is set up.") }
        let open = "is:pr is:open archived:false"
        let updated = days > 0 ? " updated:>=\(Self.day(Calendar.current.date(byAdding: .day, value: -days, to: Date())!))" : ""
        let personal: [(TrackReason, String)] = [
            (.authored, "\(open) author:@me"),
            (.requested, "\(open) user-review-requested:@me"),
            (.teamRequested, "\(open) review-requested:@me"),
            (.reviewed, "\(open) reviewed-by:@me -author:@me\(updated)"),
        ]
        var result = SearchResult()
        func add(_ nodes: [PRNode], _ reason: TrackReason, viewer: String) {
            for node in nodes {
                guard let fetched = node.fetched(viewer: viewer) else { continue }
                result.found[fetched.pr.id, default: Found(fetched: fetched, reasons: [])].reasons.insert(reason)
            }
        }
        var failures: [Error] = []
        // Each token can see different repositories, so search with all of them.
        for token in tokens {
            do {
                let (viewer, lists) = try await search(personal.map(\.1), token: token)
                result.viewer = viewer
                for (i, nodes) in lists.enumerated() { add(nodes, personal[i].0, viewer: viewer) }
            } catch {
                failures.append(error)
            }
        }
        if result.viewer.isEmpty, let failure = failures.first { throw failure }
        result.warnings = failures.map { "A token's search failed: \($0.localizedDescription)" }
        for scope in follow {
            let token = credentials.token(for: AppSettings.owner(of: scope)) ?? first
            let query = "\(open) \(scope.contains("/") ? "repo" : "user"):\(scope)\(updated)"
            do {
                let (_, lists) = try await search([query], token: token)
                add(lists.first ?? [], .followed, viewer: result.viewer)
            } catch {
                result.warnings.append("Couldn't list pull requests in \(scope): \(error.localizedDescription)")
            }
        }
        for id in result.found.keys where result.found[id]!.reasons.contains(.requested) {
            result.found[id]!.reasons.remove(.teamRequested)
        }
        return result
    }

    /// Runs searches together, then follows each one's later pages.
    private func search(_ queries: [String], token: String) async throws -> (viewer: String, results: [[PRNode]]) {
        let maxPages = 10
        let variables = queries.indices.map { "$q\($0): String!" }.joined(separator: ", ")
        let fields = queries.indices.map { "s\($0): search(query: $q\($0), type: ISSUE, first: 50) { ...page }" }.joined(separator: "\n")
        var values: [String: Any] = [:]
        for (i, query) in queries.enumerated() { values["q\(i)"] = query }
        let (data, errors) = try await graphQL("query(\(variables)) { viewer { login }\n\(fields)\n}" + Self.pageFragment + Self.prFragment,
                                               variables: values, token: token, as: MultiSearch.self)
        guard let data, let viewer = data.viewer else { throw GitHubError(message: errors.first ?? "Unexpected response from GitHub.") }
        var results: [[PRNode]] = []
        for i in queries.indices {
            guard var page = data.pages[i] else { throw GitHubError(message: errors.first ?? "A search failed.") }
            var nodes = page.items
            var count = 1
            while page.pageInfo.hasNextPage, let cursor = page.pageInfo.endCursor, count < maxPages {
                let (next, nextErrors) = try await graphQL(
                    "query($q: String!, $after: String) { s0: search(query: $q, type: ISSUE, first: 50, after: $after) { ...page } }"
                        + Self.pageFragment + Self.prFragment,
                    variables: ["q": queries[i], "after": cursor], token: token, as: MultiSearch.self)
                guard let nextPage = next?.pages[0] else { throw GitHubError(message: nextErrors.first ?? "A search failed.") }
                page = nextPage
                nodes += page.items
                count += 1
            }
            results.append(nodes)
        }
        return (viewer, results)
    }

    /// Fresh copies of pull requests by node ID. Those that can't be loaded are left out.
    func refresh(_ prs: [(nodeID: String, owner: String)]) async -> [String: FetchedPR] {
        guard let fallback = credentials.allTokens.first else { return [:] }
        let byToken = Dictionary(grouping: prs) { credentials.token(for: $0.owner) ?? fallback }
        var refreshed: [String: FetchedPR] = [:]
        for (token, prs) in byToken {
            for start in stride(from: 0, to: prs.count, by: 50) {
                let ids = prs[start..<min(start + 50, prs.count)].map(\.nodeID)
                guard let (data, _) = try? await graphQL("query($ids: [ID!]!) { viewer { login } nodes(ids: $ids) { ...pr } }" + Self.prFragment,
                                                         variables: ["ids": ids], token: token, as: NodesQuery.self),
                      let data else { continue }
                for node in data.nodes.compactMap({ $0.value }) {
                    if let fetched = node.fetched(viewer: data.viewer.login) { refreshed[fetched.nodeID] = fetched }
                }
            }
        }
        return refreshed
    }

    /// A pull request by owner, repository and number.
    func lookUp(_ key: PRKey) async throws -> FetchedPR {
        let token = try anyToken(for: key.owner)
        let (data, errors) = try await graphQL(
            "query($owner: String!, $repo: String!, $number: Int!) { viewer { login } repository(owner: $owner, name: $repo) { pullRequest(number: $number) { ...pr } } }"
                + Self.prFragment,
            variables: ["owner": key.owner, "repo": key.repo, "number": key.number], token: token, as: LookUpQuery.self)
        guard let data, let node = data.repository?.pullRequest, let fetched = node.fetched(viewer: data.viewer.login) else {
            throw GitHubError(message: errors.first.map { "Couldn't load \(key.id): \($0)" } ?? "Couldn't find \(key.id).")
        }
        return fetched
    }

    /// The pull request's conversation, along with a fresh copy of the pull request.
    func conversation(_ key: PRKey) async throws -> (FetchedPR, Conversation) {
        let token = try anyToken(for: key.owner)
        var after: String?
        var fetched: FetchedPR?
        var conversation: Conversation?
        var pages = 0
        repeat {
            var variables: [String: Any] = ["owner": key.owner, "repo": key.repo, "number": key.number]
            if let after { variables["after"] = after }
            let (data, errors) = try await graphQL(Self.conversationQuery, variables: variables, token: token, as: ConversationQuery.self)
            guard let data, let node = data.repository?.pullRequest else {
                throw GitHubError(message: errors.first.map { "Couldn't load \(key.id): \($0)" } ?? "Couldn't find \(key.id).")
            }
            if conversation == nil {
                guard let first = node.pr.fetched(viewer: data.viewer.login) else { throw GitHubError(message: "Couldn't read \(key.id).") }
                fetched = first
                conversation = Conversation(
                    bodyHTML: node.bodyHTML ?? "",
                    author: node.pr.author?.person ?? Person(login: "ghost"),
                    createdAt: node.pr.createdAt ?? node.pr.updatedAt,
                    assignees: node.assignees?.items.map(\.person) ?? [],
                    milestone: node.milestone?.title,
                    threads: node.reviewThreads?.items.compactMap(\.thread) ?? [],
                    truncated: node.reviewThreads?.pageInfo?.hasNextPage == true)
            }
            conversation!.entries += node.timelineItems?.items.compactMap(\.entry) ?? []
            after = node.timelineItems?.pageInfo?.hasNextPage == true ? node.timelineItems?.pageInfo?.endCursor : nil
            pages += 1
        } while after != nil && pages < 5
        if after != nil { conversation!.truncated = true }
        return (fetched!, conversation!)
    }

    private func anyToken(for owner: String) throws -> String {
        guard let token = credentials.token(for: owner) ?? credentials.allTokens.first else {
            throw GitHubError(message: "No GitHub token is set up.")
        }
        return token
    }

    /// Runs a query. The data may be partial when there are errors.
    func graphQL<T: Decodable>(_ query: String, variables: [String: Any], token: String,
                               as type: T.Type) async throws -> (data: T?, errors: [String]) {
        let body = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let (data, response) = try await Self.send("POST", url: Self.url("graphql"), token: token, body: body)
        try Self.check(response, data)
        let decoded = try Self.graphQLDecoder.decode(GraphQLResponse<T>.self, from: data)
        return (decoded.data, decoded.errors?.map(\.message) ?? [])
    }

    private static let graphQLDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: - Queries

    private static let pageFragment = """

        fragment page on SearchResultItemConnection { pageInfo { hasNextPage endCursor } nodes { ...pr } }
        """

    private static let prFragment = """

        fragment pr on PullRequest {
          id number title url isDraft state createdAt updatedAt closedAt mergedAt
          author { __typename login avatarUrl }
          repository { name owner { login } }
          headRefName headRefOid baseRefName baseRefOid additions deletions changedFiles
          reviewDecision mergeable
          comments { totalCount }
          labels(first: 20) { nodes { name color } }
          reviewRequests(first: 20) { nodes { requestedReviewer { __typename ... on User { login avatarUrl } ... on Team { slug organization { login } } ... on Bot { login avatarUrl } } } }
          latestOpinionatedReviews(first: 30) { nodes { state author { __typename login avatarUrl } } }
          latestReviews(first: 30) { nodes { state author { __typename login avatarUrl } } }
          commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
          activity: timelineItems(last: 8, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW, PULL_REQUEST_COMMIT, MERGED_EVENT, CLOSED_EVENT, REOPENED_EVENT, READY_FOR_REVIEW_EVENT, HEAD_REF_FORCE_PUSHED_EVENT]) {
            nodes {
              __typename
              ... on IssueComment { author { __typename login } createdAt bodyText }
              ... on PullRequestReview { author { __typename login } createdAt submittedAt state bodyText }
              ... on PullRequestCommit { commit { committedDate messageHeadline author { name user { __typename login } } } }
              ... on MergedEvent { actor { __typename login } createdAt }
              ... on ClosedEvent { actor { __typename login } createdAt }
              ... on ReopenedEvent { actor { __typename login } createdAt }
              ... on ReadyForReviewEvent { actor { __typename login } createdAt }
              ... on HeadRefForcePushedEvent { actor { __typename login } createdAt }
            }
          }
          requests: timelineItems(last: 10, itemTypes: [REVIEW_REQUESTED_EVENT]) {
            nodes { ... on ReviewRequestedEvent { createdAt requestedReviewer { __typename ... on User { login } ... on Team { slug } } } }
          }
        }
        """

    private static let conversationQuery = """
        query($owner: String!, $repo: String!, $number: Int!, $after: String) {
          viewer { login }
          repository(owner: $owner, name: $repo) { pullRequest(number: $number) {
            ...pr
            bodyHTML
            assignees(first: 10) { nodes { __typename login avatarUrl } }
            milestone { title }
            timelineItems(first: 100, after: $after, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW, PULL_REQUEST_COMMIT, MERGED_EVENT, CLOSED_EVENT, REOPENED_EVENT, READY_FOR_REVIEW_EVENT, CONVERT_TO_DRAFT_EVENT, REVIEW_REQUESTED_EVENT, REVIEW_DISMISSED_EVENT, HEAD_REF_FORCE_PUSHED_EVENT, RENAMED_TITLE_EVENT]) {
              pageInfo { hasNextPage endCursor }
              nodes {
                __typename
                ... on IssueComment { id url createdAt bodyHTML author { __typename login avatarUrl } }
                ... on PullRequestReview { id url state createdAt submittedAt bodyHTML author { __typename login avatarUrl } }
                ... on PullRequestCommit { id url commit { abbreviatedOid messageHeadline committedDate author { name user { __typename login avatarUrl } } } }
                ... on MergedEvent { id createdAt mergeRefName actor { __typename login avatarUrl } commit { abbreviatedOid } }
                ... on ClosedEvent { id createdAt actor { __typename login avatarUrl } }
                ... on ReopenedEvent { id createdAt actor { __typename login avatarUrl } }
                ... on ReadyForReviewEvent { id createdAt actor { __typename login avatarUrl } }
                ... on ConvertToDraftEvent { id createdAt actor { __typename login avatarUrl } }
                ... on ReviewRequestedEvent { id createdAt actor { __typename login avatarUrl } requestedReviewer { __typename ... on User { login } ... on Team { slug } ... on Bot { login } } }
                ... on ReviewDismissedEvent { id createdAt actor { __typename login avatarUrl } }
                ... on HeadRefForcePushedEvent { id createdAt actor { __typename login avatarUrl } }
                ... on RenamedTitleEvent { id createdAt actor { __typename login avatarUrl } previousTitle currentTitle }
              }
            }
            reviewThreads(first: 100) {
              pageInfo { hasNextPage endCursor }
              nodes {
                isResolved isOutdated path line startLine
                comments(first: 50) { nodes { url createdAt bodyHTML diffHunk author { __typename login avatarUrl } pullRequestReview { id } } }
              }
            }
          } }
        }
        """ + prFragment
}

// MARK: - Response shapes

private struct GraphQLResponse<T: Decodable>: Decodable {
    let data: T?
    let errors: [Failure]?

    struct Failure: Decodable { let message: String }
}

/// A value that decodes as nil instead of failing, for nodes that may be of another type or partly missing.
private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

private struct Nodes<T: Decodable>: Decodable {
    let nodes: [Lossy<T>]?
    let pageInfo: PageInfo?

    var items: [T] { nodes?.compactMap(\.value) ?? [] }
}

private struct PageInfo: Decodable {
    let hasNextPage: Bool
    let endCursor: String?
}

private struct DynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private struct Viewer: Decodable { let login: String }

/// The viewer and the search results aliased s0, s1, …
private struct MultiSearch: Decodable {
    struct Page: Decodable {
        let pageInfo: PageInfo
        let nodes: [Lossy<PRNode>]?
        var items: [PRNode] { nodes?.compactMap(\.value) ?? [] }
    }

    var viewer: String?
    var pages: [Int: Page] = [:]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        viewer = try? container.decode(Viewer.self, forKey: DynamicKey(stringValue: "viewer")).login
        for key in container.allKeys where key.stringValue.hasPrefix("s") {
            if let i = Int(key.stringValue.dropFirst()), let page = try? container.decode(Page.self, forKey: key) {
                pages[i] = page
            }
        }
    }
}

private struct NodesQuery: Decodable {
    let viewer: Viewer
    let nodes: [Lossy<PRNode>]
}

private struct LookUpQuery: Decodable {
    struct Repository: Decodable { let pullRequest: PRNode? }
    let viewer: Viewer
    let repository: Repository?
}

private struct ConversationQuery: Decodable {
    struct Repository: Decodable { let pullRequest: ConversationNode? }
    let viewer: Viewer
    let repository: Repository?
}

private struct Actor: Decodable {
    let __typename: String?
    let login: String
    let avatarUrl: String?

    var isBot: Bool { __typename == "Bot" || login.hasSuffix("[bot]") }
    var person: Person { Person(login: login, avatar: avatarUrl, isBot: isBot) }
}

private struct GitActor: Decodable {
    let name: String?
    let user: Actor?

    var person: Person { user?.person ?? Person(login: name ?? "someone") }
}

private struct CommitInfo: Decodable {
    let abbreviatedOid: String?
    let messageHeadline: String?
    let committedDate: Date?
    let author: GitActor?
    let statusCheckRollup: Rollup?

    struct Rollup: Decodable { let state: String }
}

private struct PRNode: Decodable {
    struct Repository: Decodable {
        struct Owner: Decodable { let login: String }
        let name: String
        let owner: Owner
    }

    struct Count: Decodable { let totalCount: Int }

    struct Reviewer: Decodable {
        let __typename: String
        let login: String?
        let avatarUrl: String?
        let slug: String?
        let organization: Viewer?
    }

    struct Request: Decodable { let requestedReviewer: Reviewer? }

    struct LatestReview: Decodable {
        let state: String
        let author: Actor?
    }

    struct CommitNode: Decodable { let commit: CommitInfo }

    struct ActivityNode: Decodable {
        let __typename: String
        let author: Actor?
        let actor: Actor?
        let createdAt: Date?
        let submittedAt: Date?
        let state: String?
        let bodyText: String?
        let commit: CommitInfo?
    }

    struct RequestEvent: Decodable {
        let createdAt: Date
        let requestedReviewer: Reviewer?
    }

    let id: String
    let number: Int
    let title: String
    let url: String
    let isDraft: Bool?
    let state: String
    let createdAt: Date?
    let updatedAt: Date
    let closedAt: Date?
    let mergedAt: Date?
    let author: Actor?
    let repository: Repository
    let headRefName: String
    let headRefOid: String
    let baseRefName: String
    let baseRefOid: String
    let additions: Int?
    let deletions: Int?
    let changedFiles: Int?
    let reviewDecision: String?
    let mergeable: String?
    let comments: Count?
    let labels: Nodes<PRLabel>?
    let reviewRequests: Nodes<Request>?
    let latestOpinionatedReviews: Nodes<LatestReview>?
    let latestReviews: Nodes<LatestReview>?
    let commits: Nodes<CommitNode>?
    let activity: Nodes<ActivityNode>?
    let requests: Nodes<RequestEvent>?

    func fetched(viewer: String) -> FetchedPR? {
        func isViewer(_ login: String?) -> Bool { login?.caseInsensitiveCompare(viewer) == .orderedSame }
        let key = PRKey(owner: repository.owner.login, repo: repository.name, number: number)
        let requested = reviewRequests?.items.compactMap(\.requestedReviewer) ?? []
        let requestedDirectly = requested.contains { $0.__typename == "User" && isViewer($0.login) }
        let teams = requested.filter { $0.__typename == "Team" }.compactMap { team in
            team.slug.map { "\(team.organization?.login ?? key.owner)/\($0)" }
        }
        let prState: PRState = switch state {
        case "MERGED": .merged
        case "CLOSED": .closed
        default: .open
        }
        let pr = PullRequest(
            key: key, title: title, author: author?.login ?? "ghost", url: url, isDraft: isDraft ?? false,
            updatedAt: updatedAt, headSha: headRefOid, headRef: headRefName, baseRef: baseRefName, baseSha: baseRefOid,
            additions: additions ?? 0, deletions: deletions ?? 0, changedFiles: changedFiles ?? 0, body: "",
            requestedDirectly: requestedDirectly, requestedTeams: teams, createdAt: createdAt, state: prState.rawValue)

        var status = PRStatus()
        status.state = prState
        status.closedAt = mergedAt ?? closedAt
        status.authorAvatar = author?.avatarUrl
        status.reviewDecision = reviewDecision
        status.checks = commits?.items.last?.commit.statusCheckRollup?.state
        status.mergeable = mergeable
        status.labels = labels?.items ?? []
        status.comments = comments?.totalCount ?? 0
        status.reviewers = reviewers(requested: requested)
        (status.activity, status.othersActivityAt, status.events) = Self.activity(activity?.items ?? [], isViewer: isViewer)
        // Requests of a team count only when I'm not requested by name.
        let requestTimes = (requests?.items ?? []).filter { event in
            guard let reviewer = event.requestedReviewer else { return false }
            if reviewer.__typename == "User" { return isViewer(reviewer.login) }
            return !requestedDirectly && reviewer.__typename == "Team"
        }
        status.lastRequestAt = requestTimes.map(\.createdAt).max()
        return FetchedPR(pr: pr, nodeID: id, status: status)
    }

    /// Requested reviewers first, then those who've reviewed, with their approval or request for changes
    /// taking precedence over later comments.
    private func reviewers(requested: [Reviewer]) -> [ReviewerState] {
        var result: [ReviewerState] = requested.compactMap { reviewer in
            if reviewer.__typename == "Team", let slug = reviewer.slug {
                return ReviewerState(login: "\(reviewer.organization?.login ?? repository.owner.login)/\(slug)", state: "REQUESTED", isTeam: true)
            }
            return reviewer.login.map { ReviewerState(login: $0, state: "REQUESTED", avatar: reviewer.avatarUrl) }
        }
        let opinions = Dictionary((latestOpinionatedReviews?.items ?? []).compactMap { review in
            review.author.map { ($0.login, review.state) }
        }) { first, _ in first }
        for review in latestReviews?.items ?? [] {
            guard let author = review.author, author.login.caseInsensitiveCompare(self.author?.login ?? "") != .orderedSame,
                  !result.contains(where: { $0.login == author.login }) else { continue }
            result.append(ReviewerState(login: author.login, state: opinions[author.login] ?? review.state, avatar: author.avatarUrl))
        }
        for (login, state) in opinions where !result.contains(where: { $0.login == login }) {
            result.append(ReviewerState(login: login, state: state))
        }
        return result
    }

    /// The latest activity not by a bot, when someone other than the viewer or a bot last did something other than merge or close,
    /// and everything recent.
    private static func activity(_ nodes: [ActivityNode], isViewer: (String?) -> Bool) -> (Activity?, Date?, [Activity]) {
        var entries: [Activity] = []
        for node in nodes {
            let actor: Actor?
            let at: Date?
            var kind: Activity.Kind
            var excerpt: String?
            switch node.__typename {
            case "IssueComment":
                (actor, at, kind) = (node.author, node.createdAt, .commented)
                excerpt = node.bodyText
            case "PullRequestReview":
                switch node.state {
                case "APPROVED": kind = .approved
                case "CHANGES_REQUESTED": kind = .changesRequested
                case "COMMENTED": kind = .commented
                default: continue
                }
                (actor, at) = (node.author, node.submittedAt ?? node.createdAt)
                excerpt = node.bodyText
            case "PullRequestCommit":
                guard let commit = node.commit else { continue }
                let person = commit.author?.person
                actor = person.map { Actor(__typename: $0.isBot ? "Bot" : "User", login: $0.login, avatarUrl: nil) }
                (at, kind) = (commit.committedDate, .pushed)
                excerpt = commit.messageHeadline
            case "MergedEvent": (actor, at, kind) = (node.actor, node.createdAt, .merged)
            case "ClosedEvent":
                if entries.last?.kind == .merged { continue }
                (actor, at, kind) = (node.actor, node.createdAt, .closed)
            case "ReopenedEvent": (actor, at, kind) = (node.actor, node.createdAt, .reopened)
            case "ReadyForReviewEvent": (actor, at, kind) = (node.actor, node.createdAt, .readyForReview)
            case "HeadRefForcePushedEvent": (actor, at, kind) = (node.actor, node.createdAt, .pushed)
            default: continue
            }
            guard let actor, let at else { continue }
            if kind == .pushed, let last = entries.last, last.kind == .pushed, last.actor == actor.login {
                entries[entries.count - 1].count += 1
                entries[entries.count - 1].at = max(last.at, at)
                continue
            }
            let text = excerpt?.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            entries.append(Activity(kind: kind, actor: actor.login, at: at, excerpt: text.map { String($0.prefix(160)) },
                                    byBot: actor.isBot ? true : nil))
        }
        let people = entries.filter { $0.byBot != true }
        let latest = people.max { $0.at < $1.at }
        let others = people.filter { !isViewer($0.actor) && $0.kind != .merged && $0.kind != .closed }.map(\.at).max()
        return (latest, others, entries)
    }
}

private struct ConversationNode: Decodable {
    struct Milestone: Decodable { let title: String }

    struct Item: Decodable {
        let __typename: String
        let id: String?
        let url: String?
        let createdAt: Date?
        let submittedAt: Date?
        let bodyHTML: String?
        let state: String?
        let author: Actor?
        let actor: Actor?
        let commit: CommitInfo?
        let mergeRefName: String?
        let requestedReviewer: PRNode.Reviewer?
        let previousTitle: String?
        let currentTitle: String?

        var entry: Conversation.Entry? {
            switch __typename {
            case "IssueComment":
                guard let id, let createdAt else { return nil }
                return .init(kind: .comment, id: id, actor: author?.person, at: createdAt, html: bodyHTML, url: url)
            case "PullRequestReview":
                guard let id, let at = submittedAt ?? createdAt, state != "PENDING" else { return nil }
                return .init(kind: .review, id: id, actor: author?.person, at: at, html: bodyHTML, url: url, reviewState: state)
            case "PullRequestCommit":
                guard let commit, let at = commit.committedDate else { return nil }
                return .init(kind: .commit, id: id ?? commit.abbreviatedOid ?? UUID().uuidString, actor: commit.author?.person, at: at,
                             url: url, text: commit.messageHeadline, commit: commit.abbreviatedOid)
            default:
                guard let createdAt, let text = eventText else { return nil }
                return .init(kind: .event, id: id ?? UUID().uuidString, actor: actor?.person, at: createdAt, text: text)
            }
        }

        private var eventText: String? {
            switch __typename {
            case "MergedEvent":
                let into = mergeRefName.map { " into \($0)" } ?? ""
                return commit?.abbreviatedOid.map { "merged commit \($0)\(into)" } ?? "merged this\(into)"
            case "ClosedEvent": return "closed this"
            case "ReopenedEvent": return "reopened this"
            case "ReadyForReviewEvent": return "marked this ready for review"
            case "ConvertToDraftEvent": return "marked this as a draft"
            case "ReviewRequestedEvent":
                guard let reviewer = requestedReviewer else { return "requested a review" }
                let name = reviewer.login ?? reviewer.slug ?? "someone"
                return "requested a review from \(name)"
            case "ReviewDismissedEvent": return "dismissed a review"
            case "HeadRefForcePushedEvent": return "force-pushed the branch"
            case "RenamedTitleEvent":
                return "changed the title from “\(previousTitle ?? "")” to “\(currentTitle ?? "")”"
            default: return nil
            }
        }
    }

    struct Thread: Decodable {
        struct Comment: Decodable {
            struct Review: Decodable { let id: String }
            let url: String
            let createdAt: Date
            let bodyHTML: String
            let diffHunk: String?
            let author: Actor?
            let pullRequestReview: Review?
        }

        let isResolved: Bool
        let isOutdated: Bool
        let path: String
        let line: Int?
        let startLine: Int?
        let comments: Nodes<Comment>?

        var thread: Conversation.Thread? {
            let comments = comments?.items ?? []
            guard let first = comments.first else { return nil }
            return .init(path: path, line: line, startLine: startLine, isResolved: isResolved, isOutdated: isOutdated,
                         diffHunk: first.diffHunk, reviewID: first.pullRequestReview?.id,
                         comments: comments.map { .init(author: $0.author?.person, at: $0.createdAt, html: $0.bodyHTML, url: $0.url) })
        }
    }

    let pr: PRNode
    let bodyHTML: String?
    let assignees: Nodes<Actor>?
    let milestone: Milestone?
    let timelineItems: Nodes<Item>?
    let reviewThreads: Nodes<Thread>?

    private enum CodingKeys: String, CodingKey {
        case bodyHTML, assignees, milestone, timelineItems, reviewThreads
    }

    init(from decoder: Decoder) throws {
        pr = try PRNode(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bodyHTML = try container.decodeIfPresent(String.self, forKey: .bodyHTML)
        assignees = try? container.decodeIfPresent(Nodes<Actor>.self, forKey: .assignees)
        milestone = try? container.decodeIfPresent(Milestone.self, forKey: .milestone)
        timelineItems = try? container.decodeIfPresent(Nodes<Item>.self, forKey: .timelineItems)
        reviewThreads = try? container.decodeIfPresent(Nodes<Thread>.self, forKey: .reviewThreads)
    }
}
