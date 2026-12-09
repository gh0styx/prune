import SwiftUI

// MARK: Settings › Rules

struct RulesSettings: View {
    @Environment(Store.self) private var store
    @AppStorage(Prefs.Key.notifications) private var notifications = true
    @State private var draft: CleanupRule?

    var body: some View {
        Text("Set a cleanup once. When it is due, Prune checks those categories and tells you what you can free. Nothing is removed until you confirm.")
            .font(Theme.sans(13)).foregroundStyle(Theme.muted)
            .fixedSize(horizontal: false, vertical: true)

        if !notifications && !store.rules.isEmpty {
            Text("Notifications are off. Turn them on in General to hear when a rule is due.")
                .font(Theme.sans(12, .medium)).foregroundStyle(Theme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }

        SettingsGroup(title: "Cleanup rules") {
            if store.rules.isEmpty {
                Text("No rules yet.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.faint)
                    .padding(.vertical, 12)
            }
            ForEach(store.rules) { rule in
                RuleRow(rule: rule) { draft = rule }
            }
        }
        .sheet(item: $draft) { rule in
            RuleEditor(rule: rule, isNew: !store.rules.contains { $0.id == rule.id },
                       onSave: { store.saveRule($0); draft = nil },
                       onCancel: { draft = nil })
        }

        HStack {
            Text("Rules are checked while Prune is open.").font(Theme.sans(12)).foregroundStyle(Theme.faint)
            Spacer()
            Button("New rule") { draft = CleanupRule() }
                .buttonStyle(.primary)
        }
    }
}

private struct RuleRow: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow
    let rule: CleanupRule
    let edit: () -> Void

    private var summary: String {
        var parts = [tr(rule.schedule == .weekly ? "Weekly" : "Monthly")]
        if rule.minimumBytes > 0 { parts.append(trf("from %@", Fmt.bytes(rule.minimumBytes))) }
        parts.append(rule.categories.map { tr($0.title) }.joined(separator: ", "))
        return parts.joined(separator: " · ")
    }

    private var status: String {
        if !rule.enabled { return tr("Off") }
        if rule.activeCategories(developerMode: store.developerMode).isEmpty { return tr("Needs Developer mode") }
        if let suggestion = rule.suggestion { return trf("%@ ready to review", Fmt.bytes(suggestion.bytes)) }
        let next = rule.nextCheck()
        if next <= Date() { return tr("Next check soon") }
        return trf("Next check %@", next.formatted(.dateTime.day().month().locale(Lang.locale)))
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(rule.name).font(Theme.sans(13, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                Text(summary).font(Theme.sans(12)).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(status)
                    .font(Theme.sans(11.5))
                    .foregroundStyle(rule.suggestion != nil ? Theme.green : Theme.faint)
            }
            Spacer(minLength: 8)
            if rule.suggestion != nil, !rule.activeCategories(developerMode: store.developerMode).isEmpty {
                Button("Review suggestion") {
                    openWindow(id: "main")
                    NSApp.activate()
                    store.openRuleReview(rule.id)
                }
                .buttonStyle(PruneButtonStyle(kind: .primary, height: 26))
            }
            Button("Edit", action: edit)
                .buttonStyle(.ghost)
            Button { store.deleteRule(rule.id) } label: {
                Image(systemName: "minus.circle").foregroundStyle(Theme.muted)
            }
            .buttonStyle(.plain)
            .help(tr("Delete rule"))
            .accessibilityLabel(tr("Delete rule"))
            Switch(isOn: Binding(get: { rule.enabled }, set: { store.setRule(rule.id, enabled: $0) }), label: rule.name)
        }
        .padding(.vertical, 12)
    }
}

// MARK: Editor

struct RuleEditor: View {
    @Environment(Store.self) private var store
    @State private var rule: CleanupRule
    let isNew: Bool
    let onSave: (CleanupRule) -> Void
    let onCancel: () -> Void
    /// Developer categories stay listed while the rule already has them, even with developer mode off.
    private let initial: Set<CategoryID>

    init(rule: CleanupRule, isNew: Bool, onSave: @escaping (CleanupRule) -> Void, onCancel: @escaping () -> Void) {
        _rule = State(initialValue: rule)
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
        initial = Set(rule.categories)
    }

    private var choices: [CategoryID] {
        CleanupRule.allowedCategories.filter { store.developerMode || $0.group != .developer || initial.contains($0) }
    }

