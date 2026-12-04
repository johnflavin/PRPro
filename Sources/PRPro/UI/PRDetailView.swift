import SwiftUI

struct DetailView: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DetailHeader(item: item)
            Divider()
            ConversationView(item: item)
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
            ReviewButton(item: item)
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
            Group {
                if let review = model.activeReview(item.id) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 12) {
                            DetailStatusRow(item: item, conversation: model.conversations[item.id])
                            Spacer(minLength: 0)
                            DraftChip(review: review)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            DetailStatusRow(item: item, conversation: model.conversations[item.id])
                            DraftChip(review: review)
                        }
                    }
                } else {
                    DetailStatusRow(item: item, conversation: model.conversations[item.id])
                }
            }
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

/// Starts a review with one click; its arrow offers the other ways to start one.
struct ReviewButton: View {
    let item: TrackedPR?
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Menu {
            Button("Review with Claude") { if let item { model.quickReview(item) } }
            Button("Review with Options…") { if let item { model.showReviewOptions(item) } }
            Divider()
            Button("Review Settings for \(item?.pr.key.slug ?? "This Repository")…") {
                if let slug = item?.pr.key.slug {
                    UserDefaults.standard.set(model.settings.repoKey(slug) ?? slug, forKey: "reviewSettingsScope")
                }
                openSettings()
            }
        } label: {
            Label("Review with Claude", systemImage: "sparkles")
        } primaryAction: {
            if let item { model.quickReview(item) }
        }
        .help("Review with Claude (⇧⌘R)")
        .disabled(!model.canStartReview(item))
    }
}

/// Jumps to the review card at the end of the conversation.
struct DraftChip: View {
    let review: Review
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.draftScrollRequest = UUID()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(text)
                Image(systemName: "arrow.down")
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.15)))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help("Go to your draft (⇧⌘J)")
    }

    private var text: String {
        switch review.status {
        case .queued, .preparing, .running: "Claude is reviewing"
        case .pending: "Pending review"
        case .failed: "Review stopped"
        default: "Your draft"
        }
    }

    private var icon: String {
        switch review.status {
        case .queued, .preparing, .running: "sparkles"
        case .pending: "paperplane"
        case .failed: "exclamationmark.triangle"
        default: "doc.text"
        }
    }

    private var tint: Color {
        switch review.status {
        case .failed: .red
        case .drafted, .posting: .accentColor
        default: .secondary
        }
    }
}
