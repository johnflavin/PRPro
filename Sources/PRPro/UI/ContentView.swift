import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 320)
        } content: {
            PRListView()
                .navigationSplitViewColumnWidth(min: 260, ideal: 340, max: 520)
        } detail: {
            if let id = model.selection, let item = model.tracked[id] {
                DetailView(item: item)
                    .id(item.id)
            } else {
                ContentUnavailableView("No Pull Request Selected", systemImage: "arrow.triangle.pull")
                    .toolbar { DetailToolbar(item: nil) }
            }
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search")
        .sheet(isPresented: $model.showingAddPR) {
            AddPullRequestSheet()
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let selection = Binding<Mailbox?>(get: { model.mailbox }, set: { if let box = $0 { model.mailbox = box } })
        List(selection: selection) {
            Section("Pull Requests") {
                ForEach(Mailbox.fixed, id: \.self) { box in
                    row(box)
                        .contextMenu { markAllRead(box) }
                }
                row(.claudeReviews)
                    .contextMenu { markAllRead(.claudeReviews) }
            }
            Section {
                ForEach(model.settings.sidebarRepos, id: \.self) { slug in
                    row(.repo(slug))
                        .contextMenu {
                            markAllRead(.repo(slug))
                            Divider()
                            Button("Settings for \(slug)…") { model.showRepositorySettings(slug) }
                            Divider()
                            Button("Remove Repository") { model.unfollowRepository(slug) }
                        }
                }
            } header: {
                HStack {
                    Text("Repositories")
                    Spacer()
                    Button { model.showAddRepository() } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .help("Add a repository")
                }
            }
            // A collapsible header shows a Hide button on hover, which shoves the + aside.
            .collapsible(false)
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PollStatusBar()
        }
        .toolbar {
            ToolbarItem {
                Button {
                    model.showingAddPR = true
                } label: {
                    Label("Add Pull Request", systemImage: "plus")
                }
                .help("Add a pull request")
            }
        }
    }

    private func markAllRead(_ box: Mailbox) -> some View {
        Button("Mark All as Read") { model.markAllRead(box) }
            .disabled(!model.hasUnread(box))
    }

    private func row(_ box: Mailbox) -> some View {
        let unread = box == .archive ? 0 : model.unreadCount(box)
        return Label {
            Text(box.title).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(systemName: box.systemImage)
        }
        .badge(unread)
        .tag(box)
    }
}

struct PollStatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            if model.isPolling {
                ProgressView().controlSize(.mini)
            }
            if let error = model.pollError {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(error).lineLimit(2).help(error)
            } else if let last = model.lastPoll {
                TimelineView(.periodic(from: last, by: 60)) { context in
                    Text("Checked \(Self.elapsed(since: last, now: context.date))")
                        .lineLimit(1)
                }
            } else {
                Text(model.isPolling ? "Checking GitHub…" : "Not checked yet")
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    static func elapsed(since date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        switch minutes {
        case ..<1: return "just now"
        case 1: return "1 minute ago"
        case ..<60: return "\(minutes) minutes ago"
        case ..<120: return "1 hour ago"
        default: return "\(minutes / 60) hours ago"
        }
    }
}

// MARK: - List

