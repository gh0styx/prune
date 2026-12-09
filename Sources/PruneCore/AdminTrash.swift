import AppKit
import Foundation

/// Moves items that macOS refused to touch (permission denied) to the Trash the way Finder does, which is
/// the only route macOS allows for protected apps and folders. Finder shows its own Touch ID or password sheet
/// when it needs one. Only items that already passed `Trasher.isSafe` get here. Nothing is deleted.
/// System Settings panes Prune points to when macOS protects something.
enum AppPermissionLinks {
    static let appManagement = "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles"
}

enum AdminTrash {
    struct Outcome: Sendable {
        /// Item id → where it now sits in the Trash.
        var moved: [String: URL] = [:]
        /// Items Finder moved to the Trash but Prune could not find there afterwards (Finder may rename them).
        /// They are recorded as untracked: put back from Finder, never touched by Prune again.
        var unlocated: Set<String> = []
        /// Item id → the reason it was not moved.
        var failed: [String: String] = [:]
        /// True when the user cancelled the Touch ID or password prompt.
        var cancelled = false
        /// Item id → the history record made when Finder moved it (already handed to `onMoved`).
        var records: [String: HistoryItem] = [:]
    }

    /// Moves the refused items the way Finder does (NSWorkspace.recycle). macOS allows Finder to move protected
    /// apps and folders, and Finder shows its own Touch ID or password sheet when it needs one. Items Finder does
    /// not take keep their reason and point to the App Management setting.
    ///
    /// Runs entirely on the calling (background) thread: the main thread stays free while Finder waits for a
    /// password. `onMoved` gets each history record the moment its item reaches the Trash, so the caller can
    /// save it before the next item is tried (a quit halfway through then loses nothing).
    static func trash(_ items: [CleanItem], onMoved: ((HistoryItem) -> Void)? = nil) -> Outcome {
        var outcome = Outcome()
        guard !items.isEmpty else { return outcome }
        let result = trashWithFinder(items, onMoved: onMoved)
        outcome.moved = result.moved
        outcome.unlocated = result.unlocated
        outcome.records = result.records
        for item in items where outcome.moved[item.id] == nil && !outcome.unlocated.contains(item.id) {
            if result.cancelled.contains(item.id) {
                outcome.cancelled = true
                outcome.failed[item.id] = tr("Administrator access was not granted.")
            } else if let reason = result.errors[item.id], reason.localizedCaseInsensitiveContains("not permitted") {
                outcome.failed[item.id] = tr("macOS protects this app's data, so even an administrator can't move it.")
            } else {
                outcome.failed[item.id] = result.errors[item.id] ?? tr("Not removed")
            }
        }
        return outcome
    }

    /// The history record for an item Finder moved: tracked when its place in the Trash is known, untracked otherwise.
    static func record(for item: CleanItem, at trashURL: URL?) -> HistoryItem {
        HistoryItem(name: item.name, kind: item.kind, originalPath: item.url.path,
                    trashPath: trashURL?.path, size: item.size, state: .inTrash)
    }

    /// One item at a time, so a refusal for one does not hide the others. Asks Finder to delete each item (an Apple
    /// event, the same as "Move to Trash" in Finder), so macOS treats it as Finder's operation, not Prune's.
    private static func trashWithFinder(_ items: [CleanItem], onMoved: ((HistoryItem) -> Void)?)
        -> (moved: [String: URL], unlocated: Set<String>, records: [String: HistoryItem], errors: [String: String],
            cancelled: Set<String>) {
        var moved: [String: URL] = [:]
        var unlocated = Set<String>()
        var records: [String: HistoryItem] = [:]
        var errors: [String: String] = [:]
        var cancelled = Set<String>()
        // May show the Automation prompt and wait for it: never on the main thread.
        if let permission = finderAutomationProblem() {
            for item in items { errors[item.id] = permission }
            return (moved, unlocated, records, errors, cancelled)
        }
        for item in items {
            // Who the item is before Finder moves it: a move within one disk keeps the file number.
            let before = FileIdentity.of(path: item.url.path)
            let outcome = FinderScript.run(.delete(item.url))
            if outcome.ok {
                let found = before.flatMap {
                    locateInTrash($0, name: item.url.lastPathComponent, in: trashFolder(near: item.url))
                }
                if let found { moved[item.id] = found } else { unlocated.insert(item.id) }
                let record = record(for: item, at: found)
                records[item.id] = record
                onMoved?(record)
            } else if outcome.cancelled {
                cancelled.insert(item.id)
            } else {
                errors[item.id] = outcome.message
            }
        }
        return (moved, unlocated, records, errors, cancelled)
    }

