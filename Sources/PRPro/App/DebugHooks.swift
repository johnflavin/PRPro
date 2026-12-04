import AppKit
import WebKit

/// Lets scripts drive the UI for testing. Only active when launched with PRPRO_DEBUG=1.
/// Post the distributed notification "app.prpro.debug" with userInfo keys:
/// "select" (a PR id), "mailbox", "settings" ("open"), "snapshot" (a PNG path; optional "window" title), and "post".
@MainActor
enum DebugHooks {
    static func install(model: AppModel) {
        guard ProcessInfo.processInfo.environment["PRPRO_DEBUG"] == "1" else { return }
        DistributedNotificationCenter.default().addObserver(forName: .init("app.prpro.debug"), object: nil, queue: .main) { note in
            let info = note.userInfo as? [String: String] ?? [:]
            MainActor.assumeIsolated {
                if let id = info["select"] { model.selection = id }
                if let box = info["mailbox"].flatMap(Mailbox.init(rawValue:)) { model.mailbox = box }
                if let filter = info["filter"].flatMap(ListFilter.init(rawValue:)) { model.filter = filter }
                if let text = info["search"] { model.searchText = text }
                if let sort = info["sort"].flatMap(ListSort.init(rawValue:)) { model.sort = sort }
                if let tab = info["detailTab"].flatMap(DetailTab.init(rawValue:)) { model.detailTab = tab }
                if let id = info["markUnread"] { model.setUnread(id, true) }
                if let id = info["markRead"] { model.setUnread(id, false) }
                if let id = info["toggleWatch"] { model.toggleWatching(id) }
                if let size = info["resize"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2,
                   let window = mainWindow {
                    window.setContentSize(NSSize(width: size[0], height: size[1]))
                }
                if let show = info["showDiscussion"] { UserDefaults.standard.set(show == "1", forKey: "showDiscussion") }
                if let mode = info["appearance"] {
                    NSApp.appearance = mode == "light" ? NSAppearance(named: .aqua) : mode == "dark" ? NSAppearance(named: .darkAqua) : nil
                }
                if let on = info["previewAll"] { UserDefaults.standard.set(on == "1", forKey: "debugPreviewAll") }
                if let id = info["toggleIgnore"] { model.toggleIgnored(id) }
                if let id = info["removeAdded"] { model.removeAdded(id) }
                if info["poll"] == "1" { Task { await model.poll() } }
                if let id = info["start"], let pr = model.tracked[id]?.pr { model.startReview(pr, options: model.reviewOptions(for: pr)) }
                if let text = info["addPR"] { Task { try? await model.addPullRequest(text) } }
                if info["showAddPR"] == "1" { model.showingAddPR = true }
                if info["showAddRepo"] == "1" { model.showingAddRepo = true }
                if let slug = info["unfollow"] { model.unfollowRepository(slug) }
                if let scope = info["addScope"] { model.addScope(scope) }
                if let scope = info["removeScope"] { model.removeScope(scope) }
                if let scope = info["follow"] {
                    var policy = model.settings.ownPolicy(scope)
                    policy.follow = true
                    model.settings.setOwnPolicy(policy, for: scope)
                }
                if let scope = info["scope"] { UserDefaults.standard.set(scope, forKey: "reviewSettingsScope") }
                if let editing = info["editingAuth"] { model.setEditingAuth(editing == "1") }
                if info["authChanged"] == "1" { model.githubAuthChanged() }
                if let path = info["dumpState"] {
                    let items = model.tracked.values.sorted { $0.id < $1.id }.map { item in
                        let reasons = item.reasons.map(\.rawValue).sorted().joined(separator: ",")
                        let state = item.isOpen ? item.attention.rawValue : item.status.state.rawValue
                        return "\(state)\t\(item.unread ? "unread" : "read")\t\(item.id)\t\(reasons)\t\(item.status.activity?.summary(viewer: model.viewer) ?? "")"
                    }
                    let lines = ["lastPoll=\(model.lastPoll.map { "\($0)" } ?? "nil") polling=\(model.isPolling) error=\(model.pollError ?? "nil")",
                                 "viewer=\(model.viewer) tracked=\(model.tracked.count) selection=\(model.selection ?? "nil") mailbox=\(model.mailbox.rawValue) visible=\(model.visible.count)"] + items
                    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
                }
                if let text = info["discuss"], let id = model.selection, let review = model.latestReview(id) {
                    UserDefaults.standard.set(true, forKey: "showDiscussion")
                    model.discuss(review.id, message: text)
                }
                // "pending", or an event such as "COMMENT". Posts to GitHub.
                if let how = info["post"], let id = model.selection, let review = model.latestReview(id) {
                    model.post(review.id, event: ReviewEvent(rawValue: how))
                }
                if let path = info["keychainTest"] {
                    Task {
                        let account = "debug-test"
                        let wrote = Keychain.write("not-a-real-token", account: account)
                        let read = Keychain.read(account)
                        let check = await GitHub.describe(token: read ?? "")
                        Keychain.delete(account)
                        let gone = Keychain.read(account) == nil
                        let report = "wrote=\(wrote) readBack=\(read == "not-a-real-token") deleted=\(gone)\ncheck: \(check)\n"
                        try? report.write(toFile: path, atomically: true, encoding: .utf8)
                    }
                }
                if info["settings"] == "open" {
                    NSApp.activate()
                    if let menu = NSApp.mainMenu?.items.first?.submenu,
                       let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
                        menu.performActionForItem(at: index)
                    }
                }
                if let tab = info["tab"] {
                    clickToolbarItem(labelled: tab)
                }
                if let y = info["scroll"].flatMap(Double.init) {
                    scroll(windowTitle: info["window"], to: y)
                }
                if let path = info["snapshot"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        snapshot(windowTitle: info["window"], to: path)
                    }
                }
            }
        }
    }

    private static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }
    }

    private static func window(titled title: String?) -> NSWindow? {
        guard let title else { return mainWindow }
        return NSApp.windows.first { $0.isVisible && $0.title.contains(title) }
    }

    /// Switches Settings tabs, which are toolbar items.
    private static func clickToolbarItem(labelled label: String) {
        for window in NSApp.windows where window.isVisible {
            if let item = window.toolbar?.items.first(where: { $0.label == label }), let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            }
        }
    }

    /// Scrolls the window's tallest scroll view.
    private static func scroll(windowTitle: String?, to y: Double) {
        let window = window(titled: windowTitle)
        var webViews: [WKWebView] = []
        func collectWeb(_ v: NSView) {
            if let web = v as? WKWebView { webViews.append(web) }
            v.subviews.forEach(collectWeb)
        }
        if let content = window?.contentView { collectWeb(content) }
        if let web = webViews.max(by: { $0.frame.height < $1.frame.height }) {
            web.evaluateJavaScript("window.scrollTo(0, \(y))")
            return
        }
        var views: [NSScrollView] = []
        func collect(_ v: NSView) {
            if let scroll = v as? NSScrollView { views.append(scroll) }
            v.subviews.forEach(collect)
        }
        if let content = window?.contentView { collect(content) }
        guard let target = views.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return }
        target.contentView.scroll(to: NSPoint(x: 0, y: y))
        target.reflectScrolledClipView(target.contentView)
    }

    private static func snapshot(windowTitle: String?, to path: String) {
        let window = switch windowTitle {
        case "sheet": NSApp.windows.first { $0.isSheet && $0.isVisible }
        case "popover": NSApp.windows.first { $0.className.contains("Popover") && $0.isVisible }
        default: window(titled: windowTitle)
        }
        guard let view = window?.contentView?.superview ?? window?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            let titles = NSApp.windows.map { "\($0.title) id=\($0.identifier?.rawValue ?? "") visible=\($0.isVisible)" }.joined(separator: "\n")
            try? titles.write(toFile: path + ".txt", atomically: true, encoding: .utf8)
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        if let window {
            var lines = ["window \(window.frame)", "layout \(window.contentLayoutRect)",
                         "content \(window.contentView?.frame ?? .zero)", "screen \(window.screen?.visibleFrame ?? .zero)"]
            func dump(_ v: NSView, _ depth: Int) {
                guard depth < 16 else { return }
                if v is NSScrollView || v is WKWebView || depth < 3 || v.frame.height > 600 {
                    let scroll = (v as? NSScrollView).map { " scrolledTo=\($0.contentView.bounds.origin)" } ?? ""
                    lines.append(String(repeating: "  ", count: depth) + "\(type(of: v)) \(v.frame)\(scroll)")
                }
                v.subviews.forEach { dump($0, depth + 1) }
            }
            dump(view, 0)
            try? lines.joined(separator: "\n").write(toFile: path + ".txt", atomically: true, encoding: .utf8)
        }
    }
}
