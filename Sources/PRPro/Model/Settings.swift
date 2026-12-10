import Foundation

/// How a pull request relates to me, for settings that treat them differently.
enum PRKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case direct, team, other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .direct: "Requested from me"
        case .team: "Requested from my team"
        case .other: "Others in followed repositories"
        }
    }

    var autoReviewKey: WritableKeyPath<ReviewPolicy, Bool?> {
        switch self {
        case .direct: \.autoReviewDirect
        case .team: \.autoReviewTeam
        case .other: \.autoReviewOther
        }
    }

    var startKey: WritableKeyPath<ReviewPolicy, Attention?> {
        switch self {
        case .direct: \.startDirect
        case .team: \.startTeam
        case .other: \.startOther
        }
    }
}

/// What to do with a review when it finishes.
enum Completion: String, Codable, CaseIterable, Identifiable, Sendable {
    case keep, pending, submit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .keep: "Keep it here to edit and post"
        case .pending: "Send it to GitHub as a pending review"
        case .submit: "Submit it on GitHub"
        }
    }
}

enum AutoCompletion: String, Codable, CaseIterable, Identifiable, Sendable {
    case same, keep, pending, submit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .same: "Same as reviews I start"
        case .keep: Completion.keep.label
        case .pending: Completion.pending.label
        case .submit: Completion.submit.label
        }
    }

    init(_ completion: Completion) {
        switch completion {
        case .keep: self = .keep
        case .pending: self = .pending
        case .submit: self = .submit
        }
    }

    func resolve(manual: Completion) -> Completion {
        switch self {
        case .same: manual
        case .keep: .keep
        case .pending: .pending
        case .submit: .submit
        }
    }
}

/// How far automatic reviews reach. Each includes the ones before it.
enum AutoReview: String, CaseIterable, Identifiable, Sendable {
    case never, requests, team, all

    var id: String { rawValue }

    var label: String {
        switch self {
        case .never: "Never"
        case .requests: "Requests for my review"
        case .team: "Requests for me or my team"
        case .all: "Every new pull request"
        }
    }

    init(direct: Bool, team: Bool, other: Bool) {
        self = other ? .all : team ? .team : direct ? .requests : .never
    }

    var direct: Bool { self != .never }
    var team: Bool { self == .team || self == .all }
    var other: Bool { self == .all }
}

enum RequestChangesRule: String, Codable, CaseIterable, Identifiable, Sendable {
    case never, claude, important

    var id: String { rawValue }

    /// Also reads the rules older versions saved.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RequestChangesRule(rawValue: raw) ?? .important
    }

    var label: String {
        switch self {
        case .never: "Never"
        case .claude: "When Claude recommends it"
        case .important: "When there are important findings"
        }
    }
}

enum ApproveRule: String, Codable, CaseIterable, Identifiable, Sendable {
    case never, claude, clean, nits, minor

    var id: String { rawValue }

    var label: String {
        switch self {
        case .never: "Never"
        case .claude: "When Claude recommends it"
        case .clean: "When there are no findings"
        case .nits: "When there are only nits"
        case .minor: "When there are only nits and pre-existing issues"
        }
    }
}

/// Chooses whether a submitted review approves, requests changes or just comments.
struct VerdictRules: Codable, Equatable, Sendable {
    var requestChanges: RequestChangesRule
    var approve: ApproveRule

    func event(comments: [DraftComment], recommended: ReviewEvent) -> ReviewEvent {
        let severities = comments.filter(\.include).map(\.severity)
        let requestsChanges = switch requestChanges {
        case .never: false
        case .claude: recommended == .requestChanges
        case .important: severities.contains(.important)
        }
        if requestsChanges { return .requestChanges }
        let approves = switch approve {
        case .never: false
        case .claude: recommended == .approve
        case .clean: severities.isEmpty
        case .nits: severities.allSatisfy { $0 == .nit }
        case .minor: severities.allSatisfy { $0 != .important }
        }
        return approves ? .approve : .comment
    }
}

/// Something that can make a pull request unread.
enum UnreadEvent: String, Codable, CaseIterable, Identifiable, Sendable {
    case opened, requested, teamRequested, readyForReview
    case commented, approved, changesRequested, pushed, reopened
    /// Counts what bots do like what people do.
    case bots
    case checksFailed, conflicts, readyToMerge

