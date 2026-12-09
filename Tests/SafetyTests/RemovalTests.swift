import XCTest
@testable import Prune

/// The removal step itself. Nothing here moves a file to the real Trash: every item passed to
/// `Trasher.trash` is either refused, report-only or a harmless command.
/// `AdminTrash.trash` asks Finder to delete files, so only the handling of its outcome is tested.
final class TrasherRemovalTests: SandboxedTestCase {
    func testRefusedItemsStayOnDisk() throws {
        let preferences = try makeFile("Library/Preferences/com.example.app.plist")
        let topLevel = try makeFile("notes.txt")
        let outsideCheckFirst = try makeFile("Documents/work/file")
        let items = [item(preferences), item(topLevel), item(outsideCheckFirst, checkFirst: true)]

        let result = Trasher.trash(items)

        XCTAssertTrue(items.allSatisfy { exists($0.url) })
        XCTAssertTrue(result.trashed.isEmpty)
        XCTAssertTrue(result.entry.items.isEmpty)
        XCTAssertEqual(result.freed, 0)
        XCTAssertEqual(result.failures.compactMap(\.id), items.map(\.id))
        XCTAssertFalse(result.failures.contains { $0.needsAdmin }, "refused items must not be retried through Finder")
    }

    func testReportOnlyItemsStayOnDiskEvenInAllowedFolders() throws {
        let file = try makeFile("Library/Caches/com.example.app/blob")
        assertAllowed([file.path])

        let result = Trasher.trash([item(file, reportOnly: true)])

        XCTAssertTrue(exists(file))
        XCTAssertTrue(result.trashed.isEmpty)
        XCTAssertEqual(result.failures.count, 1)
    }

    func testCommandItemsReportSuccessAndFailure() {
        let ok = item(URL(string: "docker://images")!, command: ["/usr/bin/true"])
        let failing = item(URL(string: "docker://volumes")!, command: ["/usr/bin/false"])

        let result = Trasher.trash([ok, failing])

        XCTAssertEqual(result.trashed, [ok.id])
        XCTAssertEqual(result.freed, ok.size)
        XCTAssertEqual(result.entry.items.map(\.state), [.pruned])
        XCTAssertEqual(result.failures.compactMap(\.id), [failing.id])
    }

    func testStopsAfterCurrentItemAndReportsItsRecord() {
        let first = item(URL(string: "docker://first")!, command: ["/usr/bin/true"])
        let second = item(URL(string: "docker://second")!, command: ["/usr/bin/true"])
        var stop = false
        var records: [HistoryEntry] = []
        let result = Trasher.trash([first, second], shouldStop: { stop }) { entry in
            records.append(entry)
            stop = true
        }
        XCTAssertEqual(result.trashed, [first.id])
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.items.count, 1)
        XCTAssertEqual(result.entry.id, records.first?.id)
    }

    func testOnlyPermissionErrorsAskForAdministratorRights() {
        let cocoa = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))])
        let missing = NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)
        let full = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        XCTAssertTrue([cocoa, posix, wrapped].allSatisfy(Trasher.isPermissionDenied))
        XCTAssertFalse([missing, full].contains(where: Trasher.isPermissionDenied))
    }

    func testAdministratorOutcomeIsFoldedIntoTheResult() {
        let moved = item(URL(fileURLWithPath: "/Applications/Moved.app"))
        let refused = item(URL(fileURLWithPath: "/Applications/Refused.app"))
        var result = Trasher.Result(entry: HistoryEntry(date: Date(), items: []))
        result.failures = [moved, refused].map {
            Trasher.Failure(name: $0.name, reason: "denied", id: $0.id, needsAdmin: true)
        }
        var outcome = AdminTrash.Outcome()
        outcome.moved[moved.id] = inHome(".Trash/Moved.app")
        outcome.failed[refused.id] = "Operation not permitted"

        result.applyAdmin(outcome, items: [moved, refused])

        XCTAssertEqual(result.trashed, [moved.id])
        XCTAssertEqual(result.freed, moved.size)
        XCTAssertEqual(result.entry.items.map(\.originalPath), [moved.url.path])
        XCTAssertEqual(result.failures.compactMap(\.id), [refused.id])
        XCTAssertEqual(result.failures.first?.settingsURL, AppPermissionLinks.appManagement)
    }

    func testCancelledAdministratorPromptLeavesTheItemUnremoved() {
        let app = item(URL(fileURLWithPath: "/Applications/Refused.app"))
        var result = Trasher.Result(entry: HistoryEntry(date: Date(), items: []))
        var outcome = AdminTrash.Outcome()
        outcome.cancelled = true

        result.applyAdmin(outcome, items: [app])

        XCTAssertTrue(result.trashed.isEmpty)
        XCTAssertTrue(result.entry.items.isEmpty)
        XCTAssertEqual(result.failures.compactMap(\.id), [app.id])
    }
}

