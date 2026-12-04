import SwiftUI

struct DetailView: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DetailHeader(item: item)
            DetailTabs(item: item)
            Divider()
            switch model.detailTab {
            case .conversation:
                ConversationView(item: item)
            case .review:
                ReviewPane(item: item)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .toolbar { DetailToolbar(item: item) }
    }
}

/// Actions on the selected pull request, above the detail column.
struct DetailToolbar: ToolbarContent {
    let item: TrackedPR?
    @Environment(AppModel.self) private var model

    var body: some ToolbarContent {
        ToolbarItemGroup {
            let watching = item?.attention == .watching
            let ignored = item?.attention == .ignored
            let unread = item?.unread ?? false
            Toggle(isOn: Binding(get: { watching }, set: { _ in if let item { model.toggleWatching(item.id) } })) {
                Label(watching ? "Stop Watching" : "Watch", systemImage: watching ? "star.fill" : "star")
            }
            .help(watching ? "Stop watching" : "Watch")
            .disabled(item == nil)
            Toggle(isOn: Binding(get: { ignored }, set: { _ in if let item { model.toggleIgnored(item.id) } })) {
                Label(ignored ? "Stop Ignoring" : "Ignore", systemImage: "eye.slash")
            }
            .help(ignored ? "Stop ignoring" : "Ignore")
            .disabled(item == nil)
            Button {
                if let item { model.setUnread(item.id, !unread) }
            } label: {
                Label(unread ? "Mark as Read" : "Mark as Unread", systemImage: unread ? "envelope.open" : "envelope.badge")
            }
            .help(unread ? "Mark as read" : "Mark as unread")
            .disabled(item == nil)
        }
        ToolbarItemGroup {
            Button {
                model.detailTab = .review
            } label: {
                Label("Review with Claude", systemImage: "sparkles")
            }
            .help("Review with Claude")
            .disabled(item?.isOpen != true)
            Button {
                if let item { NSWorkspace.shared.open(item.pr.key.webURL) }
            } label: {
                Label("Open on GitHub", systemImage: "arrow.up.forward.app")
            }
            .help("Open on GitHub")
            .disabled(item == nil)
        }
    }
}

struct DetailHeader: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model

    var body: some View {
        let pr = item.pr
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(pr.title)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                    .lineLimit(3)
                StateChip(item: item)
            }
            HStack(spacing: 4) {
                Link(destination: pr.key.webURL) {
                    Text("\(pr.key.slug) #\(String(pr.key.number))").font(.callout.monospaced())
                        .lineLimit(1)
                }
                .layoutPriority(1)
                Text("· \(pr.author) wants to merge into \(pr.baseRef) from \(pr.headRef)")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            DetailStatusRow(item: item, conversation: model.conversations[item.id])
                .padding(.top, 2)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Checks and conflicts first, then the size of the change, reviewers, assignees, labels and milestone.
struct DetailStatusRow: View {
    let item: TrackedPR
    let conversation: Conversation?

    var body: some View {
        let status = item.status
        let pr = item.pr
        FlowLayout(spacing: 16, lineSpacing: 6) {
            if status.state == .open {
                HStack(spacing: 6) {
                    Button {
                        NSWorkspace.shared.open(URL(string: pr.url + "/checks") ?? pr.key.webURL)
                    } label: {
                        checksChip(status.checks)
                    }
                    .buttonStyle(.plain)
                    .help("Open the checks on GitHub")
                    mergeChip(status.mergeable, base: pr.baseRef)
                }
            }
            HStack(spacing: 4) {
                Text("+\(pr.additions)").foregroundStyle(.green)
                Text("−\(pr.deletions)").foregroundStyle(.red)
                Text(pr.changedFiles == 1 ? "in 1 file" : "in \(pr.changedFiles) files")
            }
            .fixedSize()
            if !status.reviewers.isEmpty {
                HStack(spacing: 6) {
                    Text("Reviewers")
                    ForEach(status.reviewers, id: \.login) { ReviewerAvatar(reviewer: $0) }
                }
                .fixedSize()
            }
            if let assignees = conversation?.assignees, !assignees.isEmpty {
                HStack(spacing: 6) {
                    Text("Assigned to")
                    ForEach(assignees, id: \.login) { person in
                        AvatarImage(login: person.login, url: person.avatar)
                            .help(person.login)
                    }
                }
                .fixedSize()
            }
            if !status.labels.isEmpty {
                HStack(spacing: 4) {
                    ForEach(status.labels, id: \.name) { LabelPill(label: $0) }
                }
                .fixedSize()
            }
            if let milestone = conversation?.milestone {
                Label(milestone, systemImage: "flag")
                    .fixedSize()
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private func checksChip(_ checks: String?) -> some View {
        switch checks {
        case "SUCCESS"?: StatusChip(text: "Checks passing", symbol: "checkmark", tint: .green)
        case "FAILURE"?, "ERROR"?: StatusChip(text: "Checks failing", symbol: "xmark", tint: .red)
        case "PENDING"?, "EXPECTED"?: StatusChip(text: "Checks running", symbol: "ellipsis", tint: .orange)
        default: StatusChip(text: "No checks", symbol: "minus", tint: .secondary)
        }
    }

    private func mergeChip(_ mergeable: String?, base: String) -> some View {
        switch mergeable {
        case "CONFLICTING"?:
            StatusChip(text: "Has conflicts", symbol: "xmark", tint: .red).help("The branch conflicts with \(base)")
        case "MERGEABLE"?:
            StatusChip(text: "No conflicts", symbol: "checkmark", tint: .green).help("The branch merges cleanly into \(base)")
        default:
            StatusChip(text: "Checking for conflicts", symbol: "ellipsis", tint: .secondary).help("GitHub is still checking")
        }
    }
}

struct StatusChip: View {
    let text: String
    let symbol: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.caption.weight(.bold))
            Text(text).fontWeight(.semibold)
        }
        .foregroundStyle(tint)
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.15)))
        .fixedSize()
    }
}