struct PRListView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let items = model.visible
        List(selection: $model.selection) {
            if model.sort == .number && !model.mailbox.isRepo {
                ForEach(Self.byRepository(items), id: \.repo) { group in
                    Section(group.repo) {
                        ForEach(group.items) { row($0) }
                    }
                }
            } else {
                ForEach(items) { row($0) }
            }
        }
        .overlay {
            if items.isEmpty { emptyState }
        }
        .pullToRefresh { model.checkNow() }
        .navigationTitle(model.mailbox.title)
        .navigationSubtitle(model.filter != .all ? model.filter.label
                            : model.mailbox == .claudeReviews ? "Running, waiting for you, or ready to post" : "")
        .toolbar {
            ToolbarItem {
                Menu {
                    Picker("Show", selection: $model.filter) {
                        ForEach(ListFilter.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Picker("Sort By", selection: $model.sort) {
                        ForEach(ListSort.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Filter and Sort", systemImage: model.filter == .all
                          ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .help("Filter and sort")
            }
        }
    }

    private func row(_ item: TrackedPR) -> some View {
        PRRow(item: item, showWatched: model.mailbox != .watching)
            .tag(item.id)
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button {
                    model.setUnread(item.id, !item.unread)
                } label: {
                    Label(item.unread ? "Read" : "Unread", systemImage: item.unread ? "envelope.open" : "envelope.badge")
                }
                .tint(.blue)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                let watching = item.attention == .watching
                Button {
                    model.toggleWatching(item.id)
                } label: {
                    Label(watching ? "Stop Watching" : "Watch", systemImage: watching ? "star.slash" : "star")
                }
                .tint(.orange)
            }
            .contextMenu { PRMenuItems(item: item) }
    }

    /// Runs of pull requests in the same repository, from a list sorted by repository.
    private static func byRepository(_ items: [TrackedPR]) -> [(repo: String, items: [TrackedPR])] {
        var groups: [(repo: String, items: [TrackedPR])] = []
        for item in items {
            if let last = groups.last, last.repo.caseInsensitiveCompare(item.pr.key.slug) == .orderedSame {
                groups[groups.count - 1].items.append(item)
            } else {
                groups.append((item.pr.key.slug, [item]))
            }
        }
        return groups
    }

    @ViewBuilder
    private var emptyState: some View {
        if model.lastPoll == nil && model.tracked.isEmpty {
            ContentUnavailableView {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Checking GitHub…")
                }
            }
        } else if !model.searchText.isEmpty {
            ContentUnavailableView.search(text: model.searchText)
        } else {
            ContentUnavailableView("Nothing Here", systemImage: model.mailbox.systemImage)
        }
    }
}

struct PRMenuItems: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model

    var body: some View {
        Button(item.unread ? "Mark as Read" : "Mark as Unread") { model.setUnread(item.id, !item.unread) }
        Divider()
        Button(item.attention == .watching ? "Stop Watching" : "Watch") { model.toggleWatching(item.id) }
        Button(item.attention == .ignored ? "Stop Ignoring" : "Ignore") { model.toggleIgnored(item.id) }
        if item.reasons.contains(.added) {
            Button("Remove from List") { model.removeAdded(item.id) }
        }
        Divider()
        Button("Open on GitHub") { NSWorkspace.shared.open(item.pr.key.webURL) }
        Button("Copy Link") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.pr.key.webURL.absoluteString, forType: .string)
        }
    }
}

struct PRRow: View {
    let item: TrackedPR
    var showWatched = false
    @Environment(AppModel.self) private var model