/// Permanent deletion and undo, which work from the cleaning history.
final class TrashOpsTests: SandboxedTestCase {
    private func history(original: URL, trash: URL?, state: HistoryItem.State = .inTrash) -> HistoryItem {
        HistoryItem(name: original.lastPathComponent, kind: "test", originalPath: original.path,
                    trashPath: trash?.path, size: 16, state: state)
    }

    func testPermanentDeleteRemovesOnlyThatItemFromTheTrash() throws {
        let mine = try makeFile(".Trash/mine")
        let other = try makeFile(".Trash/other")

        XCTAssertTrue(TrashOps.deleteForever(history(original: inHome("Documents/mine"), trash: mine)))

        XCTAssertFalse(exists(mine))
        XCTAssertTrue(exists(other))
    }

    func testPermanentDeleteWorksInAnotherDisksTrash() throws {
        let file = try makeFile("disk/.Trashes/501/file")
        // The folder stands in for a mounted disk: a .Trashes folder only counts at a disk's mount point.
        let saved = TrashOps.isMounted
        let disk = inHome("disk").standardizedFileURL.path
        TrashOps.isMounted = { $0 == disk }
        defer { TrashOps.isMounted = saved }
        XCTAssertTrue(TrashOps.deleteForever(history(original: inHome("disk/file"), trash: file)))
        XCTAssertFalse(exists(file))
    }

    func testPermanentDeleteRefusesPathsOutsideATrashFolder() throws {
        let document = try makeFile("Documents/file")
        let lookalike = try makeFile("Documents/.Trash/file")

        XCTAssertFalse(TrashOps.deleteForever(history(original: document, trash: document)))
        XCTAssertFalse(TrashOps.deleteForever(history(original: lookalike, trash: lookalike)))

        XCTAssertTrue(exists(document))
        XCTAssertTrue(exists(lookalike))
    }

    func testPermanentDeleteIgnoresItemsThatAreNotInTheTrash() throws {
        let file = try makeFile(".Trash/file")
        for state in [HistoryItem.State.restored, .deleted, .pruned] {
            XCTAssertFalse(TrashOps.deleteForever(history(original: inHome("Documents/file"), trash: file, state: state)))
        }
        XCTAssertTrue(exists(file))
    }

    func testUndoMovesTheItemBack() throws {
        let trashed = try makeFile(".Trash/file")
        let original = inHome("Documents/folder/file")

        XCTAssertTrue(TrashOps.restore(history(original: original, trash: trashed)))

        XCTAssertTrue(exists(original))
        XCTAssertFalse(exists(trashed))
    }

    func testUndoNeverOverwritesWhatIsAtTheOriginalPath() throws {
        let trashed = try makeFile(".Trash/file", bytes: 16)
        let original = try makeFile("Documents/file", bytes: 32)

        XCTAssertFalse(TrashOps.restore(history(original: original, trash: trashed)))

        XCTAssertTrue(exists(trashed))
        XCTAssertEqual(try Data(contentsOf: original).count, 32)
    }
}
