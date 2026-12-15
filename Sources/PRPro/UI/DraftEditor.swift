import SwiftUI

/// Claude's draft, for the user to edit and post. Each comment, and the summary, has room for the user's own words,
/// with Claude's text below them.
struct DraftCard: View {
    @Binding var review: Review
    let item: TrackedPR
    @Environment(AppModel.self) private var model
    @State private var comparing = false

    var body: some View {
        let index = model.diffIndex(for: review)
        ReviewCardChrome(emphasized: true) {
            AvatarImage(login: model.viewer, url: nil, size: 20)
            Text("Your review").fontWeight(.semibold).layoutPriority(1)
            Pill(text: "Draft")
            Text(headerDetail).foregroundStyle(.secondary).truncationMode(.tail)
            Spacer(minLength: 4)
            if review.herdr != nil, review.agentStatus == "working" {
                ProgressView().controlSize(.mini)
                Text("Claude is working in herdr").foregroundStyle(.secondary).fixedSize()
            } else if review.herdr != nil, review.agentStatus == "blocked" {
                Image(systemName: "bubble.left.and.exclamationmark.bubble.right").foregroundStyle(.orange)
                Text("Claude is waiting for you in herdr").foregroundStyle(.secondary).fixedSize()
            }
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                if let error = review.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .lineLimit(4)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                }
                QuotedText(words: $review.summaryWords, claude: $review.summary, unquoted: $review.summaryUnquoted,
                           wordsLabel: "Your words for the summary", claudeLabel: "Claude's summary")
                    .padding(14)
                ForEach($review.comments) { $comment in
                    Divider()
                    CommentEditor(comment: $comment, pr: review.pr, context: index?.context(
                        path: comment.path, line: comment.line, startLine: comment.startLine) ?? [])
                }
            }
            .disabled(review.status == .posting)
        } footer: {
            footer
        }
        .sheet(isPresented: $comparing) {
            CompareSheet(review: review, onKeepMine: { model.keepMine(review.id) }, onUseClaudes: { model.useClaudes(review.id) })
        }
    }

    private var headerDetail: String {
        let when = (review.finishedAt ?? review.createdAt).formatted(.relative(presentation: .named))
        let placement = review.quoteClaude == false ? "Claude's comments are below your words" : "Claude's comments are quoted below your words"
        return [placement, review.command, when].compactMap { $0 }.joined(separator: " · ")
    }

    private var counts: String {
        let included = review.comments.filter(\.include)
        guard !review.comments.isEmpty else { return "No comments, only a summary" }
        let bare = included.filter { !$0.hasWords }.count
        let total = "\(included.count) of \(review.comments.count) comment\(review.comments.count == 1 ? "" : "s")"
        return bare == 0 ? total : "\(total) · \(bare) \(bare == 1 ? "has" : "have") no words of yours"
    }

    @ViewBuilder
    private var footer: some View {
        if review.status == .posting {
            ProgressView().controlSize(.small)
            Text("Posting to GitHub").fontWeight(.semibold)
            Spacer(minLength: 8)
        } else if review.incomingDraft != nil {
            wrapping {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text("Claude has a new draft, and you've changed this one").fontWeight(.semibold)
            } actions: {
                Button("Compare") { comparing = true }
                Button("Keep Mine") { model.keepMine(review.id) }
                Button("Use Claude's") { model.useClaudes(review.id) }
            }
        } else {
            wrapping { status } actions: { actions }
        }
    }

    /// The status and the actions on one line when they fit, otherwise the status above the actions, which wrap if they must.
    private func wrapping<Status: View, Actions: View>(@ViewBuilder _ status: () -> Status,
                                                       @ViewBuilder actions: () -> Actions) -> some View {
        let status = status(), actions = actions()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                status
                Spacer(minLength: 8)
                actions
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) { status }
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    actions
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) { status }
                FlowLayout(spacing: 10, lineSpacing: 8) { actions }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var status: some View {
        if let note = review.revisionNote {
            Text("Claude revised the draft").fontWeight(.semibold)
            Text(note).foregroundStyle(.secondary).truncationMode(.tail)
            if review.undoDraft != nil {
                Button("Undo") { model.undoRevision(review.id) }
            }
            Button {
                model.dismissRevisionNote(review.id)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
        } else if item.isOpen, item.pr.headSha != review.pr.headSha {
            Image(systemName: "arrow.clockwise")
            Text("New commits since Claude's review").fontWeight(.semibold)
                .help("Claude reviewed \(review.pr.headSha.prefix(7)); the head is now \(item.pr.headSha.prefix(7)).")
            Button("Review Again") { model.reviewAgain(review.id) }
        } else {
            Text(counts).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actions: some View {
        if review.herdr != nil {
            Button("Show in herdr") { model.showInHerdr(review.id) }
        } else if review.sessionID != nil, review.workspace?.hasCheckout == true {
            Button("Discuss in herdr") { model.discussInHerdr(review.id) }
                .disabled(model.openingHerdr.contains(review.id))
                .help("Continue Claude's session in a herdr tab, where it can revise the draft")
        }
        Button("Discard") { model.dismiss(review.id) }
        Picker("Review type", selection: $review.event) {
            ForEach(ReviewEvent.allCases) { Text($0.label).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .help("Post as a comment, an approval, or a request for changes")
        Menu {
            Button("Send as Pending Review") { model.post(review.id, event: nil) }
        } label: {
            Text("Post Review")
        } primaryAction: {
            model.post(review.id, event: review.event)
        }
        .menuStyle(.button)
        .buttonStyle(.borderedProminent)
        .fixedSize()
        .help("Post the review, or send it as a pending review that only you can see until you submit it on GitHub")
    }
}

/// The user's words above Claude's text, which is quoted unless the user chose otherwise.
struct QuotedText: View {
    @Binding var words: String
    @Binding var claude: String
    /// Claude's suggested fix, for a comment.
    var suggestion: Binding<String>?
    @Binding var unquoted: Bool?
    var wordsLabel: String
    var claudeLabel: String
    @State private var editing = false
    /// Whether there was a suggested fix to edit when editing started.
    @State private var editingSuggestion = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GrowingTextEditor(text: $words, minHeight: 0, placeholder: "Add your own words above Claude's")
                .accessibilityLabel(wordsLabel)
            HStack(alignment: .top, spacing: 8) {
                if editing {
                    VStack(alignment: .leading, spacing: 6) {
                        GrowingTextEditor(text: $claude, minHeight: 40)
                            .accessibilityLabel(claudeLabel)
                        if let suggestion, editingSuggestion {
                            Text("Claude suggests:").foregroundStyle(.secondary)
                            GrowingTextEditor(text: suggestion, minHeight: 0)
                                .accessibilityLabel("Claude's suggested fix")
                        }
                    }
                } else {
                    let text = DraftComment.claudeText(body: claude, suggestion: suggestion?.wrappedValue ?? "").trimmed
                    MarkdownText(text.isEmpty ? "_Nothing from Claude_" : text)
                        .foregroundStyle(unquoted == true ? .primary : .secondary)
                }
                Button {
                    editingSuggestion = !(suggestion?.wrappedValue.trimmed.isEmpty ?? true)
                    editing.toggle()
                } label: {
                    Image(systemName: editing ? "checkmark" : "pencil")
                }
                .buttonStyle(.borderless)
                .help(editing ? "Done editing Claude's text" : "Edit Claude's text")
            }
            .padding(.leading, unquoted == true ? 0 : 12)
            .overlay(alignment: .leading) {
                if unquoted != true {
                    Rectangle().fill(Color.secondary.opacity(0.45)).frame(width: 3)
                }
            }
        }
    }
}

struct CommentEditor: View {
    @Binding var comment: DraftComment
    let pr: PullRequest
    let context: [DiffIndex.Line]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("Include", isOn: $comment.include)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .padding(.top, 2)
                .help(comment.include ? "Leave this comment out" : "Include this comment")
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    SeverityMenu(severity: $comment.severity)
                    Link(destination: comment.blobURL(pr)) {
                        Text(comment.location)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    if !comment.inDiff {
                        Label("Not on a changed line, so it goes in the summary", systemImage: "arrow.turn.left.up")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Menu {
                        Toggle("Quote Claude's Text", isOn: Binding(
                            get: { comment.unquoted != true },
                            set: { comment.unquoted = $0 ? nil : true }))
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("More")
                }
                if !context.isEmpty {
                    DiffContext(lines: context, highlighted: (comment.startLine ?? comment.line)...comment.line)
                }
                QuotedText(words: $comment.words, claude: $comment.body, suggestion: $comment.suggestion,
                           unquoted: $comment.unquoted, wordsLabel: "Your words for this comment",
                           claudeLabel: "Claude's comment")
            }
        }
        .padding(14)
        .opacity(comment.include ? 1 : 0.5)
    }
}

/// A few lines of the diff, with the commented lines highlighted.
struct DiffContext: View {
    let lines: [DiffIndex.Line]
    let highlighted: ClosedRange<Int>

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines, id: \.number) { line in
                let hit = highlighted.contains(line.number)
                HStack(spacing: 0) {
                    Text(String(line.number))
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                        .padding(.trailing, 10)
                    Text((line.added ? "+" : " ") + line.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 1)
                .background(hit ? Color.green.opacity(0.28) : line.added ? Color.green.opacity(0.12) : .clear)
                .overlay(alignment: .leading) {
                    if hit { Rectangle().fill(Color.green).frame(width: 2) }
                }
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .textSelection(.enabled)
        .padding(.vertical, 3)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
    }
}

/// Claude's new draft beside the one the user changed.
private struct CompareSheet: View {
    let review: Review
    var onKeepMine: () -> Void
    var onUseClaudes: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Claude's new draft and yours").font(.headline).padding(16)
            Divider()
            ScrollView {
                Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 14) {
                    GridRow {
                        Text("Yours").font(.subheadline.weight(.semibold))
                        Text("Claude's new draft").font(.subheadline.weight(.semibold))
                    }
                    GridRow {
                        MarkdownText(review.summary)
                        MarkdownText(review.incomingDraft?.summary ?? "")
                    }
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        Divider().gridCellColumns(2)
                        GridRow {
                            side(row.spot, row.mine)
                            side(row.spot, row.claude)
                        }
                    }
                }
                .padding(16)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Keep Mine") { onKeepMine(); dismiss() }
                Button("Use Claude's") { onUseClaudes(); dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(minWidth: 760, minHeight: 480)
    }

    private struct Row {
        var spot: String
        var mine: String?
        var claude: String?
    }

    private var rows: [Row] {
        var rows = review.comments.map { Row(spot: $0.location, mine: $0.claudeText, claude: nil) }
        for comment in review.incomingDraft?.comments ?? [] {
            let spot = comment.startLine.map { "\(comment.path):\($0)-\(comment.line)" } ?? "\(comment.path):\(comment.line)"
            let parts = comment.parts
            let text = DraftComment.claudeText(body: parts.body, suggestion: parts.suggestion)
            if let i = rows.firstIndex(where: { $0.spot == spot && $0.claude == nil }) {
                rows[i].claude = text
            } else {
                rows.append(Row(spot: spot, mine: nil, claude: text))
            }
        }
        return rows
    }

    @ViewBuilder
    private func side(_ spot: String, _ text: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(spot).font(.callout.monospaced()).foregroundStyle(.secondary)
            if let text {
                MarkdownText(text)
            } else {
                Text("Not in this draft").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A text editor that grows to fit its text, for use inside a scroll view.
struct GrowingTextEditor: View {
    @Binding var text: String
    var minHeight: CGFloat
    var placeholder: String?

    var body: some View {
        // A hidden copy of the text, or the placeholder, sets the height: same font and wrapping, plus room for the
        // line being typed.
        Text(text.isEmpty ? placeholder ?? " " : text + (text.hasSuffix("\n") ? " " : ""))
            .font(.body)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .overlay(alignment: .topLeading) {
                if let placeholder, text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                TextEditor(text: $text)
                    .font(.body)
                    .scrollDisabled(true)
            }
            .editorChrome()
    }
}
