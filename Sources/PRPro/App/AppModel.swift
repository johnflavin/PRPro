import SwiftUI

struct RepoEntry: Identifiable, Hashable {
    var slug: String
    var path: String
    var id: String { slug }
}

/// Lists kept by earlier versions, brought into the tracked pull requests by the first check.
private struct LegacyLists {
    var ignored: Set<String> = []
    var added: [PRKey] = []
    var unread: Set<String> = []

    /// Nil when there's nothing to bring over.
    static func load() -> LegacyLists? {
        struct Inbox: Codable { var unread: [String] = [] }
        let fm = FileManager.default
        let names = ["ignored.json", "added.json", "inbox.json"]
        guard names.contains(where: { fm.fileExists(atPath: Store.url($0).path) }) else { return nil }
        return LegacyLists(ignored: Set(Store.load("ignored.json", default: [String: Date]()).keys),
                           added: Store.load("added.json", default: [PullRequest]()).map(\.key),
                           unread: Set(Store.load("inbox.json", default: Inbox()).unread))
    }
}

@MainActor
@Observable
final class AppModel {
    var settings: AppSettings {
        didSet { if settings != oldValue { settingsChanged(from: oldValue) } }
    }
    /// Newest first.
    var reviews: [Review] {
        didSet { scheduleSave() }
    }
    /// Tracked pull requests by ID.
    var tracked: [String: TrackedPR] = [:] {
        didSet { scheduleSave() }
    }
    var conversations: [String: Conversation] = [:]
    var conversationErrors: [String: String] = [:]
    var loadingConversations: Set<String> = []
    var showingAddPR = false
    /// Asks Settings → Repositories to open the Add Repository window.
    var addingRepository = false
    /// When each token in use expires, by token.
    var tokenExpiries: [String: Date] = [:]
    var viewer = ""
    var lastPoll: Date?
    var pollError: String?
    var isPolling = false

