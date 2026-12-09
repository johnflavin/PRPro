import SwiftUI

enum SettingsTab: String {
    case general, unread, github, reviews, repositories, local

    static let key = "settingsTab"
}

struct SettingsView: View {
    @AppStorage(SettingsTab.key) private var tab = SettingsTab.general

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            UnreadSettings()
                .tabItem { Label("Unread", systemImage: "app.badge") }
                .tag(SettingsTab.unread)
            GitHubSettings()
                .tabItem { Label("GitHub", systemImage: "person.badge.key") }
                .tag(SettingsTab.github)
            ReviewSettings()
                .tabItem { Label("Reviews", systemImage: "sparkles") }
                .tag(SettingsTab.reviews)
            RepositorySettings()
                .tabItem { Label("Repositories", systemImage: "book.closed") }
                .tag(SettingsTab.repositories)
            LocalSettings()
                .tabItem { Label("Local Setup", systemImage: "terminal") }
                .tag(SettingsTab.local)
        }
        .frame(width: 860, height: 640)
    }
}

/// A setting's label with an ⓘ whose tooltip explains it.
struct InfoLabel: View {
    let title: String
    let info: String

    init(_ title: String, info: String) {
        self.title = title
        self.info = info
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .help(info)
                .accessibilityLabel(info)
        }
    }
}

