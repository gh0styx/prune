import AppKit
import Darwin
import Foundation

/// What tells one file or folder apart from another that later takes the same path. Recorded when an item reaches
/// the Trash and checked again before Prune puts it back or deletes it, so a different item that now sits at that
/// path in the Trash is never touched.
struct FileIdentity: Codable, Hashable, Sendable {
    /// File number on its disk (stable across renames and moves within the disk).
    var inode: UInt64
    /// UUID of the disk that holds it, when the file system reports one.
    var volume: String?
    var isDirectory: Bool
    /// Byte length, regular files only (a folder's own size changes with what it holds).
    var size: Int64?
    /// Creation time in seconds since 1970 (kept as a number: dates in the history file lose their fraction).
    var created: Double?

    enum Match: Equatable { case same, otherDisk, otherItem }

    /// The identity of what is at `path` now (the item itself, links are not followed), or nil when nothing is there.
    static func of(path: String) -> FileIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let type = info.st_mode & S_IFMT
        let birth = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
        // The disk of the folder that holds it: a link's own disk, not its target's.
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        let volume = try? parent.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return FileIdentity(inode: UInt64(info.st_ino), volume: volume, isDirectory: type == S_IFDIR,
                            size: type == S_IFREG ? Int64(info.st_size) : nil, created: birth > 0 ? birth : nil)
    }

    /// Compares what was recorded (self) with what is on disk now. Fields one side lacks are not compared.
    func compare(_ now: FileIdentity) -> Match {
        if let volume, let other = now.volume, volume != other { return .otherDisk }
        guard inode == now.inode, isDirectory == now.isDirectory else { return .otherItem }
        if let size, let other = now.size, size != other { return .otherItem }
        if let created, let other = now.created, abs(created - other) > 0.001 { return .otherItem }
        return .same
    }
}

/// One thing Prune removed, and where it went.
struct HistoryItem: Codable, Hashable, Identifiable, Sendable {
    enum State: String, Codable, Sendable {
        case inTrash    // can be restored or deleted for good
        case restored   // moved back to where it was
        case deleted    // permanently removed by "Free space now", or no longer in the Trash
        case pruned     // removed by a command (Docker, snapshots), nothing to restore
        case untracked  // went to the Trash, but Prune can't tell which item there is this one: put it back in Finder

        /// A state this version does not know reads as "untracked" (nothing is done to it), so one unknown
        /// value never makes the whole history unreadable.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = State(rawValue: raw) ?? .untracked
        }
    }

    var id = UUID()
    let name: String
    let kind: String
    let originalPath: String
    let trashPath: String?
    let size: Int64
    var state: State
    /// Who the item was when it reached the Trash. Missing in history written before Prune 0.1.14.
    var identity: FileIdentity?
    /// Mount point of the disk whose Trash holds the item ("/" for the startup disk). Missing in older history.
    var volumePath: String?
    /// The disk that holds the item is not connected right now. Worked out on each check, never saved.
    var volumeOffline = false

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, originalPath, trashPath, size, state, identity, volumePath
    }

    /// For an item that just went to the Trash, records its identity and disk from what is at `trashPath` now.
    /// Without a Trash location, or when nothing can be read there, it is recorded as untracked: Prune
    /// can't put it back or delete it itself.
    init(name: String, kind: String, originalPath: String, trashPath: String?, size: Int64, state: State,
         identity: FileIdentity? = nil, volumePath: String? = nil) {
        self.name = name
        self.kind = kind
        self.originalPath = originalPath
        self.trashPath = trashPath
        self.size = size
        self.state = state
        self.identity = identity
        self.volumePath = volumePath
        guard state == .inTrash else { return }
        if let trashPath {
            self.identity = identity ?? FileIdentity.of(path: trashPath)
            self.volumePath = volumePath ?? TrashOps.mountPoint(of: trashPath)
        }
        if trashPath == nil || self.identity == nil { self.state = .untracked }
    }

    /// The disk to check before touching the item; nil means the startup disk, which is always there.
    var volumeRoot: String? {
        if let volumePath { return volumePath == "/" ? nil : volumePath }
        guard let trashPath, trashPath.hasPrefix("/Volumes/") else { return nil }
        let parts = trashPath.split(separator: "/", omittingEmptySubsequences: true)
        return parts.count >= 2 ? "/" + parts[0] + "/" + parts[1] : nil
    }

    /// "Put back" is offered: the item is in the Trash and its disk is connected.
    var canRestore: Bool { state == .inTrash && !volumeOffline }
    /// "Delete forever" is offered only for items whose identity was recorded, so it can be checked first.
    var canDeleteForever: Bool { canRestore && identity != nil }
}

