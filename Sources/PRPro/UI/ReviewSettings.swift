import SwiftUI

/// Settings for every review, and for automatic ones.
struct ReviewSettings: View {
    @AppStorage("reviewSettingsTab") private var tab = "all"

    var body: some View {
        TabView(selection: $tab) {
            AllReviewsSettings()
                .tabItem { Text("All Reviews") }
                .tag("all")
            AutomaticReviewsSettings()
                .tabItem { Text("Automatic Reviews") }
                .tag("automatic")
        }
        // Inside Settings a tab view otherwise becomes more toolbar buttons.
        .tabViewStyle(.grouped)
        .padding(20)
    }
}

/// Binds a setting for all repositories, showing the built-in value until it's set.
@MainActor
private func defaultsBinding<T>(_ model: AppModel, _ key: WritableKeyPath<ReviewPolicy, T?>) -> Binding<T> {
    Binding(get: { model.settings.policy(for: "")[key] }, set: { model.settings.reviewDefaults[keyPath: key] = $0 })
}

private func modelLabel(_ name: String) -> String {
    name.isEmpty ? "Claude's default" : name.prefix(1).uppercased() + name.dropFirst()
}

/// The usual models, Claude's default, and the current one if it's something else.
private func modelChoices(including current: String) -> [String] {
    let choices = ReviewPolicy.models + [""]
    return choices.contains(current) ? choices : choices + [current]
}