    var mailbox: Mailbox = Mailbox(rawValue: UserDefaults.standard.string(forKey: "mailbox") ?? "") ?? .watching {
        didSet { UserDefaults.standard.set(mailbox.rawValue, forKey: "mailbox") }
    }
    var filter: ListFilter = ListFilter(rawValue: UserDefaults.standard.string(forKey: "filter") ?? "") ?? .all {
        didSet { UserDefaults.standard.set(filter.rawValue, forKey: "filter") }
    }
    var searchText = ""
    /// Each list's order other than by activity, by mailbox.
    private var sorts = UserDefaults.standard.dictionary(forKey: "listSorts") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(sorts, forKey: "listSorts") }
    }
    /// The current list's order.
    var sort: ListSort {
        get { sorts[mailbox.rawValue].flatMap(ListSort.init(rawValue:)) ?? .activity }
        set { sorts[mailbox.rawValue] = newValue == .activity ? nil : newValue.rawValue }
    }
    var selection: String? = UserDefaults.standard.string(forKey: "selection") {
        didSet {
            guard selection != oldValue else { return }
            UserDefaults.standard.set(selection, forKey: "selection")
            keptUnread = nil
            if let selection {
                markSeen(selection)
                loadConversation(selection)
            }
        }
    }
    var repos: [RepoEntry] = []
    /// The pull request showing the Review with Options card.
    var optionsFor: String?
    /// Asks the detail view to scroll to the review card; changes with each request.
    var draftScrollRequest = UUID()
    /// Reviews whose herdr tab is being opened for a discussion.
    var openingHerdr: Set<UUID> = []

    let locator = RepoLocator()
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var followTask: Task<Void, Never>?
    /// The draft file last read for each review, to tell when Claude submits a new one.
    @ObservationIgnored private var draftFiles: [UUID: Data] = [:]
    /// The last change to checkouts. Each waits for the one before, so a discarded review's checkout is gone before
    /// the next review of the pull request makes its own.
    @ObservationIgnored private var checkoutChanges: Task<Void, Never>?
    @ObservationIgnored private var credentials: GitHubCredentials?
    @ObservationIgnored private var diffIndexes: [String: DiffIndex] = [:]
    @ObservationIgnored private var renderedMarkdown: [String: String] = [:]
    /// The selected pull request, when I marked it unread while viewing it.
    @ObservationIgnored private var keptUnread: String?
    /// False until the first check, when nothing has been tracked before.
    @ObservationIgnored private var hasChecked: Bool
    @ObservationIgnored private var legacy: LegacyLists?
    @ObservationIgnored private var pollAgain = false
    /// Asks the next check to refresh ignored pull requests too.
    @ObservationIgnored private var pollEverything = false
    /// Incremented when the GitHub sign-in settings change, so checks begun before then are discarded.
    @ObservationIgnored private var authGeneration = 0
    @ObservationIgnored private var editingAuth = false
    /// When the sign-in settings changed without a check since.
    @ObservationIgnored private var authChangedAt: Date?

    init() {
        settings = AppSettings.load()
        reviews = Store.load("reviews.json", default: [Review]()).map { review in
            var review = review
            for i in review.comments.indices { review.comments[i].upgrade() }
            return review
        }
        hasChecked = FileManager.default.fileExists(atPath: Store.url("tracked.json").path)
        let file = Store.load("tracked.json", default: TrackedFile())
        tracked = Dictionary(file.prs.map { ($0.id, $0) }) { first, _ in first }
        viewer = file.viewer
        lastPoll = file.checkedAt
        if case .repo(let slug) = mailbox, !settings.sidebarRepos.contains(slug) { mailbox = .watching }
        if !hasChecked { legacy = LegacyLists.load() }
        recoverAfterLaunch()
        pruneArchive()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        // Coming back to the app counts as seeing the pull request on screen.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, let selection = self.selection { self.markSeen(selection) }
            }
        }
        if settings.notify { Notifier.requestAuthorization() }
        applyAppearance()
        DebugHooks.install(model: self)
        startPolling()
        installPlugin()
        followReviews()
        if let selection { loadConversation(selection) }
    }

    // MARK: - Lists

    /// The pull requests in a mailbox, most recently active first.
    func items(in mailbox: Mailbox) -> [TrackedPR] {
        let items = mailbox == .claudeReviews
            ? tracked.values.filter { activeReview($0.id) != nil }
            : tracked.values.filter { mailbox.contains($0) }
        return items.sorted { $0.lastActivityAt > $1.lastActivityAt }
    }

    /// The pull requests shown in the list, in order: those in the mailbox that pass the filter and search.
    var visible: [TrackedPR] {
        let words = searchText.lowercased().split(separator: " ").map(String.init)
        let shown = items(in: mailbox).filter { item in
            guard filter.contains(item) else { return false }
            let text = "\(item.pr.title) \(item.pr.key.slug) #\(item.pr.key.number) \(item.pr.author)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
        guard sort == .number else { return shown }
        return shown.sorted { a, b in
            let (repoA, repoB) = (a.pr.key.slug.lowercased(), b.pr.key.slug.lowercased())
            return repoA == repoB ? a.pr.key.number > b.pr.key.number : repoA < repoB
        }
    }

    func unreadCount(_ mailbox: Mailbox) -> Int {
        if mailbox == .claudeReviews { return items(in: mailbox).count }
        return tracked.values.filter { $0.unread && mailbox.contains($0) }.count
    }

    /// The latest review of the pull request made here.
    func latestReview(_ id: String) -> Review? { reviews.first { $0.pr.id == id } }

    func review(_ id: UUID) -> Review? { reviews.first { $0.id == id } }

    /// The lines of the review's diff, for showing where comments go.
    func diffIndex(for review: Review) -> DiffIndex? {
        guard let path = review.workspace?.rawDiffPath else { return nil }
        if let index = diffIndexes[path] { return index }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let index = DiffIndex(path: path)
        diffIndexes[path] = index
        return index
    }

    func binding(for id: UUID) -> Binding<Review>? {
        guard let current = review(id) else { return nil }
        return Binding(
            get: { [weak self] in self?.review(id) ?? current },
            set: { [weak self] new in self?.update(id) { $0 = new } }
        )
    }

    // MARK: - Read, unread and attention

    private func markSeen(_ id: String) {
        guard keptUnread != id, let item = tracked[id] else { return }
        let seen = item.seenThrough
        guard item.unread || item.seenAt.map({ $0 < seen }) ?? true else { return }
        tracked[id]?.unread = false
        tracked[id]?.seenAt = seen
    }

    /// Marking the pull request on screen unread keeps it unread until I leave it.
    func setUnread(_ id: String, _ unread: Bool) {
        guard var item = tracked[id] else { return }
        item.unread = unread
        if unread {
            if id == selection { keptUnread = id }
        } else {
            item.seenAt = item.seenThrough
            if keptUnread == id { keptUnread = nil }
        }
        tracked[id] = item
    }

    func hasUnread(_ mailbox: Mailbox) -> Bool { items(in: mailbox).contains { $0.unread } }

    func markAllRead(_ mailbox: Mailbox) {
        let unread = items(in: mailbox).filter(\.unread)
        guard !unread.isEmpty else { return }
        var all = tracked
        for item in unread {
            all[item.id]?.unread = false
            all[item.id]?.seenAt = item.seenThrough
        }
        if let kept = keptUnread, all[kept]?.unread == false { keptUnread = nil }
        tracked = all
    }

    func toggleWatching(_ id: String) {
        guard let item = tracked[id] else { return }
        setAttention(id, item.attention == .watching ? .other : .watching)
    }

    func toggleIgnored(_ id: String) {
        guard let item = tracked[id] else { return }
        if item.attention == .ignored {
            let start = startAttention(item.reasons, slug: item.pr.key.slug)
            setAttention(id, start == .ignored ? .other : start)
        } else {
            setAttention(id, .ignored)
        }
    }

    /// Selects the next pull request in the list if this one leaves it.
    func setAttention(_ id: String, _ attention: Attention) {
        keepingPlace(id) {
            guard var item = tracked[id] else { return }
            item.attention = attention
            item.attentionChosen = true
            if attention == .ignored {
                item.ignoredRequestAt = item.status.lastRequestAt ?? Date()
                item.unread = false
            } else {
                item.ignoredRequestAt = nil
            }
            tracked[id] = item
        }
    }

    private func keepingPlace(_ id: String, _ change: () -> Void) {
        let before = visible.map(\.id)
        change()
        guard selection == id, let index = before.firstIndex(of: id) else { return }
        let after = Set(visible.map(\.id))
        guard !after.contains(id) else { return }
        selection = before[(index + 1)...].first { after.contains($0) } ?? before[..<index].last { after.contains($0) }
    }

    /// Where a pull request goes when it first appears, or when it's listed for new reasons.
    private func startAttention(_ reasons: Set<TrackReason>, slug: String) -> Attention {
        let policy = settings.policy(for: slug)
        return reasons.map { reason -> Attention in
            switch reason {
            case .authored, .added: .watching
            case .requested: .watching
            case .teamRequested: policy.start(.team)
            case .followed: policy.start(.other)
            case .reviewed: .other
            }
        }.max() ?? .other
    }

    // MARK: - Checking GitHub

    /// Checks now, then on the configured interval. With no interval, checks only when asked.
    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            await self?.poll()
            while !Task.isCancelled {
                guard let minutes = self?.settings.pollMinutes, minutes > 0 else { return }
                try? await Task.sleep(for: .seconds(minutes * 60))
                if Task.isCancelled { return }
                await self?.poll()
            }
        }
    }

    /// Checks every tracked pull request and reloads the conversation on screen.
    func checkNow() {
        pollEverything = true
        if let selection { loadConversation(selection) }
        Task { await poll() }
    }

    func poll() async {
        if isPolling {
            pollAgain = true
            return
        }
        // While the GitHub settings are being edited, wait for them to settle.
        if editingAuth, let changed = authChangedAt, Date().timeIntervalSince(changed) < 600 { return }
        isPolling = true
        let everything = pollEverything
        pollEverything = false
        let generation = authGeneration
        let settings = settings
        do {
            let credentials = try await GitHubCredentials.resolve(settings)
            let github = GitHub(credentials: credentials)
            let result = try await github.search(follow: settings.followedScopes, days: settings.watchDays)
            // Open pull requests the searches didn't find, except ignored ones refreshed in the last few hours unless
            // checking everything.
            let recent = Date().addingTimeInterval(-6 * 3600)
            let stale = tracked.values.filter { item in
                item.isOpen && result.found[item.id] == nil
                    && (everything || item.attention != .ignored || item.refreshedAt < recent)
            }
            let refreshed = await github.refresh(stale.map { ($0.nodeID, $0.pr.key.owner) })
            var legacyAdded: [FetchedPR] = []
            for key in legacy?.added ?? [] where !result.found.keys.contains(where: { $0.caseInsensitiveCompare(key.id) == .orderedSame }) {
                if let fetched = try? await github.lookUp(key) { legacyAdded.append(fetched) }
            }
            if generation == authGeneration {
                self.credentials = credentials
                noteTokenExpiries(credentials)
                apply(result, refreshed: refreshed, checked: Set(stale.map(\.id)), legacyAdded: legacyAdded)
                await syncPendingReviews(github: github)
                prefetchConversations()
                autoQueue()
            } else {
                pollAgain = true
            }
        } catch {
            if generation == authGeneration {
                pollError = error.localizedDescription
            } else {
                pollAgain = true
            }
        }
        isPolling = false
        if pollAgain {
            pollAgain = false
            await poll()
        }
    }

    private func apply(_ result: GitHub.SearchResult, refreshed: [String: FetchedPR], checked: Set<String>, legacyAdded: [FetchedPR]) {
        let now = Date()
        let complete = result.warnings.isEmpty
        let firstCheck = !hasChecked
        let legacy = legacy
        viewer = result.viewer
        var all = tracked
        var news: [(title: String, body: String)] = []

        /// Changes of status found by this check.
        var changes: [String: Set<UnreadEvent>] = [:]

        func requestedEvents(_ reasons: Set<TrackReason>) -> Set<UnreadEvent> {
            var events: Set<UnreadEvent> = []
            if reasons.contains(.requested) { events.insert(.requested) }
            if reasons.contains(.teamRequested) { events.insert(.teamRequested) }
            return events
        }

        func isViewer(_ login: String) -> Bool { login.caseInsensitiveCompare(result.viewer) == .orderedSame }

        /// When I last did something other than merge or close.
        func ownActivity(_ item: TrackedPR) -> Date? {
            (item.status.events ?? []).filter { isViewer($0.actor) && $0.unreadEvent != nil }.map(\.at).max()
        }

        func newItem(_ fetched: FetchedPR, reasons: Set<TrackReason>) -> TrackedPR {
            let slug = fetched.pr.key.slug
            var reasons = reasons
            if legacy?.added.contains(where: { $0.id.caseInsensitiveCompare(fetched.pr.id) == .orderedSame }) == true {
                reasons.insert(.added)
            }
            var item = TrackedPR(pr: fetched.pr, nodeID: fetched.nodeID, status: fetched.status, reasons: reasons,
                                 attention: startAttention(reasons, slug: slug))
            if let legacy {
                if legacy.ignored.contains(item.id) {
                    item.attention = .ignored
                    item.attentionChosen = true
                    item.ignoredRequestAt = item.status.lastRequestAt ?? now
                }
                item.unread = legacy.unread.contains(item.id) && item.attention != .ignored
            } else if !firstCheck {
                let policy = settings.policy(for: slug)
                let events = policy.unreadRules.events(for: item.attention)
                // Pull requests opened before I followed their repository aren't new, nor are my own.
                let opened = reasons.contains(.followed) && !reasons.contains(.authored)
                    && (fetched.pr.createdAt ?? .distantPast) >= (policy.followingSince ?? .distantFuture)
                let requested = requestedEvents(reasons)
                item.unread = !requested.isDisjoint(with: events) || (opened && events.contains(.opened))
                if item.unread && (item.attention == .watching || !requested.isEmpty) {
                    news.append((requested.isEmpty ? "New pull request" : "Review requested", "\(item.id): \(item.pr.title)"))
                }
            }
            item.seenAt = item.unread ? nil : now
            item.ownActivityAt = ownActivity(item) ?? Date(timeIntervalSince1970: 0)
            return item
        }

        for (id, found) in result.found {
            guard var item = all[id] else {
                all[id] = newItem(found.fetched, reasons: found.reasons)
                continue
            }
            let gained = found.reasons.subtracting(item.reasons)
            changes[id] = item.update(found.fetched)
            item.reasons = found.reasons.union(item.reasons.intersection([.added]))
            if !gained.isEmpty && !firstCheck && item.attention != .ignored {
                let start = startAttention(gained, slug: item.pr.key.slug)
                if !item.attentionChosen && start > item.attention { item.attention = start }
                let events = settings.policy(for: item.pr.key.slug).unreadRules.events(for: item.attention)
                if !requestedEvents(gained).isDisjoint(with: events) {
                    item.unread = true
                    news.append(("Review requested", "\(item.id): \(item.pr.title)"))
                }
            }
            all[id] = item
        }
        for fetched in legacyAdded where all[fetched.pr.id] == nil {
            all[fetched.pr.id] = newItem(fetched, reasons: [.added])
        }
        for id in checked {
            guard var item = all[id], let fetched = refreshed[item.nodeID] else { continue }
            changes[id, default: []].formUnion(item.update(fetched))
            // Only pull requests I added stay listed for no other reason.
            if complete { item.reasons.formIntersection([.added]) }
            if complete && item.isOpen && item.reasons.isEmpty && !item.attentionChosen {
                all[id] = nil
            } else {
                all[id] = item
            }
        }

        for id in all.keys {
            var item = all[id]!
            let rules = settings.policy(for: item.pr.key.slug).unreadRules
            // A review requested again since I ignored the pull request brings it back.
            if item.attention == .ignored, item.isOpen, !item.reasons.isDisjoint(with: [.requested, .teamRequested]),
               let requestedAt = item.status.lastRequestAt, requestedAt > (item.ignoredRequestAt ?? .distantFuture) {
                let start = startAttention(item.reasons, slug: item.pr.key.slug)
                if start != .ignored {
                    item.attention = start
                    item.attentionChosen = false
                    item.ignoredRequestAt = nil
                    if !requestedEvents(item.reasons).isDisjoint(with: rules.events(for: start)) {
                        item.unread = true
                        news.append(("Review requested again", "\(item.id): \(item.pr.title)"))
                    }
                }
            }
            // What I do on GitHub after a check shows I've seen everything before it.
            let mine = ownActivity(item)
            if let mine, let known = item.ownActivityAt, mine > known, rules.readOnOwnActivity, keptUnread != id {
                item.seenAt = max(item.seenAt ?? .distantPast, mine)
                if mine >= (item.status.lastRequestAt ?? .distantPast) { item.unread = false }
            }
            if item.status.events != nil { item.ownActivityAt = mine ?? item.ownActivityAt ?? Date(timeIntervalSince1970: 0) }

            let events = rules.events(for: item.attention)
            /// What makes it unread now, for a notification.
            var reasons: [(title: String, at: Date)] = changes[id, default: []].intersection(events).map { ($0.title, now) }
            // Merging or closing, unless it was my doing.
            if !item.isOpen, let closedAt = item.status.closedAt, (item.seenAt ?? .distantPast) < closedAt {
                let closing = item.status.events?.last { $0.kind == .merged || $0.kind == .closed }
                switch item.status.state == .merged ? rules.merged : rules.closed {
                case .read:
                    item.unread = false
                    item.seenAt = closedAt
                case .unread:
                    if item.attention != .ignored, closing.map({ !isViewer($0.actor) }) ?? true {
                        reasons.append((closing?.summary(viewer: viewer) ?? (item.status.state == .merged ? "Merged" : "Closed"), closedAt))
                    }
                case .leave: break
                }
            }
            for event in item.status.events ?? [] where event.at > (item.seenAt ?? .distantPast) && !isViewer(event.actor) {
                guard let kind = event.unreadEvent, events.contains(kind), event.byBot != true || events.contains(.bots) else { continue }
                reasons.append((event.summary(viewer: viewer), event.at))
            }
            if !reasons.isEmpty {
                if id == selection && keptUnread != id && NSApp.isActive {
                    item.seenAt = item.seenThrough
                    item.unread = false
                } else if !item.unread {
                    item.unread = true
                    if item.attention == .watching, let latest = reasons.max(by: { $0.at < $1.at }) {
                        news.append((latest.title, "\(item.id): \(item.pr.title)"))
                    }
                }
            }
            all[id] = item
        }

        tracked = all
        pruneArchive()
        lastPoll = now
        pollError = complete ? nil : result.warnings.joined(separator: "\n")
        if complete {
            hasChecked = true
            if legacy != nil {
                self.legacy = nil
                for name in ["ignored.json", "added.json", "inbox.json", "requested.json"] {
                    try? FileManager.default.removeItem(at: Store.url(name))
                }
            }
        }
        saveNow()
        guard settings.notify, !firstCheck, !news.isEmpty else { return }
        if news.count > 3 {
            Notifier.post(title: "\(news.count) pull request updates", body: news.map(\.body).joined(separator: "\n"))
        } else {
            for note in news { Notifier.post(title: note.title, body: note.body) }
        }
    }

    /// Drops merged and closed pull requests that have been in the Archive longer than the settings keep them.
    private func pruneArchive() {
        let cutoff = Date().addingTimeInterval(-Double(settings.archiveDays) * 24 * 3600)
        let expired = tracked.values.filter { !$0.isOpen && ($0.status.closedAt ?? $0.refreshedAt) <= cutoff }.map(\.id)
        guard !expired.isEmpty else { return }
        for id in expired { tracked[id] = nil }
        if let selection, tracked[selection] == nil { self.selection = nil }
    }

    private func autoQueue() {
        for item in tracked.values where item.isOpen && item.attention != .ignored {
            guard let kind = item.kind else { continue }
            let pr = item.pr
            let policy = settings.policy(for: pr.key.slug)
            guard policy.autoReview(kind) else { continue }
            // Only pull requests opened since following began, so starting to follow doesn't review everything.
            if kind == .other {
                guard let since = policy.followingSince, let created = pr.createdAt, created >= since else { continue }
            }
            if policy[\.skipDraftPRs] && pr.isDraft { continue }
            let existing = reviews.filter { $0.pr.key == pr.key }
            if existing.contains(where: { $0.status.isActive || $0.status.isUnsent }) { continue }
            if existing.contains(where: { $0.pr.headSha == pr.headSha }) { continue }
            if !existing.isEmpty && !policy[\.reReviewOnPush] { continue }
            startReview(pr, options: policy.options(automatic: true), automatic: true)
        }
    }

    /// Picks up edits, submission or deletion on GitHub of reviews sent as pending.
    private func syncPendingReviews(github: GitHub) async {
        for review in reviews where review.status == .pending {
            do {
                var nodeID = review.postedReviewID
                if nodeID == nil, let url = review.postedURL {
                    nodeID = try await github.reviewNodeID(review.pr.key, url: url)
                }
                guard let nodeID else { continue }
                let posted = try await github.postedReview(review.pr.key, nodeID: nodeID)
                guard posted == nil || posted != review.onGitHub || review.postedReviewID == nil else { continue }
                update(review.id) {
                    guard $0.status == .pending else { return }
                    $0.postedReviewID = nodeID
                    $0.sync(posted)
                }
            } catch {
                continue
            }
        }
    }

    private func gitHub() async throws -> GitHub {
        if credentials == nil { credentials = try await GitHubCredentials.resolve(settings) }
        return GitHub(credentials: credentials!)
    }

    // MARK: - Conversations

    /// Shows the saved copy of the conversation, if any, while loading it again.
    func loadConversation(_ id: String) {
        guard tracked[id] != nil, !loadingConversations.contains(id) else { return }
        if conversations[id] == nil { conversations[id] = ConversationCache.load(id) }
        Task { await fetchConversation(id) }
    }

    private func fetchConversation(_ id: String) async {
        guard let key = tracked[id]?.pr.key, !loadingConversations.contains(id) else { return }
        loadingConversations.insert(id)
        defer { loadingConversations.remove(id) }
        do {
            let (fetched, conversation) = try await gitHub().conversation(key)
            conversations[id] = conversation
            conversationErrors[id] = nil
            ConversationCache.save(conversation, id)
            guard tracked[id] != nil else { return }
            tracked[id]?.update(fetched)
            if id == selection { markSeen(id) }
        } catch {
            conversationErrors[id] = error.localizedDescription
        }
    }

    /// Loads conversations of watched pull requests that changed since they were last loaded, so they're ready to read.
    private func prefetchConversations() {
        let due = items(in: .watching).filter { item in
            let fetchedAt = (conversations[item.id] ?? ConversationCache.load(item.id))?.fetchedAt ?? .distantPast
            return fetchedAt < item.pr.updatedAt
        }
        Task {
            for item in due.prefix(10) { await fetchConversation(item.id) }
        }
    }

    // MARK: - Added pull requests

    /// Adds a pull request by URL or owner/repo#number and selects it.
    func addPullRequest(_ text: String) async throws {
        guard let key = PRKey(text) else {
            throw GitHubError(message: "Enter a pull request URL or owner/repo#number.")
        }
        let fetched = try await gitHub().lookUp(key)
        let id = fetched.pr.id
        var item = tracked[id] ?? TrackedPR(pr: fetched.pr, nodeID: fetched.nodeID, status: fetched.status, reasons: [], attention: .watching)
        item.update(fetched)
        item.reasons.insert(.added)
        if item.attention != .watching {
            item.attention = .watching
            item.attentionChosen = true
            item.ignoredRequestAt = nil
        }
        item.unread = false
        item.seenAt = Date()
        tracked[id] = item
        if !mailbox.contains(item) || !filter.contains(item) {
            mailbox = item.isOpen ? .watching : .archive
            filter = .all
        }
        searchText = ""
        selection = id
    }

    /// Stops listing a pull request I added, unless it's listed for another reason.
    func removeAdded(_ id: String) {
        keepingPlace(id) {
            guard var item = tracked[id] else { return }
            item.reasons.remove(.added)
            tracked[id] = item.reasons.isEmpty ? nil : item
        }
    }

    // MARK: - Repositories

    /// Follows a repository, listing every open pull request in it.
    func addRepository(_ slug: String) {
        var policy = settings.ownPolicy(slug)
        policy.follow = true
        settings.setOwnPolicy(policy, for: slug)
    }

    /// Opens Settings → Repositories with the Add Repository window.
    func showAddRepository() {
        UserDefaults.standard.set(SettingsTab.repositories.rawValue, forKey: SettingsTab.key)
        addingRepository = true
        Self.openSettings()
    }

    /// Opens Settings → Repositories at the repository, giving it settings of its own if it has none.
    func showRepositorySettings(_ slug: String) {
        if settings.repoKey(slug) == nil { settings.repos[slug] = ReviewPolicy() }
        UserDefaults.standard.set(settings.repoKey(slug) ?? slug, forKey: RepositorySettings.selectionKey)
        UserDefaults.standard.set(SettingsTab.repositories.rawValue, forKey: SettingsTab.key)
        Self.openSettings()
    }

    /// Chooses the app menu's Settings… item, which also works where SwiftUI's openSettings isn't available.
    static func openSettings() {
        NSApp.activate()
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command })
        else { return }
        menu.performActionForItem(at: index)
    }

    /// Stops listing every pull request in a repository. Its other settings stay.
    func unfollowRepository(_ slug: String) {
        guard let key = settings.repoKey(slug) else { return }
        var updated = settings
        var policy = updated.ownPolicy(key)
        policy.follow = updated.inherited(by: key).followed ? false : nil
        policy.followingSince = nil
        if policy == ReviewPolicy() {
            updated.repos[key] = nil
        } else {
            updated.setOwnPolicy(policy, for: key)
        }
        settings = updated
    }

    /// Stops following a repository and removes its settings.
    func removeRepository(_ slug: String) {
        if let key = settings.repoKey(slug) { settings.repos[key] = nil }
    }

    /// The owner/repo as GitHub names it, checking that it exists and the token can see it.
    func lookUpRepository(_ slug: String) async throws -> String {
        try await gitHub().canonicalName(slug)
    }

    /// Repositories on GitHub whose names match the text.
    func searchRepositories(_ text: String) async throws -> [String] {
        try await gitHub().searchRepositories(text)
    }

    /// Repositories seen in pull requests and local clones that aren't followed yet.
    var repoSuggestions: [String] {
        let slugs = Set((tracked.values.map(\.pr) + reviews.map(\.pr)).map(\.key.slug) + repos.map(\.slug))
        return slugs.filter { !settings.policy(for: $0).followed }.sorted { $0.lowercased() < $1.lowercased() }
    }

    // MARK: - GitHub sign-in

    /// Records when the tokens expire, and warns once a day about any expiring within a week.
    private func noteTokenExpiries(_ credentials: GitHubCredentials) {
        var expiries: [String: Date] = [:]
        for token in credentials.allTokens {
            expiries[token] = TokenExpiry.date(for: token)
        }
        if expiries != tokenExpiries { tokenExpiries = expiries }
        guard settings.notify else { return }
        let defaults = UserDefaults.standard
        var warned = defaults.dictionary(forKey: "tokenExpiryWarnings") as? [String: Date] ?? [:]
        for entry in credentials.entries {
            guard let expiry = expiries[entry.token], expiry.timeIntervalSinceNow < 7 * 24 * 3600 else { continue }
            let name = entry.owner.isEmpty ? "Any owner" : entry.owner
            if let last = warned[name], Calendar.current.isDateInToday(last) { continue }
            warned[name] = Date()
            let when = expiry < Date() ? "has expired" : "expires \(expiry.formatted(.relative(presentation: .named)))"
            Notifier.post(title: "GitHub token expiring", body: "The token for \(name) \(when).")
        }
        defaults.set(warned, forKey: "tokenExpiryWarnings")
    }

    /// Call when a token in the keychain changes. Settings changes call it themselves.
    func githubAuthChanged() {
        authGeneration += 1
        credentials = nil
        pollError = nil
        authChangedAt = Date()
        if !editingAuth { refreshAfterAuthChange() }
    }

    /// Checks GitHub are held while the sign-in settings are being edited, then run once editing ends.
    func setEditingAuth(_ editing: Bool) {
        editingAuth = editing
        if !editing { refreshAfterAuthChange() }
    }

    func authTestSucceeded() {
        refreshAfterAuthChange()
    }

    private func refreshAfterAuthChange() {
        guard authChangedAt != nil else { return }
        authChangedAt = nil
        Task { await poll() }
    }

    // MARK: - Reviews

    /// The settings a review of the pull request starts with.
    func reviewOptions(for pr: PullRequest, automatic: Bool = false) -> ReviewOptions {
        settings.policy(for: pr.key.slug).options(automatic: automatic)
    }

    /// The review shown at the end of the pull request's conversation: one being set up, running, drafted, or
    /// pending on GitHub, or one that failed.
    func activeReview(_ id: String) -> Review? {
        guard let review = latestReview(id) else { return nil }
        switch review.status {
        case .queued, .preparing, .running, .drafted, .posting, .pending, .failed: return review
        case .posted, .dismissed: return nil
        }
    }

    func canStartReview(_ item: TrackedPR?) -> Bool {
        guard let item, item.isOpen else { return false }
        return !(latestReview(item.id)?.status.isActive ?? false)
    }

    /// Starts a review with the settings for its repository, in herdr when it's running.
    func quickReview(_ item: TrackedPR) {
        guard canStartReview(item) else { return }
        optionsFor = nil
        startReview(item.pr, options: reviewOptions(for: item.pr))
        draftScrollRequest = UUID()
    }

    func showReviewOptions(_ item: TrackedPR) {
        guard canStartReview(item) else { return }
        optionsFor = item.id
        draftScrollRequest = UUID()
    }

    /// Starts a review. Without a command, Claude runs `/prpro:review` at the options' level and focus, where the settings
    /// say unless told otherwise. Automatic reviews, and those in the background, wait for a free place among the
    /// reviews at once.
    func startReview(_ pr: PullRequest, options: ReviewOptions, command: String? = nil, place: ReviewPlace? = nil,
                     automatic: Bool = false) {
        for review in reviews where review.pr.key == pr.key && [.drafted, .failed].contains(review.status) {
            dismiss(review.id)
        }
        let command = command ?? ReviewPlugin.command(level: options.effort, number: pr.key.number, focus: options.focus)
        let review = Review(pr: pr, options: options, command: command, place: place ?? settings.runIn, automatic: automatic)
        reviews.insert(review, at: 0)
        if review.waitsForPlace {
            pump()
        } else {
            launch(review.id)
        }
    }

    /// Starts the review over, the same way.
    func reviewAgain(_ id: UUID) {
        guard let review = review(id), let item = tracked[review.pr.id], item.isOpen else { return }
        var options = reviewOptions(for: item.pr, automatic: review.automatic)
        options.effort = review.effort
        startReview(item.pr, options: options, command: review.command, place: review.place)
        draftScrollRequest = UUID()
    }

    /// Stops a review that's running. A review in herdr loses its tab.
    func cancel(_ id: UUID) {
        guard let review = review(id) else { return }
        if let tab = review.herdr, review.status == .running, let herdr = Herdr.locate(settings) {
            Task { await herdr.close(tab) }
            update(id) {
                $0.herdr = nil
                $0.agentStatus = nil
                $0.status = .failed
                $0.error = "You stopped it."
            }
            cleanupWorkspace(id)
        } else if let task = tasks[id] {
            task.cancel()
        } else {
            update(id) { if $0.status == .queued { $0.status = .failed; $0.error = "You stopped it." } }
        }
    }

    /// Discards the review, closing its herdr tab.
    func dismiss(_ id: UUID) {
        if let task = tasks[id] { task.cancel() }
        closeHerdrTab(id)
        update(id) { $0.status = .dismissed }
        cleanupWorkspace(id)
    }

    /// Posts the draft. A nil event creates a pending review on GitHub instead.
    func post(_ id: UUID, event: ReviewEvent?, notify: Bool = false) {
        guard let review = review(id), review.status == .drafted else { return }
        update(id) { $0.status = .posting; $0.error = nil }
        let footer = settings.policy(for: review.pr.key.slug)[\.footer]
        let settings = settings
        Task {
            do {
                let credentials = try await GitHubCredentials.resolve(settings)
                let outcome = try await Poster.post(review, event: event, footer: footer, github: GitHub(credentials: credentials))
                update(id) {
                    $0.status = event == nil ? .pending : .posted
                    $0.postedURL = outcome.url
                    $0.postedReviewID = outcome.reviewID
                    $0.postedBody = outcome.body
                    $0.postedEvent = event
                    $0.postedNote = outcome.note
                }
                closeHerdrTab(id)
                cleanupWorkspace(id)
                if notify && settings.notify {
                    let how = event.map { "Posted (\($0.label.lowercased()))" } ?? "Sent as a pending review"
                    Notifier.post(title: how, body: "\(review.pr.key.id): \(review.pr.title)")
                }
                await poll()
                loadConversation(review.pr.id)
            } catch {
                update(id) { $0.status = .drafted; $0.error = "Couldn't post: \(error.localizedDescription)" }
                if notify && settings.notify {
                    Notifier.post(title: "Couldn't post a review", body: "\(review.pr.key.id): \(error.localizedDescription)")
                }
            }
        }
    }

    func showInHerdr(_ id: UUID) {
        guard let tab = review(id)?.herdr, let herdr = Herdr.locate(settings) else { return }
        Task { await herdr.show(tab) }
    }

    /// Continues a background review's Claude session in a herdr tab, where Claude can revise the draft.
    func discussInHerdr(_ id: UUID) {
        guard let review = review(id), review.herdr == nil, let workspace = review.workspace, workspace.hasCheckout,
              let session = review.sessionID, !openingHerdr.contains(id) else { return }
        guard let herdr = Herdr.locate(settings) else {
            update(id) { $0.error = "Couldn't find herdr. Set the path to herdr-app in Settings → Local Setup." }
            return
        }
        guard Herdr.isRunning else {
            update(id) { $0.error = "Open herdr first." }
            return
        }
        openingHerdr.insert(id)
        let settings = settings
        Task {
            defer { openingHerdr.remove(id) }
            do {
                if let github = try? await gitHub() {
                    await Pipeline.saveDiscussion(review.pr.key, to: workspace, github: github)
                }
                let tab = try await Pipeline.discussInHerdr(review, workspace: workspace, sessionID: session, herdr: herdr,
                                                            claude: try Pipeline.claudePath(settings))
                update(id) { $0.herdr = tab; $0.place = .herdr; $0.error = nil }
                await herdr.show(tab)
            } catch {
                update(id) { $0.error = "Couldn't open a herdr tab: \(error.localizedDescription)" }
            }
        }
    }

    func undoRevision(_ id: UUID) {
        update(id) {
            guard let previous = $0.undoDraft else { return }
            $0.restore(previous)
            $0.undoDraft = nil
            $0.revisionNote = nil
        }
    }

    func dismissRevisionNote(_ id: UUID) {
        update(id) { $0.revisionNote = nil }
    }

    /// Keeps the user's edited draft over the one Claude sent since.
    func keepMine(_ id: UUID) {
        update(id) {
            $0.claudeDraft = $0.incomingDraft ?? $0.claudeDraft
            $0.incomingDraft = nil
        }
    }

    /// Replaces the user's edits with the draft Claude sent since. The user's own words stay.
    func useClaudes(_ id: UUID) {
        guard let review = review(id), let incoming = review.incomingDraft else { return }
        let index = DiffIndex(path: review.workspace?.rawDiffPath ?? "")
        update(id) {
            let before = $0.snapshot
            $0.claudeDraft = nil
            $0.take(incoming, index: index)
            $0.undoDraft = before
            $0.revisionNote = "Replaced your changes to Claude's text"
        }
    }

    /// Starts queued reviews while there are fewer running than the reviews at once.
    private func pump() {
        let running = reviews.filter { $0.waitsForPlace && ($0.status == .preparing || $0.status == .running) }
        var free = settings.maxConcurrent - running.count
        for review in reviews.reversed() where review.waitsForPlace && review.status == .queued && free > 0 {
            free -= 1
            launch(review.id)
        }
    }

    private func launch(_ id: UUID) {
        update(id) { $0.status = .preparing; $0.startedAt = Date() }
        tasks[id] = Task { await self.execute(id) }
    }

    private func execute(_ id: UUID) async {
        guard var review = review(id) else { return }
        let settings = settings
        let log: @Sendable (LogEntry) -> Void = { [weak self] entry in
            Task { @MainActor in self?.appendLog(entry, to: id) }
        }
        do {
            var herdr: Herdr?
            if review.runsIn == .herdr {
                let found = Herdr.locate(settings)
                if let found, Herdr.isRunning {
                    herdr = found
                } else {
                    log(.info(found == nil ? "Couldn't find herdr, so the review runs in the background."
                                           : "herdr isn't open, so the review runs in the background."))
                    update(id) { $0.place = .background }
                }
            }
            let prepared = try await Pipeline.prepare(key: review.pr.key, settings: settings, locator: locator, log: log)
            update(id) {
                $0.pr = prepared.pr
                $0.workspace = prepared.workspace
            }
            try Task.checkCancellation()
            let workspace = try await changeCheckouts { try await Pipeline.checkOut(prepared, log: log) }.value
            update(id) {
                $0.workspace = workspace
                if $0.status == .preparing { $0.status = .running }
            }
            try Task.checkCancellation()
            review = self.review(id) ?? review
            if let herdr {
                let started = try await Pipeline.startInHerdr(review, workspace: workspace, herdr: herdr,
                                                              claude: try Pipeline.claudePath(settings), log: log)
                update(id) {
                    $0.herdr = started.tab
                    $0.sessionID = started.sessionID
                }
                if self.review(id)?.status != .running { closeHerdrTab(id) }
            } else {
                let limits = limits(for: review)
                let claude = ClaudeOptions(path: try Pipeline.claudePath(settings), maxBudgetUSD: limits.budget,
                                           timeoutMinutes: limits.minutes)
                let outcome = try await ReviewRunner.run(review, workspace: workspace, claude: claude, log: log)
                update(id) {
                    $0.sessionID = outcome.sessionID
                    $0.costUSD = outcome.costUSD
                }
                importDraft(id)
                finishDraft(id)
            }
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            update(id) {
                if $0.claudeDraft != nil, !cancelled {
                    $0.log.append(.error(error.localizedDescription))
                    return
                }
                guard $0.status != .dismissed else { return }
                $0.status = .failed
                $0.finishedAt = Date()
                $0.error = cancelled ? "You stopped it." : error.localizedDescription
            }
            if self.review(id)?.status != .drafted { cleanupWorkspace(id) }
        }
        tasks[id] = nil
        pump()
    }

    /// Posts an automatic review if its settings say to, and otherwise says the draft is ready.
    private func finishDraft(_ id: UUID) {
        guard let review = review(id), review.status == .drafted else { return }
        switch review.completion ?? .keep {
        case .keep:
            if settings.notify {
                Notifier.post(title: "Review ready", body: "\(review.pr.key.id): \(review.pr.title)")
            }
        case .pending:
            post(id, event: nil, notify: true)
        case .submit:
            let rules = review.verdict ?? settings.policy(for: review.pr.key.slug).verdict
            post(id, event: rules.event(comments: review.comments, recommended: review.event), notify: true)
        }
    }

    /// The review's cost and time limits; zero means none.
    private func limits(for review: Review) -> (budget: Double, minutes: Double) {
        let policy = settings.policy(for: review.pr.key.slug)
        return ((review.budget ?? policy[\.budget]).effective, (review.timeLimit ?? policy[\.timeLimit]).effective)
    }

    /// Picks up drafts Claude submits and follows reviews running in herdr.
    private func followReviews() {
        followTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                for review in self.reviews where review.workspace != nil && [.running, .drafted].contains(review.status) {
                    self.importDraft(review.id)
                }
                await self.followHerdr()
                self.pump()
            }
        }
    }

    /// Reads the draft Claude last submitted for the review, if it's new.
    private func importDraft(_ id: UUID) {
        guard let review = review(id), let workspace = review.workspace,
              let data = FileManager.default.contents(atPath: workspace.claudeDraftPath), data != draftFiles[id] else { return }
        draftFiles[id] = data
        guard let draft = try? JSONDecoder().decode(ClaudeDraft.self, from: data),
              draft != review.claudeDraft, draft != review.incomingDraft else { return }
        let index = DiffIndex(path: workspace.rawDiffPath)
        let first = review.claudeDraft == nil && review.comments.isEmpty && review.summary.isEmpty
        update(id) {
            if first {
                $0.take(draft, index: index)
                $0.status = .drafted
                $0.finishedAt = Date()
            } else if $0.changedClaudeText {
                $0.incomingDraft = draft
            } else {
                let before = $0.snapshot
                if let changes = $0.take(draft, index: index) {
                    $0.undoDraft = before
                    $0.revisionNote = changes
                }
            }
        }
        // A background review finishes when Claude exits; one in herdr, with its first draft.
        if first, review.runsIn == .herdr {
            if review.automatic {
                finishDraft(id)
            } else if settings.notify, !NSApp.isActive {
                Notifier.post(title: "Claude's draft is ready", body: "\(review.pr.key.id): \(review.pr.title)")
            }
        }
    }

    private func followHerdr() async {
        let followed = reviews.filter { $0.herdr != nil && [.running, .drafted, .posting].contains($0.status) }
        guard !followed.isEmpty, Herdr.isRunning, let herdr = Herdr.locate(settings),
              let terminals = try? await herdr.terminals() else { return }
        for review in followed {
            guard let tab = review.herdr else { continue }
            let terminal = terminals[tab.terminal]
            // Claude reports no status while it starts up, and none after it exits, leaving its shell.
            if let terminal, terminal.status != nil || review.agentStatus == nil {
                if review.agentStatus != terminal.status { update(review.id) { $0.agentStatus = terminal.status } }
                if terminal.status == "blocked", review.agentStatus != "blocked", review.automatic, review.status == .running,
                   settings.notify {
                    Notifier.post(title: "Claude is waiting for you in herdr", body: "\(review.pr.key.id): \(review.pr.title)")
                }
                continue
            }
            update(review.id) {
                guard $0.herdr == tab else { return }
                $0.agentStatus = nil
                if terminal == nil { $0.herdr = nil }
                guard $0.status == .running else { return }
                $0.status = .failed
                $0.finishedAt = Date()
                $0.error = terminal == nil ? "Its herdr tab closed before Claude gave PRPro a draft."
                                           : "Claude stopped before giving PRPro a draft."
            }
        }
    }

    private func closeHerdrTab(_ id: UUID) {
        guard let tab = review(id)?.herdr else { return }
        update(id) { $0.herdr = nil; $0.agentStatus = nil }
        guard let herdr = Herdr.locate(settings) else { return }
        Task { await herdr.close(tab) }
    }

    func update(_ id: UUID, _ change: (inout Review) -> Void) {
        guard let i = reviews.firstIndex(where: { $0.id == id }) else { return }
        change(&reviews[i])
    }

    private func appendLog(_ entry: LogEntry, to id: UUID) {
        update(id) {
            $0.log.append(entry)
            if $0.log.count > 500 { $0.log.removeFirst($0.log.count - 500) }
        }
    }

    private func cleanupWorkspace(_ id: UUID) {
        guard let workspace = review(id)?.workspace else { return }
        update(id) { $0.workspace = nil }
        draftFiles[id] = nil
        changeCheckouts { await WorkspaceBuilder.remove(workspace) }
    }

    /// Makes a change to checkouts once the ones asked for before it are done.
    @discardableResult
    private func changeCheckouts<T: Sendable>(_ change: @escaping @Sendable () async throws -> T) -> Task<T, Error> {
        let previous = checkoutChanges
        let task = Task.detached {
            await previous?.value
            return try await change()
        }
        checkoutChanges = Task { _ = try? await task.value }
        return task
    }

    /// Reviews that were starting or running in the background when PRPro quit have stopped; those in herdr carry on.
    private func recoverAfterLaunch() {
        var keep = Set<String>()
        for i in reviews.indices {
            switch reviews[i].status {
            case .running where reviews[i].herdr != nil:
                break
            case .queued, .preparing, .running:
                reviews[i].status = .failed
                reviews[i].error = "PRPro quit while it was running."
            case .posting:
                reviews[i].status = .drafted
                reviews[i].error = "Posting was interrupted. Check GitHub before posting again."
            case .posted where reviews[i].postedEvent == nil && reviews[i].onGitHub == nil:
                // Sent as pending by a version without the pending status.
                reviews[i].status = .pending
            default:
                break
            }
            if [.drafted, .running].contains(reviews[i].status), let workspace = reviews[i].workspace {
                keep.insert(workspace.runDir)
            } else {
                reviews[i].workspace = nil
            }
        }
        let checkouts = Set(reviews.compactMap { $0.workspace?.worktree })
        let kept = keep
        changeCheckouts { await WorkspaceBuilder.cleanOrphans(keeping: kept, checkouts: checkouts) }
    }

    // MARK: - Markdown

    /// HTML for Markdown as GitHub would render it in a comment on `repo`.
    func renderMarkdown(_ text: String, repo: String) async throws -> String {
        let key = repo + "\n" + text
        if let html = renderedMarkdown[key] { return html }
        let html = try await gitHub().renderMarkdown(text, repo: repo)
        if renderedMarkdown.count > 300 { renderedMarkdown.removeAll() }
        renderedMarkdown[key] = html
        return html
    }

    // MARK: - Repositories

    func rescanRepos() async {
        let found = await locator.scan(roots: settings.repoRoots + [settings.cloneDir])
        repos = found.map { RepoEntry(slug: $0.key, path: $0.value) }.sorted { $0.slug < $1.slug }
    }

    // MARK: - Persistence

    private func settingsChanged(from old: AppSettings) {
        Store.save(settings, "settings.json")
        if settings.appearance != old.appearance { applyAppearance() }
        if settings.pollMinutes != old.pollMinutes { startPolling() }
        if settings.githubAuth != old.githubAuth || settings.githubTokens != old.githubTokens || settings.ghPath != old.ghPath {
            githubAuthChanged()
        } else if settings.followedScopes != old.followedScopes || settings.watchDays != old.watchDays {
            Task { await poll() }
        }
        if settings.archiveDays != old.archiveDays { pruneArchive() }
        if case .repo(let slug) = mailbox, !settings.sidebarRepos.contains(slug) { mailbox = .watching }
        if settings.notify && !old.notify { Notifier.requestAuthorization() }
        if settings.reviewDefaults != old.reviewDefaults || settings.repos != old.repos {
            autoQueue()
        }
        if settings.maxConcurrent != old.maxConcurrent { pump() }
        if settings.reviewInstructionsText != old.reviewInstructionsText { installPlugin() }
    }

    private func installPlugin() {
        do {
            try ReviewPlugin.install(instructions: settings.reviewInstructionsText)
        } catch {
            NSLog("Couldn't write the review plugin: \(error)")
        }
    }

    private func scheduleSave() {
        updateBadge()
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    private func saveNow() {
        saveTask?.cancel()
        Store.save(reviews, "reviews.json")
        Store.save(TrackedFile(viewer: viewer, checkedAt: lastPoll, prs: tracked.values.sorted { $0.id < $1.id }), "tracked.json")
    }

    private func applyAppearance() {
        NSApplication.shared.appearance = switch settings.appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// Unread pull requests I'm watching, and Claude's drafts waiting to be posted.
    private func updateBadge() {
        let count = unreadCount(.watching) + reviews.filter { $0.status.isUnsent }.count
        NSApplication.shared.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }
}
