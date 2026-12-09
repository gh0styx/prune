import SwiftUI

extension Store {
    // MARK: Clean

    func requestClean(_ list: [CleanItem]) {
        guard !list.isEmpty, !isCleaning, !isScanning else { return }
        confirming = list
    }

    func clean(_ list: [CleanItem]) {
        confirming = nil
        guard !isCleaning else { return }
        isCleaning = true
        Task {
            // Each record goes to the history worker as soon as its item has moved (pending in memory and in the
            // journal), so quitting halfway through a long cleaning loses no record: the quit flush writes it.
            let worker = historyWorker
            var result = await Task.detached(priority: .userInitiated) {
                Trasher.trash(list) { worker.add($0) }
            }.value
            // Items the file system refused get one more try with administrator rights. macOS shows its own
            // password dialog for that; if the user cancels, the items stay in the list with the reason.
            let refused = list.filter { item in result.failures.contains { $0.id == item.id && $0.needsAdmin } }
            if !refused.isEmpty {
                let partial = PartialEntry(result.entry)
                let outcome = await Task.detached(priority: .userInitiated) {
                    AdminTrash.trash(refused) { worker.add(partial.adding($0)) }
                }.value
                result.applyAdmin(outcome, items: refused)
            }
            withAnimation(.snappy) {
                if !result.entry.items.isEmpty {
                    recordHistory(result.entry)
                    lastEntryID = result.entry.id
                }
                apps = apps?.filter { !result.trashed.contains($0.item.id) }.map { app in
                    // Data that went to the Trash leaves its app's row too, even when the app itself stayed.
                    AppInfo(item: app.item, leftovers: app.leftovers.filter { !result.trashed.contains($0.id) },
                            bundleID: app.bundleID, version: app.version, lastUsed: app.lastUsed)
                }
                for c in CategoryID.allCases where items[c] != nil {
                    items[c] = items(c).filter { !result.trashed.contains($0.id) }
                }
                selection.subtract(result.trashed)
                // Items that were not removed stay in the list, marked with the reason, and are deselected
                // so the Clean total only counts what can go. Reselect one to try again.
                for id in result.trashed { failedReasons[id] = nil }
                for f in result.failures {
                    guard let id = f.id else { continue }
                    failedReasons[id] = f.reason
                    selection.remove(id)
                }
                var deleted: [String: Int64] = [:]
                for item in list where result.trashed.contains(item.id) && item.command == nil {
                    deleted[item.url.resolvingSymlinksInPath().path] = item.size + item.shared
                }
                removeFromTree(deleted)
                isCleaning = false
                disk = .current()
                updateRules(cleaned: list.filter { result.trashed.contains($0.id) })
                let failed = list.count - result.trashed.count
                // Undo is offered only for what Prune can put back itself.
                toastHasActions = !result.entry.restorable.isEmpty
                // Say what can be put back and what is gone for good, instead of calling everything "moved to Trash".
                let summary = Self.cleanSummary(result.entry)
                let snapshotsRemoved = list.filter { $0.command?.first == "/usr/bin/tmutil" && result.trashed.contains($0.id) }.count
                var parts: [String] = []
                if summary.trashed > 0 || (summary.removed == 0 && snapshotsRemoved == 0) {
                    parts.append(trf("%@ moved to Trash", Fmt.bytes(summary.trashed)))
                }
                if summary.removed > 0 { parts.append(trf("%@ removed for good", Fmt.bytes(summary.removed))) }
                if summary.untracked > 0 { parts.append(trf("%lld to put back in Finder", summary.untracked)) }
                if failed > 0 { parts.append(trf("%lld skipped", failed)) }
                // Snapshots report no size, so tell the user what is free now instead of a freed total.
                if snapshotsRemoved > 0 {
                    parts.append(trf("%lld snapshots removed", snapshotsRemoved))
                    parts.append(trf("%@ free now", Fmt.bytes(disk.free)))
                }
                toast = parts.joined(separator: " · ")
                toastLink = result.failures.compactMap(\.settingsURL).first.flatMap(URL.init(string:))
                if let first = result.failures.first {
                    // Say why, and what to do, instead of only counting the skipped items.
                    var lines = [trf("Not removed: %@ — %@", first.name, first.reason)]
                    if let hint = first.hint { lines.append(hint) }
                    toast = ([toast ?? ""] + lines).joined(separator: "\n")
                }
            }
            let trashedBytes = Self.cleanSummary(result.entry).trashed
            if !NSApp.isActive && trashedBytes > 0 {
                Notifier.shared.post("clean", title: "Cleaning done",
                                     body: trf("%@ moved to the Trash. Empty it to free the space.", Fmt.bytes(trashedBytes)))
            }
            let token = UUID()
            toastToken = token
            // Longer when there is a rule to offer, so there is time to read it and click.
            try? await Task.sleep(for: .seconds(ruleOffer == nil ? 3.5 : 8))
            if toastToken == token { withAnimation(.easeOut) { toast = nil } }
        }
    }

    /// Bytes that went to the Trash, bytes removed for good by a command, and how many trashed items only
    /// Finder can put back.
    nonisolated static func cleanSummary(_ entry: HistoryEntry) -> (trashed: Int64, removed: Int64, untracked: Int) {
        let trashed = entry.items.filter { $0.state == .inTrash || $0.state == .untracked }.reduce(0) { $0 + $1.size }
        let removed = entry.items.filter { $0.state == .pruned }.reduce(0) { $0 + $1.size }
        return (trashed, removed, entry.items.filter { $0.state == .untracked }.count)
    }
}

/// The entry of a cleaning that is still running, grown one record at a time from the cleaning's thread.
final class PartialEntry: @unchecked Sendable {
    private let lock = NSLock()
    private var entry: HistoryEntry

    init(_ entry: HistoryEntry) { self.entry = entry }

    /// Adds a record and returns the entry as it is now.
    func adding(_ item: HistoryItem) -> HistoryEntry {
        lock.lock()
        defer { lock.unlock() }
        entry.items.append(item)
        return entry
    }
}
