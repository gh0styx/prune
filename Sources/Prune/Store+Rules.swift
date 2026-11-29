import SwiftUI

/// A rule's suggestion opened for the user to look through before anything is removed.
struct RuleReview: Equatable {
    let token = UUID()
    let ruleID: UUID
    let name: String
    let categories: [CategoryID]
    /// The items on the review page; nil while Prune is still checking.
    var itemIDs: Set<String>?
}

extension Store {
    // MARK: Editing

    func saveRule(_ draft: CleanupRule) {
        var rule = draft
        rule.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if rule.name.isEmpty { rule.name = rule.schedule.defaultName }
        rule.categories = CleanupRule.allowedCategories.filter(rule.categories.contains)
        if let i = rules.firstIndex(where: { $0.id == rule.id }) {
            let old = rules[i]
            // A background check may have run while the editor was open.
            rule.lastCheck = old.lastCheck
            let sameSearch = Set(old.categories) == Set(rule.categories) && old.minimumBytes == rule.minimumBytes
            rule.suggestion = sameSearch ? old.suggestion : nil
            rules[i] = rule
        } else {
            rule.lastCheck = Date()
            rules.append(rule)
            Notifier.shared.requestPermissionIfNeeded()
        }
        CleanupRuleFile.save(rules)
        ruleDraft = nil
    }

    func setRule(_ id: UUID, enabled: Bool) {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[i].enabled = enabled
        if !enabled { rules[i].suggestion = nil }
        CleanupRuleFile.save(rules)
    }

    func deleteRule(_ id: UUID) {
        rules.removeAll { $0.id == id }
        CleanupRuleFile.save(rules)
        if ruleReview?.ruleID == id { closeRuleReview() }
    }

    /// Opens the editor with the categories of the last cleanup.
    func draftRuleFromOffer() {
        guard let offer = ruleOffer else { return }
        ruleDraft = CleanupRule(categories: CleanupRule.allowedCategories.filter(offer.contains))
        ruleOffer = nil
        withAnimation(.easeOut) { toast = nil }
    }

    /// After a cleanup: offers to save it as a rule, and retires suggestions it already took care of.
    func updateRules(cleaned: [CleanItem]) {
        let categories = Set(cleaned.filter(CleanupRule.accepts).map(\.category))
        let covered = rules.contains { categories.isSubset(of: $0.categories) }
        ruleOffer = categories.isEmpty || covered ? nil : categories

        let ids = Set(cleaned.map(\.id))
        var changed = false
        for i in rules.indices where rules[i].suggestion?.itemIDs.contains(where: ids.contains) == true {
            rules[i].suggestion = nil
            changed = true
        }
        if changed { CleanupRuleFile.save(rules) }
    }

    // MARK: Due rules

    /// Scans the categories of every due rule in the background and tells the user what each can free.
    /// Leaves the lists and the selection on screen alone, and never removes anything.
    func checkDueRules() {
        // Like scheduled scans, skipped until the permissions the scans need are granted.
        guard !isCheckingRules, !isScanning, !isCleaning, AppPermissions.allGranted else { return }
        let now = Date()
        let developer = developerMode
        let due = rules.filter { $0.isDue(at: now) && !$0.activeCategories(developerMode: developer).isEmpty }
        guard !due.isEmpty else { return }
        isCheckingRules = true
        let wanted = Set(due.flatMap { $0.activeCategories(developerMode: developer) })
        Task {
            let found = await Task.detached(priority: .utility) {
                Catalog.scan(wanted).values.flatMap { $0 }
            }.value
            for checked in due {
                // Edited, switched off or deleted during the scan: leave it for the next check.
                guard let i = rules.firstIndex(where: { $0.id == checked.id }), rules[i] == checked else { continue }
                rules[i].lastCheck = now
                rules[i].suggestion = checked.suggestion(from: found, developerMode: developer, now: now)
                if let suggestion = rules[i].suggestion {
                    Notifier.shared.post("rule-\(checked.id.uuidString)",
                                         title: trf("Rule '%@' can free %@", checked.name, Fmt.bytes(suggestion.bytes)),
                                         body: trf("Click to review %@. Nothing is removed until you confirm.",
                                                   plural(suggestion.itemIDs.count, .item)),
                                         rule: checked.id)
                }
            }
            CleanupRuleFile.save(rules)
            isCheckingRules = false
        }
    }

    // MARK: Review

    /// The items on the review page that are still there.
    var ruleReviewItems: [CleanItem] {
        guard let review = ruleReview, let ids = review.itemIDs else { return [] }
        return review.categories.flatMap { items($0) }.filter { ids.contains($0.id) && !$0.reportOnly }
    }

    /// Checks the rule's categories again and shows what it suggested, all selected, ready to review.
    func openRuleReview(_ id: UUID) {
        guard let rule = rules.first(where: { $0.id == id }) else { return }
        if ruleReview?.ruleID == id, ruleReview?.itemIDs == nil { route = .ruleReview; return }
        let categories = rule.activeCategories(developerMode: developerMode)
        // Only developer categories while developer mode is off: keep the suggestion for later.
        guard !categories.isEmpty, requirePermissions(for: .ruleReview(id)) else { return }
        let review = RuleReview(ruleID: id, name: rule.name, categories: categories)
        ruleReview = review
        route = .ruleReview
        Task {
            // A scan or cleanup in progress would overwrite the lists, so wait for it.
            while isScanning || isCleaning {
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard ruleReview?.token == review.token else { return }
            let found = await Task.detached(priority: .userInitiated) { Catalog.scan(Set(categories)) }.value
            while isCleaning {
                try? await Task.sleep(for: .milliseconds(200))
            }
            // A newer review or a scan replaced this one.
            guard ruleReview?.token == review.token, let i = rules.firstIndex(where: { $0.id == id }) else { return }
            var ids = Set(rules[i].matches(found.values.flatMap { $0 }, developerMode: developerMode).map(\.id))
            // Exactly what the notification was about, minus whatever is gone or hidden since.
            if let suggested = rules[i].suggestion?.itemIDs { ids.formIntersection(suggested) }
            if ids.isEmpty, rules[i].suggestion != nil {
                rules[i].suggestion = nil
                CleanupRuleFile.save(rules)
            }
            withAnimation(.snappy(duration: 0.5)) {
                for c in categories { items[c] = found[c] ?? [] }
                selection = ids
                ruleReview?.itemIDs = ids
            }
        }
    }

    func closeRuleReview() {
        ruleReview = nil
        if route == .ruleReview { route = .overview }
    }
}
