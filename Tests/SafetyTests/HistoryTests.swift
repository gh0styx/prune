import XCTest
@testable import Prune

/// The cleaning history: disks that come and go, items that are not the one Prune put in the Trash,
/// updates that race with each other, and history written by older versions.
final class HistoryTests: SandboxedTestCase {
    private var mounted: Set<String> = []
    private var savedIsMounted: ((String) -> Bool)!

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedIsMounted = TrashOps.isMounted
        mounted = []
        // A pretend external disk: a folder in the temporary home that counts as mounted only while listed.
        TrashOps.isMounted = { [unowned self] in self.mounted.contains($0) }
    }

    override func tearDownWithError() throws {
        TrashOps.isMounted = savedIsMounted
        try super.tearDownWithError()
    }

    private func trashed(_ trash: URL, original: String = "Documents/file", volume: URL? = nil) -> HistoryItem {
        HistoryItem(name: trash.lastPathComponent, kind: "test", originalPath: inHome(original).path,
                    trashPath: trash.path, size: 16, state: .inTrash, volumePath: volume?.path)
    }

    private func entries(_ items: HistoryItem...) -> [HistoryEntry] { [HistoryEntry(date: Date(), items: items)] }

    func testInterleavedWritersKeepEntriesAndTerminalStates() throws {
        let first = HistoryItem(name: "first", kind: "test", originalPath: "/first",
                                trashPath: nil, size: 1, state: .pruned)
        var pending = first
        pending.state = .inTrash
        let initial = HistoryEntry(date: Date(), items: [pending])
        let other = HistoryEntry(date: Date().addingTimeInterval(1), items: [first])
        XCTAssertNotNil(HistoryFile.save([initial]))
        let stale = [initial]
        XCTAssertNotNil(HistoryFile.save([other]))
        XCTAssertNotNil(HistoryFile.updateStates([pending.id: .restored]))
        XCTAssertNotNil(HistoryFile.save(stale))
        let saved = HistoryFile.load()
        XCTAssertEqual(Set(saved.map(\.id)), Set([initial.id, other.id]))
        XCTAssertEqual(saved.first { $0.id == initial.id }?.items[0].state, .restored)
    }

    func testConcurrentWritersKeepEveryEntry() throws {
        let records = (0..<40).map { index in
            HistoryEntry(date: Date().addingTimeInterval(Double(index)), items: [
                HistoryItem(name: "\(index)", kind: "test", originalPath: "/\(index)",
                            trashPath: nil, size: 1, state: .pruned)
            ])
        }
        DispatchQueue.concurrentPerform(iterations: records.count) { index in
            _ = HistoryFile.save([records[index]])
        }
        XCTAssertEqual(Set(HistoryFile.load().map(\.id)), Set(records.map(\.id)))
    }

    func testUnreadableHistoryIsNotOverwritten() throws {
        let url = HistoryFile.url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let invalid = Data("invalid history".utf8)
        try invalid.write(to: url)
        XCTAssertNil(HistoryFile.save([]))
        XCTAssertEqual(try Data(contentsOf: url), invalid)
    }

    func testFailedSaveIsRetriedWithoutDuplicatingEntry() throws {
        let url = HistoryFile.url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: url)
        let worker = HistoryWorker()
        let item = HistoryItem(name: "item", kind: "test", originalPath: "/item",
                               trashPath: nil, size: 1, state: .pruned)
        let entry = HistoryEntry(date: Date(), items: [item])
        worker.add(entry)
        XCTAssertEqual(worker.loadNow(check: false).entries.map(\.id), [entry.id])
        XCTAssertTrue(worker.hasPending)
        try Data("[]".utf8).write(to: url)
        _ = worker.loadNow(check: false)
        _ = worker.loadNow(check: false)
        XCTAssertFalse(worker.hasPending)
        XCTAssertEqual(HistoryFile.load().map(\.id), [entry.id])
    }

    // MARK: 1. A disk that is not connected

    func testItemOnADiskThatIsNotConnectedStaysInTheTrash() throws {
        let disk = inHome("Volumes/USB")
        mounted.insert(disk.path)
        let file = try makeFile("Volumes/USB/.Trashes/501/file")
        let item = trashed(file, volume: disk)
        XCTAssertEqual(item.state, .inTrash)

        // The disk goes away: its Trash can't be read, but that says nothing about the item.
        mounted.remove(disk.path)
        try FileManager.default.removeItem(at: disk)
        XCTAssertEqual(TrashOps.status(of: item), .volumeUnavailable)
        let offline = HistoryFile.reconciled(entries(item))
        XCTAssertEqual(offline[0].items[0].state, .inTrash, "must not be saved as deleted")
        XCTAssertTrue(offline[0].items[0].volumeOffline)
        XCTAssertFalse(offline[0].items[0].canRestore)
        XCTAssertFalse(TrashOps.restore(offline[0].items[0]))
        XCTAssertFalse(TrashOps.deleteForever(offline[0].items[0]))

        // Saved and read back, the unavailable flag is not kept: it is worked out again on each check.
        let data = try JSONEncoder().encode(offline)
        let decoded = try JSONDecoder().decode([HistoryEntry].self, from: data)
        XCTAssertFalse(decoded[0].items[0].volumeOffline)
        XCTAssertEqual(decoded[0].items[0].state, .inTrash)
    }

    func testItemBecomesRestorableWhenItsDiskIsBack() throws {
        let disk = inHome("Volumes/USB")
        mounted.insert(disk.path)
        let file = try makeFile("Volumes/USB/.Trashes/501/file")
        let item = trashed(file, original: "Volumes/USB/file", volume: disk)
        mounted.remove(disk.path)
        var list = HistoryFile.reconciled(entries(item))
        XCTAssertTrue(list[0].items[0].volumeOffline)

        mounted.insert(disk.path)
        HistoryFile.apply(HistoryFile.check(list), to: &list)

        XCTAssertEqual(list[0].items[0].state, .inTrash)
        XCTAssertFalse(list[0].items[0].volumeOffline)
        XCTAssertTrue(list[0].items[0].canRestore)
        XCTAssertTrue(TrashOps.restore(list[0].items[0]))
        XCTAssertTrue(exists(inHome("Volumes/USB/file")))
    }

    func testItemEmptiedFromTheTrashOfAConnectedDiskIsDeleted() throws {
        let file = try makeFile(".Trash/file")
        let item = trashed(file)
        try FileManager.default.removeItem(at: file)

        let list = HistoryFile.reconciled(entries(item))

        XCTAssertEqual(list[0].items[0].state, .deleted)
    }

    func testOlderHistoryOnAMissingVolumesPathIsNotMarkedDeleted() throws {
        // Written before mount points were recorded: the disk is worked out from /Volumes/<name>.
        let item = HistoryItem(name: "file", kind: "test", originalPath: "/Volumes/PruneTestNoSuchDisk/file",
                               trashPath: "/Volumes/PruneTestNoSuchDisk/.Trashes/501/file", size: 16, state: .deleted)
        var old = item
        old.state = .inTrash
        XCTAssertEqual(old.volumeRoot, "/Volumes/PruneTestNoSuchDisk")

        let list = HistoryFile.reconciled(entries(old))

        XCTAssertEqual(list[0].items[0].state, .inTrash)
        XCTAssertTrue(list[0].items[0].volumeOffline)
    }

    // MARK: 2. The file, not just the path

    func testRestoreRefusesADifferentItemAtTheSameTrashPath() throws {
        let file = try makeFile(".Trash/file", bytes: 16)
        let item = trashed(file)
        XCTAssertNotNil(item.identity)
        // The user empties the Trash, then something else with the same name goes there.
        try FileManager.default.removeItem(at: file)
        let other = try makeFile(".Trash/file", bytes: 64)

        XCTAssertEqual(TrashOps.status(of: item), .replaced)
        XCTAssertFalse(TrashOps.restore(item))
        XCTAssertFalse(TrashOps.deleteForever(item))

        XCTAssertTrue(exists(other))
        XCTAssertEqual(try Data(contentsOf: other).count, 64)
        XCTAssertFalse(exists(inHome("Documents/file")))
        XCTAssertEqual(HistoryFile.reconciled(entries(item))[0].items[0].state, .deleted)
    }

    func testRestoreRefusesAFolderThatReplacedAFile() throws {
        let file = try makeFile(".Trash/thing")
        let item = trashed(file)
        try FileManager.default.removeItem(at: file)
        let folder = try makeFolder(".Trash/thing")

        XCTAssertFalse(TrashOps.restore(item))
        XCTAssertFalse(TrashOps.deleteForever(item))
        XCTAssertTrue(exists(folder))
    }

    func testIdentityIsKeptThroughTheHistoryFile() throws {
        let file = try makeFile(".Trash/file")
        let item = trashed(file)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode([HistoryEntry].self, from: encoder.encode(entries(item)))

        XCTAssertEqual(decoded[0].items[0].identity, item.identity)
        XCTAssertEqual(TrashOps.status(of: decoded[0].items[0]), .present)
        XCTAssertTrue(TrashOps.deleteForever(decoded[0].items[0]))
        XCTAssertFalse(exists(file))
    }

    func testOlderHistoryWithoutIdentityDecodesAndIsTreatedCarefully() throws {
        let file = try makeFile(".Trash/old")
        let json = """
        [{"id":"\(UUID().uuidString)","date":"2026-01-01T10:00:00Z","items":[
          {"id":"\(UUID().uuidString)","name":"old","kind":"test","originalPath":"\(inHome("Documents/old").path)",
           "trashPath":"\(file.path)","size":16,"state":"inTrash"},
          {"id":"\(UUID().uuidString)","name":"new","kind":"test","originalPath":"/x","size":1,"state":"somethingNewer"}
        ]}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let list = try decoder.decode([HistoryEntry].self, from: Data(json.utf8))
        let old = list[0].items[0]

        XCTAssertNil(old.identity)
        XCTAssertEqual(old.state, .inTrash)
        XCTAssertEqual(list[0].items[1].state, .untracked, "an unknown state must not make the history unreadable")
        // Putting back is offered (it never overwrites anything); deleting for good is not, since it can't be checked.
        XCTAssertTrue(old.canRestore)
        XCTAssertFalse(old.canDeleteForever)
        XCTAssertFalse(TrashOps.deleteForever(old))
        XCTAssertTrue(exists(file))
        XCTAssertTrue(TrashOps.restore(old))
        XCTAssertTrue(exists(inHome("Documents/old")))
    }

    func testItemWithoutAKnownTrashLocationIsUntracked() {
        let item = HistoryItem(name: "App.app", kind: "test", originalPath: "/Applications/App.app",
                               trashPath: nil, size: 16, state: .inTrash)
        XCTAssertEqual(item.state, .untracked)
        XCTAssertFalse(item.canRestore)
        XCTAssertFalse(item.canDeleteForever)
        XCTAssertFalse(TrashOps.restore(item))
        XCTAssertFalse(TrashOps.deleteForever(item))
    }

    func testFinderMovedItemIsFoundByIdentityNotByName() throws {
        // Finder renamed ours on a name clash ("file 2"); a different "file" is already in the Trash.
        let original = try makeFile("Documents/file", bytes: 16)
        let identity = try XCTUnwrap(FileIdentity.of(path: original.path))
        try makeFile(".Trash/file", bytes: 64)
        let renamed = inHome(".Trash/file 2")
        try FileManager.default.moveItem(at: original, to: renamed)

        let found = AdminTrash.locateInTrash(identity, name: "file", in: inHome(".Trash"))

        XCTAssertEqual(found?.standardizedFileURL.path, renamed.standardizedFileURL.path)
    }

    func testAdministratorMoveThatCouldNotBeLocatedIsRecordedAsUntracked() {
        let app = item(URL(fileURLWithPath: "/Applications/Moved.app"))
        var result = Trasher.Result(entry: HistoryEntry(date: Date(), items: []))
        result.failures = [Trasher.Failure(name: app.name, reason: "denied", id: app.id, needsAdmin: true)]
        var outcome = AdminTrash.Outcome()
        outcome.unlocated = [app.id]

        result.applyAdmin(outcome, items: [app])

        XCTAssertEqual(result.trashed, [app.id])
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.entry.items.map(\.state), [.untracked])
        XCTAssertTrue(result.entry.restorable.isEmpty)
    }

    // MARK: 3. Updates keyed by id

    func testStatesAreAppliedByIdAfterTheListChanged() throws {
        let a = trashed(try makeFile(".Trash/a"))
        let b = trashed(try makeFile(".Trash/b"))
        var list = entries(a, b)
        let purging = list[0]
        // While a delete runs, another cleaning finishes and its entry goes first.
        let newer = trashed(try makeFile(".Trash/c"))
        list.insert(HistoryEntry(date: Date(), items: [newer]), at: 0)

        HistoryFile.setStates([purging.items[1].id: .deleted], in: &list)

        XCTAssertEqual(list[0].items.map(\.state), [.inTrash], "the newer entry must not change")
        XCTAssertEqual(list[1].items.map(\.state), [.inTrash, .deleted])
    }

    func testACheckNeverUndoesARestoreThatHappenedMeanwhile() throws {
        let file = try makeFile(".Trash/file")
        var list = entries(trashed(file))
        let checks = HistoryFile.check(list) // taken before the restore
        XCTAssertTrue(TrashOps.restore(list[0].items[0]))
        HistoryFile.setStates([list[0].items[0].id: .restored], in: &list)

        let changed = HistoryFile.apply(checks, to: &list)

        XCTAssertFalse(changed)
        XCTAssertEqual(list[0].items[0].state, .restored)
    }

    func testACheckThatFindsAnItemGoneOnlyChangesThatItem() throws {
        let keep = try makeFile(".Trash/keep")
        let gone = try makeFile(".Trash/gone")
        var list = entries(trashed(keep), trashed(gone))
        try FileManager.default.removeItem(at: gone)

        let changed = HistoryFile.apply(HistoryFile.check(list), to: &list)

        XCTAssertTrue(changed)
        XCTAssertEqual(list[0].items.map(\.state), [.inTrash, .deleted])
    }

    func testTrimKeepsNewestAndAnythingStillInTrash() {
        func entry(_ i: Int, _ state: HistoryItem.State) -> HistoryEntry {
            HistoryEntry(date: Date(timeIntervalSince1970: Double(1000 - i)),
                         items: [HistoryItem(name: "\(i)", kind: "test", originalPath: "/\(i)",
                                             trashPath: nil, size: 1, state: state)])
        }
        var all = (0..<5).map { entry($0, .pruned) }
        all.append(entry(5, .inTrash))
        all.append(entry(6, .deleted))
        let kept = HistoryFile.trimmed(all, limit: 3)
        XCTAssertEqual(kept.map { $0.items[0].name }, ["0", "1", "2", "5"])
    }
}
