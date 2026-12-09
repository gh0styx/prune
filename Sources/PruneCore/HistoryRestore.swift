import Foundation

/// Putting items back from the history, shared by the CLI (`prune history restore`). It only picks items and
/// records the outcome: the move itself is `TrashOps.restore`, with the same identity checks as the app.
enum HistoryRestorer {
    enum Lookup {
        case found([HistoryEntry])
        case none
        case ambiguous([HistoryEntry])
    }

    /// "all" is every entry; otherwise an entry id, or the start of one (at least 4 characters is sensible, but any
    /// prefix that names exactly one entry works).
    static func lookup(_ query: String, in entries: [HistoryEntry]) -> Lookup {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q == "all" { return .found(entries) }
        guard !q.isEmpty else { return .none }
        let matches = entries.filter { $0.id.uuidString.lowercased().hasPrefix(q) }
        switch matches.count {
        case 0: return .none
        case 1: return .found(matches)
        default: return .ambiguous(matches)
        }
    }

    /// Why an item in the list is not going to be put back, or nil when it will be tried.
    static func skipReason(_ item: HistoryItem) -> String? {
        switch item.state {
        case .inTrash: return item.volumeOffline ? "disk not connected" : nil
        case .untracked: return "put it back in Finder (Prune can't tell which item in the Trash it is)"
        case .restored: return "already restored"
        case .deleted: return "no longer in the Trash"
        case .pruned: return "removed by a command, nothing to restore"
        }
    }

    struct Outcome {
        var restored: [HistoryItem] = []
        var failed: [HistoryItem] = []
        /// False when history.json could not be updated (the items were still moved).
        var saved = true
    }

    /// Restores each item that can be restored and records the new states in history.json, where the app sees them.
    static func restore(_ items: [HistoryItem], onItem: ((HistoryItem, Bool) -> Void)? = nil) -> Outcome {
        var outcome = Outcome()
        var changes: [UUID: HistoryItem.State] = [:]
        for item in items where skipReason(item) == nil {
            let ok = TrashOps.restore(item)
            onItem?(item, ok)
            if ok {
                outcome.restored.append(item)
                changes[item.id] = .restored
            } else {
                outcome.failed.append(item)
            }
        }
        if !changes.isEmpty { outcome.saved = HistoryFile.updateStates(changes) != nil }
        return outcome
    }
}
