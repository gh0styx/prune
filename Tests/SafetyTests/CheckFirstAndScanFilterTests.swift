import XCTest
@testable import Prune

/// Check-first items (data the user ticks by hand) have their own, separate list of allowed folders.
final class CheckFirstTests: SandboxedTestCase {
    private let appFolders = [
        "Library/Application Support", "Library/Containers", "Library/Group Containers", "Library/Caches",
        "Library/Preferences", "Library/Saved Application State", "Library/HTTPStorages", "Library/WebKit",
        "Library/Logs",
    ]

    func testCheckFirstFoldersAreExactlyThese() {
        let fixed = [
            ".cursor", ".claude", ".vscode/extensions", ".local", ".ollama/models", ".cache/codex-runtimes",
            "Library/Developer/Xcode/Archives", "Library/Application Support/Cursor/snapshots",
            "Library/Application Support/Claude/scratch-workspaces",
        ]
        XCTAssertEqual(SystemData.checkFirstPlaces.map(\.path), fixed)
        XCTAssertEqual(SystemData.checkFirstRoots, (fixed + appFolders).map { inHome($0).path })
    }

    func testItemsInsideCheckFirstFoldersAreAllowed() {
        let places = SystemData.checkFirstPlaces.map(\.path)
        assertAllowed(places.map { inHome($0).path }, checkFirst: true)
        assertAllowed((places + appFolders).map { inHome("\($0)/com.example.app").path }, checkFirst: true)
    }

    func testEverythingElseIsRefused() {
        assertRefused([
            home.path, inHome("Documents/file").path, inHome("Projects/app").path, inHome(".ssh/id_ed25519").path,
            inHome(".vscode").path, inHome(".ollama").path, inHome(".cache").path,
            inHome(".cursor-backup/file").path, inHome("Library").path, inHome("Library/Keychains/login").path,
            inHome("Library/Mail/V10").path, inHome("Library/Messages/chat.db").path,
            inHome("Library/Mobile Documents/file").path, inHome("Library/Developer/Xcode/DerivedData").path,
            "/Applications/Some.app", "/Volumes/PruneSafetyTest-NoSuchDisk/file", "/System/Library",
            "/Library/Application Support/vendor",
        ], checkFirst: true)
    }

    /// The shared app-data folders themselves never pass, only one app's entry directly inside them.
    /// (They used to pass: a check-first item for ~/Library/Application Support would have taken every app's data.)
    func testTheListedFoldersThemselvesAreRefused() {
        assertRefused(appFolders.map { inHome($0).path }, checkFirst: true)
        assertRefused(appFolders.map { inHome("\($0)/com.example.app/deeper").path }, checkFirst: true)
    }

    func testLinksAreFollowedBeforeTheCheck() throws {
        try makeFolder("Documents/work")
        let link = try makeLink("Library/Application Support/Example", to: inHome("Documents/work"))
        let system = try makeLink(".local/system", to: URL(fileURLWithPath: "/System"))
        assertRefused([link.path, system.path, system.path + "/Library"], checkFirst: true)
    }
}

/// What the scan results keep, which is also what the app and the CLI offer to remove.
final class ScanFilterTests: SandboxedTestCase {
    func testRefusedItemsAreDroppedFromResults() {
        let kept = Catalog.keep([
            item(inHome("Library/Caches/com.example.app")),
            item(inHome("Library/Keychains/login.keychain-db")),
            item(inHome("Documents")),
            item(URL(fileURLWithPath: "/System/Library")),
        ])
        XCTAssertEqual(kept.map(\.url.path), [inHome("Library/Caches/com.example.app").path])
    }

    /// Command, report-only and check-first items are listed without the path check; removal checks them again.
    func testItemsWithTheirOwnRemovalRulesStayListed() {
        let items = [
            item(URL(string: "docker://images")!, command: ["/usr/bin/true"]),
            item(URL(fileURLWithPath: "/private/var/log"), reportOnly: true),
            item(inHome(".ollama/models"), checkFirst: true),
        ]
        XCTAssertEqual(Catalog.keep(items).count, items.count)
    }

    /// Current behaviour: caches inside an app's sandbox container and downloadable VM images are not on the
    /// allow list, so these rows are filtered out of the results even though `SystemData` scans for them.
    func testContainerCachesAndVMImagesAreRefused() {
        let container = inHome("Library/Containers/com.example.app/Data/Library/Caches")
        let images = inHome("Library/Application Support/Claude/vm_bundles")
        assertRefused([container.path, images.path])
        XCTAssertEqual(Catalog.keep([item(container, category: .systemData), item(images, category: .systemData)]), [])
    }

    func testAppCacheScanLeavesOutAppleCachesPackageCachesAndSmallFolders() throws {
        let big = 6_000_000
        try makeFile("Library/Caches/com.example.big/blob", bytes: big)
        try makeFile("Library/Caches/com.apple.Safari/blob", bytes: big)
        try makeFile("Library/Caches/com.apple.dt.Xcode/blob", bytes: big)
        try makeFile("Library/Caches/Homebrew/blob", bytes: big)
        try makeFile("Library/Caches/com.example.small/blob", bytes: 1000)

        XCTAssertEqual(Scanner().scanAppCaches().map(\.url.lastPathComponent), ["com.example.big"])
    }

    /// Apple caches are kept out by the app cache scan. The path rules themselves treat them like any cache.
    func testPathRulesDoNotSingleOutAppleCaches() {
        assertAllowed([inHome("Library/Caches/com.apple.Safari").path])
    }

    func testXcodeArchivesAreNeverSelectedByDefault() {
        XCTAssertFalse(CategoryID.xcode.selectedByDefault(item(inHome("Library/Developer/Xcode/Archives"))))
        for category in [CategoryID.appCaches, .messengerCaches, .largeFiles, .downloads, .iosBackups, .apps,
                         .duplicates, .security, .systemData] {
            XCTAssertFalse(category.selectedByDefault(item(inHome("x/y"))), category.rawValue)
        }
    }
}
