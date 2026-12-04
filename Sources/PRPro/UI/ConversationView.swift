import SwiftUI
import WebKit

/// The pull request's description, comments, reviews and events, with its details alongside.
struct ConversationView: View {
    let item: TrackedPR
    @Environment(AppModel.self) private var model

    var body: some View {
        let conversation = model.conversations[item.id]
        ZStack {
            if let conversation {
                ConversationWebView(html: ConversationHTML(item: item, conversation: conversation, viewer: model.viewer).document)
            } else if let error = model.conversationErrors[item.id] {
                ContentUnavailableView {
                    Label("Couldn't Load the Conversation", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { model.loadConversation(item.id) }
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if conversation != nil, let error = model.conversationErrors[item.id] {
                Banner(icon: "exclamationmark.triangle.fill", text: "Couldn't refresh: \(error)") {
                    Button("Try Again") { model.loadConversation(item.id) }
                }
                .background(.bar)
            }
        }
    }
}

/// A web view that fills the space it's given, rather than asking for room for the whole page.
private final class FillingWebView: WKWebView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
}

/// A web view that keeps its scroll position when its HTML changes.
private struct ConversationWebView: NSViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> FillingWebView {
        let configuration = WKWebViewConfiguration()
        // The HTML comes from GitHub; the app's own scripts still run.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = FillingWebView(frame: .zero, configuration: configuration)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = context.coordinator
        return view
    }

    func updateNSView(_ view: FillingWebView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.loadedHTML != html else { return }
        let first = coordinator.loadedHTML == nil
        coordinator.loadedHTML = html
        if first {
            view.loadHTMLString(html, baseURL: URL(string: "https://github.com/"))
            return
        }
        view.evaluateJavaScript("window.scrollY") { result, _ in
            coordinator.restoreY = result as? Double
            view.loadHTMLString(html, baseURL: URL(string: "https://github.com/"))
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedHTML: String?
        var restoreY: Double?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let y = restoreY else { return }
            restoreY = nil
            webView.evaluateJavaScript("window.scrollTo(0, \(y))")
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
        <body><div class="layout"><main>\(main)</main><aside>\(aside)</aside></div></body></html>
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

    // MARK: Details

    private var aside: String {
        let status = item.status
        var sections: [String] = []
        let reviewers = status.reviewers.map { reviewer -> String in
            let (text, tone) = switch reviewer.state {
            case "APPROVED": ("Approved", "good")
            case "CHANGES_REQUESTED": ("Changes requested", "bad")
            case "REQUESTED": ("Requested", "muted")
            case "DISMISSED": ("Dismissed", "muted")
            default: ("Commented", "muted")
            }
            let person = Person(login: reviewer.login, avatar: reviewer.avatar)
            let face = reviewer.isTeam ? "<span class=\"avatar team\" style=\"width:18px;height:18px\"></span>" : avatar(person, size: 18)
            return "<div class=\"person\">\(face)<span class=\"grow\">\(escape(reviewer.login))</span><span class=\"\(tone)\">\(text)</span></div>"
        }
        sections.append(section("Reviewers", reviewers.isEmpty ? "<span class=\"muted\">None</span>" : reviewers.joined()))
        if status.state == .open {
            let checks: (String, String) = switch status.checks {
            case "SUCCESS"?: ("Passing", "good")
            case "FAILURE"?, "ERROR"?: ("Failing", "bad")
            case "PENDING"?, "EXPECTED"?: ("Running", "warn")
            default: ("None", "muted")
            }
            sections.append(section("Checks", "<span class=\"\(checks.1)\">\(checks.0)</span>"))
            let merging: (String, String) = switch status.mergeable {
            case "CONFLICTING"?: ("Has conflicts", "bad")
            case "MERGEABLE"?: ("No conflicts", "good")
            default: ("Checking…", "muted")
            }
            sections.append(section("Merging", "<span class=\"\(merging.1)\">\(merging.0)</span>"))
        }
        if !conversation.assignees.isEmpty {
            sections.append(section("Assignees", conversation.assignees.map { person in
                "<div class=\"person\">\(avatar(person, size: 18))<span class=\"grow\">\(escape(person.login))</span></div>"
            }.joined()))
        }
        if !status.labels.isEmpty {
            sections.append(section("Labels", "<div class=\"labels\">" + status.labels.map { label in
                "<span class=\"label\" style=\"--label:#\(escape(label.color))\">\(escape(label.name))</span>"
            }.joined() + "</div>"))
        }
        if let milestone = conversation.milestone {
            sections.append(section("Milestone", escape(milestone)))
        }
        sections.append(section("Branch", "<code class=\"branch\">\(escape(item.pr.headRef))</code> <span class=\"muted\">into</span> <code class=\"branch\">\(escape(item.pr.baseRef))</code>"))
        let files = item.pr.changedFiles == 1 ? "1 file" : "\(item.pr.changedFiles) files"
        sections.append(section("Changes", "<span class=\"good\">+\(item.pr.additions)</span> <span class=\"bad\">−\(item.pr.deletions)</span> in \(files)"))
        return sections.joined()
    }

    private func section(_ title: String, _ content: String) -> String {
        "<div class=\"section\"><h4>\(title)</h4>\(content)</div>"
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
        html, body { overflow-y: auto; overflow-x: hidden; }
        .body { overflow-wrap: anywhere; } .body pre { overflow-x: auto; white-space: pre-wrap; } .body table { display: block; overflow-x: auto; }
        .card > header { flex-wrap: wrap; }
        .layout { display: flex; gap: 28px; padding: 16px 20px 48px; align-items: flex-start; }
        main { flex: 1 1 auto; min-width: 0; max-width: 900px; }
        aside { flex: 0 0 190px; font-size: 12px; position: sticky; top: 16px; }
        @media (max-width: 640px) {
          .layout { flex-direction: column; align-items: stretch; gap: 12px; }
          aside { position: static; flex: none; width: 100%; padding-top: 12px; border-top: 1px solid var(--border);
                  display: grid; grid-template-columns: repeat(auto-fill, minmax(170px, 1fr)); gap: 4px 20px; }
        }
        .muted { color: var(--muted); } .good { color: var(--good); } .bad { color: var(--bad); } .warn { color: var(--warn); }
        a.muted:hover { color: var(--link); }
        .item { margin: 0 0 16px; }
        .avatar { border-radius: 50%; flex: none; background: var(--header); display: inline-block; vertical-align: middle; }
        .avatar.team { border-radius: 4px; }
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
        .section { padding: 0 0 12px; margin: 0 0 12px; border-bottom: 1px solid var(--border); }
        .section h4 { margin: 0 0 6px; font-size: 11px; font-weight: 600; color: var(--muted); }
        .person { display: flex; align-items: center; gap: 7px; margin: 4px 0; } .grow { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
        .labels { display: flex; flex-wrap: wrap; gap: 4px; }
        .label { font-size: 11px; font-weight: 600; padding: 1px 8px; border-radius: 999px; border: 1px solid var(--label); color: var(--fg);
                 background: color-mix(in srgb, var(--label) 22%, transparent); }
        code.branch { font-size: 11px; word-break: break-all; }
        """
}
