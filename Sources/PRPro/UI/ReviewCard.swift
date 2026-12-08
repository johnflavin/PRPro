import SwiftUI

/// Claude's review at the end of the conversation: its options before it starts, its progress, and then the draft.
/// The footer shows where the local draft stands.
struct ReviewCard: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 12) {
            if model.optionsFor == item.id, model.canStartReview(item) {
                ReviewOptionsCard(item: item)
            }
            current
        }
    }

    @ViewBuilder
    private var current: some View {
        if let review = model.activeReview(item.id) {
            switch review.status {
            case .queued, .preparing, .running:
                RunningCard(review: review)
            case .drafted, .posting:
                if let binding = model.binding(for: review.id) {
                    DraftCard(review: binding, item: item)
                }
            case .pending:
                PendingCard(review: review, item: item)
            case .failed:
                FailedCard(review: review)
            case .posted, .dismissed:
                EmptyView()
            }
        }
    }
}

// MARK: - Chrome

/// A card in the conversation's style, with a footer bar. Drafts stand out with a stronger header and footer.
struct ReviewCardChrome<Header: View, Content: View, Footer: View>: View {
    var emphasized = false
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        let border = Color.secondary.opacity(emphasized ? 0.55 : 0.3)
        let fill = Color.secondary.opacity(emphasized ? 0.16 : 0.09)
        VStack(spacing: 0) {
            HStack(spacing: 6) { header }
                .font(.system(size: 12.5))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill)
            Rectangle().fill(border).frame(height: 1)
            content
            Rectangle().fill(border).frame(height: 1)
            HStack(spacing: 10) { footer }
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(fill)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(border))
    }
}

private struct Spinner: View {
    var body: some View { ProgressView().controlSize(.small) }
}

private func elapsed(since start: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(start)))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

// MARK: - Options