/// A reviewer's avatar, badged with where their review stands.
struct ReviewerAvatar: View {
    let reviewer: ReviewerState

    var body: some View {
        let (text, badge, tint): (String, String?, Color) = switch reviewer.state {
        case "APPROVED": ("Approved", "checkmark", .green)
        case "CHANGES_REQUESTED": ("Changes requested", "exclamationmark", .red)
        case "REQUESTED": ("Review requested", nil, .clear)
        case "DISMISSED": ("Review dismissed", "minus", .gray)
        default: ("Commented", "ellipsis", .gray)
        }
        AvatarImage(login: reviewer.login, url: reviewer.avatar, isTeam: reviewer.isTeam)
            .opacity(reviewer.state == "REQUESTED" ? 0.5 : 1)
            .overlay(alignment: .bottomTrailing) {
                if let badge {
                    Image(systemName: badge)
                        .font(.system(size: 6, weight: .black))
                        .foregroundStyle(.white)
                        .frame(width: 11, height: 11)
                        .background(Circle().fill(tint))
                        .overlay(Circle().stroke(Color(nsColor: .textBackgroundColor), lineWidth: 1.5))
                        .offset(x: 4, y: 3)
                }
            }
            .help("\(reviewer.login): \(text)")
            .accessibilityElement()
            .accessibilityLabel("\(reviewer.login): \(text)")
    }
}

/// A GitHub avatar, or a placeholder while it loads.
struct AvatarImage: View {
    let login: String
    let url: String?
    var size: CGFloat = 20
    var isTeam = false

    var body: some View {
        Group {
            if isTeam {
                RoundedRectangle(cornerRadius: size / 4)
                    .fill(Color.secondary.opacity(0.25))
                    .overlay(Image(systemName: "person.2.fill").font(.system(size: size * 0.42)).foregroundStyle(.secondary))
            } else {
                AsyncImage(url: URL(string: url ?? "https://github.com/\(login).png?size=\(Int(size * 2))")) { image in
                    image.resizable()
                } placeholder: {
                    Color.secondary.opacity(0.25)
                }
                .clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
    }
}

struct LabelPill: View {
    let label: PRLabel

    var body: some View {
        let color = Color(hex: label.color) ?? .secondary
        Text(label.name)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.22)))
            .overlay(Capsule().stroke(color))
    }
}

