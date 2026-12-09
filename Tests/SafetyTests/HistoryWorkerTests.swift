import XCTest
@testable import Prune

/// History written off the main thread: a locked history file, records kept across a quit, Trash checks that
/// race with operations, and items swapped at the Trash path between the check and the move.
final class HistoryWorkerTests: SandboxedTestCase {
    private var savedTimeout: TimeInterval = 10

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedTimeout = HistoryFile.lockTimeout
    }

    override func tearDownWithError() throws {
        HistoryFile.lockTimeout = savedTimeout
        TrashOps.beforeMove = nil
        try super.tearDownWithError()
    }

    private func pruned(_ name: String, date: Date = Date()) -> HistoryEntry {
        HistoryEntry(date: date, items: [HistoryItem(name: name, kind: "test", originalPath: "/" + name,
                                                     trashPath: nil, size: 1, state: .pruned)])
    }

    private func trashed(_ file: URL, original: String = "Documents/file") -> HistoryItem {
        HistoryItem(name: file.lastPathComponent, kind: "test", originalPath: inHome(original).path,
                    trashPath: file.path, size: 16, state: .inTrash)
    }

    /// Holds the history lock the way another writer (the CLI) would, until `release` is called.
    private func holdLock() throws -> () -> Void {
        let url = HistoryFile.url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        return { flock(fd, LOCK_UN); close(fd) }
    }

    private func leftovers(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(".prune-delete-") }
    }

    // MARK: Records saved while a cleaning runs

    /// Each moved item reaches the worker right away; a quit (flush) halfway through keeps what already moved,
    /// and one entry holds every item, written once per batch instead of once per item.
    func testCleaningHandsEachRecordToTheWorkerAsItMoves() throws {
        let files = try (0..<4).map { try makeFile("Library/Caches/app\($0)/data") }
        let items = files.map { item($0.deletingLastPathComponent()) }
        let worker = HistoryWorker()
        var seen: [Int] = []
        let result = Trasher.trash(items) { entry in
            seen.append(entry.items.count)
            worker.add(entry)
        }
        XCTAssertEqual(seen, [1, 2, 3, 4])
        XCTAssertTrue(worker.flush(timeout: 5))
        let saved = try HistoryFile.read()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.id, result.entry.id)
        XCTAssertEqual(Set(saved.first?.items.map(\.id) ?? []), Set(result.entry.items.map(\.id)))
    }

    /// While the history file is locked, records of a running cleaning wait in the journal, so a quit then
    /// still leaves them for the next launch.
    func testRecordsOfARunningCleaningSurviveAQuitWhileLocked() throws {
        HistoryFile.lockTimeout = 0.05
        let release = try holdLock()
        let file = try makeFile("Library/Caches/app/data")
        let worker = HistoryWorker()
        _ = Trasher.trash([item(file.deletingLastPathComponent())]) { worker.add($0) }
        worker.flush(timeout: 1)
        XCTAssertTrue(worker.hasPending, "the lock is held, so nothing reached history.json")
        XCTAssertEqual(HistoryJournal.read().entries.flatMap(\.items).count, 1)
        release()
        // Let the worker finish inside this test, so nothing is written after the home folder is emptied.
        _ = worker.loadNow(check: false)
        XCTAssertEqual(try HistoryFile.read().flatMap(\.items).count, 1)
    }

    // MARK: Lock

    func testAStuckLockMakesTheWriteGiveUpInsteadOfWaitingForever() throws {
        let release = try holdLock()
        defer { release() }
        HistoryFile.lockTimeout = 0.2
        let started = Date()
        XCTAssertNil(HistoryFile.save([pruned("a")]))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testRecordsWaitWhileLockedAndAreWrittenOnceItIsFree() throws {
        HistoryFile.lockTimeout = 0.1
        let release = try holdLock()
        let worker = HistoryWorker()
        let entry = pruned("a")
        worker.add(entry)
        // While locked: shown from memory, kept in the journal, not lost.
        XCTAssertEqual(worker.loadNow(check: false).entries.map(\.id), [entry.id])
        XCTAssertTrue(worker.hasPending)
        XCTAssertEqual(HistoryJournal.read().entries.map(\.id), [entry.id])
        release()
        _ = worker.loadNow(check: false)
        XCTAssertFalse(worker.hasPending)
        XCTAssertEqual(HistoryFile.load().map(\.id), [entry.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: HistoryFile.journalURL.path), "journal is removed once written")
    }

    // MARK: Journal

    func testRecordsPendingAtQuitAreMergedOnNextLaunchWithoutDuplicates() throws {
        HistoryFile.lockTimeout = 0.1
        let release = try holdLock()
        let first = HistoryWorker()
        let entry = pruned("a")
        first.add(entry)
        first.setStates([entry.items[0].id: .deleted])
        first.flush(timeout: 1)
        XCTAssertTrue(first.hasPending, "the lock is held, so nothing reached history.json")
        release()

        // Next launch: a new worker finds the journal.
        let second = HistoryWorker()
        let loaded = second.loadNow(check: false)
        XCTAssertEqual(loaded.entries.map(\.id), [entry.id])
        XCTAssertEqual(loaded.entries[0].items[0].state, .deleted)
        XCTAssertFalse(second.hasPending)
        // Replaying the same journal again (a crash right after the write) does not add the entry twice.
        HistoryJournal.write(HistoryJournal(entries: [entry], states: [:]))
        _ = HistoryWorker().loadNow(check: false)
        XCTAssertEqual(HistoryFile.load().map(\.id), [entry.id])
        XCTAssertEqual(HistoryFile.load()[0].items[0].state, .deleted)
    }

    func testFlushAtQuitWritesPendingRecords() throws {
        let worker = HistoryWorker()
        let entry = pruned("a")
        worker.add(entry)
        XCTAssertTrue(worker.flush(timeout: 5))
        XCTAssertEqual(HistoryFile.load().map(\.id), [entry.id])
    }

    func testUnreadableJournalIsMovedAsideNotDeleted() throws {
        let url = HistoryFile.journalURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: url)
        XCTAssertTrue(HistoryJournal.read().isEmpty)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("bad")), Data("garbage".utf8))
    }

    // MARK: Checks and operations

    func testACheckLeavesBusyItemsAndPendingStatesAlone() throws {
        let busy = try makeFile(".Trash/busy")
        let restored = try makeFile(".Trash/restored")
        let a = trashed(busy), b = trashed(restored, original: "Documents/other")
        let worker = HistoryWorker()
        worker.add(HistoryEntry(date: Date(), items: [a, b]))
        _ = worker.loadNow(check: false)
        try FileManager.default.removeItem(at: busy)      // a delete is half done
        try FileManager.default.removeItem(at: restored)  // a restore finished, its state not saved yet
        worker.markBusy([a.id])
        worker.setStates([b.id: .restored])

        let states = worker.loadNow(check: true).entries[0].items.map(\.state)

        XCTAssertEqual(states, [.inTrash, .restored])
        worker.release([a.id])
        XCTAssertEqual(worker.loadNow(check: true).entries[0].items.map(\.state), [.deleted, .restored])
    }

    @MainActor
    func testStoreDropsOlderResultsAndKeepsItsOwnNewerChanges() async throws {
        let store = Store()
        await store.refreshHistoryNow()
        let entry = pruned("a")
        let stale = store.historyWorker.loadNow(check: false)  // taken before the cleaning below
        store.recordHistory(entry)
        store.publish(stale, checked: false)
        XCTAssertEqual(store.history.map(\.id), [entry.id], "an older result must not hide the new cleaning")
        await store.reloadHistory()
        XCTAssertEqual(store.history.map(\.id), [entry.id])
        XCTAssertTrue(store.historyUnconfirmed.isEmpty)
        store.historyWorker.flush(timeout: 5)
        XCTAssertEqual(HistoryFile.load().map(\.id), [entry.id])
    }

    @MainActor
    func testStoreRestoreRunsOffTheMainThreadAndRecordsTheState() async throws {
        let file = try makeFile(".Trash/file")
        let item = trashed(file)
        let entry = HistoryEntry(date: Date(), items: [item])
        XCTAssertNotNil(HistoryFile.save([entry]))
        let store = Store()
        await store.refreshHistoryNow()
        TrashOps.beforeMove = { _ in XCTAssertFalse(Thread.isMainThread) }

        await store.restoreNow(entry)

        XCTAssertTrue(exists(inHome("Documents/file")))
        XCTAssertEqual(store.history[0].items[0].state, .restored)
        store.historyWorker.flush(timeout: 5)
        XCTAssertEqual(HistoryFile.load()[0].items[0].state, .restored)
    }

    // MARK: Swapped between the check and the move

    func testDeleteForeverLeavesAnItemSwappedInAfterTheCheck() throws {
        let file = try makeFile(".Trash/file", bytes: 16)
        let item = trashed(file)
        TrashOps.beforeMove = { path in
            try? FileManager.default.removeItem(atPath: path)
            FileManager.default.createFile(atPath: path, contents: Data(repeating: 1, count: 64))
        }

        XCTAssertFalse(TrashOps.deleteForever(item))

        XCTAssertEqual(try Data(contentsOf: file).count, 64, "the swapped-in item is back where it was, untouched")
        XCTAssertEqual(leftovers(in: inHome(".Trash")), [])
    }

    func testDeleteForeverRemovesOurItemAndLeavesNoPrivateFolder() throws {
        let folder = try makeFolder(".Trash/folder")
        try makeFile(".Trash/folder/inside")
        XCTAssertTrue(TrashOps.deleteForever(trashed(folder)))
        XCTAssertFalse(exists(folder))
        XCTAssertEqual(leftovers(in: inHome(".Trash")), [])
    }

    func testDeleteForeverTreatsAnItemEmptiedAfterTheCheckAsGone() throws {
        let file = try makeFile(".Trash/file")
        TrashOps.beforeMove = { try? FileManager.default.removeItem(atPath: $0) }
        XCTAssertTrue(TrashOps.deleteForever(trashed(file)))
        XCTAssertEqual(leftovers(in: inHome(".Trash")), [])
    }

    func testRestoreMovesBackAnItemSwappedInAfterTheCheck() throws {
        let file = try makeFile(".Trash/file", bytes: 16)
        let item = trashed(file)
        TrashOps.beforeMove = { path in
            try? FileManager.default.removeItem(atPath: path)
            FileManager.default.createFile(atPath: path, contents: Data(repeating: 1, count: 64))
        }

        XCTAssertFalse(TrashOps.restore(item))

        XCTAssertFalse(exists(inHome("Documents/file")), "nothing that is not ours is put at the original path")
        XCTAssertEqual(try Data(contentsOf: file).count, 64)
    }

    func testRestoreNeverReplacesAnItemThatAppearsAtTheOriginalPathAfterTheCheck() throws {
        let file = try makeFile(".Trash/file", bytes: 16)
        let original = inHome("Documents/file")
        TrashOps.beforeMove = { _ in
            FileManager.default.createFile(atPath: original.path, contents: Data(repeating: 1, count: 32))
        }

        XCTAssertFalse(TrashOps.restore(trashed(file)))

        XCTAssertEqual(try Data(contentsOf: original).count, 32)
        XCTAssertTrue(exists(file))
    }
}
