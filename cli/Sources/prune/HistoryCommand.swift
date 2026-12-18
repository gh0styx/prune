import Foundation

/// `prune history` lists what Prune moved to the Trash. `show <id>` lists one entry's items and
/// `restore <id|all>` puts items that are still in the Trash back, through the same checks as the app.
enum HistoryCommand {
    static func run(_ o: Options) -> Int32 {
        switch o.names.first?.lowercased() {
        case nil: return list(o)
        case "show":
            guard o.names.count == 2 else { fail("use: prune history show <entry-id>", code: 2) }
            return show(o, query: o.names[1])
        case "restore":
            guard o.names.count == 2 else { fail("use: prune history restore <entry-id|all> [--yes] [--dry-run]", code: 2) }
            return restore(o, query: o.names[1])
        case "restore-item":
            guard o.names.count == 2, let id = UUID(uuidString: o.names[1]) else {
                fail("use: prune history restore-item <item-uuid> [--yes]", code: 2)
            }
            return restoreItem(o, id: id)
        default:
            fail("use: prune history [show <id>|restore <id|all>] [--items] [--json]", code: 2)
        }
    }

    static func shortID(_ id: UUID) -> String { String(id.uuidString.lowercased().prefix(8)) }

    private static func dateFormatter() -> DateFormatter {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df
    }

    private static func printJSON(_ entries: [HistoryEntry]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = (try? encoder.encode(entries)) ?? Data("[]".utf8)
        FileHandle.standardOutput.write(data)
        say("")
    }

    private static func stateText(_ item: HistoryItem) -> String {
        if item.state == .inTrash && item.volumeOffline { return Style.yellow("offline") }
        switch item.state {
        case .inTrash: return Style.green("in Trash")
        case .restored: return Style.cyan("restored")
        case .deleted: return Style.dim("deleted")
        case .pruned: return Style.dim("removed")
        case .untracked: return Style.yellow("untracked")
        }
    }

    private static func printItems(_ entry: HistoryEntry) {
        for item in entry.items {
            say("    " + column(stateText(item), 10) + rightColumn(bytes(item.size), 10) + "  " + Style.dim(Fmt.tilde(item.originalPath)))
            if let trash = item.trashPath, item.state == .inTrash {
                say("        " + Style.dim("in Trash: " + Fmt.tilde(trash)))
            }
        }
    }

    private static func printEntry(_ e: HistoryEntry, df: DateFormatter) {
        let inTrash = e.inTrash.count
        say(Style.cyan(shortID(e.id)) + "  " + column(df.string(from: e.date), 22) + rightColumn(bytes(e.total), 10) + "  "
            + Style.dim("\(e.items.count) items" + (inTrash > 0 ? ", \(inTrash) still in Trash" : "")))
    }

    // MARK: list / show

    static func list(_ o: Options) -> Int32 {
        let entries = Array(HistoryFile.load().prefix(o.limit))
        if o.json { printJSON(entries); return 0 }
        guard !entries.isEmpty else {
            say("No cleaning history yet.")
            return 0
        }
        let df = dateFormatter()
        for e in entries {
            printEntry(e, df: df)
            if o.items { printItems(e) }
        }
        say(Style.dim("\nPut items back: prune history restore <id|all>. Items of one entry: prune history show <id>."))
        return 0
    }

    private static func resolve(_ query: String, in entries: [HistoryEntry]) -> [HistoryEntry] {
        switch HistoryRestorer.lookup(query, in: entries) {
        case .found(let found): return found
        case .none: fail("no history entry matches '\(query)'. Run prune history to see ids.")
        case .ambiguous(let found):
            note(Style.red("prune: ") + "'\(query)' matches several entries, use more characters:")
            for e in found { note("  " + e.id.uuidString.lowercased()) }
            exit(1)
        }
    }

    static func show(_ o: Options, query: String) -> Int32 {
        let found = resolve(query, in: HistoryFile.load())
        if o.json { printJSON(found); return 0 }
        let df = dateFormatter()
        for e in found {
            printEntry(e, df: df)
            printItems(e)
        }
        return 0
    }

    private static func restoreItem(_ o: Options, id: UUID) -> Int32 {
        let matching = HistoryFile.load().flatMap(\.items).filter { $0.id == id }
        guard matching.count == 1, let item = matching.first else { fail("cleanup item not found") }
        if let reason = HistoryRestorer.skipReason(item) { fail(reason) }
        if !o.yes {
            if o.json { sayJSON(["originalPath": item.originalPath]) }
            else { say("Would put back \(item.originalPath). Add --yes to restore it.") }
            return 0
        }
        let outcome = HistoryRestorer.restore([item])
        guard outcome.restored.count == 1 else {
            fail("could not restore; the item may have changed, its disk may be disconnected, or its original path is occupied")
        }
        if o.json { sayJSON(["historySaved": outcome.saved]) }
        else { say(outcome.saved ? "Restored \(item.originalPath)" : "Restored, but could not update history.") }
        return 0
    }

    // MARK: restore

    static func restore(_ o: Options, query: String) -> Int32 {
        let entries = resolve(query, in: HistoryFile.load())
        let items = entries.flatMap(\.items)
        let candidates = items.filter { HistoryRestorer.skipReason($0) == nil }
        // Only items that were in the Trash are worth explaining; restored or deleted ones are history.
        let skipped = items.filter { $0.state == .untracked || ($0.state == .inTrash && HistoryRestorer.skipReason($0) != nil) }
        if candidates.isEmpty {
            say("Nothing to put back: no item of \(query.lowercased() == "all" ? "the history" : "this entry") can be restored.")
        } else {
            say(Style.bold("Would put back") + Style.dim("  (\(candidates.count) items, \(bytes(candidates.reduce(Int64(0)) { $0 + $1.size })))"))
            for item in candidates {
                say("  " + rightColumn(bytes(item.size), 10) + "  " + Fmt.tilde(item.originalPath))
            }
        }
        for item in skipped {
            say(Style.yellow("  skip ") + Fmt.tilde(item.originalPath) + Style.dim(" — " + (HistoryRestorer.skipReason(item) ?? "")))
        }
        guard !candidates.isEmpty else { return 0 }
        if o.dryRun {
            say("\nDry run: nothing was moved.")
            return 0
        }
        if !o.yes {
            guard isatty(STDIN_FILENO) != 0 else {
                say("\nNothing was moved. Re-run with " + Style.cyan("--yes") + " to put these back.")
                return 1
            }
            guard confirm("\n  Put these back where they were?") else {
                say("Nothing was moved.")
                return 0
            }
        }
        let outcome = HistoryRestorer.restore(candidates) { item, ok in
            say((ok ? Style.green("restored ") : Style.yellow("not restored ")) + Fmt.tilde(item.originalPath))
        }
        say("\n" + Style.green("Restored \(outcome.restored.count)")
            + (outcome.failed.isEmpty ? "" : Style.yellow("  could not restore \(outcome.failed.count)")))
        if !outcome.failed.isEmpty {
            say(Style.dim("An item stays in the Trash when something already sits at its old path, when the Trash item changed, or when Finder refused."))
        }
        if !outcome.saved { say(Style.yellow("Could not save history. Check the Prune application support folder.")) }
        return outcome.failed.isEmpty && outcome.saved ? 0 : 1
    }
}
