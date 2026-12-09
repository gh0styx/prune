import XCTest
import AppKit
@testable import Prune

/// Adversarial checks of PruneCore: path rules, the never-clean list, rule dates, sizes, commands and the
/// places other scanners assume. Every test works in the temporary home folder or a temporary directory.
final class CoreAdversarialTests: SandboxedTestCase {
    private let fm = FileManager.default

    // MARK: Path rules: spelling of a path

    /// APFS is case-insensitive: "~/library/Keychains" is ~/Library/Keychains and must get its rules.
    func testCaseVariantOfLibraryIsNotAWayAround() throws {
        try makeFile("Library/Keychains/login.keychain-db")
        try makeFile("Library/Mail/V10/INBOX")
        try makeFolder("Library/Caches/com.example.app")
        let h = home.path
        assertRefused([
            "\(h)/library/Keychains/login.keychain-db",
            "\(h)/LIBRARY/Mail/V10/INBOX",
            "\(h)/Library/keychains/login.keychain-db",
            // Not on disk: the spelling alone must not open anything up.
            "\(h)/library/Preferences/com.example.plist",
            "\(h)/LiBrArY/Mobile Documents/com~apple~CloudDocs/file",
        ])
        assertAllowed(["\(h)/library/Caches/com.example.app"])
    }

    func testTrailingSlashAndDotSegmentsDoNotChangeTheAnswer() throws {
        try makeFolder("Library/Caches/app")
        let h = home.path
        assertAllowed(["\(h)/Library/Caches/app/", "\(h)/Library/Caches/./app", "\(h)//Library//Caches//app"])
        assertRefused(["\(h)/Library/Caches/", "\(h)/Library/Caches/app/../", "\(h)/Library/./Keychains/x/",
                       "\(h)/Library/Caches/app/../../Mail/V10"])
    }

    /// A link sitting in a protected folder is moved itself (not its target), so its own folder decides.
    func testLinkInAProtectedFolderIsRefusedWhateverItPointsTo() throws {
        let target = try makeFolder("Library/Caches/com.example.app")
        let link = try makeLink("Library/Preferences/com.example.app.plist", to: target)
        let mobile = try makeLink("Library/Mobile Documents/com~apple~CloudDocs/cache", to: target)
        assertRefused([link.path, mobile.path])
    }

    func testLinkPointingOutOfHomeIsRefused() throws {
        let link = try makeLink("Documents/etc-link", to: URL(fileURLWithPath: "/private/etc"))
        let sys = try makeLink("Projects/sys", to: URL(fileURLWithPath: "/System/Library"))
        assertRefused([link.path, sys.path, link.path + "/hosts", sys.path + "/CoreServices"])
    }

    func testFirmlinkedSpellingsOfSystemFoldersAreRefused() {
        assertRefused([
            "/System/Volumes/Data/Users", "/System/Volumes/Data/private/etc/hosts",
            "/System/Volumes/Data/Applications/Safari.app/Contents", "/Volumes", "/Volumes/",
            "/Volumes/Ext", "/Volumes/Ext/.Spotlight-V100", "/Volumes/Ext/.fseventsd/x",
            "/Volumes/Ext/.Trashes",
        ])
    }

    func testUnicodeSpellingsOfOneNameAreTheSameFolder() throws {
        let nfc = "Caf\u{E9}", nfd = "Cafe\u{301}"
        try makeFolder("Documents/\(nfc)/node_modules")
        IgnoreList.add(inHome("Documents/\(nfc)"))
        IgnoreList.reload()
        let item = inHome("Documents/\(nfd)/node_modules")
        XCTAssertTrue(IgnoreList.contains(item))
        XCTAssertTrue(IgnoreList.protects(item))
        XCTAssertFalse(Trasher.isSafe(item))
    }

    // MARK: Check-first items