    private func hint(_ c: CategoryID) -> String? {
        switch c {
        case .nodeModules, .buildArtifacts: "Stale projects only"
        case .xcode: "Archives are never included"
        case .docker: "Unused images and build cache. Can't be restored."
        case .appCaches: "Apps rebuild them on their own"
        case .downloads: "Installers untouched for 90+ days"
        default: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Text(isNew ? "New rule" : "Edit rule")
                    .font(Theme.sans(17, .semibold))
                    .foregroundStyle(Theme.text)
                TextField(rule.schedule.defaultName, text: $rule.name)
                    .textFieldStyle(.plain)
                    .font(Theme.sans(13))
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .card(radius: 8)
            }
            .padding(24)

            Hairline()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(choices) { c in
                        let on = rule.categories.contains(c)
                        Button {
                            if on { rule.categories.removeAll { $0 == c } } else { rule.categories.append(c) }
                        } label: {
                            HoverRow {
                                HStack(spacing: 12) {
                                    CheckBox(state: on)
                                    Circle().fill(c.color).frame(width: 6, height: 6)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(tr(c.title)).font(Theme.sans(13)).foregroundStyle(Theme.text)
                                        if let hint = hint(c) {
                                            Text(tr(hint)).font(Theme.sans(11)).foregroundStyle(Theme.faint)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 24)
                                .padding(.vertical, 6)
                                .frame(minHeight: 34)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(height: 220)
            .background(Theme.bg)
            Hairline()

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Check").font(Theme.sans(13, .medium)).foregroundStyle(Theme.text)
                    Spacer()
                    Segmented(selection: $rule.schedule, options: [(.weekly, "Weekly"), (.monthly, "Monthly")])
                }
                HStack {
                    Text("Tell me from").font(Theme.sans(13, .medium)).foregroundStyle(Theme.text)
                    Spacer()
                    Segmented(selection: $rule.minimumBytes,
                              options: [(0, "Any size"), (500_000_000, "500 MB"), (1_000_000_000, "1 GB"), (5_000_000_000, "5 GB")])
                }
                Text("Large files, iPhone backups, Xcode Archives, System data and messenger media are never part of a rule. Nothing is removed until you confirm.")
                    .font(Theme.sans(11.5)).foregroundStyle(Theme.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Hairline()
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
                Button("Save rule") { onSave(rule) }
                    .buttonStyle(.primary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(rule.categories.isEmpty)
            }
            .padding(20)
        }
        .frame(width: 500)
        .background(Theme.card)
    }
}

// MARK: Review

/// What a rule found, all selected. The user unticks what to keep and confirms as for any cleanup.
struct RuleReviewView: View {
    @Environment(Store.self) private var store

    var body: some View {
        let items = store.ruleReviewItems
        let selected = items.filter { store.selection.contains($0.id) }

        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: store.ruleReview?.name ?? "Cleanup rules",
                       subtitle: "Found by your rule. Untick anything you want to keep. Nothing is removed until you confirm.") {
                CleanButton(items: selected)
            }
            .padding(.horizontal, 32)
            .padding(.top, 14)
            .padding(.bottom, 20)

            VStack(spacing: 0) {
                if let review = store.ruleReview, review.itemIDs == nil {
                    VStack(spacing: 12) {
                        Spinner(size: 18)
                        Text("Checking what this rule can free…")
                            .font(Theme.sans(13)).foregroundStyle(Theme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if items.isEmpty {
                    VStack(spacing: 10) {
                        IconTile(symbol: "checkmark", color: Theme.green, size: 40)
                        Text("Nothing to clean here")
                            .font(Theme.sans(14, .semibold)).foregroundStyle(Theme.text)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(store.ruleReview?.categories ?? []) { category in
                                let rows = items.filter { $0.category == category }
                                if !rows.isEmpty {
                                    HStack {
                                        SectionLabel(text: category.title)
                                        Spacer()
                                        Text(Fmt.bytes(rows.reduce(0) { $0 + $1.size }))
                                            .font(Theme.mono(11)).foregroundStyle(Theme.faint)
                                    }
                                    .padding(.horizontal, 16)
                                    .frame(height: 32)
                                    .background(Theme.bg)
                                    ForEach(rows) { item in
                                        Hairline()
                                        ItemRow(item: item, selected: store.selection.contains(item.id))
                                            .onTapGesture { store.toggle(item) }
                                    }
                                    Hairline()
                                }
                            }
                        }
                    }
                }
            }
            .card()
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 32)
            .padding(.bottom, 28)
        }
    }
}