private struct AllReviewsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showingSkill = false

    var body: some View {
        @Bindable var model = model
        let modelName = defaultsBinding(model, \.model)
        Form {
            Section {
                Picker("Level", selection: defaultsBinding(model, \.effort)) {
                    ForEach(ReviewPolicy.levels, id: \.self) { Text($0).tag($0) }
                }
                Picker("Model", selection: modelName) {
                    ForEach(modelChoices(including: modelName.wrappedValue), id: \.self) { Text(modelLabel($0)).tag($0) }
                }
                Picker("Run reviews in", selection: $model.settings.runIn) {
                    Text("A herdr tab, when herdr is open").tag(ReviewPlace.herdr)
                    Text(ReviewPlace.background.label).tag(ReviewPlace.background)
                }
            }
            Section("Instructions for every review") {
                TextEditor(text: Binding(
                    get: { model.settings.reviewInstructionsText },
                    set: { model.settings.reviewInstructions = $0 == ReviewPlugin.defaultInstructions ? nil : $0 }))
                    .frame(height: 200)
                    .editorChrome()
                HStack {
                    Spacer()
                    Button("Restore Default") { model.settings.reviewInstructions = nil }
                        .disabled(model.settings.reviewInstructions == nil)
                }
                DisclosureGroup(isExpanded: $showingSkill) {
                    Text(ReviewPlugin.requiredSkill)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    HStack {
                        Text("PRPro's part of the review skill")
                        Spacer()
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: ReviewPlugin.skillPath)])
                        }
                    }
                }
            }
            Section("Posting") {
                Toggle("Quote Claude's text", isOn: defaultsBinding(model, \.quoteClaude))
                TextField("Footer", text: defaultsBinding(model, \.footer), prompt: Text("None"), axis: .vertical)
                    .lineLimit(1...4)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AutomaticReviewsSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let completion = Binding<Completion>(
            get: { model.settings.policy(for: "").completion(automatic: true) },
            set: { model.settings.reviewDefaults.afterAutomatic = $0 })
        Form {
            Section {
                Picker("Review automatically", selection: Binding(
                    get: { model.settings.policy(for: "").autoReview },
                    set: { model.settings.reviewDefaults.autoReview = $0 })) {
                    ForEach(AutoReview.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Skip draft pull requests", isOn: defaultsBinding(model, \.skipDraftPRs))
                Toggle("Review again after new commits", isOn: defaultsBinding(model, \.reReviewOnPush))
            }
            Section("Limits") {
                LabeledContent {
                    LimitControl(limit: defaultsBinding(model, \.budget), unit: .dollars)
                } label: {
                    InfoLabel("Cost limit", info: "Only for reviews in the background. Measured at API prices; with a subscription, reviews count against your usage limits instead.")
                }
                LabeledContent {
                    LimitControl(limit: defaultsBinding(model, \.timeLimit), unit: .minutes)
                } label: {
                    InfoLabel("Time limit", info: "Only for reviews in the background.")
                }
                LabeledContent("Reviews at once") {
                    HStack(spacing: 6) {
                        Text("\(model.settings.maxConcurrent)").monospacedDigit()
                        Stepper("Reviews at once", value: $model.settings.maxConcurrent, in: 1...6).labelsHidden()
                    }
                }
            }
            Section("When a review finishes") {
                Picker("Then", selection: completion) {
                    ForEach(Completion.allCases) { Text($0.label).tag($0) }
                }
                if completion.wrappedValue == .submit {
                    Picker(selection: defaultsBinding(model, \.requestChanges)) {
                        ForEach(RequestChangesRule.allCases) { Text($0.label).tag($0) }
                    } label: {
                        Text("Request changes").padding(.leading, 16)
                    }
                    Picker(selection: defaultsBinding(model, \.approve)) {
                        ForEach(ApproveRule.allCases) { Text($0.label).tag($0) }
                    } label: {
                        Text("Approve").padding(.leading, 16)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Repositories

/// Each repository's own settings, in a list like Mail's accounts.
struct RepositorySettings: View {
    static let selectionKey = "repositorySettingsSelection"
    static let tabKey = "repositorySettingsTab"

    @Environment(AppModel.self) private var model
    @AppStorage(selectionKey) private var stored = ""
    @State private var window: NSWindow?

    private var selection: String? {
        model.settings.repoKey(stored) ?? model.settings.settingsRepos.first
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    List(selection: Binding(get: { selection }, set: { stored = $0 ?? "" })) {
                        ForEach(model.settings.settingsRepos, id: \.self) { slug in
                            RepositoryRow(slug: slug).tag(slug).id(slug)
                        }
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: false))
                    .onChange(of: selection) { if let selection { proxy.scrollTo(selection) } }
                }
                ListButtonBar(addHelp: "Add a repository", removeHelp: "Remove the repository and its settings",
                              canRemove: selection != nil, add: presentAdd, remove: remove)
            }
            .overlay(Rectangle().strokeBorder(Color(nsColor: .separatorColor)))
            .frame(width: 220)
            .padding([.leading, .vertical], 20)
            if let selection {
                RepositoryForm(slug: selection).id(selection)
            } else {
                ContentUnavailableView("No Repositories", systemImage: "book.closed")
            }
        }
        .background(WindowReader { window = $0 })
        .onAppear(perform: presentAddIfAsked)
        .onChange(of: model.addingRepository) { presentAddIfAsked() }
        .onChange(of: window) { presentAddIfAsked() }
    }

    private func presentAdd() {
        AddRepositoryWindow.present(over: window, model: model) { stored = $0 }
    }

    private func presentAddIfAsked() {
        guard model.addingRepository, window != nil else { return }
        model.addingRepository = false
        // Let the Settings window open first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { presentAdd() }
    }

    private func remove() {
        guard let selection else { return }
        let list = model.settings.settingsRepos
        let index = list.firstIndex(of: selection) ?? 0
        model.removeRepository(selection)
        let rest = model.settings.settingsRepos
        stored = rest.isEmpty ? "" : rest[min(index, rest.count - 1)]
    }
}

private struct RepositoryRow: View {
    let slug: String
    @Environment(AppModel.self) private var model

    var body: some View {
        let owner = AppSettings.owner(of: slug)
        HStack(spacing: 9) {
            OwnerAvatar(owner: owner)
            VStack(alignment: .leading, spacing: 1) {
                Text(slug.split(separator: "/").last.map(String.init) ?? slug)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Text(model.settings.policy(for: slug).followed ? owner : "\(owner) · Not followed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}

/// The owner's GitHub avatar, with their initials until it loads.
private struct OwnerAvatar: View {
    let owner: String

    var body: some View {
        AsyncImage(url: URL(string: "https://github.com/\(owner).png?size=64")) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Circle()
                .fill(Color.gray)
                .overlay(Text(initials).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white))
        }
        .frame(width: 30, height: 30)
        .clipShape(Circle())
    }

    private var initials: String {
        let words = owner.split { $0 == "-" || $0 == "_" || $0 == "." }
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined() : String(owner.prefix(2))
        return letters.uppercased()
    }
}

private struct RepositoryForm: View {
    let slug: String
    @Environment(AppModel.self) private var model
    @AppStorage(RepositorySettings.tabKey) private var tab = "pulls"

    private var own: Binding<ReviewPolicy> {
        Binding(get: { model.settings.ownPolicy(slug) }, set: { model.settings.setOwnPolicy($0, for: slug) })
    }

    private var defaults: EffectivePolicy { model.settings.inherited(by: slug) }

    var body: some View {
        let path = model.repos.first { $0.slug.caseInsensitiveCompare(slug) == .orderedSame }?.path
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(slug).font(.title3.weight(.semibold))
                HStack(spacing: 4) {
                    if let path {
                        Text("Clone at \(Tools.abbreviate(path))")
                        Text("·")
                    }
                    Link("Open on GitHub", destination: URL(string: "https://github.com/\(slug)")!)
                        .foregroundStyle(.tint)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            TabView(selection: $tab) {
                pullRequests
                    .tabItem { Text("Pull Requests") }
                    .tag("pulls")
                reviews
                    .tabItem { Text("Reviews") }
                    .tag("reviews")
            }
            .tabViewStyle(.grouped)
            HStack {
                Spacer()
                Button("Reset to Defaults") { own.wrappedValue = own.wrappedValue.reset }
                    .disabled(own.wrappedValue == own.wrappedValue.reset)
            }
        }
        .padding(20)
    }

    private var pullRequests: some View {
        let custom = own.wrappedValue.unreadRules != nil
        return Form {
            Section {
                Toggle("Follow", isOn: Binding(get: { own.wrappedValue.follow == true }, set: { own.wrappedValue.follow = $0 ? true : nil }))
                DefaultPicker("New pull requests start in", value: own.startOther, inherited: defaults[\.startOther],
                              options: [.watching, .other], label: \.label)
                Picker("Unread rules", selection: Binding(
                    get: { custom },
                    set: { own.wrappedValue.unreadRules = $0 ? defaults.unreadRules : nil })) {
                    Text("Default").tag(false)
                    Text("Custom").tag(true)
                }
            }
            UnreadRulesSections(rules: Binding(
                get: { own.wrappedValue.unreadRules ?? defaults.unreadRules },
                set: { own.wrappedValue.unreadRules = $0 }))
                .disabled(!custom)
        }
        .formStyle(.grouped)
    }

    private var reviews: some View {
        let currentModel = own.wrappedValue.model ?? defaults[\.model]
        return Form {
            Section {
                DefaultPicker("Review automatically", value: own.autoReview, inherited: defaults.autoReview,
                              options: AutoReview.allCases, label: \.label)
                DefaultPicker("Level", value: own.effort, inherited: defaults[\.effort], options: ReviewPolicy.levels) { $0 }
                DefaultPicker("Model", value: own.model, inherited: defaults[\.model],
                              options: modelChoices(including: currentModel), label: modelLabel)
                DefaultPicker("When an automatic review finishes", value: own.afterAutomatic,
                              inherited: defaults.completion(automatic: true), options: Completion.allCases, label: \.label)
            }
            Section("Focus") {
                TextEditor(text: Binding(get: { own.wrappedValue.instructions ?? "" },
                                         set: { own.wrappedValue.instructions = $0.isEmpty ? nil : $0 }))
                    .frame(height: 60)
                    .editorChrome()
            }
        }
        .formStyle(.grouped)
    }
}

/// A menu whose first choice follows the default, naming what that is now.
private struct DefaultPicker<Value: Hashable>: View {
    let title: String
    @Binding var value: Value?
    let inherited: Value
    let options: [Value]
    let label: (Value) -> String

    init(_ title: String, value: Binding<Value?>, inherited: Value, options: [Value], label: @escaping (Value) -> String) {
        self.title = title
        _value = value
        self.inherited = inherited
        self.options = options
        self.label = label
    }

    var body: some View {
        Picker(title, selection: $value) {
            Text("Default (\(label(inherited)))").tag(Value?.none)
            Divider()
            ForEach(options, id: \.self) { Text(label($0)).tag(Optional($0)) }
        }
    }
}

/// Reports the window a view is in.
struct WindowReader: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void

    final class Reader: NSView {
        var onWindow: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Not during the view update that moved it.
            DispatchQueue.main.async { [weak self] in self?.onWindow?(self?.window) }
        }
    }

    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ view: Reader, context: Context) {}
}