struct HistoryEntry: Codable, Identifiable, Sendable {
    var id = UUID()
    let date: Date
    var items: [HistoryItem]

    var total: Int64 { items.reduce(0) { $0 + $1.size } }
    var inTrash: [HistoryItem] { items.filter { $0.state == .inTrash } }
    var inTrashSize: Int64 { inTrash.reduce(0) { $0 + $1.size } }
    var restorable: [HistoryItem] { items.filter(\.canRestore) }
    var deletable: [HistoryItem] { items.filter(\.canDeleteForever) }
    var deletableSize: Int64 { deletable.reduce(0) { $0 + $1.size } }
}

/// Reads and writes the cleaning history (~/Library/Application Support/Prune/history.json).
enum HistoryFile {
    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Prune/history.json")
    }

    /// Records the app has not managed to write into history.json yet (see `HistoryJournal`).
    static var journalURL: URL { url.deletingLastPathComponent().appending(path: "history.pending.json") }

    /// How long a writer waits for another writer (the app or the CLI) to release the lock before giving up.
    /// The app retries what it could not write later, so it never waits for long.
    nonisolated(unsafe) static var lockTimeout: TimeInterval = 10

    /// The history as saved, without checking the Trash. Throws when the file exists but can't be read.
    static func read() throws -> [HistoryEntry] {
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([HistoryEntry].self, from: data)
        } catch {
            if (error as NSError).domain == NSCocoaErrorDomain &&
                (error as NSError).code == NSFileReadNoSuchFileError { return [] }
            throw error
        }
    }

    static func load() -> [HistoryEntry] {
        do { return reconciled(try read()) }
        catch { NSLog("Prune: cannot read history: \(error)"); return [] }
    }

    /// Serializes read-modify-write across the app and CLI. Never replace unreadable history.
    private static func update(_ mutate: (inout [HistoryEntry]) -> Void) -> [HistoryEntry]? {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url.path + ".lock", O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { close(fd) }
            // Never block indefinitely: a writer stuck holding the lock must not freeze the caller.
            let deadline = Date().addingTimeInterval(lockTimeout)
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let error = errno
                if error == EINTR { continue }
                guard error == EWOULDBLOCK, Date() < deadline else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(error == EWOULDBLOCK ? ETIMEDOUT : error))
                }
                usleep(20_000)
            }
            defer { flock(fd, LOCK_UN) }
            var entries = try read()
            mutate(&entries)
            entries = trimmed(entries)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted]
            try encoder.encode(entries).write(to: url, options: .atomic)
            return entries
        } catch {
            NSLog("Prune: cannot save history: \(error)")
            return nil
        }
    }

    /// Keeps the newest `limit` entries (newest first), plus any older entry that still has an item
    /// in the Trash (tracked or Finder-only), so trimming never takes away a way to restore something.
    static func trimmed(_ entries: [HistoryEntry], limit: Int = 200) -> [HistoryEntry] {
        guard entries.count > limit else { return entries }
        return entries.enumerated()
            .filter { $0.offset < limit || $0.element.items.contains { $0.state == .inTrash || $0.state == .untracked } }
            .map(\.element)
    }

    /// What a check found for one item still marked "in the Trash".
    struct Check: Equatable, Sendable {
        var state: HistoryItem.State
        var volumeOffline: Bool
    }

    /// Looks at every item marked "in the Trash". Reads the disk; call it off the main thread when it can wait.
    static func check(_ entries: [HistoryEntry]) -> [UUID: Check] {
        var result: [UUID: Check] = [:]
        for item in entries.flatMap(\.items) where item.state == .inTrash {
            switch TrashOps.status(of: item) {
            case .present: result[item.id] = Check(state: .inTrash, volumeOffline: false)
            // The disk is not connected (or another disk took its name): nothing is known, so nothing is saved.
            case .volumeUnavailable: result[item.id] = Check(state: .inTrash, volumeOffline: true)
            // The user emptied the Trash (and maybe something else now has the name): it can't come back.
            case .gone, .replaced: result[item.id] = Check(state: .deleted, volumeOffline: false)
            }
        }
        return result
    }

    /// Applies checks by item id. Only items still "in the Trash" change, so a check that raced with
    /// a restore or a delete never undoes it. Returns true when a saved state changed.
    @discardableResult
    static func apply(_ checks: [UUID: Check], to entries: inout [HistoryEntry]) -> Bool {
        var changed = false
        for e in entries.indices {
            for i in entries[e].items.indices {
                let item = entries[e].items[i]
                guard item.state == .inTrash, let check = checks[item.id] else { continue }
                entries[e].items[i].volumeOffline = check.volumeOffline
                if check.state != item.state {
                    entries[e].items[i].state = check.state
                    changed = true
                }
            }
        }
        return changed
    }

    /// Sets item states by item id, wherever those items sit in the list now (entries may have been added or
    /// reordered since the ids were taken).
    static func setStates(_ changes: [UUID: HistoryItem.State], in entries: inout [HistoryEntry]) {
        guard !changes.isEmpty else { return }
        for e in entries.indices {
            for i in entries[e].items.indices {
                if let state = changes[entries[e].items[i].id] { entries[e].items[i].state = state }
            }
        }
    }

    /// Items whose file is gone from the Trash become "deleted". Items on a disk that is not connected stay
    /// "in the Trash" (shown as unavailable) and are checked again once the disk is back.
    static func reconciled(_ entries: [HistoryEntry]) -> [HistoryEntry] {
        var result = entries
        let checks = check(entries)
        if apply(checks, to: &result) { _ = applyChecks(checks) }
        return result
    }

    /// Merge snapshots by entry and item ID. A terminal state on disk wins over a stale snapshot;
    /// explicit state changes below are ordered by the lock and the last committed change wins.
    @discardableResult
    static func save(_ entries: [HistoryEntry]) -> [HistoryEntry]? {
        update { current in
            for entry in entries {
                guard let index = current.firstIndex(where: { $0.id == entry.id }) else {
                    current.append(entry)
                    continue
                }
                for item in entry.items {
                    guard let itemIndex = current[index].items.firstIndex(where: { $0.id == item.id }) else {
                        current[index].items.append(item)
                        continue
                    }
                    if current[index].items[itemIndex].state == .inTrash && item.state != .inTrash {
                        current[index].items[itemIndex].state = item.state
                    }
                }
            }
            current.sort { $0.date > $1.date }
        }
    }

    static func updateStates(_ changes: [UUID: HistoryItem.State]) -> [HistoryEntry]? {
        update { setStates(changes, in: &$0) }
    }

    static func applyChecks(_ checks: [UUID: Check]) -> [HistoryEntry]? {
        update { apply(checks, to: &$0) }
    }

}