    /// Finds the item Finder just moved in the Trash of its disk: first under its own name, then among
    /// everything at the top of the Trash (Finder adds " 2" and the like on a name clash). Only an item with the
    /// same file number on the same disk counts, so a different item with that name is never taken for it.
    static func locateInTrash(_ identity: FileIdentity, name: String, in trash: URL) -> URL? {
        let fm = FileManager.default
        func isIt(_ url: URL) -> Bool {
            guard let now = FileIdentity.of(path: url.path) else { return false }
            return now.inode == identity.inode && now.isDirectory == identity.isDirectory
                && (identity.volume == nil || now.volume == nil || identity.volume == now.volume)
        }
        let direct = trash.appending(path: name)
        if isIt(direct) { return direct }
        let names = (try? fm.contentsOfDirectory(atPath: trash.path)) ?? []
        return names.lazy.map { trash.appending(path: $0) }.first(where: isIt)
    }

    /// The Trash of the disk that held `original` (~/.Trash on the startup disk, .Trashes/<uid> on others).
    static func trashFolder(near original: URL) -> URL {
        let fm = FileManager.default
        return (try? fm.url(for: .trashDirectory, in: .userDomainMask,
                            appropriateFor: original.deletingLastPathComponent(), create: false))
            ?? fm.homeDirectoryForCurrentUser.appending(path: ".Trash")
    }

    /// Asks macOS for permission to control Finder (Automation), showing its prompt the first time.
    /// Returns nil when allowed, otherwise the reason to show.
    static func finderAutomationProblem() -> String? {
        let finder = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        let status = AEDeterminePermissionToAutomateTarget(finder.aeDesc, 0x2A2A2A2A, 0x2A2A2A2A, true)
        if status == noErr { return nil }
        return tr("Prune isn't allowed to control Finder. Turn it on in System Settings → Privacy & Security → Automation.")
    }
}

extension Trasher.Result {
    /// Folds the administrator pass into the result: moved items join the trashed set and the history,
    /// and items still refused get a reason the user can act on.
    mutating func applyAdmin(_ outcome: AdminTrash.Outcome, items: [CleanItem]) {
        for item in items {
            let dst = outcome.moved[item.id]
            if dst != nil || outcome.unlocated.contains(item.id) {
                freed += item.size
                trashed.insert(item.id)
                // The record made when Finder moved it (already saved by the caller), so it is not written twice.
                // Without a known place in the Trash the record is untracked: Prune won't offer to put it back.
                let record = outcome.records[item.id] ?? AdminTrash.record(for: item, at: dst)
                if !entry.items.contains(where: { $0.id == record.id }) { entry.items.append(record) }
                failures.removeAll { $0.id == item.id }
                continue
            }
            let raw = outcome.failed[item.id] ?? ""
            var failure: Trasher.Failure
            if outcome.cancelled {
                failure = Trasher.Failure(name: item.name, reason: tr("Administrator access was not granted."),
                                          hint: tr("Select it again and clean to confirm with Touch ID or your password."), id: item.id)
            } else if raw.contains("Operation not permitted") {
                // Root is refused too: macOS privacy protection (App Management) guards this folder, not the file mode.
                failure = Trasher.Failure(name: item.name,
                                          reason: tr("macOS protects this app's data, so even an administrator can't move it."),
                                          hint: tr("Allow Prune in System Settings → Privacy & Security → App Management, or quit the app and try again."),
                                          id: item.id, settingsURL: AppPermissionLinks.appManagement)
            } else {
                failure = Trasher.Failure(name: item.name, reason: raw.isEmpty ? tr("Not removed") : raw, id: item.id)
            }
            if let i = failures.firstIndex(where: { $0.id == item.id }) {
                failures[i] = failure
            } else {
                failures.append(failure)
            }
        }
    }
}
