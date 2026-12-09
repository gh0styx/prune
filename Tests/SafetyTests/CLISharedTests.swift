import XCTest
@testable import Prune

/// Logic the `prune` CLI shares with the app: history restore and the version constant.
final class CLISharedTests: SandboxedTestCase {
    func testVersionConstantMatchesInfoPlist() throws {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources/Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, AppVersion.current)
    }

    func testLookupByPrefixAllAndAmbiguity() {
        let a = HistoryEntry(id: UUID(uuidString: "AAAA1111-0000-0000-0000-000000000000")!, date: Date(), items: [])
        let b = HistoryEntry(id: UUID(uuidString: "AAAA2222-0000-0000-0000-000000000000")!, date: Date(), items: [])
        let all = [a, b]
        guard case .found(let one) = HistoryRestorer.lookup("aaaa1", in: all) else { return XCTFail("prefix") }
        XCTAssertEqual(one.map(\.id), [a.id])
        guard case .ambiguous = HistoryRestorer.lookup("aaaa", in: all) else { return XCTFail("ambiguous") }
        guard case .found(let every) = HistoryRestorer.lookup("ALL", in: all) else { return XCTFail("all") }
        XCTAssertEqual(every.count, 2)
        guard case .none = HistoryRestorer.lookup("zz", in: all) else { return XCTFail("none") }
        guard case .none = HistoryRestorer.lookup("", in: all) else { return XCTFail("empty") }
    }

    func testRestoreMovesBackAndRecordsStateSkippingUntracked() throws {
        let trash = try makeFile(".Trash/note.txt")
        let original = inHome("Documents/note.txt")
        let tracked = HistoryItem(name: "note.txt", kind: "test", originalPath: original.path,
                                  trashPath: trash.path, size: 16, state: .inTrash)
        let finderOnly = HistoryItem(name: "x", kind: "test", originalPath: inHome("Documents/x").path,
                                     trashPath: nil, size: 1, state: .inTrash)
        XCTAssertEqual(finderOnly.state, .untracked)
        XCTAssertNotNil(HistoryRestorer.skipReason(finderOnly))
        let entry = HistoryEntry(date: Date(), items: [tracked, finderOnly])
        XCTAssertNotNil(HistoryFile.save([entry]))

        let outcome = HistoryRestorer.restore(entry.items)
        XCTAssertEqual(outcome.restored.map(\.id), [tracked.id])
        XCTAssertTrue(outcome.failed.isEmpty && outcome.saved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        let saved = try HistoryFile.read()
        XCTAssertEqual(saved.first?.items.first { $0.id == tracked.id }?.state, .restored)
        XCTAssertEqual(saved.first?.items.first { $0.id == finderOnly.id }?.state, .untracked)
    }

    func testRestoreNeverOverwritesAndKeepsItemInTrash() throws {
        let trash = try makeFile(".Trash/note.txt")
        let original = try makeFile("Documents/note.txt")
        let item = HistoryItem(name: "note.txt", kind: "test", originalPath: original.path,
                               trashPath: trash.path, size: 16, state: .inTrash)
        let entry = HistoryEntry(date: Date(), items: [item])
        XCTAssertNotNil(HistoryFile.save([entry]))
        let outcome = HistoryRestorer.restore(entry.items)
        XCTAssertEqual(outcome.failed.map(\.id), [item.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.path))
        XCTAssertEqual(try HistoryFile.read().first?.items.first?.state, .inTrash)
    }
}