/// The + and − buttons attached to the bottom of a list.
struct ListButtonBar: View {
    var addHelp: String
    var removeHelp: String
    var canRemove: Bool
    var add: () -> Void
    var remove: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: add) {
                Image(systemName: "plus").frame(width: 26, height: 22).contentShape(Rectangle())
            }
            .help(addHelp)
            Divider()
            Button(action: remove) {
                Image(systemName: "minus").frame(width: 26, height: 22).contentShape(Rectangle())
            }
            .disabled(!canRemove)
            .help(removeHelp)
            Divider()
            Spacer()
        }
        .frame(height: 22)
        .buttonStyle(.borderless)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .top) { Divider() }
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Appearance", selection: $model.settings.appearance) {
                    ForEach(AppearanceMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section("Checking GitHub") {
                Picker("Check GitHub", selection: $model.settings.pollMinutes) {
                    ForEach(AppSettings.pollChoices, id: \.self) { Text(AppSettings.pollLabel($0)).tag($0) }
                }
                Toggle("Show notifications", isOn: $model.settings.notify)
            }
            Section("Pull requests") {
                Picker("Team review requests start in", selection: start(\.startTeam)) { places(\.startTeam) }
                Picker("New pull requests in followed repositories start in", selection: start(\.startOther)) {
                    places(\.startOther)
                }
                Picker(selection: $model.settings.watchDays) {
                    ForEach(AppSettings.watchDayChoices, id: \.self) { days in
                        Text(days == 0 ? "Don't hide" : "\(days) days").tag(days)
                    }
                } label: {
                    InfoLabel("Hide pull requests with no activity for",
                              info: "Applies to pull requests in followed repositories and ones you've reviewed. Your own, requests for your review and ones you add stay listed while they're open.")
                }
                Picker("Keep merged and closed pull requests in Archive for", selection: $model.settings.archiveDays) {
                    ForEach(AppSettings.archiveDayChoices, id: \.self) { days in
                        Text(days == 0 ? "Don't keep" : "\(days) days").tag(days)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func start(_ key: WritableKeyPath<ReviewPolicy, Attention?>) -> Binding<Attention> {
        Binding(get: { model.settings.policy(for: "")[key] }, set: { model.settings.reviewDefaults[keyPath: key] = $0 })
    }

    @ViewBuilder
    private func places(_ key: WritableKeyPath<ReviewPolicy, Attention?>) -> some View {
        Text(Attention.watching.label).tag(Attention.watching)
        Text(Attention.other.label).tag(Attention.other)
        if model.settings.policy(for: "")[key] == .ignored {
            Text(Attention.ignored.label).tag(Attention.ignored)
        }
    }
}

private struct LocalSettings: View {
    @Environment(AppModel.self) private var model
    @State private var selectedRoot: String?
    @State private var showingRepos = false

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Command-line tools") {
                TextField("claude", text: $model.settings.claudePath,
                          prompt: Text(Tools.locate("claude") ?? "Not found"))
                TextField("herdr-app", text: $model.settings.herdrPath,
                          prompt: Text(Herdr.defaultPath ?? "Not found"))
            }
            Section("Local clones") {
                LabeledContent("Look for clones in") {
                    VStack(spacing: 0) {
                        List(model.settings.repoRoots, id: \.self, selection: $selectedRoot) { root in
                            Label(root, systemImage: "folder")
                        }
                        .listStyle(.bordered(alternatesRowBackgrounds: false))
                        .frame(height: CGFloat(max(model.settings.repoRoots.count, 2)) * 24 + 8)
                        ListButtonBar(addHelp: "Add a folder", removeHelp: "Remove the folder",
                                      canRemove: selectedRoot != nil, add: addFolder) {
                            model.settings.repoRoots.removeAll { $0 == selectedRoot }
                            selectedRoot = nil
                        }
                    }
                    .overlay(Rectangle().strokeBorder(Color(nsColor: .separatorColor)))
                    .frame(width: 340)
                }
                LabeledContent("Clone other repositories into") {
                    HStack(spacing: 8) {
                        Text(model.settings.cloneDir)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Choose…") { chooseCloneFolder() }
                    }
                }
                DisclosureGroup(isExpanded: $showingRepos) {
                    ForEach(model.repos) { repo in
                        LabeledContent(repo.slug, value: Tools.abbreviate(repo.path))
                    }
                } label: {
                    HStack {
                        Text("Found \(model.repos.count) repositories")
                        Spacer()
                        Button("Rescan") { Task { await model.rescanRepos() } }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.rescanRepos() }
    }

    private func chooseFolder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return Tools.abbreviate(url.path)
    }

    private func addFolder() {
        guard let path = chooseFolder() else { return }
        if !model.settings.repoRoots.contains(path) { model.settings.repoRoots.append(path) }
    }

    private func chooseCloneFolder() {
        if let path = chooseFolder() { model.settings.cloneDir = path }
    }
}

private struct GitHubSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Sign in with", selection: Binding(
                    get: { model.settings.githubAuth },
                    set: { mode in
                        if mode != .ghCLI || confirmGHLogin() { model.settings.githubAuth = mode }
                    })) {
                    ForEach(GitHubAuthMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
            }
            switch model.settings.githubAuth {
            case .ghCLI:
                Section {
                    TextField("gh", text: $model.settings.ghPath, prompt: Text(Tools.locate("gh") ?? "Not found"))
                }
            case .tokens:
                Section {
                    ForEach($model.settings.githubTokens) { $entry in
                        TokenRow(entry: $entry) {
                            Keychain.delete(entry.id)
                            model.settings.githubTokens.removeAll { $0.id == entry.id }
                        }
                    }
                    Button("Add Token") { model.settings.githubTokens.append(TokenEntry()) }
                } header: {
                    InfoLabel("Tokens", info: "Make a fine-grained token for each organization, with Pull requests: Read and write and Contents: Read. The Create link fills these in. A token with no owner covers everything else.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.setEditingAuth(true) }
        .onDisappear { model.setEditingAuth(false) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
            model.setEditingAuth(false)
        }
    }

    /// Asks in a window of its own, not a sheet.
    private func confirmGHLogin() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Use your gh login?"
        alert.informativeText = "The gh token can usually do anything your GitHub account can, in every organization you belong to. Personal access tokens can be limited to reading pull requests and posting reviews."
        alert.addButton(withTitle: "Use gh Login")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

private struct TokenRow: View {
    @Binding var entry: TokenEntry
    var onDelete: () -> Void
    @Environment(AppModel.self) private var model
    @State private var token = ""
    @State private var status: (ok: Bool, text: String)?
    @State private var testing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Owner", text: $entry.owner, prompt: Text("Any owner"))
                    .labelsHidden()
                    .frame(width: 150)
                SecureField("Token", text: $token, prompt: Text("Paste token"))
                    .labelsHidden()
                    .onChange(of: token) {
                        guard token != (Keychain.read(entry.id) ?? "") else { return }
                        Keychain.write(token, account: entry.id)
                        status = nil
                        model.githubAuthChanged()
                    }
                Button(testing ? "Testing…" : "Test") { test() }
                    .disabled(token.isEmpty || testing)
                Button(action: onDelete) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove this token")
            }
            HStack(alignment: .firstTextBaseline) {
                statusText
                Spacer()
                Link(entry.owner.isEmpty ? "Create a token" : "Create a token for \(entry.owner)", destination: createURL)
            }
            .font(.caption)
        }
        .onAppear { token = Keychain.read(entry.id) ?? "" }
    }

    /// The last test's result, or else when the token expires.
    @ViewBuilder private var statusText: some View {
        if let status {
            Text(status.text)
                .foregroundStyle(status.ok ? Color.secondary : Color.red)
                .textSelection(.enabled)
        } else if let expiry = model.tokenExpiries[token.trimmingCharacters(in: .whitespacesAndNewlines)] {
            if expiry < Date() {
                Text("Expired \(expiry.formatted(date: .long, time: .omitted)).").foregroundStyle(.red)
            } else if expiry.timeIntervalSinceNow < 7 * 24 * 3600 {
                Text("Expires \(expiry.formatted(.relative(presentation: .named))).").foregroundStyle(.orange)
            } else {
                Text("Expires \(expiry.formatted(date: .long, time: .omitted)).").foregroundStyle(.secondary)
            }
        }
    }

    private var createURL: URL {
        let owner = entry.owner.trimmingCharacters(in: .whitespaces)
        var components = URLComponents(string: "https://github.com/settings/personal-access-tokens/new")!
        components.queryItems = [
            URLQueryItem(name: "name", value: owner.isEmpty ? "PRPro" : "PRPro (\(owner))"),
            URLQueryItem(name: "description", value: "Lets PRPro read pull requests and post reviews."),
            URLQueryItem(name: "expires_in", value: "90"),
            URLQueryItem(name: "pull_requests", value: "write"),
            URLQueryItem(name: "contents", value: "read"),
            URLQueryItem(name: "statuses", value: "read"),
        ] + (owner.isEmpty ? [] : [URLQueryItem(name: "target_name", value: owner)])
        return components.url!
    }

    private func test() {
        testing = true
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let result = await GitHub.describe(token: token)
            status = result
            testing = false
            if result.ok { model.authTestSucceeded() }
        }
    }
}
