import SwiftUI

/// A change the store made to the history that the worker may not have reflected in a result yet.
enum HistoryChange {
    case add(HistoryEntry)
    case states([UUID: HistoryItem.State])
}

extension Store {
    // MARK: History

    /// Moves everything still in the Trash from this entry back to where it was.
    func restore(_ entry: HistoryEntry, only item: HistoryItem? = nil) {
        Task { await restoreNow(entry, only: item) }
    }

    func restoreNow(_ entry: HistoryEntry, only item: HistoryItem? = nil) async {
        await reloadHistory()
        // Read the entry as it is now, not as the caller saw it: another operation may have changed it.
        guard let current = history.first(where: { $0.id == entry.id }) else { return }
        // Items another delete or restore is working on are left to it.
        let targets = current.restorable.filter { (item == nil || $0.id == item!.id) && !historyWorker.isBusy($0.id) }
        guard !targets.isEmpty else { return showToast(tr("Nothing could be restored")) }
        let ids = targets.map(\.id)
        historyWorker.markBusy(ids)
        // Off the main thread: a restore may wait for the disk, or for Finder to ask for a password.
        let done = await Task.detached(priority: .userInitiated) { targets.filter(TrashOps.restore).map(\.id) }.value
        // The new states are pending in the worker before the items are released, so no check can slip between.
        setHistoryStates(Dictionary(uniqueKeysWithValues: done.map { ($0, .restored) }))
        historyWorker.release(ids)
        showToast(!done.isEmpty ? trf("Restored %@", plural(done.count, .item)) : tr("Nothing could be restored"))
        if done.count < targets.count { refreshHistory() }
    }

    func requestPurge(_ entry: HistoryEntry) {
        Task {
            await reloadHistory()
            guard let current = history.first(where: { $0.id == entry.id }), !current.deletable.isEmpty else { return }
            confirmingPurge = current
        }
    }

    /// Permanently deletes what this entry put in the Trash. Only called after the user confirms.
    func purge(_ entry: HistoryEntry) {
        confirmingPurge = nil
        Task { await purgeNow(entry) }
    }

    func purgeNow(_ entry: HistoryEntry) async {
        await reloadHistory()
        guard let current = history.first(where: { $0.id == entry.id }) else { return }
        let items = current.deletable.filter { !historyWorker.isBusy($0.id) }
        guard !items.isEmpty else { return }
        let ids = items.map(\.id)
        historyWorker.markBusy(ids)
        let done = await Task.detached(priority: .userInitiated) {
            items.filter(TrashOps.deleteForever).map(\.id)
        }.value
        // By item id: the list may have gained entries (another cleaning) while this ran.
        setHistoryStates(Dictionary(uniqueKeysWithValues: done.map { ($0, .deleted) }))
        historyWorker.release(ids)
        let freed = items.filter { done.contains($0.id) }.reduce(0) { $0 + $1.size }
        disk = .current()
        showToast(freed > 0 ? trf("Freed %@", Fmt.bytes(freed)) : tr("Couldn't delete. Empty the Trash in Finder instead"))
        if done.count < items.count { refreshHistory() }
    }

    /// A new cleaning: shown at once, written to disk in the background.
    func recordHistory(_ entry: HistoryEntry) {
        let ticket = historyWorker.add(entry)
        historyUnconfirmed.append((ticket, .add(entry)))
        Self.apply(.add(entry), to: &history)
    }

    /// Sets item states by id, wherever the items are in the list now. Shown at once, saved in the background.
    func setHistoryStates(_ changes: [UUID: HistoryItem.State]) {
        guard !changes.isEmpty else { return }
        let ticket = historyWorker.setStates(changes)
        historyUnconfirmed.append((ticket, .states(changes)))
        Self.apply(.states(changes), to: &history)
    }