/// Review with Options: the level, where Claude runs, and the command it gets, before the review starts.
struct ReviewOptionsCard: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model
    @State private var level = ""
    @State private var place = ReviewPlace.herdr
    @State private var command = ""

    var body: some View {
        ReviewCardChrome {
            Image(systemName: "sparkles").foregroundStyle(.purple)
            Text("New review").fontWeight(.semibold).layoutPriority(1)
            Text(model.activeReview(item.id)?.status == .drafted
                 ? "Starting it discards your current draft" : "Your draft will appear here when Claude finishes")
                .foregroundStyle(.secondary)
        } content: {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("Level").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    Picker("Level", selection: $level) {
                        ForEach(ReviewPolicy.levels, id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                GridRow {
                    Text("Run in").foregroundStyle(.secondary)
                    Picker("Run in", selection: $place) {
                        Text(herdrLabel).tag(ReviewPlace.herdr)
                        Text(ReviewPlace.background.label).tag(ReviewPlace.background)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                GridRow(alignment: .firstTextBaseline) {
                    Text("Command").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Command", text: $command, axis: .vertical)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(2...6)
                            .textFieldStyle(.roundedBorder)
                        Text("Sent to Claude as written. Changing the level changes the command.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        } footer: {
            Text("\(level) · \(place == .herdr ? "in " + herdrLabel.lowercased() : "in the background")")
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button("Cancel") { model.optionsFor = nil }
                .keyboardShortcut(.cancelAction)
            Button("Start Review") { start() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(command.trimmed.isEmpty)
                .help("Start Review (⌘↩)")
        }
        .onAppear(perform: reset)
        .onChange(of: item.id) { reset() }
        .onChange(of: level) { old, new in command = Self.replacingLevel(in: command, old: old, new: new) }
    }

    private var herdrLabel: String {
        let path = model.repos.first { $0.slug.caseInsensitiveCompare(item.pr.key.slug) == .orderedSame }?.path
        return path.map { "A herdr tab in \(Tools.abbreviate($0))" } ?? "A herdr tab"
    }

    private func reset() {
        let options = model.reviewOptions(for: item.pr)
        level = options.effort
        place = model.settings.runIn
        command = ReviewPlugin.command(level: options.effort, number: item.pr.key.number, focus: options.focus)
    }

    private func start() {
        var options = model.reviewOptions(for: item.pr)
        options.effort = level
        model.optionsFor = nil
        model.startReview(item.pr, options: options, command: command.trimmed, place: place)
    }

    /// The command with its level argument changed, when it has one.
    static func replacingLevel(in command: String, old: String, new: String) -> String {
        var parts = command.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts[1] == old || ReviewPolicy.levels.contains(parts[1]) else { return command }
        parts[1] = new
        return parts.joined(separator: " ")
    }
}

// MARK: - Running

struct RunningCard: View {
    let review: Review
    @Environment(AppModel.self) private var model
    @State private var showingSteps = false

    var body: some View {
        ReviewCardChrome {
            Image(systemName: "sparkles").foregroundStyle(.purple)
            Text("Claude is reviewing").fontWeight(.semibold).layoutPriority(1)
            Text(whereText).foregroundStyle(.secondary).truncationMode(.middle)
        } content: {
            DisclosureGroup("Claude's steps (\(review.log.count))", isExpanded: $showingSteps) {
                LogView(entries: review.log, follow: true)
                    .frame(height: 220)
                    .padding(.top, 6)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } footer: {
            footer
        }
    }

    private var whereText: String {
        let command = review.command ?? ""
        if let tab = review.herdr {
            return "\(command) in herdr tab #\(review.pr.key.number), \(Tools.abbreviate(tab.cwd))"
        }
        return review.runsIn == .herdr ? command : "\(command) in the background"
    }

    @ViewBuilder
    private var footer: some View {
        let start = review.startedAt ?? review.createdAt
        if review.status == .queued {
            Spinner()
            Text("Waiting to start").fontWeight(.semibold)
            Text("Other reviews are running").foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Stop") { model.cancel(review.id) }
        } else if review.status == .preparing || (review.runsIn == .herdr && review.herdr == nil) {
            Spinner()
            Text(review.runsIn == .herdr ? "Opening a herdr tab" : "Getting ready").fontWeight(.semibold)
            Text("#\(review.pr.key.number)").foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Cancel") { model.cancel(review.id) }
        } else if review.herdr != nil, let status = review.agentStatus, status != "working" {
            Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                .foregroundStyle(.orange)
            Text("Claude is waiting for you in herdr").fontWeight(.semibold)
            Text(status == "blocked" ? "It needs your answer" : "It stopped before giving PRPro a draft")
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Stop") { model.cancel(review.id) }
            Button("Show in herdr") { model.showInHerdr(review.id) }
                .buttonStyle(.borderedProminent)
        } else if review.herdr != nil {
            Spinner()
            Text("Reviewing in herdr").fontWeight(.semibold)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("Working · \(elapsed(since: start, now: context.date))").monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Stop") { model.cancel(review.id) }
            Button("Show in herdr") { model.showInHerdr(review.id) }
        } else {
            Spinner()
            Text("Reviewing in the background").fontWeight(.semibold)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text([review.automatic ? "Automatic" : nil, review.effort, elapsed(since: start, now: context.date)]
                        .compactMap { $0 }.joined(separator: " · "))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Stop") { model.cancel(review.id) }
        }
    }
}

// MARK: - Pending and failed

struct PendingCard: View {
    let review: Review
    let item: TrackedPR
    @State private var copied = false

    var body: some View {
        ReviewCardChrome {
            Image(systemName: "paperplane").foregroundStyle(.blue)
            Text("Your review").fontWeight(.semibold).layoutPriority(1)
            Pill(text: "Pending")
        } content: {
            ReviewReadOnly(review: review)
                .padding(14)
        } footer: {
            Image(systemName: "paperplane")
            Text("Pending on GitHub").fontWeight(.semibold)
            Text("Only you can see it until you submit it").foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button(copied ? "Copied" : "Copy Summary") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(review.onGitHub?.body ?? review.postedBody ?? review.summaryText, forType: .string)
                copied = true
            }
            .help("GitHub drops a pending review's summary when you submit from the web; paste it into the Submit review box.")
            Button("Submit on GitHub") {
                NSWorkspace.shared.open(URL(string: item.pr.url + "/files") ?? item.pr.key.webURL)
            }
        }
    }
}

struct FailedCard: View {
    let review: Review
    @Environment(AppModel.self) private var model
    @State private var showingLog = false

    var body: some View {
        ReviewCardChrome {
            Image(systemName: "sparkles").foregroundStyle(.secondary)
            Text("Claude's review").fontWeight(.semibold).layoutPriority(1)
            Text(review.command ?? "").foregroundStyle(.secondary)
        } content: {
            if showingLog {
                LogView(entries: review.log)
                    .frame(height: 220)
                    .padding(14)
            }
        } footer: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
            Text("The review stopped").fontWeight(.semibold)
            Text(review.error ?? "").foregroundStyle(.secondary).truncationMode(.tail).help(review.error ?? "")
            Spacer(minLength: 8)
            Button("Discard") { model.dismiss(review.id) }
            if review.herdr != nil {
                Button("Show in herdr") { model.showInHerdr(review.id) }
            }
            Button(showingLog ? "Hide Log" : "Show Log") { showingLog.toggle() }
            Button("Try Again") { model.reviewAgain(review.id) }
        }
    }
}

/// The review as it is on GitHub once synced from there, or else as drafted.
struct ReviewReadOnly: View {
    let review: Review

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let posted = review.onGitHub {
                MarkdownText(posted.body.isEmpty ? "_No summary_" : posted.body)
                ForEach(posted.comments, id: \.url) { comment in
                    VStack(alignment: .leading, spacing: 4) {
                        Link(comment.location, destination: URL(string: comment.url) ?? review.pr.key.webURL)
                            .font(.callout.monospaced())
                        MarkdownText(comment.body)
                    }
                }
            } else {
                MarkdownText(review.summaryText)
                ForEach(review.comments.filter(\.include)) { comment in
                    VStack(alignment: .leading, spacing: 4) {
                        Link(comment.location, destination: comment.blobURL(review.pr))
                            .font(.callout.monospaced())
                        MarkdownText(comment.text)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
