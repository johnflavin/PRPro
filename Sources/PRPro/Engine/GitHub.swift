import Foundation

struct GitHubError: LocalizedError {
    var message: String
    var unprocessable = false
    var errorDescription: String? { message }
}

/// GitHub tokens, chosen by repository owner.
struct GitHubCredentials: Sendable {
    struct Entry: Sendable {
        var owner: String
        var token: String
    }

    var entries: [Entry]

    /// The owner's token, or else the token that has no owner.
    func token(for owner: String) -> String? {
        entries.first { !$0.owner.isEmpty && $0.owner.caseInsensitiveCompare(owner) == .orderedSame }?.token
            ?? entries.first { $0.owner.isEmpty }?.token
    }

    var allTokens: [String] {
        var seen = Set<String>()
        return entries.map(\.token).filter { seen.insert($0).inserted }
    }

    static func resolve(_ settings: AppSettings) async throws -> GitHubCredentials {
        if let token = ProcessInfo.processInfo.environment["PRPRO_TOKEN"], !token.isEmpty {
            return GitHubCredentials(entries: [Entry(owner: "", token: token)])
        }
        switch settings.githubAuth {
        case .ghCLI:
            guard let gh = Tools.locate("gh", override: settings.ghPath) else {
                throw GitHubError(message: "Couldn't find the gh CLI. Set its path in Settings → GitHub, or use personal access tokens.")
            }
            let token = try await Shell.check(gh, ["auth", "token"])
            return GitHubCredentials(entries: [Entry(owner: "", token: token)])
        case .tokens:
            let stored = Keychain.tokens()
            if let error = Keychain.readError { throw GitHubError(message: error) }
            let entries = settings.githubTokens.compactMap { entry in
                stored[entry.id].map { Entry(owner: entry.owner.trimmingCharacters(in: .whitespaces), token: $0) }
            }
            guard !entries.isEmpty else { throw GitHubError(message: "Add a GitHub token in Settings → GitHub.") }
            return GitHubCredentials(entries: entries)
        }
    }
}

/// The GitHub API.
struct GitHub: Sendable {
    let credentials: GitHubCredentials

    static let requestedQuery = "is:pr is:open archived:false review-requested:@me"

    /// Repositories whose names match the text, which may start with an owner and a slash.
    func searchRepositories(_ text: String) async throws -> [String] {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let owner = parts.count == 2 ? parts[0] : ""
        let name = parts.last ?? ""
        let query = [name.isEmpty ? nil : "\(name) in:name", owner.isEmpty ? nil : "user:\(owner)"].compactMap { $0 }
        guard !query.isEmpty, let token = credentials.token(for: owner) ?? credentials.allTokens.first else { return [] }
        struct Results: Decodable {
            struct Repo: Decodable { let full_name: String }
            let items: [Repo]
        }
        let data = try await get("search/repositories", query: ["q": query.joined(separator: " "), "per_page": "10"], token: token)
        return try JSONDecoder().decode(Results.self, from: data).items.map(\.full_name)
    }

    /// The canonical name of an owner, or of an owner/repo, as the credentials see it.
    func canonicalName(_ scope: String) async throws -> String {
        let owner = String(scope.split(separator: "/").first ?? "")
        guard let token = credentials.token(for: owner) ?? credentials.allTokens.first else {
            throw GitHubError(message: "No GitHub token is set up.")
        }
        if scope.contains("/") {
            struct Repo: Decodable { let full_name: String }
            return try JSONDecoder().decode(Repo.self, from: try await get("repos/\(scope)", token: token)).full_name
        }
        return try JSONDecoder().decode(Login.self, from: try await get("users/\(scope)", token: token)).login
    }

    func pullRequest(_ key: PRKey) async throws -> (viewer: String, pr: PullRequest) {
        guard let token = credentials.token(for: key.owner) ?? credentials.allTokens.first else {
            throw GitHubError(message: "No GitHub token is set up.")
        }
        let viewer = try await viewerLogin(token: token)
        return (viewer, try await pull(key, viewer: viewer, token: token))
    }