    private static func apply(_ change: HistoryChange, to list: inout [HistoryEntry]) {
        switch change {
        case .add(let entry):
            // A cleaning is saved item by item while it runs: a later copy of the entry has more items. Items
            // already in the list keep their state (a check may have moved them on), new ones are added.
            if let i = list.firstIndex(where: { $0.id == entry.id }) {
                for item in entry.items where !list[i].items.contains(where: { $0.id == item.id }) {
                    list[i].items.append(item)
                }
                return
            }
            list.insert(entry, at: list.firstIndex { $0.date <= entry.date } ?? list.endIndex)
        case .states(let changes):
            HistoryFile.setStates(changes, in: &list)
        }
    }

    /// Shows a result from the worker. Older results than the one shown are dropped; changes the store made
    /// after the result was taken are put back on top. Without a fresh check, the "disk not connected" flags
    /// shown now are kept.
    func publish(_ snapshot: HistoryWorker.Snapshot, checked: Bool) {
        guard snapshot.ticket >= historyTicket else { return }
        historyTicket = snapshot.ticket
        historyUnconfirmed.removeAll { $0.ticket <= snapshot.ticket }
        var list = snapshot.entries
        if !checked {
            let offline = Set(history.flatMap(\.items).filter(\.volumeOffline).map(\.id))
            for e in list.indices {
                for i in list[e].items.indices where list[e].items[i].state == .inTrash && offline.contains(list[e].items[i].id) {
                    list[e].items[i].volumeOffline = true
                }
            }
        }
        for (_, change) in historyUnconfirmed { Self.apply(change, to: &list) }
        history = list
    }

    /// Reads the history again (in the background) and writes anything still pending.
    func reloadHistory() async {
        publish(await historyWorker.load(check: false), checked: false)
    }

    /// Checks again what is still in the Trash: items whose disk came back become available, items whose
    /// disk is gone are shown as unavailable, items the user emptied become "deleted".
    func refreshHistory() {
        Task { await refreshHistoryNow() }
    }

    func refreshHistoryNow() async {
        publish(await historyWorker.load(check: true), checked: true)
    }

    private func showToast(_ text: String) {
        withAnimation(.snappy) { toastHasActions = false; ruleOffer = nil; toastLink = nil; toast = tr(text) }
        let token = UUID()
        toastToken = token
        Task {
            try? await Task.sleep(for: .seconds(3.5))
            if toastToken == token { withAnimation(.easeOut) { toast = nil } }
        }
    }

    // MARK: Exclusions

    func isIgnored(_ item: CleanItem) -> Bool {
        Catalog.isIgnored(item)
    }

    /// Adds to the never-clean list and takes what it covers off every page.
    func exclude(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        urls.forEach(IgnoreList.add)
        ignored = IgnoreList.paths
        withAnimation(.snappy) {
            for (category, list) in items {
                let hidden = Set(list.filter(isIgnored).map(\.id))
                guard !hidden.isEmpty else { continue }
                items[category] = list.filter { !hidden.contains($0.id) }
                selection.subtract(hidden)
            }
            apps = apps?.compactMap { app in
                guard !IgnoreList.protects(app.item.url) else { return nil }
                return AppInfo(item: app.item, leftovers: app.leftovers.filter { !IgnoreList.protects($0.url) },
                               bundleID: app.bundleID, version: app.version, lastUsed: app.lastUsed)
            }
            for url in urls where url.isFileURL {
                let path = url.standardizedFileURL.path
                if let node = tree?.node(at: path) { removeFromTree([path: node.size]) }
            }
        }
        showToast("Excluded. Undo in Settings › Scanning")
    }

    func unignore(_ path: String) {
        IgnoreList.remove(path)
        ignored = IgnoreList.paths
        if apps != nil { loadApps() }
    }

    /// Picks up changes the prune command made to the shared list.
    func refreshExclusions() {
        IgnoreList.reload()
        ignored = IgnoreList.paths
    }

    // MARK: Disk map

    /// Takes paths (path → bytes) off the disk map after they were removed or excluded.
    func removeFromTree(_ paths: [String: Int64]) {
        guard let tree, !paths.isEmpty else { return }
        tree.remove(deleted: paths)
        // If the folder on screen was removed, step back to the nearest folder that's still there.
        var focus = spaceFocus
        while let f = focus, !f.isAttached(to: tree) { focus = f.parent }
        spaceFocus = focus ?? tree
        treeVersion += 1
    }
}
