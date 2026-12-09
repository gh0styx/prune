import Foundation

/// `prune rules list` shows the cleanup rules saved by Prune.app (~/Library/Application Support/Prune/rules.json).
/// `prune rules run` checks them now and moves what they match to the Trash, only with --yes.
enum RulesCommand {
    static func run(_ o: Options) -> Int32 {
        switch o.names.first?.lowercased() {
        case nil, "list": return list(o)
        case "run": return runRules(o)
        default: fail("use: prune rules [list|run [--due] [--dry-run] [--yes]]", code: 2)
        }
    }

    /// Developer mode is a setting of Prune.app, so it is read from the app's preferences, not the CLI's.
    static var developerMode: Bool {
        let app = UserDefaults.standard.persistentDomain(forName: "dev.prune.app")
        return (app?[Prefs.Key.developerMode] as? Bool) ?? false
    }

    private static func shortID(_ id: UUID) -> String { String(id.uuidString.lowercased().prefix(8)) }

    private static func dateText(_ date: Date) -> String {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .none
        return df.string(from: date)
    }

    private static func categoryText(_ rule: CleanupRule) -> String {
        var names: [String] = []
        for c in rule.categories {
            let name = Groups.name(of: c)
            if !names.contains(name) { names.append(name) }
        }
        return names.isEmpty ? "no categories" : names.joined(separator: ", ")
    }

    static func list(_ o: Options) -> Int32 {
        let rules = CleanupRuleFile.load()
        if rules.isEmpty {
            say("No cleanup rules. Create one in Prune.app (Settings → Rules).")
            return 0
        }
        let now = Date()
        say(Style.bold("Cleanup rules") + Style.dim("  (check now: prune rules run --dry-run)"))
        for r in rules {
            let name = r.name.isEmpty ? r.schedule.rawValue + " cleanup" : r.name
            let state = !r.enabled ? Style.dim("off") : r.isDue(at: now) ? Style.yellow("due") : Style.green("on")
            say("  " + Style.cyan(shortID(r.id)) + "  " + column(name, 24) + column(state, 5) + Style.dim(r.schedule.rawValue))
            var detail = categoryText(r)
            if r.minimumBytes > 0 { detail += " · at least " + bytes(r.minimumBytes) }
            say("      " + Style.dim(detail))
            say("      " + Style.dim("last check " + dateText(r.lastCheck) + ", next " + dateText(r.nextCheck())))
            if let s = r.suggestion {
                say("      " + "Suggestion: " + Style.bold(bytes(s.bytes)) + Style.dim(", \(s.itemIDs.count) items, from " + dateText(s.date)))
            }
        }
        return 0
    }

    static func runRules(_ o: Options) -> Int32 {
        var rules = CleanupRuleFile.load()
        let filters = o.names.dropFirst().map { $0.lowercased() }
        let now = Date()
        let developer = developerMode
        let chosen = rules.filter { r in
            guard r.enabled, !r.activeCategories(developerMode: developer).isEmpty else { return false }
            if o.due && !r.isDue(at: now) { return false }
            guard !filters.isEmpty else { return true }
            return filters.contains { r.name.lowercased() == $0 || r.id.uuidString.lowercased().hasPrefix($0) }
        }
        guard !chosen.isEmpty else {
            say(o.due ? "No rule is due." : "No rule to run. See prune rules list.")
            return 0
        }
        let wanted = Set(chosen.flatMap { $0.activeCategories(developerMode: developer) })
        note("Scanning for \(chosen.count) rule(s)…")
        let found = Catalog.scan(wanted, scanner: Commands.scanner(o)).values.flatMap { $0 }
        var plan: [CleanItem] = []
        var seen = Set<String>()
        for r in chosen {
            // Same filter the app uses for suggestions: nothing check-first, report-only or ignored.
            let matched = r.matches(found, developerMode: developer)
                .filter { !Commands.isTrashRow($0) && !IgnoreList.contains($0.url) }
            let size = matched.reduce(Int64(0)) { $0 + $1.size }
            let name = r.name.isEmpty ? r.schedule.rawValue + " cleanup" : r.name
            if matched.isEmpty || size < r.minimumBytes {
                say(Style.bold(name) + Style.dim(matched.isEmpty ? "  nothing to free" : "  \(bytes(size)), below the minimum of \(bytes(r.minimumBytes))"))
                continue
            }
            say(Style.bold(name) + Style.dim("  \(matched.count) items, \(bytes(size))"))
            plan += matched.filter { seen.insert($0.id).inserted }
        }
        plan.sort { $0.size > $1.size }
        say("")
        let code = Commands.execute(plan, o)
        // After a real run the rules count as checked now and their suggestions are taken care of, as in the app.
        if o.yes, code != 130 {
            let ran = Set(chosen.map(\.id))
            for i in rules.indices where ran.contains(rules[i].id) {
                rules[i].lastCheck = now
                rules[i].suggestion = nil
            }
            CleanupRuleFile.save(rules)
        }
        return code
    }
}