    static let arrival: [UnreadEvent] = [.opened, .requested, .teamRequested, .readyForReview]
    static let people: [UnreadEvent] = [.commented, .approved, .changesRequested, .pushed, .reopened, .bots]
    static let status: [UnreadEvent] = [.checksFailed, .conflicts, .readyToMerge]

    var id: String { rawValue }

    var label: String {
        switch self {
        case .opened: "A pull request is opened in a repository I follow"
        case .requested: "My review is requested"
        case .teamRequested: "My team’s review is requested"
        case .readyForReview: "A draft is marked ready for review"
        case .commented: "Someone comments"
        case .approved: "Someone approves"
        case .changesRequested: "Someone requests changes"
        case .pushed: "Someone pushes commits"
        case .reopened: "Someone reopens it"
        case .bots: "Also when a bot does any of these"
        case .checksFailed: "Checks fail"
        case .conflicts: "Conflicts appear"
        case .readyToMerge: "It becomes ready to merge"
        }
    }

    /// For a notification.
    var title: String {
        switch self {
        case .checksFailed: "Checks failed"
        case .conflicts: "Conflicts"
        case .readyToMerge: "Ready to merge"
        default: "Pull request updated"
        }
    }
}

/// What merging or closing does to a pull request's unread mark.
enum FinishedRule: String, Codable, CaseIterable, Identifiable, Sendable {
    case unread, read, leave

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unread: "Mark as Unread"
        case .read: "Mark as Read"
        case .leave: "Leave as It Is"
        }
    }
}

/// Which events make a pull request unread or read.
struct UnreadRules: Codable, Equatable, Sendable {
    var watching = UnreadRules.usual
    var other = UnreadRules.usual
    var merged = FinishedRule.read
    var closed = FinishedRule.leave
    /// Commenting, reviewing or pushing on GitHub marks the pull request read.
    var readOnOwnActivity = false

    static let usual: Set<UnreadEvent> = [.opened, .requested, .teamRequested, .readyForReview,
                                          .commented, .approved, .changesRequested, .pushed, .reopened]

    init() {}

    func events(for attention: Attention) -> Set<UnreadEvent> {
        switch attention {
        case .watching: watching
        case .other: other
        case .ignored: []
        }
    }

    private enum CodingKeys: String, CodingKey {
        case watching, other, merged, closed, readOnOwnActivity
    }

    /// Also reads rules saved by versions with other events.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func events(_ key: CodingKeys) -> Set<UnreadEvent>? {
            (try? values.decode([String].self, forKey: key)).map { Set($0.compactMap(UnreadEvent.init(rawValue:))) }
        }
        watching = events(.watching) ?? watching
        other = events(.other) ?? other
        merged = (try? values.decode(FinishedRule.self, forKey: .merged)) ?? merged
        closed = (try? values.decode(FinishedRule.self, forKey: .closed)) ?? closed
        readOnOwnActivity = (try? values.decode(Bool.self, forKey: .readOnOwnActivity)) ?? readOnOwnActivity
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(watching.map(\.rawValue).sorted(), forKey: .watching)
        try values.encode(other.map(\.rawValue).sorted(), forKey: .other)
        try values.encode(merged, forKey: .merged)
        try values.encode(closed, forKey: .closed)
        try values.encode(readOnOwnActivity, forKey: .readOnOwnActivity)
    }
}

struct Limit: Codable, Equatable, Sendable {
    var on: Bool
    var value: Double

    /// Zero when there's no limit.
    var effective: Double { on ? max(0, value) : 0 }
}

/// Settings for all repositories or for one. A nil value in a repository's follows all repositories'.
struct ReviewPolicy: Codable, Equatable, Sendable {
    /// List every open pull request. Repositories only.
    var follow: Bool?
    var followingSince: Date?

    var autoReviewDirect: Bool?
    var autoReviewTeam: Bool?
    var autoReviewOther: Bool?
    /// Where a pull request goes when it first appears.
    var startDirect: Attention?
    var startTeam: Attention?
    var startOther: Attention?
    var skipDraftPRs: Bool?
    var reReviewOnPush: Bool?