    /// Creates a review. Without an `event` in the payload, GitHub leaves it pending for the user to submit.
    func submitReview(_ key: PRKey, payload: Data) async throws -> (url: String?, nodeID: String?) {
        let token = try reviewToken(key)
        let (data, response) = try await Self.send("POST", url: Self.url("repos/\(key.slug)/pulls/\(key.number)/reviews"),
                                                   token: token, body: payload)
        try Self.check(response, data)
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["html_url"] as? String, object?["node_id"] as? String)
    }

    /// A review as it is now on GitHub, or nil if it was deleted.
    func postedReview(_ key: PRKey, nodeID: String) async throws -> PostedReview? {
        let query = """
            query($id: ID!) { node(id: $id) { ... on PullRequestReview {
              state body url comments(first: 100) { nodes { path line startLine body url } }
            } } }
            """
        let body = try JSONSerialization.data(withJSONObject: ["query": query, "variables": ["id": nodeID]])
        let (data, response) = try await Self.send("POST", url: Self.url("graphql"), token: try reviewToken(key), body: body)
        try Self.check(response, data)
        let result = try JSONDecoder().decode(ReviewQuery.self, from: data)
        if let node = result.data?.node {
            return PostedReview(state: node.state, body: node.body, url: node.url, comments: node.comments.nodes)
        }
        if result.errors?.contains(where: { $0.type == "NOT_FOUND" }) == true { return nil }
        throw GitHubError(message: result.errors?.first?.message ?? "Unexpected response from GitHub.")
    }

    /// The node ID of the review a `#pullrequestreview-` URL points to.
    func reviewNodeID(_ key: PRKey, url: String) async throws -> String? {
        guard let id = url.components(separatedBy: "#pullrequestreview-").last.flatMap({ Int($0) }) else { return nil }
        struct Review: Decodable { let node_id: String }
        let data = try await get("repos/\(key.slug)/pulls/\(key.number)/reviews/\(id)", token: try reviewToken(key))
        return try JSONDecoder().decode(Review.self, from: data).node_id
    }

    private func reviewToken(_ key: PRKey) throws -> String {
        guard let token = credentials.token(for: key.owner) else {
            throw GitHubError(message: "No GitHub token is set up for \(key.owner). Add one in Settings → GitHub.")
        }
        return token
    }

    /// Whether the token works, and a short description of what it can see or why it doesn't work.
    static func describe(token: String) async -> (ok: Bool, text: String) {
        do {
            let (data, response) = try await send("GET", url: url("user"), token: token)
            try check(response, data)
            let login = try JSONDecoder().decode(Login.self, from: data).login
            var text = "Works as @\(login)"
            if let expiry = response.value(forHTTPHeaderField: "github-authentication-token-expiration") {
                text += ", expires \(expiry.prefix(10))"
            }
            // Only classic tokens report scopes.
            if let scopes = response.value(forHTTPHeaderField: "X-OAuth-Scopes"),
               !scopes.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "repo" }) {
                text += ". Without the repo scope it can't see private repositories"
            }
            let (searchData, searchResponse) = try await send("GET", url: url("search/issues", query: ["q": requestedQuery, "per_page": "1"]), token: token)
            try check(searchResponse, searchData)
            struct Count: Decodable { let total_count: Int }
            let count = try JSONDecoder().decode(Count.self, from: searchData).total_count
            text += ". It can see \(count) open review request\(count == 1 ? "" : "s")."
            return (true, text)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func viewerLogin(token: String) async throws -> String {
        try JSONDecoder().decode(Login.self, from: try await get("user", token: token)).login
    }

    /// Renders Markdown as GitHub does in comments, with `repo` as the context for issue and commit references.
    func renderMarkdown(_ text: String, repo: String) async throws -> String {
        let owner = String(repo.split(separator: "/").first ?? "")
        guard let token = credentials.token(for: owner) ?? credentials.allTokens.first else {
            throw GitHubError(message: "No GitHub token is set up.")
        }
        let body = try JSONSerialization.data(withJSONObject: ["text": text, "mode": "gfm", "context": repo])
        let (data, response) = try await Self.send("POST", url: Self.url("markdown"), token: token, body: body, accept: "text/html")
        try Self.check(response, data)
        return String(decoding: data, as: UTF8.self)
    }

    private func pull(_ key: PRKey, viewer: String, token: String) async throws -> PullRequest {
        // The "full" media type adds body_html, the description as GitHub renders it.
        let data = try await get("repos/\(key.slug)/pulls/\(key.number)", token: token, accept: "application/vnd.github.full+json")
        return try JSONDecoder().decode(RESTPull.self, from: data).pullRequest(key: key, viewer: viewer)
    }

    // MARK: - HTTP

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    private static let etags = ETagCache()

    /// GETs with conditional requests; GitHub doesn't count unchanged (304) responses against the rate limit.
    private func get(_ path: String, query: [String: String] = [:], token: String,
                     accept: String = GitHub.defaultAccept) async throws -> Data {
        try await fetch(Self.url(path, query: query), token: token, accept: accept).data
    }

    /// Returns the body and the pagination Link header.
    private func fetch(_ url: URL, token: String, accept: String = GitHub.defaultAccept) async throws -> (data: Data, link: String?) {
        let key = "\(token.hashValue)|\(accept)|\(url.absoluteString)"
        let cached = await Self.etags.entry(key)
        let (data, response) = try await Self.send("GET", url: url, token: token, etag: cached?.etag, accept: accept)
        if response.statusCode == 304, let cached { return (cached.data, cached.link) }
        try Self.check(response, data)
        let link = response.value(forHTTPHeaderField: "Link")
        if let etag = response.value(forHTTPHeaderField: "ETag") {
            await Self.etags.store(key, entry: .init(etag: etag, data: data, link: link))
        }
        return (data, link)
    }

    static func url(_ path: String, query: [String: String] = [:]) -> URL {
        var components = URLComponents(string: "https://api.github.com/" + path)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return components.url!
    }

    static let defaultAccept = "application/vnd.github+json"

    static func send(_ method: String, url: URL, token: String, etag: String? = nil,
                             body: Data? = nil, accept: String = defaultAccept) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("PRPro", forHTTPHeaderField: "User-Agent")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubError(message: "Unexpected response from GitHub.")
        }
        if let expiry = http.value(forHTTPHeaderField: "github-authentication-token-expiration") {
            TokenExpiry.record(expiry, token: token)
        }
        return (data, http)
    }

    static func check(_ response: HTTPURLResponse, _ data: Data) throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        var detail = object?["message"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
        if let errors = object?["errors"] as? [Any], !errors.isEmpty {
            detail += ": " + errors.map { ($0 as? [String: Any])?["message"] as? String ?? "\($0)" }.joined(separator: "; ")
        }
        switch response.statusCode {
        case 401:
            detail += ". The token may be wrong, expired or revoked."
        case 403, 404:
            detail += ". Check that the token's owner and permissions cover this repository."
        default:
            break
        }
        throw GitHubError(message: "GitHub returned \(response.statusCode): \(detail)", unprocessable: response.statusCode == 422)
    }
}