/// Changes the app made to the history but has not managed to write to history.json yet (the file was locked
/// or unwritable). Kept in a small file next to it so they survive a quit or a crash, and merged into the history
/// on the next launch. Merging is by entry and item id, so a record that did reach history.json is not added twice.
struct HistoryJournal: Codable, Sendable {
    var entries: [HistoryEntry] = []
    var states: [UUID: HistoryItem.State] = [:]

    var isEmpty: Bool { entries.isEmpty && states.isEmpty }

    /// What the journal holds; empty when there is none. An unreadable journal is moved aside, never lost.
    static func read(at url: URL = HistoryFile.journalURL) -> HistoryJournal {
        guard let data = try? Data(contentsOf: url) else { return HistoryJournal() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let journal = try? decoder.decode(HistoryJournal.self, from: data) { return journal }
        NSLog("Prune: unreadable history journal, moved aside")
        let aside = url.appendingPathExtension("bad")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        return HistoryJournal()
    }

    /// Replaces the journal with `journal` (atomically), or removes it when there is nothing left to write.
    @discardableResult
    static func write(_ journal: HistoryJournal, to url: URL = HistoryFile.journalURL) -> Bool {
        let fm = FileManager.default
        if journal.isEmpty {
            do { try fm.removeItem(at: url) } catch {
                if (error as NSError).code != NSFileNoSuchFileError { return false }
            }
            return true
        }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(journal).write(to: url, options: .atomic)
            return true
        } catch {
            NSLog("Prune: cannot write history journal: \(error)")
            return false
        }
    }
}

