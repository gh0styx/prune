import XCTest
@testable import Prune

/// App-side state rules: scan against cleaning, duplicate selection, quick tools and translations.
@MainActor
final class AppLogicTests: SandboxedTestCase {
    private func item(_ name: String, category: CategoryID = .logs) -> CleanItem {
        CleanItem(url: inHome("Library/Logs/" + name), category: category, name: name, kind: "test",
                  location: "~/Library/Logs", size: 1, lastActivity: nil, isStale: false)
    }

    // MARK: Scan and clean

    func testNoScanStartsWhileFilesAreBeingMoved() {
        let store = Store()
        store.isCleaning = true
        store.scan()
        XCTAssertFalse(store.isScanning)
        XCTAssertNil(store.gatedAction)
    }

    func testNewResultsForgetWhyAnItemWasNotRemoved() throws {
        try makeFile("Library/Logs/app/a.log")
        let store = Store()
        let old = item("app")
        store.apply([.logs], [old])
        store.failedReasons[old.id] = "busy"
        store.apply([.logs], [old])
        XCTAssertNil(store.failedReasons[old.id])
    }

    @MainActor
    func testAnUnpluggedDiskLeavesTheMap() async {
        let store = Store()
        let url = URL(fileURLWithPath: "/Volumes/prune-test-gone-\(UUID().uuidString)")
        store.mapVolume = Volume(url: url, name: "Gone", total: 1, free: 0, isBoot: false, isInternal: false,
                                 isRemovable: true)
        store.items[.largeFiles] = [item("big", category: .largeFiles)]
        let listed = await store.refreshVolumesNow(timeout: 30)
        XCTAssertTrue(listed)
        XCTAssertNil(store.mapVolume)
        XCTAssertNil(store.items[.largeFiles])
    }

    // MARK: Duplicates

    func testOneCopyStaysUntickedWhenTheKeptOneIsGone() {
        let older = DuplicateFile(url: inHome("a"), modified: Date(timeIntervalSince1970: 1), size: 1)
        let newer = DuplicateFile(url: inHome("b"), modified: Date(timeIntervalSince1970: 2), size: 1)
        let group = DuplicateGroup(files: [older, newer], identical: true)
        XCTAssertEqual(DuplicatesView.keepingOne([older.url, newer.url], in: [group]), [older.url])
        XCTAssertEqual(DuplicatesView.keepingOne([newer.url], in: [group]), [newer.url])
    }

    // MARK: Quick tools

    func testKeepAwakeEndsWhenItsTimePassedDuringSleep() {
        let awake = KeepAwake.shared
        defer { awake.stop() }
        awake.start(minutes: 15)
        awake.expireIfDue(now: Date().addingTimeInterval(60))
        XCTAssertTrue(awake.isOn)
        awake.expireIfDue(now: Date().addingTimeInterval(3600))
        XCTAssertFalse(awake.isOn)
    }

    func testOnlyDisksStillMountedAreReportedBusy() {
        let mounted = [URL(fileURLWithPath: "/Volumes/Photos")]
        XCTAssertEqual(EjectTool.stillBusy(["Photos", "Backup"], mounted: mounted), ["Photos"])
    }

    // MARK: Translations

    private func strings(_ language: String) throws -> [String: String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "Resources/\(language).lproj/Localizable.strings"))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
    }

    /// The format specifiers of a string in argument order ("%2$@ … %1$lld" reads as lld, @).
    private func specifiers(_ text: String) -> [String] {
        let plain = text.replacingOccurrences(of: "%%", with: "")
        let found = plain.matches(of: #/%(?:(\d+)\$)?(lld|ld|d|@|\.\d+f|f)/#)
        return found.enumerated()
            .sorted { (Int($0.element.1 ?? "") ?? $0.offset) < (Int($1.element.1 ?? "") ?? $1.offset) }
            .map { String($0.element.2) }
    }

    func testRussianAndUkrainianHaveTheSameKeysAndFormats() throws {
        let russian = try strings("ru"), ukrainian = try strings("uk")
        XCTAssertEqual(Set(russian.keys).symmetricDifference(ukrainian.keys), [])
        for table in [russian, ukrainian] {
            for (key, value) in table {
                XCTAssertEqual(specifiers(key), specifiers(value), key)
            }
        }
    }
}
