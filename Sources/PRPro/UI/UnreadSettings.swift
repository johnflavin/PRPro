import SwiftUI

/// Which events make a pull request unread, in all repositories.
struct UnreadSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            UnreadRulesSections(rules: Binding(
                get: { model.settings.policy(for: "").unreadRules },
                set: { model.settings.reviewDefaults.unreadRules = $0 }))
        }
        .formStyle(.grouped)
    }
}

/// The unread rules as a form's sections, with a checkbox for each list.
struct UnreadRulesSections: View {
    @Binding var rules: UnreadRules
    @Environment(\.isEnabled) private var isEnabled

    private static let columnWidth: CGFloat = 64

    var body: some View {
        Section {
            rows(UnreadEvent.arrival)
        } header: {
            HStack(alignment: .lastTextBaseline, spacing: 0) {
                Text("Mark as unread when")
                Spacer()
                ForEach([Attention.watching, .other]) { list in
                    Text(list.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: Self.columnWidth)
                }
            }
        }
        Section { rows(UnreadEvent.people) }
        Section { rows(UnreadEvent.status) }
        Section("When a pull request is") {
            finished("Merged", \.merged)
            finished("Closed without merging", \.closed)
        }
        Section("Mark as read when") {
            Toggle(isOn: $rules.readOnOwnActivity) { label("I comment, review or push on GitHub") }
                .toggleStyle(.checkbox)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(isEnabled ? .primary : .secondary)
    }

    private func rows(_ events: [UnreadEvent]) -> some View {
        ForEach(events) { event in
            LabeledContent {
                HStack(spacing: 0) {
                    checkbox(event, \.watching, list: .watching)
                    checkbox(event, \.other, list: .other)
                }
            } label: {
                label(event.label)
            }
        }
    }

    private func checkbox(_ event: UnreadEvent, _ key: WritableKeyPath<UnreadRules, Set<UnreadEvent>>, list: Attention) -> some View {
        Toggle("In \(list.label): \(event.label)", isOn: Binding(
            get: { rules[keyPath: key].contains(event) },
            set: { on in
                if on { rules[keyPath: key].insert(event) } else { rules[keyPath: key].remove(event) }
            }))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .frame(width: Self.columnWidth)
    }

    private func finished(_ title: String, _ key: WritableKeyPath<UnreadRules, FinishedRule>) -> some View {
        Picker(selection: $rules[dynamicMember: key]) {
            ForEach(FinishedRule.allCases) { Text($0.label).tag($0) }
        } label: {
            label(title)
        }
    }
}
