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
                Button("Check GitHub") { Task { await model.poll() } }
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
                Divider()
                Button("Review with Claude") { model.detailTab = .review }
                    .disabled(item?.isOpen != true)
                Button("Open on GitHub") {
                    if let item { NSWorkspace.shared.open(item.pr.key.webURL) }
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}
