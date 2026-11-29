import XCTest
@testable import Prune

/// Folders the user chose to ignore are skipped by scans and refused by removal.
final class IgnoreListTests: SandboxedTestCase {
    func testListIsStoredInTheHomeFolder() throws {
        XCTAssertEqual(IgnoreList.fileURL.path, inHome("Library/Application Support/Prune/ignored.json").path)
        IgnoreList.add(inHome("Documents/keep"))
        let stored = try JSONDecoder().decode([String].self, from: Data(contentsOf: IgnoreList.fileURL))
        XCTAssertEqual(stored, [inHome("Documents/keep").path])
    }

    func testIgnoredFolderAndItsContentsAreRefused() {
        let keep = inHome("Documents/keep")
        assertAllowed([keep.path, keep.path + "/node_modules"])
        IgnoreList.add(keep)
        assertRefused([keep.path, keep.path + "/", keep.path + "/node_modules", keep.path + "/a/b/c"])
    }

    func testNamesThatOnlyShareAPrefixAreNotIgnored() {
        IgnoreList.add(inHome("Documents/keep"))
        assertAllowed([inHome("Documents/keep-other").path, inHome("Documents/keeper/file").path])
    }

    func testRemovingAnEntryAllowsTheFolderAgain() {
        let keep = inHome("Documents/keep")
        IgnoreList.add(keep)
        IgnoreList.remove(keep.path + "/")
        XCTAssertEqual(IgnoreList.paths, [])
        assertAllowed([keep.path])
    }

    func testPathsAreStandardizedAndStoredOnce() {
        IgnoreList.add(URL(fileURLWithPath: home.path + "/Documents/other/../keep/"))
        IgnoreList.add(inHome("Documents/keep"))
        XCTAssertEqual(IgnoreList.paths, [inHome("Documents/keep").path])
        assertRefused([home.path + "/Documents/x/../keep/file"])
    }

    func testIgnoreListOverridesEveryAllowRule() {
        let app = "/Applications/Kept.app"
        let disk = "/Volumes/PruneSafetyTest-NoSuchDisk/kept"
        let cache = inHome("Library/Caches/com.example.kept").path
        let preferences = inHome("Library/Preferences/com.example.kept.plist").path
        let models = inHome(".ollama/models").path
        assertAllowed([app, disk, cache])
        assertAllowed([preferences], leftover: true)
        assertAllowed([models], checkFirst: true)

        for path in [app, disk, cache, preferences, models] { IgnoreList.add(URL(fileURLWithPath: path)) }

        assertRefused([app, disk, cache])
        assertRefused([preferences], leftover: true)
        assertRefused([models], checkFirst: true)
    }

    /// Removing a parent folder would take the ignored folder with it, so the parent is refused too.
    func testParentOfAnIgnoredFolderIsRefused() {
        IgnoreList.add(inHome("Documents/project/keep"))
        assertRefused([inHome("Documents/project").path])
        assertAllowed([inHome("Documents/other").path])
    }

    /// The same ignored folder reached through a linked parent is still recognised.
    func testIgnoredFolderReachedThroughALinkIsRefused() throws {
        let keep = try makeFolder("Projects/keep")
        try makeLink("Documents/alias", to: inHome("Projects"))
        IgnoreList.add(keep)
        assertRefused([keep.path])
        assertRefused([inHome("Documents/alias/keep").path])
    }

    func testRemovalLeavesIgnoredFilesInPlace() throws {
        let file = try makeFile("Library/Caches/com.example.kept/blob")
        IgnoreList.add(file.deletingLastPathComponent())

        let result = Trasher.trash([item(file)])

        XCTAssertTrue(exists(file))
        XCTAssertTrue(result.trashed.isEmpty)
        XCTAssertEqual(result.failures.map(\.id), [item(file).id])
    }

    func testResultsInsideIgnoredFoldersAreDropped() {
        let ignored = inHome("Library/Caches/com.example.kept")
        IgnoreList.add(ignored)
        let kept = Catalog.keep([
            item(ignored),
            item(ignored.appending(path: "command"), command: ["/usr/bin/true"]),
            item(ignored.appending(path: "report"), reportOnly: true),
            item(ignored.appending(path: "check"), checkFirst: true),
            item(inHome("Library/Caches/com.example.other")),
        ])
        XCTAssertEqual(kept.map(\.url.lastPathComponent), ["com.example.other"])
    }

    func testProjectScanSkipsIgnoredFolders() throws {
        try makeFile("Code/open/node_modules/pkg/index.js", bytes: 4096)
        try makeFile("Code/kept/node_modules/pkg/index.js", bytes: 4096)
        IgnoreList.add(inHome("Code/kept"))

        var scanner = Scanner()
        scanner.projectRootOverride = [inHome("Code")]

        XCTAssertEqual(scanner.scanProjects().map(\.name), ["open"])
    }
}