    var model: String?
    var effort: String?
    var budget: Limit?
    var timeLimit: Limit?

    /// Added to the review command.
    var instructions: String?

    var afterManual: Completion?
    var afterAuto: AutoCompletion?
    var requestChanges: RequestChangesRule?
    var approve: ApproveRule?
    var footer: String?
    /// Posts Claude's text as a quote below the user's words, unless the user chooses otherwise for a comment.
    var quoteClaude: Bool?

    var unreadRules: UnreadRules?

    static let builtIn = ReviewPolicy(
        autoReviewDirect: false, autoReviewTeam: false, autoReviewOther: false,
        startDirect: .watching, startTeam: .other, startOther: .other,
        skipDraftPRs: true, reReviewOnPush: false,
        model: "opus", effort: "high",
        budget: Limit(on: true, value: 5), timeLimit: Limit(on: true, value: 30),
        instructions: "",
        afterManual: .keep, afterAuto: .keep, requestChanges: .important, approve: .nits, footer: "", quoteClaude: true,
        unreadRules: UnreadRules())

    static let levels = ["low", "medium", "high", "xhigh", "max"]
    static let models = ["opus", "sonnet", "fable", "haiku"]

    /// The automatic reviews set here, or nil when they follow all repositories'.
    var autoReview: AutoReview? {
        get {
            guard autoReviewDirect != nil || autoReviewTeam != nil || autoReviewOther != nil else { return nil }
            return AutoReview(direct: autoReviewDirect ?? false, team: autoReviewTeam ?? false, other: autoReviewOther ?? false)
        }
        set {
            autoReviewDirect = newValue?.direct
            autoReviewTeam = newValue?.team
            autoReviewOther = newValue?.other
        }
    }

    /// What happens to an automatic review when it finishes, set here.
    var afterAutomatic: Completion? {
        get { afterAuto?.resolve(manual: .keep) }
        set { afterAuto = newValue.map(AutoCompletion.init) }
    }

    /// Clears everything but following.
    var reset: ReviewPolicy {
        ReviewPolicy(follow: follow, followingSince: followingSince)
    }
}

/// The settings that apply somewhere, combined from each level.
struct EffectivePolicy: Sendable {
    /// Least specific first. The first is `ReviewPolicy.builtIn`.
    let layers: [ReviewPolicy]

    subscript<T>(_ key: KeyPath<ReviewPolicy, T?>) -> T {
        for layer in layers.reversed() {
            if let value = layer[keyPath: key] { return value }
        }
        preconditionFailure("ReviewPolicy.builtIn has no value for \(key)")
    }

    var followed: Bool { layers.last { $0.follow != nil }?.follow ?? false }
    var followingSince: Date? { layers.last { $0.follow != nil }?.followingSince }

    var instructions: String {
        layers.compactMap { $0.instructions?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    func autoReview(_ kind: PRKind) -> Bool { self[kind.autoReviewKey] }
    func start(_ kind: PRKind) -> Attention { self[kind.startKey] }

    var autoReview: AutoReview {
        AutoReview(direct: self[\.autoReviewDirect], team: self[\.autoReviewTeam], other: self[\.autoReviewOther])
    }

    /// Reviews I start always wait for me to edit and post them.
    func completion(automatic: Bool) -> Completion {
        automatic ? self[\.afterAuto].resolve(manual: .keep) : .keep
    }

    var verdict: VerdictRules { VerdictRules(requestChanges: self[\.requestChanges], approve: self[\.approve]) }

    var unreadRules: UnreadRules { self[\.unreadRules] }

    func options(automatic: Bool) -> ReviewOptions {
        ReviewOptions(model: self[\.model], effort: self[\.effort], budget: self[\.budget], timeLimit: self[\.timeLimit],
                      focus: instructions, completion: completion(automatic: automatic), verdict: verdict,
                      quoteClaude: self[\.quoteClaude])
    }
}

/// The settings for one review.
struct ReviewOptions: Equatable, Sendable {
    var model: String
    var effort: String
    var budget: Limit
    var timeLimit: Limit
    /// Added to the review command, such as a question for Claude or something to look at closely.
    var focus: String
    var completion: Completion
    var verdict: VerdictRules
    var quoteClaude: Bool
}

enum GitHubAuthMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case tokens, ghCLI

    var id: String { rawValue }

    var label: String {
        switch self {
        case .tokens: "Personal access tokens (recommended)"
        case .ghCLI: "My GitHub CLI (gh) login"
        }
    }
}

/// A personal access token's settings. The token itself is kept in the keychain under `id`.
struct TokenEntry: Codable, Hashable, Identifiable, Sendable {
    var id = UUID().uuidString
    /// The user or organization whose repositories the token is for. Empty means any owner.
    var owner = ""
}

enum AppearanceMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

struct AppSettings: Codable, Equatable, Sendable {
    /// Zero means only when asked.
    var pollMinutes: Double = 5
    /// Pull requests I follow or have reviewed aren't listed unless updated within this many days. Zero lists them all.
    var watchDays = 30
    /// How long merged and closed pull requests stay in the Archive.
    var archiveDays = 30
    var maxConcurrent = 2
    var notify = true
    var appearance: AppearanceMode = .system