    /// Check-first items are whole app folders (one level down) or the fixed places. The shared parent folders
    /// themselves, and anything deeper inside an app's folder, are not.
    func testCheckFirstNeverTakesASharedLibraryFolderOrAnAppleOne() throws {
        let h = home.path
        assertRefused([
            "\(h)/Library/Application Support", "\(h)/Library/Containers", "\(h)/Library/Group Containers",
            "\(h)/Library/Preferences", "\(h)/Library/Caches", "\(h)/Library/Logs",
            "\(h)/Library/Containers/com.apple.mail", "\(h)/Library/Group Containers/group.com.apple.notes",
            "\(h)/Library/Application Support/AddressBook", "\(h)/Library/Application Support/MobileSync",
            "\(h)/Library/Application Support/com.apple.TCC",
            "\(h)/Library/Application Support/Example/deeper",
            "\(h)/Library/Containers/com.example.app/Data/Documents",
            "\(h)/Library/Keychains", "\(h)/Documents",
        ], checkFirst: true)
        assertAllowed([
            "\(h)/Library/Application Support/Example", "\(h)/Library/Containers/com.example.app",
            "\(h)/Library/Group Containers/ABCDE12345.com.example.shared",
            "\(h)/Library/Preferences/com.example.app.plist",
            "\(h)/.vscode/extensions", "\(h)/.vscode/extensions/ms-python.python-2024",
            "\(h)/Library/Application Support/Cursor/snapshots",
        ], checkFirst: true)
    }

    func testLargeAppSupportFoldersLeaveApplesOwnDataAlone() {
        for name in ["AddressBook", "CallHistoryDB", "CloudDocs", "FileProvider", "Knowledge", "MobileSync",
                     "com.apple.sharedfilelist", "com.apple.TCC", "iCloud"] {
            XCTAssertTrue(SystemData.isAppleOwned(supportFolder: name), name)
        }
        for name in ["Google", "Slack", "Code", "Example"] {
            XCTAssertFalse(SystemData.isAppleOwned(supportFolder: name), name)
        }
    }

    // MARK: Leftovers of removed apps

    /// Group containers carry a team ID in front ("2BUA8C4S2C.com.1password"): that is still the installed app.
    func testTeamPrefixedGroupContainerOfAnInstalledAppIsNotALeftover() {
        let installed: Set<String> = ["com.1password.1password", "com.microsoft.word", "ru.keepcoder.telegram"]
        XCTAssertTrue(SystemData.isInstalled(leftover: "2BUA8C4S2C.com.1password", installed: installed))
        XCTAssertTrue(SystemData.isInstalled(leftover: "group.com.1password", installed: installed))
        XCTAssertTrue(SystemData.isInstalled(leftover: "6N38VWS5BX.ru.keepcoder.Telegram", installed: installed))
        // A team ID with only a product name after it can't be told apart: never offered.
        XCTAssertTrue(SystemData.isInstalled(leftover: "UBF8T346G9.Office", installed: installed))
        XCTAssertTrue(SystemData.isInstalled(leftover: "UBF8T346G9.ms", installed: installed))
        // Gone for real.
        XCTAssertFalse(SystemData.isInstalled(leftover: "com.removed.app", installed: installed))
        XCTAssertFalse(SystemData.isInstalled(leftover: "ABCDE12345.com.removed.app", installed: installed))
        XCTAssertFalse(SystemData.isInstalled(leftover: "com.removed.app.plist", installed: installed))
    }