/// Undo and "free space now" for items Prune moved to the Trash.
enum TrashOps {
    enum Status: Equatable {
        case present            // the same item is still there
        case volumeUnavailable  // its disk is not connected, or a different disk is mounted under that name
        case gone               // nothing is at the Trash path any more
        case replaced           // a different item now sits at the Trash path
    }

    /// Whether a disk is mounted at `path`. Tests replace it to stand in for a disk that comes and goes.
    nonisolated(unsafe) static var isMounted: (String) -> Bool = { path in
        let url = URL(fileURLWithPath: path)
        guard let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume else { return false }
        return volume.standardizedFileURL.path == url.standardizedFileURL.path
    }

    /// Runs between the identity check and the move in `restore` and `deleteForever`. Tests use it to swap the
    /// item at the Trash path in that gap; it is nil otherwise.
    nonisolated(unsafe) static var beforeMove: ((String) -> Void)?

    /// Mount point of the disk that holds `path` (its nearest existing folder).
    static func mountPoint(of path: String) -> String? {
        var url = URL(fileURLWithPath: path).deletingLastPathComponent()
        while url.path != "/" {
            if let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume { return volume.standardizedFileURL.path }
            url.deleteLastPathComponent()
        }
        return "/"
    }

    /// Where the item stands now. Never changes anything.
    static func status(of item: HistoryItem) -> Status {
        guard let trash = item.trashPath else { return .gone }
        if let root = item.volumeRoot, !isMounted(root) { return .volumeUnavailable }
        guard let now = FileIdentity.of(path: trash) else {
            let lookupError = errno
            // The disk may have gone away between the two checks.
            if let root = item.volumeRoot, !isMounted(root) { return .volumeUnavailable }
            if lookupError != ENOENT && lookupError != ENOTDIR { return .volumeUnavailable }
            return .gone
        }
        guard let recorded = item.identity else { return .present } // older history: only the path is known
        switch recorded.compare(now) {
        case .same: return .present
        case .otherDisk: return .volumeUnavailable
        case .otherItem: return .replaced
        }
    }

    /// True for a path inside a Trash folder: ~/.Trash/… on the startup disk, <disk>/.Trashes/<uid>/… on others,
    /// where <disk> is where a disk is mounted. A ".Trashes" folder anywhere else (inside the user's own files)
    /// does not count: "delete for good" used to accept any path that merely contained "/.Trashes/".
    static func isTrashLocation(_ path: String) -> Bool {
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if standard.hasPrefix(home + "/.Trash/") { return true }
        guard let range = standard.range(of: "/.Trashes/") else { return false }
        let disk = String(standard[..<range.lowerBound])
        let rest = standard[range.upperBound...].split(separator: "/")
        return !disk.isEmpty && rest.count >= 2 && isMounted(disk)
    }

    /// `rename(2)` that fails with EEXIST instead of replacing whatever sits at `to`. Returns 0 or the errno.
    static func renameExclusive(_ from: String, _ to: String) -> Int32 {
        renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }

