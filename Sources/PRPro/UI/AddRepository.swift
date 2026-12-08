import SwiftUI

/// Add Repository: a window of its own, floating over the window it was opened from, which waits until it closes.
@MainActor
enum AddRepositoryWindow {
    private final class Delegate: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) { NSApp.stopModal() }
    }

    private static var delegate = Delegate()

    static func present(over parent: NSWindow?, model: AppModel, onAdd: @escaping (String) -> Void) {
        let parent = parent ?? NSApp.keyWindow
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Add Repository"
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        let view = AddRepositoryView(
            onAdd: { slug in
                window.close()
                onAdd(slug)
            },
            onCancel: { window.close() })
        let controller = NSHostingController(rootView: view.environment(model))
        controller.sizingOptions = .preferredContentSize
        window.contentViewController = controller
        window.setContentSize(controller.view.fittingSize)
        if let parent {
            let size = window.frame.size
            let frame = parent.frame
            window.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - frame.height * 0.3 - size.height))
        } else {
            window.center()
        }
        // From the run loop rather than the main queue, which would stay blocked until the window closes.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                // Shown first, or runModal centers it on the screen.
                window.makeKeyAndOrderFront(nil)
                _ = NSApp.runModal(for: window)
            }
        }
    }
}

private struct AddRepositoryView: View {
    var onAdd: (String) -> Void
    var onCancel: () -> Void
    @Environment(AppModel.self) private var model
    @State private var text = ""
    @State private var found: [String] = []
    @State private var selected: String?
    @State private var problem: String?
    @State private var checking = false
    @State private var searchTask: Task<Void, Never>?
    @State private var search = SearchFieldReference()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RepositorySearchField(text: $text, reference: search, onMove: move, onSubmit: { add(chosen) }, onCancel: onCancel)
            List(selection: $selected) {
                ForEach(items, id: \.self) { slug in
                    Label(slug, systemImage: "book.closed").tag(slug)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { slugs in
                if let slug = slugs.first { add(slug) }
            }
            .frame(height: 160)
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if checking { ProgressView().controlSize(.small) }
                Spacer()
                if problem != nil, let name = chosen {
                    Button("Add Anyway") { finish(name) }
                }
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Add") { add(chosen) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen == nil || checking)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 440)
        .onChange(of: text) { lookUp() }
        .onChange(of: items) { keepSelection() }
    }

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Repositories from clones and pull requests that match, then GitHub's results, those from familiar owners first.
    private var items: [String] {
        let lowered = query.lowercased()
        let local = model.repoSuggestions.filter { lowered.isEmpty || $0.lowercased().contains(lowered) }
        var seen = Set(local.map { $0.lowercased() })
        let remote = found.filter { !model.settings.sidebarRepos.contains($0) && seen.insert($0.lowercased()).inserted }
        let owners = Set((model.repoSuggestions + model.settings.settingsRepos).map { AppSettings.owner(of: $0).lowercased() })
        let familiar = remote.filter { owners.contains(AppSettings.owner(of: $0).lowercased()) }
        return Array((local + familiar + remote.filter { !familiar.contains($0) }).prefix(30))
    }

    /// The selected repository, or else what was typed when it names one.
    private var chosen: String? {
        if let selected, items.contains(selected) { return selected }
        return Self.slug(from: query)
    }

    /// Accepts owner/repo and GitHub links.
    static func slug(from text: String) -> String? {
        var value = text
        for prefix in ["https://", "http://", "github.com/"] where value.hasPrefix(prefix) {
            value.removeFirst(prefix.count)
        }
        if value.hasSuffix(".git") { value.removeLast(4) }
        let parts = value.split(separator: "/", omittingEmptySubsequences: true).prefix(2)
        guard parts.count == 2 else { return nil }
        value = parts.joined(separator: "/")
        return value.range(of: #"^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil ? value : nil
    }

    private func lookUp() {
        problem = nil
        searchTask?.cancel()
        let text = query
        guard !text.isEmpty else {
            found = []
            return
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let results = (try? await model.searchRepositories(text)) ?? []
            guard !Task.isCancelled else { return }
            found = results
        }
    }

    /// Selects the first result while typing, keeping a selection that's still listed.
    private func keepSelection() {
        if let selected, items.contains(selected) { return }
        selected = query.isEmpty ? nil : items.first
    }

    private func move(_ step: Int) {
        guard !items.isEmpty else { return }
        let index = selected.flatMap { items.firstIndex(of: $0) }
        selected = items[min(max((index.map { $0 + step }) ?? (step > 0 ? 0 : items.count - 1), 0), items.count - 1)]
    }

    private func add(_ name: String?) {
        guard let name, !checking else { return }
        checking = true
        problem = nil
        Task {
            do {
                finish(try await model.lookUpRepository(name))
            } catch {
                problem = "Couldn't find \(name). \(error.localizedDescription)"
            }
            checking = false
        }
    }

    private func finish(_ name: String) {
        if let field = search.field {
            let recent = query.isEmpty ? name : query
            field.recentSearches = [recent] + field.recentSearches.filter { $0 != recent }
        }
        model.addRepository(name)
        onAdd(model.settings.repoKey(name) ?? name)
    }
}

private final class SearchFieldReference {
    weak var field: NSSearchField?
}

/// A search field whose magnifying glass opens the recent searches.
private struct RepositorySearchField: NSViewRepresentable {
    @Binding var text: String
    let reference: SearchFieldReference
    var onMove: (Int) -> Void
    var onSubmit: () -> Void
    var onCancel: () -> Void

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search GitHub"
        field.recentsAutosaveName = "AddRepositorySearches"
        field.maximumRecents = 10
        field.searchMenuTemplate = Self.menu()
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        reference.field = field
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    private static func menu() -> NSMenu {
        let menu = NSMenu(title: "Recent Searches")
        func item(_ title: String, _ tag: Int) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.tag = tag
            return item
        }
        menu.addItem(item("Recent Searches", NSSearchField.recentsTitleMenuItemTag))
        menu.addItem(item("", NSSearchField.recentsMenuItemTag))
        let separator = NSMenuItem.separator()
        separator.tag = NSSearchField.recentsTitleMenuItemTag
        menu.addItem(separator)
        menu.addItem(item("Clear Recent Searches", NSSearchField.clearRecentsMenuItemTag))
        menu.addItem(item("No Recent Searches", NSSearchField.noRecentsMenuItemTag))
        return menu
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: RepositorySearchField

        init(parent: RepositorySearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { parent.text = field.stringValue }
        }

        /// Choosing a recent search fills the field and sends the action.
        @objc func changed(_ sender: NSSearchField) {
            if parent.text != sender.stringValue { parent.text = sender.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)):
                parent.onMove(1)
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)):
                // Escape clears the text first, then closes.
                guard parent.text.isEmpty else { return false }
                parent.onCancel()
            default:
                return false
            }
            return true
        }
    }
}