extension Color {
    /// A color from six hex digits, such as GitHub gives for labels.
    init?(hex: String) {
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

struct StateChip: View {
    let item: TrackedPR

    var body: some View {
        let (text, tint): (String, Color) = switch item.status.state {
        case .merged: ("Merged", .purple)
        case .closed: ("Closed", .red)
        case .open: item.pr.isDraft ? ("Draft", .secondary) : ("Open", .green)
        }
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(tint.opacity(0.8)))
            .fixedSize()
    }
}

struct DetailTabs: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 18) {
            tab("Conversation", .conversation)
            tab("Claude Review", .review, badge: reviewBadge)
        }
        .padding(.horizontal, 20)
    }

    private var reviewBadge: String? {
        switch model.latestReview(item.id)?.status {
        case .queued?, .preparing?, .running?: "Running"
        case .drafted?: "Draft"
        case .pending?: "Pending"
        default: nil
        }
    }

    private func tab(_ title: String, _ value: DetailTab, badge: String? = nil) -> some View {
        let selected = model.detailTab == value
        return Button {
            model.detailTab = value
        } label: {
            HStack(spacing: 6) {
                Text(title).fontWeight(.semibold)
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.18)))
                }
            }
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(selected ? Color.accentColor : .clear).frame(height: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Claude's review of the pull request: starting one, following it, and the draft it wrote.
struct ReviewPane: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model

    var body: some View {
        let review = model.latestReview(item.id)
        VStack(alignment: .leading, spacing: 0) {
            if let review, review.pr.headSha != item.pr.headSha, !review.status.isActive, item.isOpen {
                Banner(icon: "arrow.triangle.2.circlepath",
                       text: "New commits were pushed after this review (reviewed \(review.pr.headSha.prefix(7)), now \(item.pr.headSha.prefix(7))).",
                       tint: .blue) {
                    ReviewAgainButton(pr: item.pr)
                }
                Divider()
            }
            if let review {
                switch review.status {
                case .queued, .preparing, .running:
                    RunningView(review: review)
                case .drafted, .posting:
                    if let binding = model.binding(for: review.id) {
                        DraftEditor(review: binding)
                    }
                case .pending, .posted, .dismissed:
                    FinishedView(review: review, pr: item.pr)
                case .failed:
                    FailedView(review: review, pr: item.pr)
                }
            } else if item.isOpen {
                ScrollView {
                    ReviewLauncher(pr: item.pr)
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView("No Review", systemImage: "sparkles",
                                       description: Text("Claude didn't review this pull request."))
            }
        }
    }
}

/// The settings for a review, starting from those in Settings, and the button that starts it.
struct ReviewLauncher: View {
    let pr: PullRequest
    var buttonLabel = "Start Review"
    var onStart: (() -> Void)?

    @Environment(AppModel.self) private var model
    @State private var chosen: ReviewOptions?
    @State private var extra = ""

    var body: some View {
        let defaults = model.reviewOptions(for: pr)
        let options = Binding(get: { chosen ?? defaults }, set: { chosen = $0 })
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Scope").gridColumnAlignment(.trailing)
                    presetPicker(.scope, selection: options.scopePresetID)
                }
                GridRow {
                    Text("Voice")
                    presetPicker(.voice, selection: options.voicePresetID)
                }
                GridRow {
                    Text("Model")
                    HStack(spacing: 8) {
                        ModelField(text: options.model)
                        Picker("Effort", selection: options.effort) {
                            ForEach(ModelField.efforts, id: \.self) { Text("\($0) effort").tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                GridRow {
                    Text("Limits")
                    HStack(spacing: 16) {
                        LimitControl(limit: options.budget, unit: .dollars, title: "Cost")
                        LimitControl(limit: options.timeLimit, unit: .minutes, title: "Time")
                    }
                }
                GridRow(alignment: .firstTextBaseline) {
                    Text("Also")
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Extra instructions for this review (optional)", text: $extra, axis: .vertical)
                            .lineLimit(2...6)
                        if !options.wrappedValue.instructions.isEmpty {
                            Text("Added to the additional instructions in Settings.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: 520)
                }
                GridRow {
                    Text("Then")
                    Picker("Then", selection: options.completion) {
                        ForEach(Completion.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if options.wrappedValue.completion == .submit {
                    GridRow {
                        Text("Verdict")
                        VStack(alignment: .leading, spacing: 6) {
                            Picker("Request changes", selection: options.verdict.requestChanges) {
                                ForEach(RequestChangesRule.allCases) { Text($0.label).tag($0) }
                            }
                            Picker("Approve", selection: options.verdict.approve) {
                                ForEach(ApproveRule.allCases) { Text($0.label).tag($0) }
                            }
                        }
                        .fixedSize()
                    }
                }
            }
            HStack(spacing: 12) {
                Button(buttonLabel) {
                    model.startReview(pr, options: options.wrappedValue, extra: extra)
                    onStart?()
                }
                .buttonStyle(.borderedProminent)
                if chosen != nil && chosen != defaults {
                    Button("Use Settings") { chosen = nil }
                        .help("Go back to the settings for \(pr.key.slug)")
                }
            }
        }
    }

    private func presetPicker(_ kind: PresetKind, selection: Binding<String>) -> some View {
        Picker(kind.title, selection: selection) {
            ForEach(model.presets(kind)) { Text($0.name).tag($0.id) }
        }
        .labelsHidden()
        .frame(maxWidth: 260)
    }
}

struct ReviewAgainButton: View {
    let pr: PullRequest
    var label = "Review Again…"
    @State private var showing = false

    var body: some View {
        Button(label) { showing = true }
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                ReviewLauncher(pr: pr, onStart: { showing = false })
                    .padding(16)
                    .frame(width: 520)
            }
    }
}

struct RunningView: View {
    let review: Review
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(review.status.label + "…").font(.headline).fixedSize()
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(elapsed(since: review.startedAt ?? review.createdAt, now: context.date))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Spacer(minLength: 8)
                Text("\(review.model) · \(review.effort) effort")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Button("Cancel") { model.cancel(review.id) }
                    .fixedSize()
            }
            LogView(entries: review.log, follow: true)
        }
        .padding(20)
    }

    private func elapsed(since start: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

struct FinishedView: View {
    let review: Review
    let pr: PullRequest
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    statusIcon
                        .font(.title3)
                    Text(statusText)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    ReviewAgainButton(pr: pr)
                        .fixedSize()
                }
                if let url = gitHubURL {
                    HStack(spacing: 16) {
                        Link("Open on GitHub", destination: url)
                        if pending {
                            Button(copied ? "Copied" : "Copy Summary") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(review.onGitHub?.body ?? review.postedBody ?? review.summary, forType: .string)
                                copied = true
                            }
                        }
                    }
                }
                if pending {
                    Text("GitHub doesn't show the summary of a pending review, and drops it when you submit from the web. Paste it into the Submit review box.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note = review.postedNote {
                    Text(note).foregroundStyle(.secondary)
                }
                ReviewReadOnly(review: review)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: review.id) { copied = false }
    }

    private var pending: Bool { review.status == .pending }

    /// A pending review has no page of its own, so its link is the pull request's changes, where it can be submitted.
    private var gitHubURL: URL? {
        if pending { return URL(string: pr.url + "/files") }
        guard review.status == .posted else { return nil }
        return review.postedURL.flatMap { URL(string: $0) }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch review.status {
        case .pending: Image(systemName: "paperplane.fill").foregroundStyle(.blue)
        case .posted: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        default: Image(systemName: "xmark.circle").foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        switch review.status {
        case .pending: return "Pending on GitHub"
        case .posted: return review.postedEvent.map { "Posted (\($0.label.lowercased()))" } ?? "Posted"
        default: return "Discarded"
        }
    }
}

struct FailedView: View {
    let review: Review
    let pr: PullRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Banner(icon: "exclamationmark.triangle.fill", text: review.error ?? "The review failed.", tint: .red) {
                ReviewAgainButton(pr: pr, label: "Try Again…")
            }
            LogView(entries: review.log)
                .padding(20)
        }
    }
}

/// The review as it is on GitHub once synced from there, or else as drafted.
struct ReviewReadOnly: View {
    let review: Review

    var body: some View {
        let repo = review.pr.key.slug
        VStack(alignment: .leading, spacing: 14) {
            if let posted = review.onGitHub {
                if posted.body.isEmpty {
                    Text("No summary").foregroundStyle(.secondary)
                } else {
                    MarkdownPreview(text: posted.body, repo: repo)
                }
                ForEach(posted.comments, id: \.url) { comment in
                    PostedCommentCard(location: comment.location, url: URL(string: comment.url) ?? review.pr.key.webURL,
                                text: comment.body, repo: repo)
                }
            } else {
                MarkdownPreview(text: review.summary, repo: repo)
                ForEach(review.comments.filter(\.include)) { comment in
                    PostedCommentCard(severity: comment.severity, location: comment.location, url: comment.blobURL(review.pr),
                                text: comment.body, repo: repo)
                }
            }
        }
    }
}

private struct PostedCommentCard: View {
    var severity: Severity?
    let location: String
    let url: URL
    let text: String
    let repo: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if let severity { SeverityBadge(severity: severity) }
                Link(location, destination: url)
                    .font(.callout.monospaced())
            }
            MarkdownPreview(text: text, repo: repo)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }
}