    /// Whether what sits at `path` now is the item recorded in `identity` (nil: older history, only the path is known).
    private static func isSame(_ identity: FileIdentity?, at path: String) -> Bool {
        guard let identity else { return FileIdentity.of(path: path) != nil }
        guard let now = FileIdentity.of(path: path) else { return false }
        return identity.compare(now) == .same
    }

    /// Moves an item back from the Trash. Refuses if something already sits at the original path, or if what is
    /// at the Trash path is not the item Prune put there.
    ///
    /// The move is one `renamex_np(RENAME_EXCL)`: it never replaces what appeared at the original path, and the
    /// moved item is checked again right after it lands. If it is not ours (it was swapped in between the check
    /// and the move), it goes straight back to the Trash path. What remains: for the instant between the move and
    /// that second check a swapped-in item sits at the original path; and the two fallbacks below (another disk,
    /// a folder only Finder may write to) move by path after the first check, with no atomic re-check.
    static func restore(_ item: HistoryItem) -> Bool {
        guard item.state == .inTrash, let trash = item.trashPath, status(of: item) == .present else { return false }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: item.originalPath) else { return false }
        let original = URL(fileURLWithPath: item.originalPath)
        do {
            try fm.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            if URL(fileURLWithPath: trash).lastPathComponent == original.lastPathComponent,
               moveViaFinder(trash, toFolder: original.deletingLastPathComponent().path) { return true }
            NSLog("Prune: restore failed for \(item.originalPath): \(error)")
            return false
        }
        beforeMove?(trash)
        switch renameExclusive(trash, item.originalPath) {
        case 0:
            if isSame(item.identity, at: item.originalPath) { return true }
            // Not the item that was checked: put it back where it was and leave it alone.
            if renameExclusive(item.originalPath, trash) != 0 {
                NSLog("Prune: restore moved an unexpected item to \(item.originalPath) and could not move it back")
            }
            return false
        case EEXIST, ENOTEMPTY:
            return false // something appeared at the original path meanwhile: never overwrite it
        case EXDEV:
            // The original folder is on another disk now (a rename can't cross disks): copy and remove instead.
            do {
                try fm.moveItem(at: URL(fileURLWithPath: trash), to: original)
                return true
            } catch {
                NSLog("Prune: restore failed for \(item.originalPath): \(error)")
                return false
            }
        case let error:
            // Protected folders (such as /Applications) need Finder, which asks for the password or Touch ID.
            if URL(fileURLWithPath: trash).lastPathComponent == original.lastPathComponent,
               moveViaFinder(trash, toFolder: original.deletingLastPathComponent().path) { return true }
            NSLog("Prune: restore failed for \(item.originalPath): errno \(error)")
            return false
        }
    }

    /// Finder moves the item back (it can write to folders that only an administrator may change). Runs on the
    /// calling thread: restores already run off the main thread, which stays free while Finder asks for a password.
    private static func moveViaFinder(_ path: String, toFolder folder: String) -> Bool {
        FinderScript.run(.move(URL(fileURLWithPath: path), toFolder: URL(fileURLWithPath: folder))).ok
    }

    /// Permanently deletes exactly what Prune put in the Trash (never anything else in there). Returns true when
    /// the item is gone afterwards, including when the user had already emptied the Trash.
    static func deleteForever(_ item: HistoryItem) -> Bool {
        // Without a recorded identity Prune can't tell its item from another one with the same name: Finder only.
        guard item.state == .inTrash, item.identity != nil, let trash = item.trashPath else { return false }
        // Only ever touch paths inside a Trash folder.
        guard isTrashLocation(trash) else { return false }
        switch status(of: item) {
        case .gone: return true // already emptied by the user
        case .volumeUnavailable, .replaced: return false
        case .present: break
        }
        // First the item is moved (one atomic rename, same folder so same disk) into a private folder only this
        // user can open, and checked again there. Only then is it deleted. A different item swapped in at the
        // Trash path after the check above is what gets moved, fails the second check and goes back untouched.
        // What remains: a process running as the same user can still reach into the private folder, and the
        // contents of a folder item are not compared one by one (only the folder itself is).
        let folder = (trash as NSString).deletingLastPathComponent
        let staging = folder + "/.prune-delete-" + UUID().uuidString
        guard mkdir(staging, S_IRWXU) == 0 else {
            NSLog("Prune: delete failed for \(trash): cannot create a private folder (errno \(errno))")
            return false
        }
        defer { rmdir(staging) }
        let staged = staging + "/" + (trash as NSString).lastPathComponent
        beforeMove?(trash)
        switch renameExclusive(trash, staged) {
        case 0: break
        case ENOENT: return true // emptied by the user in the meantime
        case let error:
            NSLog("Prune: delete failed for \(trash): errno \(error)")
            return false
        }
        guard isSame(item.identity, at: staged) else {
            if renameExclusive(staged, trash) != 0 {
                NSLog("Prune: delete set aside an unexpected item and could not put it back: \(staged)")
            }
            return false
        }
        do {
            try FileManager.default.removeItem(atPath: staged)
            return true
        } catch {
            NSLog("Prune: delete failed for \(trash): \(error)")
            // Whatever could not be removed goes back to the Trash, where the user can see it.
            if renameExclusive(staged, trash) != 0 {
                NSLog("Prune: partly deleted item left in \(staging)")
            }
            return false
        }
    }
}