    var githubAuth: GitHubAuthMode = .tokens
    var githubTokens: [TokenEntry] = []

    var repoRoots: [String] = AppSettings.defaultRepoRoots
    var cloneDir = "~/Library/Application Support/PRPro/clones"
    var claudePath = ""
    var ghPath = ""
    var herdrPath = ""
    /// The review skill's instructions, when changed from PRPro's.
    var reviewInstructions: String?
    /// What earlier versions added after their fixed instructions, which are now PRPro's editable default.
    var skillInstructions = ""
    /// Where reviews I start run.
    var runIn = ReviewPlace.herdr

    /// Review settings for all repositories.
    var reviewDefaults = ReviewPolicy.builtIn
    /// Overrides keyed by owner/repo.
    var repos: [String: ReviewPolicy] = [:]

    static let pollChoices: [Double] = [0, 1, 2, 5, 10, 15, 30, 60]
    static let watchDayChoices = [7, 14, 30, 90, 0]
    static let archiveDayChoices = [0, 7, 30, 90]

    static func pollLabel(_ minutes: Double) -> String {
        switch minutes {
        case ...0: "Manually"
        case 1: "Every minute"
        case 60: "Every hour"
        default: "Every \(Int(minutes)) minutes"
        }
    }

    static var defaultRepoRoots: [String] {
        let candidates = ["~/repos", "~/src", "~/code", "~/Developer", "~/Projects", "~/git", "~/workspace"]
        let existing = candidates.filter { FileManager.default.fileExists(atPath: Tools.expand($0)) }
        return existing.isEmpty ? ["~"] : existing
    }

    /// Loads the saved settings, converting those saved by earlier versions.
    static func load() -> AppSettings {
        var settings = Store.load("settings.json", default: AppSettings())
        if let data = try? Data(contentsOf: Store.url("settings.json")),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any], raw["reviewDefaults"] == nil,
           let legacy = try? JSONDecoder().decode(LegacySettings.self, from: data) {
            settings.reviewDefaults = legacy.policy
        }
        settings.convertOlderSettings()
        settings.recordFollowStarts()
        return settings
    }

    /// Settings that earlier versions had and this one sets another way.
    private mutating func convertOlderSettings() {
        // Automatic reviews could finish the same way as reviews I start, which now always wait for me.
        if reviewDefaults.afterAuto == .same {
            reviewDefaults.afterAuto = AutoCompletion(reviewDefaults.afterManual ?? .keep)
        }
        for key in repos.keys where repos[key]!.afterAuto == .same {
            repos[key]!.afterAuto = AutoCompletion(policy(for: key)[\.afterManual])
        }
        // A focus for every review belongs with the skill's instructions.
        let focus = reviewDefaults.instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !focus.isEmpty {
            skillInstructions = [skillInstructions.trimmingCharacters(in: .whitespacesAndNewlines), focus]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        reviewDefaults.instructions = ""
        repos = repos.filter { $0.value != ReviewPolicy() }
        let added = skillInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !added.isEmpty {
            reviewInstructions = (reviewInstructions ?? ReviewPlugin.defaultInstructions) + "\n\n" + added
        }
        skillInstructions = ""
    }

    /// The review skill's instructions.
    var reviewInstructionsText: String { reviewInstructions ?? ReviewPlugin.defaultInstructions }
}

// MARK: - Repositories

/// Settings scopes are identified by "" for all repositories, or owner/repo.
extension AppSettings {
    func repoKey(_ slug: String) -> String? {
        repos.keys.first { $0.caseInsensitiveCompare(slug) == .orderedSame }
    }