    var body: some View {
        let state = PRDisplayState(item, viewer: model.viewer)
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(item.unread ? Color.accentColor : .clear)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
                .accessibilityLabel(item.unread ? "Unread" : "")
            state.icon
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    (Text("#\(String(item.pr.key.number))").fontWeight(.bold).monospacedDigit()
                        + Text(" ")
                        + Text(item.pr.title).fontWeight(item.unread ? .semibold : .regular))
                        .lineLimit(2)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text(Self.shortTime(item.lastActivityAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                HStack(spacing: 4) {
                    if showWatched && item.attention == .watching {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.yellow)
                            .accessibilityLabel("Watching")
                    }
                    Text(state.conflicts ? "\(item.pr.key.slug) · Conflicts ·" : "\(item.pr.key.slug) ·")
                        .layoutPriority(1)
                    if let review = model.activeReview(item.id) {
                        ReviewStatusLine(review: review)
                    } else {
                        Text(state.detail)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }

    /// The time today, the day this week, or the date.
    static func shortTime(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

/// How a pull request's state is shown in the list: the icon's shape and color for the review, a badge for checks that are failing or running.
struct PRDisplayState {
    enum ChecksBadge { case failing, running }

    var symbol: String
    var color: Color
    var text: String
    var detail: String
    var checksBadge: ChecksBadge?
    /// Open and conflicting with its base branch.
    var conflicts = false

    init(_ item: TrackedPR, viewer: String) {
        let status = item.status
        let mine = item.isMine
        let myReview = status.reviewers.first { $0.login.caseInsensitiveCompare(viewer) == .orderedSame }
        let conflicts = status.conflicting
        let awaitingReview = status.awaitingReview
        detail = status.activity?.summary(viewer: viewer) ?? "Opened by \(item.pr.author)"
        switch status.state {
        case .merged:
            (symbol, color, text) = ("arrow.triangle.merge", .purple, "Merged")
        case .closed:
            (symbol, color, text) = ("xmark.circle", .secondary, "Closed")
        case .open:
            if item.pr.isDraft {
                (symbol, color, text) = ("circle.dashed", .secondary, "Draft")
            } else if !mine && myReview?.state == "REQUESTED" {
                (symbol, color, text) = ("eye", .blue, "Your review is requested")
            } else if status.reviewDecision == "CHANGES_REQUESTED" {
                (symbol, color, text) = ("exclamationmark.circle", .orange, "Changes requested")
            } else if status.readyToMerge {
                (symbol, color, text) = ("checkmark.circle.fill", .green, "Ready to merge")
            } else if status.reviewDecision == "APPROVED" {
                (symbol, color, text) = ("checkmark.circle", .secondary, "Approved")
            } else if status.reviewers.contains(where: { $0.state == "COMMENTED" }) {
                (symbol, color, text) = ("text.bubble", .secondary, "Reviewed")
            } else if status.reviewDecision == "REVIEW_REQUIRED" || awaitingReview {
                (symbol, color, text) = ("clock", .secondary, "Waiting for review")
            } else {
                (symbol, color, text) = ("arrow.triangle.pull", .secondary, "Open")
            }
        }
        guard status.state == .open else { return }
        self.conflicts = conflicts
        if conflicts { text += " · conflicts" }
        switch status.checks {
        case "FAILURE", "ERROR": checksBadge = .failing
        case "PENDING", "EXPECTED": checksBadge = .running
        default: break
        }
    }

    /// The text, with the checks' state when it shows as a badge.
    var help: String {
        switch checksBadge {
        case .failing: text + " · checks failing"
        case .running: text + " · checks running"
        case nil: text
        }
    }

    var icon: some View {
        Image(systemName: symbol)
            .foregroundStyle(color)
            .frame(width: 16, height: 16)
            .mask {
                // Cut the icon away around the badge so the badge stands apart on any background.
                Rectangle().overlay(alignment: .bottomTrailing) {
                    if checksBadge != nil {
                        Circle().frame(width: 12, height: 12).offset(x: 3, y: 3).blendMode(.destinationOut)
                    }
                }
                .compositingGroup()
            }
            .overlay(alignment: .bottomTrailing) {
                if let checksBadge {
                    Circle()
                        .fill(checksBadge == .failing ? Color.red : Color.gray)
                        .overlay {
                            Image(systemName: checksBadge == .failing ? "xmark" : "ellipsis")
                                .font(.system(size: 5, weight: .black))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 9, height: 9)
                        .offset(x: 1.5, y: 1.5)
                }
            }
            .help(help)
            .accessibilityElement()
            .accessibilityLabel(help)
    }
}

/// Adds a pull request that isn't listed otherwise.
struct AddPullRequestSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var adding = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a Pull Request").font(.headline)
            Text("Track any pull request, whether or not it involves you. It goes in Watching.")
                .foregroundStyle(.secondary)
            TextField("Pull request", text: $text, prompt: Text("Pull request URL or owner/repo#123"))
                .labelsHidden()
                .onSubmit(add)
                .onChange(of: text) { problem = nil }
            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if adding { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(PRKey(text) == nil || adding)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            if let copied = NSPasteboard.general.string(forType: .string), copied.contains("github.com/"),
               copied.contains("/pull/"), PRKey(copied) != nil {
                text = copied.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private func add() {
        guard PRKey(text) != nil, !adding else { return }
        adding = true
        Task {
            do {
                try await model.addPullRequest(text)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
            adding = false
        }
    }
}

/// A list row's line about Claude's review of the pull request.
struct ReviewStatusLine: View {
    let review: Review

    var body: some View {
        let (text, tint) = Self.describe(review)
        HStack(spacing: 4) {
            Image(systemName: "sparkles").font(.system(size: 9))
            Text(text)
        }
        .font(.caption)
        .foregroundStyle(tint)
        .lineLimit(1)
    }

    static func describe(_ review: Review) -> (String, Color) {
        switch review.status {
        case .queued:
            return ("Claude's review is waiting to start", .secondary)
        case .preparing, .running:
            if review.herdr != nil, let status = review.agentStatus, status != "working" {
                return ("Claude is waiting for you in herdr", .orange)
            }
            return (review.runsIn == .herdr ? "Claude is reviewing in herdr" : "Claude is reviewing in the background", .secondary)
        case .drafted:
            if review.incomingDraft != nil { return ("Claude has a new draft", .orange) }
            let count = review.comments.filter(\.include).count
            return ("Claude's draft is ready: \(count) comment\(count == 1 ? "" : "s")", .primary)
        case .posting:
            return ("Posting your review", .secondary)
        case .pending:
            return ("Your review is pending on GitHub", .blue)
        case .failed:
            return ("Claude's review stopped", .red)
        case .posted, .dismissed:
            return ("", .secondary)
        }
    }
}