/// Finder commands run through `osascript` on the calling thread (never the main thread), for items that only
/// Finder may move (protected apps, folders only an administrator may change).
enum FinderScript {
    enum Command {
        /// `delete`: Finder's "Move to Trash".
        case delete(URL)
        /// `move … to folder`: puts an item back where Prune may not write itself.
        case move(URL, toFolder: URL)
    }

    /// The `osascript` arguments for a Finder command. Paths travel as arguments, never inside the script text,
    /// so no file name can change what the script does.
    static func osascriptArguments(_ command: Command) -> [String] {
        switch command {
        case .delete(let url):
            // POSIX file must be built outside the Finder block: inside it Finder resolves the
            // reference itself and fails with -1728 ("Can't get POSIX file").
            return ["-e", "on run argv", "-e", "set f to POSIX file (item 1 of argv)",
                    "-e", "tell application \"Finder\" to delete f",
                    "-e", "end run", url.path]
        case .move(let url, let folder):
            return ["-e", "on run argv",
                    "-e", "set f to POSIX file (item 1 of argv)", "-e", "set d to POSIX file (item 2 of argv)",
                    "-e", "tell application \"Finder\" to move f to d",
                    "-e", "end run", url.path, folder.path]
        }
    }

    /// Runs a Finder command through `osascript`, on the calling thread. It used to run as an NSAppleScript on
    /// the main thread, which froze every window while Finder waited for a password. Waits up to five minutes
    /// (the password sheet), then gives up.
    static func run(_ command: Command) -> (ok: Bool, cancelled: Bool, message: String) {
        let run = Shell.execute("/usr/bin/osascript", osascriptArguments(command), timeout: 300)
        return result(status: run.status, timedOut: run.timedOut, error: run.errorText)
    }

    /// Reads osascript's exit status and message: -128 is "User canceled" (the password sheet was dismissed).
    static func result(status: Int32, timedOut: Bool, error: String) -> (ok: Bool, cancelled: Bool, message: String) {
        if status == 0 && !timedOut { return (true, false, "") }
        if timedOut { return (false, false, tr("Not removed")) }
        if error.contains("(-128)") || error.localizedCaseInsensitiveContains("User canceled") { return (false, true, "") }
        // "…: execution error: Finder got an error: <message> (-10000)" → "<message>"
        var message = error
        if let range = message.range(of: "execution error: ") { message = String(message[range.upperBound...]) }
        if let range = message.range(of: "Finder got an error: ") { message = String(message[range.upperBound...]) }
        if let paren = message.range(of: " (-", options: .backwards), message.hasSuffix(")") {
            message = String(message[..<paren.lowerBound])
        }
        message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return (false, false, message.isEmpty ? tr("Not removed") : message)
    }
}
