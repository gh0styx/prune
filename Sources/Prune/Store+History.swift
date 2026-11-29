import SwiftUI

extension Store {
    // MARK: History

    /// Moves everything still in the Trash from this entry back to where it was.
    func restore(_ entry: HistoryEntry, only item: HistoryItem? = nil) {
        guard let index = history.firstIndex(where: { $0.id == entry.id }) else { return }
        var restored = 0
        for (i, it) in history[index].items.enumerated() where it.state == .inTrash && (item == nil || it.id == item!.id) {
            if TrashOps.restore(it) {
                history[index].items[i].state = .restored
                restored += 1
            }
        }
        HistoryFile.save(history)
        showToast(restored > 0 ? trf("Restored %@", plural(restored, .item)) : tr("Nothing could be restored"))
    }

    func requestPurge(_ entry: HistoryEntry) {
        guard !entry.inTrash.isEmpty else { return }
        confirmingPurge = entry
    }

    /// Permanently deletes what this entry put in the Trash. Only called after the user confirms.
    func purge(_ entry: HistoryEntry) {
        confirmingPurge = nil
        guard let index = history.firstIndex(where: { $0.id == entry.id }) else { return }
        let items = history[index].items
        Task {
            let done = await Task.detached(priority: .userInitiated) {
                items.map { $0.state == .inTrash && TrashOps.deleteForever($0) }
            }.value
            var freed: Int64 = 0
            for (i, ok) in done.enumerated() where ok {
                history[index].items[i].state = .deleted
                freed += items[i].size
            }
            HistoryFile.save(history)
            disk = .current()
            showToast(freed > 0 ? trf("Freed %@", Fmt.bytes(freed)) : tr("Couldn't delete. Empty the Trash in Finder instead"))
        }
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
