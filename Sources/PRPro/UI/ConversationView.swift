import SwiftUI
import WebKit

/// The pull request's description, comments, reviews and events, then Claude's review, in one scrolling column.
struct ConversationView: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model
    @State private var pageHeight: CGFloat = 0

    var body: some View {
        let conversation = model.conversations[item.id]
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let conversation {
                        ConversationWebView(html: ConversationHTML(item: item, conversation: conversation, viewer: model.viewer).document,
                                            height: $pageHeight)
                            .frame(height: max(pageHeight, 1))
                    } else if let error = model.conversationErrors[item.id] {
                        ContentUnavailableView {
                            Label("Couldn't Load the Conversation", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("Try Again") { model.loadConversation(item.id) }
                        }
                        .padding(.vertical, 40)
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    }
                    ReviewCard(item: item)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                        .id(Self.cardID)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.draftScrollRequest) {
                withAnimation { proxy.scrollTo(Self.cardID, anchor: .top) }
            }
        }
        .overlay(alignment: .top) {
            if conversation != nil, let error = model.conversationErrors[item.id] {
                Banner(icon: "exclamationmark.triangle.fill", text: "Couldn't refresh: \(error)") {
                    Button("Try Again") { model.loadConversation(item.id) }
                }
                .background(.bar)
            }
        }
    }

    static let cardID = "review-card"
}

/// A web view that never scrolls itself, so the scroll view around it keeps working.
private final class PageWebView: WKWebView {
    var onWidthChange: (() -> Void)?
    private var lastWidth: CGFloat = 0

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastWidth) > 0.5 {
            lastWidth = newSize.width
            onWidthChange?()
        }
    }
}