    static func owner(of scope: String) -> String {
        String(scope.split(separator: "/").first ?? "")
    }

    /// The settings in force for a scope.
    func policy(for scope: String) -> EffectivePolicy {
        var layers = [ReviewPolicy.builtIn, reviewDefaults]
        if let key = repoKey(scope) { layers.append(repos[key]!) }
        return EffectivePolicy(layers: layers)
    }

    /// The settings a scope inherits.
    func inherited(by scope: String) -> EffectivePolicy {
        scope.isEmpty ? EffectivePolicy(layers: [.builtIn]) : policy(for: "")
    }

    /// The scope's own settings.
    func ownPolicy(_ scope: String) -> ReviewPolicy {
        if scope.isEmpty { return reviewDefaults }
        return repoKey(scope).flatMap { repos[$0] } ?? ReviewPolicy()
    }

    mutating func setOwnPolicy(_ policy: ReviewPolicy, for scope: String) {
        if scope.isEmpty {
            reviewDefaults = policy
        } else {
            repos[repoKey(scope) ?? scope] = policy
        }
        recordFollowStarts()
    }

    /// Repositories whose open pull requests are all listed.
    var followedScopes: [String] { sidebarRepos }

    /// Followed repositories, as the sidebar lists them.
    var sidebarRepos: [String] {
        repos.keys.filter { policy(for: $0).followed }.sorted { $0.lowercased() < $1.lowercased() }
    }

    /// Repositories with settings of their own, followed or not.
    var settingsRepos: [String] {
        repos.keys.sorted { $0.lowercased() < $1.lowercased() }
    }

    /// Notes when following started, so pull requests opened before then aren't new, nor reviewed automatically.
    mutating func recordFollowStarts() {
        for key in repos.keys {
            if repos[key]!.follow == true, repos[key]!.followingSince == nil { repos[key]!.followingSince = Date() }
            if repos[key]!.follow != true, repos[key]!.followingSince != nil { repos[key]!.followingSince = nil }
        }
    }
}

/// Settings as saved before they could vary by organization and repository.
private struct LegacySettings: Decodable {
    var autoReview: String?
    var skipDraftPRs: Bool?
    var reReviewOnPush: Bool?
    var afterReview: String?
    var model: String?
    var effort: String?
    var maxBudgetUSD: Double?
    var timeoutMinutes: Double?
    var extraInstructions: String?
    var footer: String?

    var policy: ReviewPolicy {
        var policy = ReviewPolicy.builtIn
        if let autoReview {
            policy.autoReviewDirect = autoReview != "off"
            policy.autoReviewTeam = autoReview == "all"
        }
        policy.skipDraftPRs = skipDraftPRs ?? policy.skipDraftPRs
        policy.reReviewOnPush = reReviewOnPush ?? policy.reReviewOnPush
        switch afterReview {
        case "pending": policy.afterAuto = .pending
        case "post":
            policy.afterAuto = .submit
            policy.requestChanges = .never
            policy.approve = .never
        default: break
        }
        policy.model = model ?? policy.model
        policy.effort = effort ?? policy.effort
        if let maxBudgetUSD { policy.budget = Limit(on: maxBudgetUSD > 0, value: maxBudgetUSD > 0 ? maxBudgetUSD : 5) }
        if let timeoutMinutes { policy.timeLimit = Limit(on: timeoutMinutes > 0, value: timeoutMinutes > 0 ? timeoutMinutes : 30) }
        policy.instructions = extraInstructions ?? policy.instructions
        policy.footer = footer ?? policy.footer
        return policy
    }
}
