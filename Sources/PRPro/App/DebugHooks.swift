import AppKit
import WebKit

/// Lets scripts drive the UI for testing. Only active when launched with PRPRO_DEBUG=1.
/// Post the distributed notification "app.prpro.debug" with userInfo keys:
/// "select" (a PR id), "mailbox", "settings" ("open"), "snapshot" (a PNG path; optional "window" title), "start",
/// "submitDraft", and "post".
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
                if let id = info["markUnread"] { model.setUnread(id, true) }
                if let id = info["markRead"] { model.setUnread(id, false) }
                if let box = info["markAllRead"].flatMap(Mailbox.init(rawValue:)) { model.markAllRead(box) }
                if let id = info["toggleWatch"] { model.toggleWatching(id) }
                if let size = info["resize"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2,
                   let window = mainWindow {
                    window.setContentSize(NSSize(width: size[0], height: size[1]))
                }
                if let mode = info["appearance"] {
                    NSApp.appearance = mode == "light" ? NSAppearance(named: .aqua) : mode == "dark" ? NSAppearance(named: .darkAqua) : nil
                }
                if let on = info["previewAll"] { UserDefaults.standard.set(on == "1", forKey: "debugPreviewAll") }
                if let id = info["toggleIgnore"] { model.toggleIgnored(id) }
                if let id = info["removeAdded"] { model.removeAdded(id) }
                if info["poll"] == "1" { Task { await model.poll() } }
                if let id = info["start"], let item = model.tracked[id] { model.quickReview(item) }
                if let id = info["reviewOptions"], let item = model.tracked[id] { model.showReviewOptions(item) }
                if info["goToDraft"] == "1" { model.draftScrollRequest = UUID() }
                // Stands in for Claude submitting a draft: copies a submit_review JSON file to the selected review's draft path.
                if let path = info["submitDraft"], let id = model.selection, let review = model.latestReview(id),
                   let target = review.workspace?.claudeDraftPath, let data = FileManager.default.contents(atPath: path) {
                    try? data.write(to: URL(fileURLWithPath: target), options: .atomic)
                }
                if let id = info["discard"], let review = model.latestReview(id) { model.dismiss(review.id) }
                if let action = info["reviewAction"], let id = model.selection, let review = model.latestReview(id) {
                    switch action {
                    case "undo": model.undoRevision(review.id)
                    case "keepMine": model.keepMine(review.id)
                    case "useClaudes": model.useClaudes(review.id)
                    case "cancel": model.cancel(review.id)
                    case "discuss": model.discussInHerdr(review.id)
                    default: break
                    }
                }
                // "index|text" for the selected review's comment, or index -1 for the summary: the user's words, or Claude's text as the user edited it.
                for key in ["setWords", "editClaude"] {
                    guard let value = info[key], let bar = value.firstIndex(of: "|"), let index = Int(value[..<bar]),
                          let id = model.selection, let review = model.latestReview(id) else { continue }
                    let text = String(value[value.index(after: bar)...])
                    model.update(review.id) { review in
                        if index < 0 {
                            if key == "setWords" { review.summaryWords = text } else { review.summary = text }
                        } else if review.comments.indices.contains(index) {
                            if key == "setWords" { review.comments[index].words = text } else { review.comments[index].body = text }
                        }
                    }
                }
                // "repository path|branch|output path": the herdr space a review there would open its tab in.
                if let value = info["herdrPlace"], let herdr = Herdr.locate(model.settings) {
                    let parts = value.components(separatedBy: "|")
                    if parts.count == 3 {
                        Task {
                            var checkout = parts[0]
                            if let git = Git.make(),
                               let found = await WorkspaceBuilder.worktree(of: parts[0], branch: parts[1], git: git) {
                                checkout = found
                            }
                            let place = try? await herdr.place(checkout: checkout)
                            try? "\(place?.spaceID ?? "new space") \(place?.cwd ?? "failed")\n"
                                .write(toFile: parts[2], atomically: true, encoding: .utf8)
                        }
                    }
                }
                if let text = info["addPR"] { Task { try? await model.addPullRequest(text) } }
                if info["showAddPR"] == "1" { model.showingAddPR = true }
                if info["showAddRepo"] == "1" { model.showAddRepository() }
                if let slug = info["repoSettings"] { model.showRepositorySettings(slug) }
                if let slug = info["unfollow"] { model.unfollowRepository(slug) }
                if let slug = info["addRepo"] { model.addRepository(slug) }
                if let slug = info["removeRepo"] { model.removeRepository(slug) }
                if let scope = info["follow"] {
                    var policy = model.settings.ownPolicy(scope)
                    policy.follow = true
                    model.settings.setOwnPolicy(policy, for: scope)
                }
                if let slug = info["repoSelection"] { UserDefaults.standard.set(slug, forKey: RepositorySettings.selectionKey) }
                if let tab = info["settingsTab"] { UserDefaults.standard.set(tab, forKey: SettingsTab.key) }
                if let tab = info["reviewsTab"] { UserDefaults.standard.set(tab, forKey: "reviewSettingsTab") }
                if let tab = info["repoTab"] { UserDefaults.standard.set(tab, forKey: RepositorySettings.tabKey) }
                if let editing = info["editingAuth"] { model.setEditingAuth(editing == "1") }
                if info["authChanged"] == "1" { model.githubAuthChanged() }
                if let path = info["dumpMenu"] {
                    let lines = (NSApp.mainMenu?.items ?? []).flatMap { top -> [String] in
                        top.submenu?.update()
                        return [top.title] + (top.submenu?.items ?? []).map { item in
                            let keys = item.keyEquivalent.isEmpty ? "" : " [\(item.keyEquivalentModifierMask.rawValue >> 16):\(item.keyEquivalent)]"
                            return "  \(item.isSeparatorItem ? "—" : item.title)\(keys)\(item.isEnabled ? "" : " (disabled)")"
                        }
                    }
                    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
                }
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
                if info["settings"] == "open" { AppModel.openSettings() }
                if let tab = info["tab"] {
                    clickToolbarItem(labelled: tab)
                }
                if let y = info["scroll"].flatMap(Double.init) {
                    scroll(windowTitle: info["window"], to: y)
                }
                if let text = info["addRepoSearch"],
                   let window = NSApp.windows.first(where: { $0.title == "Add Repository" && $0.isVisible }),
                   let field = findView(NSSearchField.self, in: window.contentView) {
                    field.stringValue = text
                    field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
                }
                // "up", "down", "return" or "escape" in the Add Repository search field.
                if let key = info["addRepoKey"],
                   let window = NSApp.windows.first(where: { $0.title == "Add Repository" && $0.isVisible }),
                   let field = findView(NSSearchField.self, in: window.contentView),
                   let editor = field.currentEditor() as? NSTextView {
                    let selector = switch key {
                    case "up": #selector(NSResponder.moveUp(_:))
                    case "down": #selector(NSResponder.moveDown(_:))
                    case "return": #selector(NSResponder.insertNewline(_:))
                    default: #selector(NSResponder.cancelOperation(_:))
                    }
                    if field.delegate?.control?(field, textView: editor, doCommandBy: selector) != true { editor.doCommand(by: selector) }
                }
                if let path = info["snapshot"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + (info["delay"].flatMap(Double.init) ?? 1.0)) {
                        snapshot(windowTitle: info["window"], to: path)
                    }
                }
            }
        }
    }

    private static func findView<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        if let match = view as? V { return match }
        for child in view.subviews {
            if let match = findView(type, in: child) { return match }
        }
        return nil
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

    /// Scrolls the window's tallest scroll view; a negative offset counts from the bottom.
    private static func scroll(windowTitle: String?, to y: Double) {
        let window = window(titled: windowTitle)
        var views: [NSScrollView] = []
        func collect(_ v: NSView) {
            if let scroll = v as? NSScrollView { views.append(scroll) }
            v.subviews.forEach(collect)
        }
        if let content = window?.contentView { collect(content) }
        guard let target = views.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return }
        let height = target.documentView?.frame.height ?? 0
        target.contentView.scroll(to: NSPoint(x: 0, y: y < 0 ? max(0, height - target.contentView.bounds.height + y + 1) : y))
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
        // The layer tree too, which shows some controls that cacheDisplay leaves blank.
        if let layer = view.layer {
            let scale = window?.backingScaleFactor ?? 2
            if let context = CGContext(data: nil, width: Int(view.bounds.width * scale), height: Int(view.bounds.height * scale),
                                       bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                context.scaleBy(x: scale, y: scale)
                layer.render(in: context)
                if let image = context.makeImage() {
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: ".layer.png")))
                }
            }
        }
        if let window {
            var lines = ["window \(window.frame)", "layout \(window.contentLayoutRect)",
                         "content \(window.contentView?.frame ?? .zero)", "screen \(window.screen?.visibleFrame ?? .zero)"]
            func dump(_ v: NSView, _ depth: Int) {
                guard depth < 16 else { return }
                if v is NSScrollView || v is WKWebView || depth < 3 || v.frame.height > 600 {
                    let scroll = (v as? NSScrollView).map { " scrolledTo=\($0.contentView.bounds.origin)" } ?? ""
                    lines.append(String(repeating: "  ", count: depth) + "\(type(of: v)) \(v.frame)\(scroll)")
                }
                if let tabs = v as? NSTabView {
                    lines.append(String(repeating: "  ", count: depth) + "tabs \(tabs.tabViewItems.map(\.label)) type=\(tabs.tabViewType.rawValue)")
                }
                v.subviews.forEach { dump($0, depth + 1) }
            }
            dump(view, 0)
            try? lines.joined(separator: "\n").write(toFile: path + ".txt", atomically: true, encoding: .utf8)
        }
    }
}