    /// Apps in vendor folders (/Applications/Adobe Photoshop 2025/…, /Applications/Setapp/…) count as installed.
    func testAppsInsideVendorFoldersCountAsInstalled() throws {
        let apps = try makeFolder("Apps")
        for (folder, id) in [("Vendor Suite/Tool.app", "com.vendor.tool"), ("Plain.app", "com.plain.app")] {
            let contents = apps.appending(path: folder + "/Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: contents.appending(path: "Info.plist"))
        }
        let ids = SystemData.installedBundleIDs(in: [apps.path])
        XCTAssertTrue(ids.contains("com.vendor.tool"), "\(ids)")
        XCTAssertTrue(ids.contains("com.plain.app"), "\(ids)")
    }

    // MARK: Never Clean list

    func testNeverCleanEntryDoesNotCoverASiblingWithALongerName() throws {
        let entries = [inHome("Projects/foo").path]
        XCTAssertFalse(IgnoreList.matches(inHome("Projects/foobar/node_modules"), entries: entries))
        XCTAssertFalse(IgnoreList.protects(inHome("Projects/foobar/node_modules"), entries: entries))
        XCTAssertFalse(IgnoreList.protects(inHome("Projects/fo"), entries: entries))
        XCTAssertTrue(IgnoreList.protects(inHome("Projects"), entries: entries))
        XCTAssertTrue(IgnoreList.matches(inHome("Projects/foo/node_modules"), entries: entries))
    }

    /// An entry typed with another case ("~/work" for ~/Work) still protects the folder on a case-insensitive disk.
    func testNeverCleanEntryWithAnotherCaseStillProtects() throws {
        try makeFolder("Work/app/node_modules")
        let entries = [inHome("work").path]
        let item = inHome("Work/app/node_modules")
        XCTAssertTrue(IgnoreList.matches(item, entries: entries))
        XCTAssertTrue(IgnoreList.protects(item, entries: entries))
    }

    /// Hand-edited or older lists may hold "/path/" or "/path/./x": the folder itself is still excluded.
    func testNeverCleanEntriesAreReadInTheirStandardForm() throws {
        let folder = try makeFolder("Work/app")
        let file = IgnoreList.fileURL
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([folder.path + "/", inHome("Projects/./x").path]).write(to: file)
        IgnoreList.reload()
        XCTAssertTrue(IgnoreList.contains(folder))
        XCTAssertTrue(IgnoreList.contains(inHome("Projects/x")))
        XCTAssertFalse(Trasher.isSafe(folder))
    }

    func testDockerEntryDoesNotMatchFiles() {
        let entries = ["docker://images", "snapshot://2026-01-01-000000"]
        XCTAssertFalse(IgnoreList.matches(inHome("Projects/docker:/images"), entries: entries))
        XCTAssertFalse(IgnoreList.protects(inHome("Projects/app"), entries: entries))
        XCTAssertTrue(IgnoreList.matches(URL(string: "docker://images")!, entries: entries))
    }

    // MARK: Cleanup rules

    func testMonthlyRuleFromTheLastDayOfAMonthIsDueAMonthLater() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Kyiv"))
        var rule = CleanupRule()
        rule.schedule = .monthly
        rule.lastCheck = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 23)))
        let next = rule.nextCheck(calendar: calendar)
        XCTAssertEqual(calendar.dateComponents([.month, .day], from: next), DateComponents(month: 2, day: 28))
        XCTAssertFalse(rule.isDue(at: next.addingTimeInterval(-1), calendar: calendar))
        XCTAssertTrue(rule.isDue(at: next, calendar: calendar))
    }

    func testWeeklyRuleAcrossADaylightSavingChangeStaysAWeek() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Kyiv"))
        var rule = CleanupRule()
        rule.schedule = .weekly
        // The clocks go forward on 29 March 2026 in Kyiv.
        rule.lastCheck = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 25, hour: 10)))
        let next = rule.nextCheck(calendar: calendar)
        XCTAssertEqual(calendar.dateComponents([.day, .hour], from: next), DateComponents(day: 1, hour: 10))
    }

    /// A check time in the future (the clock was wrong, or the file came from another Mac) must not silence the
    /// rule for months: it is due no later than one period from now.
    func testRuleCheckedInTheFutureIsNotSilencedForever() {
        var rule = CleanupRule()
        rule.schedule = .weekly
        let now = Date()
        rule.lastCheck = now.addingTimeInterval(60 * 60 * 24 * 365 * 5)
        XCTAssertTrue(rule.isDue(at: now))
        rule.lastCheck = now.addingTimeInterval(60 * 60)
        XCTAssertFalse(rule.isDue(at: now), "a few minutes of clock drift changes nothing")
    }

    func testRuleWithoutDatesOrSwitchDecodesSafely() throws {
        let json = #"[{"id":"7F1C2E30-6B1B-4C2B-9B7B-6A9D1E0C1A11","name":"Old","categories":["logs","bogus"],"schedule":"yearly"}]"#
        let rules = try CleanupRuleFile.decode(Data(json.utf8))
        XCTAssertEqual(rules.first?.categories, [.logs])
        XCTAssertEqual(rules.first?.schedule, .monthly)
        XCTAssertEqual(rules.first?.minimumBytes, 0)
    }

    func testRuleNeverAcceptsItemsWithoutADate() {
        let downloads = CleanItem(url: inHome("Downloads/setup.dmg"), category: .downloads, name: "setup.dmg",
                                  kind: "dmg", location: "~/Downloads", size: 10, lastActivity: nil, isStale: false)
        let project = CleanItem(url: inHome("Projects/a/node_modules"), category: .nodeModules, name: "a",
                                kind: "node_modules", location: "~/Projects", size: 10, lastActivity: nil, isStale: false)
        XCTAssertFalse(CleanupRule.accepts(downloads))
        XCTAssertFalse(CleanupRule.accepts(project))
    }

    // MARK: Sizes

    func testHardLinkInsideAndOutsideTheFolder() throws {
        let folder = try makeFolder("Projects/a/node_modules")
        let inside = try makeFile("Projects/a/node_modules/one.bin", bytes: 200_000)
        try fm.linkItem(at: inside, to: folder.appending(path: "two.bin"))
        let shared = try makeFile("Projects/a/node_modules/shared.bin", bytes: 300_000)
        try fm.linkItem(at: shared, to: inHome("store-shared.bin"))
        let m = Sizer.measure(folder)
        XCTAssertGreaterThanOrEqual(m.unique, 200_000)
        XCTAssertLessThan(m.unique, 300_000, "the link kept outside must not count as freed")
        XCTAssertGreaterThanOrEqual(m.shared, 300_000)
    }

    func testCloneCountsAsSharedAndSparseFileAsWhatItHolds() throws {
        let original = try makeFile("store/big.bin", bytes: 2_000_000)
        let folder = try makeFolder("Projects/b/node_modules")
        let clone = folder.appending(path: "big.bin")
        guard clonefile(original.path, clone.path, 0) == 0 else { throw XCTSkip("volume can't clone") }
        let m = Sizer.measure(folder)
        XCTAssertLessThan(m.unique, 100_000)
        XCTAssertGreaterThan(m.shared, 1_900_000)

        let sparse = inHome("Projects/b/sparse.bin")
        XCTAssertTrue(fm.createFile(atPath: sparse.path, contents: nil))
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 1 << 30)
        try handle.close()
        XCTAssertLessThan(Sizer.size(of: sparse), 1 << 20)
    }

    func testSizeOfALinkIsNotItsTarget() throws {
        let target = try makeFile("Big/huge.bin", bytes: 3_000_000)
        let link = try makeLink("Projects/c/huge.bin", to: target)
        let folderLink = try makeLink("Projects/c/folder", to: target.deletingLastPathComponent())
        XCTAssertLessThan(Sizer.size(of: link), 100_000)
        XCTAssertLessThan(Sizer.size(of: folderLink), 100_000)
    }

    // MARK: Commands

    func testLargeOutputOnBothPipesDoesNotStall() {
        let script = "head -c 3000000 /dev/zero | tr '\\0' a; head -c 3000000 /dev/zero | tr '\\0' b >&2; echo done"
        let start = Date()
        let run = Shell.execute("/bin/sh", ["-c", script], timeout: 20)
        XCTAssertFalse(run.timedOut)
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(run.out.count, 3_000_005)
        XCTAssertEqual(run.err.count, 3_000_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        // stderr is filled while nobody reads stdout through `capture`.
        XCTAssertEqual(Shell.capture("/bin/sh", ["-c", script], timeout: 20).status, 0)
    }

    func testCommandThatIgnoresTermIsKilled() {
        let start = Date()
        let out = Shell.run("/bin/sh", ["-c", "trap '' TERM; sleep 60"], timeout: 1)
        XCTAssertNil(out)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testChildLeftHoldingThePipeDoesNotHoldUpTheCaller() {
        let start = Date()
        let out = Shell.run("/bin/sh", ["-c", "sleep 60 & echo hi"], timeout: 30)
        XCTAssertEqual(out?.trimmingCharacters(in: .whitespacesAndNewlines), "hi")
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testArgumentsWithSpacesAndQuotesArriveWhole() {
        let tricky = "a b \"c\" 'd' $(echo x) ; e"
        XCTAssertEqual(Shell.run("/bin/echo", [tricky])?.trimmingCharacters(in: .newlines), tricky)
        XCTAssertNil(Shell.run("/nonexistent/tool", []))
        XCTAssertEqual(Shell.capture("/nonexistent/tool", []).status, -1)
    }

    func testFinderScriptKeepsPathsOutOfTheScriptText() {
        let path = "/tmp/x\" to delete POSIX file \"/etc"
        let args = FinderScript.osascriptArguments(.delete(URL(fileURLWithPath: path)))
        XCTAssertEqual(args.last, path)
        XCTAssertFalse(args.dropLast().contains { $0.contains(path) })
        XCTAssertTrue(FinderScript.result(status: 1, timedOut: false, error: "0:52: execution error: User canceled. (-128)").cancelled)
        let denied = FinderScript.result(status: 1, timedOut: false,
                                         error: "0:80: execution error: Finder got an error: Operation not permitted. (-10000)")
        XCTAssertEqual(denied.message, "Operation not permitted.")
        XCTAssertFalse(FinderScript.result(status: 0, timedOut: true, error: "").ok)
    }

    /// Runs the real Finder script on a temp file (a move, which needs no password). It caught a
    /// script that failed on every call with -1728 because POSIX file was built inside the Finder block.
    func testFinderScriptReallyMovesAFile() throws {
        try XCTSkipUnless(!NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").isEmpty,
                          "Finder is not running")
        let dir = FileManager.default.temporaryDirectory.appending(path: "prune-finder-\(UUID().uuidString)")
        let dest = dir.appending(path: "dest")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "a \"quoted\" & name.txt")
        try Data("x".utf8).write(to: file)
        let result = FinderScript.run(.move(file, toFolder: dest))
        try XCTSkipIf(result.message.contains("-1743") || result.message.localizedCaseInsensitiveContains("not authorized"),
                      "No Automation permission for Finder in this environment")
        XCTAssertTrue(result.ok, result.message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appending(path: file.lastPathComponent).path))
    }

    // MARK: Messengers and Trash paths

    func testMessengerCachePathsAreExact() {
        XCTAssertTrue(Messengers.isCachePath("Library/Caches/com.hnc.Discord/"))
        XCTAssertFalse(Messengers.isCachePath("Library/Caches/com.hnc.Discord/../../Application Support/discord"))
        XCTAssertFalse(Messengers.isCachePath("Library/Application Support/discord/Local Storage"))
        XCTAssertFalse(Messengers.isCachePath("Library/Application Support/discord"))
        XCTAssertFalse(Messengers.isCachePath("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/appstore/account-1/postbox/media/x"))
    }

    /// "Delete for good" only reaches into a real Trash folder: ~/.Trash or <disk>/.Trashes/<uid>.
    func testDeleteForeverOnlyTouchesTrashFolders() throws {
        let decoy = try makeFile("Documents/.Trashes/501/keep.txt")
        let identity = try XCTUnwrap(FileIdentity.of(path: decoy.path))
        let item = HistoryItem(name: "keep.txt", kind: "test", originalPath: inHome("Documents/keep.txt").path,
                               trashPath: decoy.path, size: 16, state: .inTrash, identity: identity, volumePath: "/")
        XCTAssertFalse(TrashOps.deleteForever(item))
        XCTAssertTrue(exists(decoy))
        XCTAssertTrue(TrashOps.isTrashLocation(inHome(".Trash/a").path))
        let saved = TrashOps.isMounted
        TrashOps.isMounted = { $0 == "/Volumes/Ext" }
        defer { TrashOps.isMounted = saved }
        XCTAssertTrue(TrashOps.isTrashLocation("/Volumes/Ext/.Trashes/501/a"))
        XCTAssertFalse(TrashOps.isTrashLocation("/Volumes/Ext/.Trashes/501"))
        XCTAssertFalse(TrashOps.isTrashLocation("/Volumes/Ext/Projects/.Trashes/501/a"))
        XCTAssertFalse(TrashOps.isTrashLocation("/Volumes/Other/.Trashes/501/a"))
        XCTAssertFalse(TrashOps.isTrashLocation(inHome(".Trash").path))
        XCTAssertFalse(TrashOps.isTrashLocation(inHome(".Trash/../Documents/a").path))
    }

    // MARK: Project activity

    /// A project outside the home folder on a path shorter than the home folder's still has its git history read.
    func testGitActivityIsReadForProjectsOutsideHome() throws {
        let longHome = URL(fileURLWithPath: "/Users/" + String(repeating: "x", count: 240))
        let repo = try makeFolder("r")
        guard Shell.run("/usr/bin/git", ["-C", repo.path, "init", "-q"]) != nil,
              Shell.run("/usr/bin/git", ["-C", repo.path, "-c", "user.email=t@t", "-c", "user.name=t",
                                         "commit", "-q", "--allow-empty", "-m", "x"]) != nil else {
            throw XCTSkip("git is not available")
        }
        let project = try makeFolder("r/app")
        XCTAssertTrue(GitActivity(home: longHome).lastActivity(for: project).fromGit)
    }

    // MARK: Duplicates

    func testDuplicateScanOfTheHomeFolderSkipsLibrary() throws {
        try makeFile("Library/Application Support/App/a.bin", bytes: 1_100_000)
        try makeFile("Library/Application Support/App/b.bin", bytes: 1_100_000)
        try makeFile("Documents/c.bin", bytes: 1_200_000)
        try makeFile("Documents/d.bin", bytes: 1_200_000)
        let groups = DuplicateFinder.identical(progress: DupProgress(), in: [home])
        let paths = groups.flatMap(\.files).map(\.url.path)
        XCTAssertFalse(paths.contains { $0.contains("/Library/") }, "\(paths)")
        XCTAssertEqual(groups.count, 1)
    }

    /// Files that only exist in iCloud (dataless) are never read: reading one downloads it.
    func testDuplicateScanSkipsFilesThatAreNotDownloaded() throws {
        let a = try makeFile("Documents/a.bin", bytes: 1_100_000)
        try makeFile("Documents/b.bin", bytes: 1_100_000)
        let saved = DuplicateFinder.isDataless
        DuplicateFinder.isDataless = { $0.lastPathComponent == a.lastPathComponent }
        defer { DuplicateFinder.isDataless = saved }
        XCTAssertTrue(DuplicateFinder.identical(progress: DupProgress(), in: [inHome("Documents")]).isEmpty)
    }

    func testDatalessFlagIsRead() throws {
        let file = try makeFile("Documents/local.bin")
        XCTAssertFalse(DuplicateFinder.isDataless(file))
        XCTAssertFalse(DuplicateFinder.isDataless(inHome("missing")))
    }
}
