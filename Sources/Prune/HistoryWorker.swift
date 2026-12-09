import Foundation

/// Does every read and write of the cleaning history (history.json, its lock, its journal and the Trash checks)
/// on one serial background queue, so the main thread never waits for the disk or for the CLI holding the lock.
///
/// Changes from the app are taken synchronously into `pending` (under a lock) and written later on the queue.
/// Until they reach history.json they are also kept in the journal, so a quit or a crash does not lose them.
/// Every result carries a ticket: the number of the last change it already reflects. The store uses it to drop
/// results that are older than what it shows and to keep its own newer changes on top.
final class HistoryWorker: @unchecked Sendable {
    struct Snapshot: Sendable {
        /// The last change (from `add` or `setStates`) this list already includes.
        let ticket: Int
        let entries: [HistoryEntry]
    }

    private let queue = DispatchQueue(label: "app.prune.history", qos: .utility)
    /// Guards the fields below; never held while touching the disk, except `journalLock`.
    private let lock = NSLock()
    private var pendingEntries: [HistoryEntry] = []
    private var pendingStates: [UUID: HistoryItem.State] = [:]
    private var busy = Set<UUID>()
    private var ticket = 0
    /// A write is already queued; further changes ride along with it instead of queueing one write each.
    private var persistQueued = false
    /// Serializes journal writes so the newest pending records are always the ones written last.
    private let journalLock = NSLock()

    // Queue only.
    private var journalMerged = false
    private var lastGood: [HistoryEntry] = []

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: Changes (any thread, return at once)

    /// A new cleaning. Returns the ticket of this change.
    @discardableResult
    func add(_ entry: HistoryEntry) -> Int {
        let t = locked {
            if let i = pendingEntries.firstIndex(where: { $0.id == entry.id }) { pendingEntries[i] = entry }
            else { pendingEntries.append(entry) }
            ticket += 1
            return ticket
        }
        schedulePersist()
        return t
    }

    /// Queues one write for everything pending. A cleaning adds its entry once per moved item; those calls share
    /// the write that is already queued instead of rewriting history.json for every item.
    private func schedulePersist() {
        let queueIt = locked { () -> Bool in
            if persistQueued { return false }
            persistQueued = true
            return true
        }
        if queueIt { queue.async { self.persist() } }
    }

    /// Item states set by the user (put back, deleted for good). Applied by item id wherever the item is.
    @discardableResult
    func setStates(_ changes: [UUID: HistoryItem.State]) -> Int {
        let t = locked {
            pendingStates.merge(changes) { _, new in new }
            HistoryFile.setStates(changes, in: &pendingEntries)
            ticket += 1
            return ticket
        }
        schedulePersist()
        return t
    }

    /// Items an operation is working on: Trash checks leave them alone until they are released.
    func markBusy(_ ids: some Sequence<UUID>) { locked { busy.formUnion(ids) } }
    func release(_ ids: some Sequence<UUID>) { locked { busy.subtract(ids) } }
    func isBusy(_ id: UUID) -> Bool { locked { busy.contains(id) } }

    var hasPending: Bool { locked { !pendingEntries.isEmpty || !pendingStates.isEmpty } }

    // MARK: Reads (on the queue)

    /// The history as saved plus what is still waiting to be saved. With `check`, items marked "in the Trash"
    /// are looked at first (items in use by an operation, or with a state change still pending, are skipped).
    func load(check: Bool) async -> Snapshot {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.snapshot(check: check)) }
        }
    }

    /// Runs `snapshot` synchronously on the queue. For tests and for code that is already off the main thread.
    func loadNow(check: Bool) -> Snapshot { queue.sync { snapshot(check: check) } }

    private func snapshot(check: Bool) -> Snapshot {
        dispatchPrecondition(condition: .onQueue(queue))
        persist()
        var entries: [HistoryEntry]
        do {
            entries = try HistoryFile.read()
            lastGood = entries
        } catch {
            NSLog("Prune: cannot read history: \(error)")
            entries = lastGood
        }
        if check {
            var checks = HistoryFile.check(entries)
            let skip = locked { busy.union(pendingStates.keys) }
            checks = checks.filter { !skip.contains($0.key) }
            if HistoryFile.apply(checks, to: &entries), let saved = HistoryFile.applyChecks(checks) {
                entries = saved
                lastGood = saved
                // `saved` has the new states but not the "disk not connected" flags, which are never written.
                HistoryFile.apply(checks, to: &entries)
            }
        }
        return locked {
            for entry in pendingEntries where !entries.contains(where: { $0.id == entry.id }) {
                entries.append(entry)
            }
            entries.sort { $0.date > $1.date }
            HistoryFile.setStates(pendingStates, in: &entries)
            return Snapshot(ticket: ticket, entries: entries)
        }
    }

    // MARK: Writing

    /// Writes what is pending to history.json. What could not be written stays pending (and in the journal)
    /// and is tried again on the next change, load or flush.
    private func persist() {
        dispatchPrecondition(condition: .onQueue(queue))
        // Cleared before reading what is pending: a change made after this point queues a write of its own.
        locked { persistQueued = false }
        if !journalMerged {
            journalMerged = true
            let journal = HistoryJournal.read()
            if !journal.isEmpty {
                locked {
                    for entry in journal.entries where !pendingEntries.contains(where: { $0.id == entry.id }) {
                        pendingEntries.append(entry)
                    }
                    // Changes made in this session are newer than the journal's.
                    pendingStates.merge(journal.states) { current, _ in current }
                }
            }
        }
        let (entries, states) = locked { (pendingEntries, pendingStates) }
        guard !entries.isEmpty || !states.isEmpty else { return writeJournal() }
        // Written ahead: if the app quits or the write below fails, the journal still has the records.
        writeJournal()
        if !entries.isEmpty, let saved = HistoryFile.save(entries) {
            lastGood = saved
            // Only the versions that were written leave `pending`. A running cleaning replaces its entry with a
            // longer one while this write is under way; dropping it by entry id alone lost those newer items.
            let written = Dictionary(entries.map { ($0.id, Set($0.items.map(\.id))) }, uniquingKeysWith: { $0.union($1) })
            locked {
                pendingEntries.removeAll { entry in
                    written[entry.id].map { Set(entry.items.map(\.id)).isSubset(of: $0) } ?? false
                }
            }
        }
        let stillHasEntries = locked { !pendingEntries.isEmpty }
        // States go in after their entries, so a state for an entry that is not saved yet is not dropped.
        if !states.isEmpty, !stillHasEntries, let saved = HistoryFile.updateStates(states) {
            lastGood = saved
            locked {
                for (id, state) in states where pendingStates[id] == state { pendingStates[id] = nil }
            }
        }
        writeJournal()
    }

    /// Makes the journal match what is pending right now (removes it when nothing is).
    private func writeJournal() {
        journalLock.lock()
        defer { journalLock.unlock() }
        let journal = locked { HistoryJournal(entries: pendingEntries, states: pendingStates) }
        HistoryJournal.write(journal)
    }

    /// Before the app quits: tries to write what is pending, waiting at most `timeout`. If the queue is still
    /// busy by then, the journal is written from here so the next launch picks the records up. Returns true when
    /// nothing was left only in memory.
    @discardableResult
    func flush(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async {
            self.persist()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .success { return true }
        writeJournal()
        return false
    }
}