private actor ETagCache {
    struct Entry {
        var etag: String
        var data: Data
        var link: String?
    }

    private var entries: [String: Entry] = [:]

    func entry(_ key: String) -> Entry? { entries[key] }
    func store(_ key: String, entry: Entry) { entries[key] = entry }
}

// MARK: - Response shapes

private struct Login: Decodable { let login: String }

private struct ReviewQuery: Decodable {
    let data: Result?
    let errors: [Failure]?

    struct Result: Decodable { let node: Node? }
    struct Node: Decodable {
        let state: String
        let body: String
        let url: String
        let comments: Comments
    }
    struct Comments: Decodable { let nodes: [PostedReview.Comment] }
    struct Failure: Decodable {
        let type: String?
        let message: String
    }
}

private struct RESTPull: Decodable {
    let title: String
    let html_url: String
    let body: String?
    let body_html: String?
    let draft: Bool?
    let state: String?
    let merged_at: String?
    let created_at: String?
    let updated_at: String
    let user: Login?
    let head: Ref
    let base: Ref
    let additions: Int?
    let deletions: Int?
    let changed_files: Int?
    let requested_reviewers: [Login]?
    let requested_teams: [Team]?

    struct Ref: Decodable {
        struct Repo: Decodable { let full_name: String }
        let sha: String
        let ref: String
        let repo: Repo?
    }

    struct Team: Decodable { let slug: String }

    func pullRequest(key: PRKey, viewer: String) -> PullRequest {
        PullRequest(
            // GitHub's spelling of the owner and repository, whatever the caller used.
            key: PRKey(html_url).flatMap { $0.number == key.number ? $0 : nil } ?? key,
            title: title,
            author: user?.login ?? "ghost",
            url: html_url,
            isDraft: draft ?? false,
            updatedAt: ISO8601DateFormatter().date(from: updated_at) ?? Date(),
            headSha: head.sha,
            headRef: head.ref,
            baseRef: base.ref,
            baseSha: base.sha,
            additions: additions ?? 0,
            deletions: deletions ?? 0,
            changedFiles: changed_files ?? 0,
            body: body ?? "",
            requestedDirectly: (requested_reviewers ?? []).contains { $0.login.caseInsensitiveCompare(viewer) == .orderedSame },
            requestedTeams: (requested_teams ?? []).map { "\(key.owner)/\($0.slug)" },
            bodyHTML: body_html,
            createdAt: created_at.flatMap { ISO8601DateFormatter().date(from: $0) },
            state: merged_at != nil ? "merged" : state,
            headRepo: head.repo?.full_name
        )
    }
}

/// When each token expires, as GitHub reports with each response.
enum TokenExpiry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var dates: [String: Date] = [:]

    static func record(_ header: String, token: String) {
        guard let date = parse(header) else { return }
        lock.withLock { dates[token] = date }
    }

    static func date(for token: String) -> Date? {
        lock.withLock { dates[token] }
    }

    /// GitHub sends a date such as "2026-03-02 16:00:00 UTC" or "2026-03-02 16:00:00 -0500".
    static func parse(_ header: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss zzz", "yyyy-MM-dd HH:mm:ss Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: header) { return date }
        }
        return nil
    }
}