/// The conversation page at its full height, which it reports as it changes.
private struct ConversationWebView: NSViewRepresentable {
    let html: String
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    func makeNSView(context: Context) -> PageWebView {
        let configuration = WKWebViewConfiguration()
        // The HTML comes from GitHub; the app's own scripts still run.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let coordinator = context.coordinator
        // Reports the height whenever it changes, as when images load or a thread is opened.
        let script = WKUserScript(source: """
            new ResizeObserver(() => webkit.messageHandlers.height.postMessage(document.documentElement.scrollHeight))
                .observe(document.body);
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
        configuration.userContentController.addUserScript(script)
        configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "height")
        let view = PageWebView(frame: .zero, configuration: configuration)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = coordinator
        view.onWidthChange = { [weak view] in
            if let view { coordinator.measure(view) }
        }
        return view
    }

    func updateNSView(_ view: PageWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.height = $height
        guard coordinator.loadedHTML != html else { return }
        coordinator.loadedHTML = html
        view.loadHTMLString(html, baseURL: URL(string: "https://github.com/"))
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var height: Binding<CGFloat>
        var loadedHTML: String?

        init(height: Binding<CGFloat>) { self.height = height }

        func measure(_ view: WKWebView) {
            view.evaluateJavaScript("document.documentElement.scrollHeight") { [weak self] result, _ in
                if let value = result as? Double { self?.set(value) }
            }
        }

        private func set(_ value: Double) {
            let measured = CGFloat(value.rounded(.up))
            if abs(height.wrappedValue - measured) > 0.5 { height.wrappedValue = measured }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let value = message.body as? Double { set(value) } else if let value = message.body as? Int { set(Double(value)) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            measure(webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url else { return .allow }
            if url.fragment != nil, url.absoluteString.hasPrefix("https://github.com/#") { return .allow }
            NSWorkspace.shared.open(url)
            return .cancel
        }
    }
}

/// The conversation as an HTML page.
struct ConversationHTML {
    let item: TrackedPR
    let conversation: Conversation
    let viewer: String

    var document: String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="color-scheme" content="light dark">
        <style>\(MarkdownStyle.css)\(Self.css)</style></head>
        <body><main>\(main)</main></body></html>
        """
    }

    // MARK: Timeline

    private var main: String {
        var html = card(person: conversation.author, action: "opened this pull request", at: conversation.createdAt,
                        body: conversation.bodyHTML.isEmpty ? "<p class=\"muted\">No description provided.</p>" : conversation.bodyHTML)
        let reviewIDs = Set(conversation.entries.filter { $0.kind == .review }.map(\.id))
        let threadsByReview = Dictionary(grouping: conversation.threads.filter { $0.reviewID.map(reviewIDs.contains) ?? false }) { $0.reviewID! }
        var commits: [Conversation.Entry] = []
        func flushCommits() {
            guard !commits.isEmpty else { return }
            html += commitGroup(commits)
            commits = []
        }
        var previous: Conversation.Entry?
        for entry in conversation.entries {
            defer { previous = entry }
            if entry.kind == .commit {
                if let last = commits.last, last.actor?.login != entry.actor?.login { flushCommits() }
                commits.append(entry)
                continue
            }
            flushCommits()
            switch entry.kind {
            case .comment:
                html += card(person: entry.actor, action: "commented", at: entry.at, body: entry.html ?? "", url: entry.url)
            case .review:
                html += review(entry, threads: threadsByReview[entry.id] ?? [])
            case .event:
                // GitHub closes a pull request as it merges it.
                if entry.text == "closed this", previous?.text?.hasPrefix("merged") == true { break }
                html += event(entry.actor, text: escape(entry.text ?? ""), at: entry.at)
            case .commit:
                break
            }
        }
        flushCommits()
        if conversation.truncated {
            html += "<p class=\"muted note\">Some of the history isn't shown here. <a href=\"\(escape(item.pr.url))\">See it on GitHub</a>.</p>"
        }
        return html
    }

    private func card(person: Person?, action: String, at: Date, body: String, url: String? = nil, badge: String = "") -> String {
        let name = person.map(name) ?? "ghost"
        let time = url.map { "<a class=\"muted\" href=\"\(escape($0))\">\(relative(at))</a>" } ?? "<span class=\"muted\">\(relative(at))</span>"
        return """
            <section class="item"><div class="card">
            <header>\(avatar(person, size: 20))<b>\(name)</b> <span class="muted">\(action)</span>\(badge)<span class="spacer"></span>\(time)</header>
            <div class="body">\(body)</div></div></section>
            """
    }

    private func review(_ entry: Conversation.Entry, threads: [Conversation.Thread]) -> String {
        let (action, icon, tone) = switch entry.reviewState {
        case "APPROVED": ("approved these changes", "✓", "good")
        case "CHANGES_REQUESTED": ("requested changes", "!", "bad")
        case "DISMISSED": ("reviewed (dismissed)", "–", "muted")
        default: ("reviewed", "•", "muted")
        }
        let body = entry.html ?? ""
        // Replies to earlier threads are shown in those threads.
        if body.isEmpty && threads.isEmpty && entry.reviewState == "COMMENTED" { return "" }
        if body.isEmpty && threads.isEmpty {
            return event(entry.actor, text: action, at: entry.at, mark: "<span class=\"dot \(tone)\">\(icon)</span>")
        }
        let threadHTML = threads.map(thread).joined()
        let name = entry.actor.map(name) ?? "ghost"
        let time = entry.url.map { "<a class=\"muted\" href=\"\(escape($0))\">\(relative(entry.at))</a>" } ?? relative(entry.at)
        return """
            <section class="item"><div class="card">
            <header><span class="dot \(tone)">\(icon)</span>\(avatar(entry.actor, size: 20))<b>\(name)</b> <span class="muted">\(action)</span><span class="spacer"></span>\(time)</header>
            \(body.isEmpty ? "" : "<div class=\"body\">\(body)</div>")\(threadHTML.isEmpty ? "" : "<div class=\"threads\">\(threadHTML)</div>")
            </div></section>
            """
    }

    private func thread(_ thread: Conversation.Thread) -> String {
        var location = escape(thread.path)
        if let line = thread.line { location += thread.startLine.map { ":\($0)-\(line)" } ?? ":\(line)" }
        var tags = ""
        if thread.isOutdated { tags += "<span class=\"tag\">Outdated</span>" }
        if thread.isResolved { tags += "<span class=\"tag\">Resolved</span>" }
        let hunk = thread.diffHunk.map { hunk in
            let lines = hunk.split(separator: "\n", omittingEmptySubsequences: false).suffix(4)
            let rows = lines.map { line -> String in
                let kind = line.hasPrefix("+") ? "add" : line.hasPrefix("-") ? "del" : ""
                return "<div class=\"\(kind)\">\(escape(String(line)))</div>"
            }.joined()
            return "<div class=\"hunk\">\(rows)</div>"
        } ?? ""
        let comments = thread.comments.map { comment in
            """
            <div class="comment"><div class="who">\(avatar(comment.author, size: 16))<b>\(comment.author.map(name) ?? "ghost")</b>
            <a class="muted" href="\(escape(comment.url))">\(relative(comment.at))</a></div><div class="body">\(comment.html)</div></div>
            """
        }.joined()
        let open = thread.isResolved ? "" : " open"
        return "<details class=\"thread\"\(open)><summary><code>\(location)</code>\(tags)</summary>\(hunk)\(comments)</details>"
    }

    private func commitGroup(_ commits: [Conversation.Entry]) -> String {
        let actor = commits.first?.actor
        let count = commits.count == 1 ? "a commit" : "\(commits.count) commits"
        let list = commits.map { commit in
            let sha = commit.commit.map { "<code>\(escape($0))</code>" } ?? ""
            let headline = escape(commit.text ?? "")
            let link = commit.url.map { "<a href=\"\(escape($0))\">\(headline)</a>" } ?? headline
            return "<li>\(link) \(sha)</li>"
        }.joined()
        return event(actor, text: "added \(count)", at: commits.last!.at, extra: "<ul class=\"commits\">\(list)</ul>")
    }

    private func event(_ actor: Person?, text: String, at: Date, mark: String = "<span class=\"dot\"></span>", extra: String = "") -> String {
        "<div class=\"event\">\(mark)<div><b>\(actor.map(name) ?? "Someone")</b> \(text) <span class=\"muted\">\(relative(at))</span>\(extra)</div></div>"
    }

    // MARK: Helpers

    private func name(_ person: Person) -> String {
        let login = escape(person.login)
        let you = person.login.caseInsensitiveCompare(viewer) == .orderedSame ? " <span class=\"tag\">You</span>" : ""
        return person.isBot ? "\(login) <span class=\"tag\">bot</span>" : login + you
    }

    private func avatar(_ person: Person?, size: Int) -> String {
        guard let person else { return "<span class=\"avatar\" style=\"width:\(size)px;height:\(size)px\"></span>" }
        let source = person.avatar ?? "https://github.com/\(person.login).png?size=\(size * 2)"
        return "<img class=\"avatar\" src=\"\(escape(source))\" width=\"\(size)\" height=\"\(size)\" alt=\"\">"
    }

    private func relative(_ date: Date) -> String {
        let text = Date().timeIntervalSince(date) < 30 * 24 * 3600
            ? Self.relativeFormatter.localizedString(for: date, relativeTo: Date())
            : "on " + date.formatted(date: .abbreviated, time: .omitted)
        return "<span title=\"\(date.formatted(date: .long, time: .shortened))\">\(text)</span>"
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let css = """
        :root { --card: rgba(127,127,127,0.06); --header: rgba(127,127,127,0.09); --good: #1a7f37; --bad: #cf222e; --warn: #9a6700; }
        @media (prefers-color-scheme: dark) { :root { --good: #3fb950; --bad: #f85149; --warn: #d29922; } }
        html, body { overflow: hidden; }
        .body { overflow-wrap: anywhere; } .body pre { overflow-x: auto; white-space: pre-wrap; } .body table { display: block; overflow-x: auto; }
        .card > header { flex-wrap: wrap; }
        main { display: block; padding: 16px 20px 4px; }
        .muted { color: var(--muted); } .good { color: var(--good); } .bad { color: var(--bad); } .warn { color: var(--warn); }
        a.muted:hover { color: var(--link); }
        .item { margin: 0 0 16px; }
        .avatar { border-radius: 50%; flex: none; background: var(--header); display: inline-block; vertical-align: middle; }
        .card { flex: 1; min-width: 0; border: 1px solid var(--border); border-radius: 8px; overflow: hidden; }
        .card > header { display: flex; align-items: center; gap: 6px; padding: 7px 12px; background: var(--header); border-bottom: 1px solid var(--border); font-size: 12.5px; }
        .card > .body { padding: 10px 12px; }
        .card > .body > :first-child { margin-top: 0; } .card > .body > :last-child { margin-bottom: 0; }
        .spacer { flex: 1; }
        .dot { width: 18px; height: 18px; border-radius: 50%; flex: none; display: inline-flex; align-items: center; justify-content: center;
               font-size: 11px; font-weight: 700; color: white; background: var(--muted); align-self: center; }
        .dot.good { background: var(--good); } .dot.bad { background: var(--bad); }
        .event > .dot:empty { width: 8px; height: 8px; margin: 0 5px; }
        .event { display: flex; gap: 10px; align-items: flex-start; margin: 0 0 16px 12px; font-size: 12.5px; }
        .event > .dot { align-self: flex-start; margin-top: 1px; } .event > .dot:empty { margin-top: 5px; }
        .commits { margin: 6px 0 0; padding-left: 18px; } .commits li { margin: 2px 0; }
        .commits a { color: inherit; } .commits code { font-size: 11px; color: var(--muted); }
        .threads { padding: 4px 12px 10px; }
        .thread { border: 1px solid var(--border); border-radius: 6px; margin-top: 8px; overflow: hidden; }
        .thread > summary { padding: 6px 10px; background: var(--header); font-size: 12px; display: flex; gap: 8px; align-items: center; list-style: none; }
        .thread > summary::-webkit-details-marker { display: none; }
        .thread > summary code { background: none; padding: 0; }
        .hunk { font: 11px/1.45 ui-monospace, Menlo, monospace; white-space: pre-wrap; border-bottom: 1px solid var(--border); padding: 4px 0; }
        .hunk > div { padding: 0 10px; } .hunk .add { background: rgba(46,160,67,0.15); } .hunk .del { background: rgba(248,81,73,0.15); }
        .comment { padding: 8px 10px; } .comment + .comment { border-top: 1px solid var(--border); }
        .comment .who { display: flex; align-items: center; gap: 6px; font-size: 12px; margin-bottom: 4px; } .comment .body > :last-child { margin-bottom: 0; }
        .tag { font-size: 10.5px; font-weight: 600; border: 1px solid var(--border); border-radius: 999px; padding: 0 6px; color: var(--muted); margin-left: 4px; }
        .note { margin-left: 12px; }
        """
}
