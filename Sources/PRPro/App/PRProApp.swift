import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Keep polling with the window closed; the Dock icon brings it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct PRProApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("PRPro", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 860, minHeight: 540)
        }
        .defaultSize(width: 1320, height: 820)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Pull Request…") { model.showingAddPR = true }
                    .keyboardShortcut("n")
                Button("Add Repository…") { model.showAddRepository() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Check GitHub") { model.checkNow() }
                    .keyboardShortcut("r")
            }
            CommandMenu("Pull Request") {
                let item = model.selection.flatMap { model.tracked[$0] }
                Button(item?.attention == .watching ? "Stop Watching" : "Watch") {
                    if let item { model.toggleWatching(item.id) }
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                Button(item?.attention == .ignored ? "Stop Ignoring" : "Ignore") {
                    if let item { model.toggleIgnored(item.id) }
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                Button(item?.unread == true ? "Mark as Read" : "Mark as Unread") {
                    if let item { model.setUnread(item.id, !item.unread) }
                }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                Button("Mark All in \(model.mailbox.title) as Read") { model.markAllRead(model.mailbox) }
                    .keyboardShortcut("u", modifiers: [.command, .shift, .option])
                    .disabled(!model.hasUnread(model.mailbox))
                Divider()
                let review = item.flatMap { model.activeReview($0.id) }
                Button("Review with Claude") { if let item { model.quickReview(item) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!model.canStartReview(item))
                Button("Review with Options…") { if let item { model.showReviewOptions(item) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift, .option])
                    .disabled(!model.canStartReview(item))
                Button("Go to Your Draft") { model.draftScrollRequest = UUID() }
                    .keyboardShortcut("j", modifiers: [.command, .shift])
                    .disabled(review == nil)
                Button("Show Review in herdr") { if let review { model.showInHerdr(review.id) } }
                    .disabled(review?.herdr == nil)
                Button("Post Review") { if let review { model.post(review.id, event: review.event) } }
                    .disabled(review?.status != .drafted)
                Button("Send Review as Pending") { if let review { model.post(review.id, event: nil) } }
                    .disabled(review?.status != .drafted)
                Button("Discard Review") { if let review { model.dismiss(review.id) } }
                    .disabled(review.map { ![.drafted, .failed].contains($0.status) } ?? true)
                Divider()
                Button("Open on GitHub") {
                    if let item { NSWorkspace.shared.open(item.pr.key.webURL) }
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Settings for \(item?.pr.key.slug ?? "Repository")…") {
                    if let item { model.showRepositorySettings(item.pr.key.slug) }
                }
                .keyboardShortcut(",", modifiers: [.command, .option])
                .disabled(item == nil)
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}
