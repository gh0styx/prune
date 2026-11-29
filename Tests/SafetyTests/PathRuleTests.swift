import XCTest
@testable import Prune

/// `Trasher.isSafe`: what may go to the Trash and what is refused.
final class PathRuleTests: SandboxedTestCase {
    /// The nineteen cases `Prune --selftest` prints as "Path rules". Keep the two lists in step.
    func testSelfTestPathRules() {
        let h = home.path
        let cases: [(String, Bool)] = [
            ("\(h)/Library/Mobile Documents/com~apple~CloudDocs", false),
            ("\(h)/Library/Mail/V10", false),
            ("\(h)/Library/Containers/com.apple.Notes", false),
            ("\(h)/Library/Preferences/com.apple.finder.plist", false),
            ("\(h)/Library/Caches", false),
            ("\(h)/Library/Caches/com.google.Chrome", true),
            ("\(h)/Library/Developer/Xcode/DerivedData/App-abc", true),
            ("\(h)/Library/pnpm/store", true),
            ("\(h)/Documents", false),
            ("\(h)/Documents/dev/app/node_modules", true),
            ("\(h)/.npm/_cacache", true),
            ("/Applications/Some.app", true),
            ("/Applications/Utilities/Terminal.app", false),
            ("/System/Library", false),
            ("\(h)/Library/Application Support/MobileSync/Backup/00008-ABC", true),
            ("\(h)/Library/Application Support/Slack", false),
            ("\(h)/Library/Messages/Attachments", false),
            ("/Applications/Install macOS Sonoma.app", true),
            ("/Applications/Install macOS Sonoma.app/Contents", false),
        ]
        XCTAssertEqual(cases.count, 19)
        assertAllowed(cases.filter(\.1).map(\.0))
        assertRefused(cases.filter { !$0.1 }.map(\.0))
    }

    // MARK: Home folder

    func testHomeFolderAndItsTopLevelEntriesAreRefused() throws {
        try makeFile("notes.txt")
        assertRefused([
            home.path, home.path + "/", home.path + "/.",
            inHome("notes.txt").path, inHome("Documents").path, inHome("Desktop").path,
            inHome("Downloads").path, inHome("Pictures").path, inHome("Library").path,
            inHome(".ssh").path, inHome(".Trash").path, inHome("Projects").path,
        ])
    }

    func testEntriesBelowTopLevelFoldersAreAllowed() {
        assertAllowed([
            "Documents/report.pdf", "Desktop/old", "Downloads/installer.dmg", "Movies/clip.mov",
            "Projects/app/node_modules", "Projects/app/.next", ".cargo/registry/cache", ".Trash/file",
        ].map { inHome($0).path })
    }

    /// Outside ~/Library there is no list of protected names: dot folders are treated like any other folder.
    func testHiddenFoldersGetNoSpecialProtection() {
        assertAllowed([inHome(".ssh/id_ed25519").path, inHome(".config/tool").path])
    }

    func testPathsOutsideHomeAreRefused() {
        assertRefused([
            "/", "/System", "/System/Library", "/System/Library/CoreServices/Finder.app",
            "/System/Applications/Mail.app", "/Library", "/Library/Caches/com.apple.thing",
            "/Library/Caches/vendor", "/Library/LaunchDaemons/x.plist", "/usr", "/usr/local/bin/tool",
            "/bin/ls", "/sbin/mount", "/etc/hosts", "/private/etc/hosts", "/var/log/system.log",
            "/private/var/db/thing", "/private/tmp/thing", "/tmp/thing", "/opt/homebrew/bin/brew",
            "/Users", "/Users/Shared/file", "/Users/someone-else/Documents/file",
            // A folder that only shares the home folder's name as a prefix.
            home.path + "-backup/Documents/file",
        ])
    }

    func testDotDotIsResolvedBeforeTheCheck() throws {
        try makeFolder("Library/Caches/app")
        try makeFolder("Documents/project")
        assertRefused([
            inHome("Library/Caches/app/../../Keychains/login.keychain-db").path,
            inHome("Library/Caches/app/..").path,
            inHome("Documents/project/..").path,
            inHome("Documents/project/../..").path,
            inHome("Documents/../../outside/file").path,
            "/Applications/../System/Library",
        ])
    }

    // MARK: ~/Library

    func testRebuildableLibraryFoldersAreAllowed() {
        assertAllowed([
            "Library/Caches/com.example.app", "Library/Caches/com.example.app/data",
            "Library/Logs/Example", "Library/Logs/example.log",
            "Library/Developer/Xcode", "Library/Developer/CoreSimulator/Caches",
            "Library/pnpm/store",
            "Library/Application Support/MobileSync/Backup/00008-ABC",
            "Library/Containers/com.apple.mail/Data/Library/Mail Downloads/1234",
            "Library/Mail Downloads/1234",
        ].map { inHome($0).path })
    }

    func testTheAllowedLibraryFoldersThemselvesAreRefused() {
        assertRefused([
            "Library/Caches", "Library/Logs", "Library/Developer", "Library/pnpm",
            "Library/Application Support/MobileSync", "Library/Application Support/MobileSync/Backup",
            "Library/Containers/com.apple.mail/Data/Library/Mail Downloads", "Library/Mail Downloads",
        ].map { inHome($0).path })
    }

    func testUserDataInLibraryIsRefused() {
        assertRefused([
            "Library/Keychains/login.keychain-db", "Library/Mail/V10/INBOX", "Library/Messages/chat.db",
            "Library/Safari/History.db", "Library/Cookies/Cookies.binarycookies",
            "Library/Preferences/com.example.app.plist", "Library/Mobile Documents/com~apple~CloudDocs/file",
            "Library/CloudStorage/Dropbox/file", "Library/Photos/thing",
            "Library/Containers/com.example.app", "Library/Containers/com.example.app/Data/Documents/file",
            "Library/Containers/com.apple.mail/Data/Library/Mail", "Library/Application Support",
            "Library/Application Support/Example", "Library/Application Support/Example/database.sqlite",
            "Library/Application Support/Prune/ignored.json", "Library/Application Support/Prune/history.json",
            "Library/Unknown/folder/file",
        ].map { inHome($0).path })
    }

    func testAppCacheFolderNamesAreExactlyThese() {
        XCTAssertEqual(SystemData.appCacheFolders, [
            "Cache", "Code Cache", "GPUCache", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache",
            "CachedData", "CachedExtensionVSIXs",
        ])
    }

    func testElectronCachesDirectlyUnderAnAppFolderAreAllowed() {
        assertAllowed(SystemData.appCacheFolders.map { inHome("Library/Application Support/Example/\($0)").path })
    }

    func testOtherFoldersUnderAnAppFolderAreRefused() {
        assertRefused([
            "Local Storage", "IndexedDB", "Cookies", "User", "cache", "Caches",
            // The cache names count only at exactly that depth.
            "Partitions/Cache", "Cache/Cache_Data",
        ].map { inHome("Library/Application Support/Example/\($0)").path })
    }

    func testGroupContainerCachesAreAllowed() {
        let container = "Library/Group Containers/group.com.example"
        assertAllowed([
            inHome("\(container)/Library/Caches").path,
            inHome("\(container)/Library/Caches/blobs/1").path,
        ])
        assertRefused([container, "\(container)/Library", "\(container)/Library/Preferences",
                       "\(container)/Caches", "\(container)/Data/Library/Caches"].map { inHome($0).path })
    }

    func testOnlyMessengerMediaCachesAreAllowed() {
        let telegram = inHome("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram").path + "/appstore/"
        assertAllowed([
            telegram + "account-1/postbox/media", telegram + "account-1/postbox/media/",
            telegram + "account-99/postbox/media", telegram + "trlottie-animations",
        ])
        assertRefused([
            telegram + "account-1/postbox/db", telegram + "account-1/postbox", telegram + "account-1",
            telegram + "accounts-metadata", telegram + ".tempkeyEncrypted",
            telegram + "account-1/postbox/media/../db", telegram + "account-1/postbox/mediaX",
            telegram + "account-1/nested/postbox/media",
            inHome("Library/Group Containers/other.messenger/appstore/account-1/postbox/media").path,
        ])
    }

    func testOnlyASingleUserLaunchAgentPlistIsAllowed() {
        assertAllowed([inHome("Library/LaunchAgents/com.example.agent.plist").path])
        assertRefused([
            inHome("Library/LaunchAgents").path,
            inHome("Library/LaunchAgents/script.sh").path,
            inHome("Library/LaunchAgents/folder/com.example.agent.plist").path,
            inHome("Library/LaunchDaemons/com.example.daemon.plist").path,
            "/Library/LaunchAgents/com.example.agent.plist",
        ])
    }

    // MARK: Uninstall leftovers

    func testLeftoverFoldersAreExactlyThese() {
        XCTAssertEqual(Scanner.leftoverDirs, [
            "Application Support", "Caches", "Containers", "Preferences", "Saved Application State",
            "HTTPStorages", "WebKit", "Logs", "Application Scripts",
        ])
    }

    func testUninstallAllowsOneEntryInsideEachLeftoverFolder() {
        let entries = Scanner.leftoverDirs.map { inHome("Library/\($0)/com.example.app").path }
        assertAllowed(entries, leftover: true)
        // Without the uninstall flag only the cache and log folders accept the same entry.
        let always = [inHome("Library/Caches/com.example.app").path, inHome("Library/Logs/com.example.app").path]
        assertAllowed(always)
        assertRefused(entries.filter { !always.contains($0) })
    }

    func testUninstallFlagDoesNotOpenUpTheRestOfTheSystem() {
        assertRefused(Scanner.leftoverDirs.filter { !["Caches", "Logs"].contains($0) }.flatMap {
            [inHome("Library/\($0)").path, inHome("Library/\($0)/com.example.app/deeper").path]
        }, leftover: true)
        assertRefused([
            inHome("Library/Keychains/login.keychain-db").path, inHome("Library/Mail/V10").path,
            inHome("Library/Messages/chat.db").path, inHome("Library/Mobile Documents/com~apple~CloudDocs").path,
            inHome("Library/Group Containers/group.com.example").path,
            inHome("Documents").path, home.path, "/System/Library/Caches/x", "/Library/Application Support/x",
        ], leftover: true)
    }

    func testFoundLeftoversBelongToTheAppAndPassTheUninstallRules() throws {
        try makeFile("Library/Application Support/com.example.app/data")
        try makeFile("Library/Application Support/Example/data")
        try makeFile("Library/Preferences/com.example.app.plist")
        try makeFile("Library/Caches/com.example.app/blob")
        try makeFile("Library/Application Support/Neighbour/data")
        try makeFile("Library/Preferences/com.other.app.plist")

        let found = Scanner().leftovers(bundleID: "com.example.app", name: "Example")

        XCTAssertEqual(Set(found.map(\.url.path)), Set([
            "Library/Application Support/com.example.app", "Library/Application Support/Example",
            "Library/Preferences/com.example.app.plist", "Library/Caches/com.example.app",
        ].map { inHome($0).path }))
        XCTAssertTrue(found.allSatisfy(\.isLeftover))
        assertAllowed(found.map(\.url.path), leftover: true)
    }

    // MARK: /Applications

    func testWholeAppsInApplicationsAreAllowed() {
        assertAllowed(["/Applications/Some.app", "/Applications/My Other App.app", "/Applications/Some.app/"])
    }

    func testEverythingElseInApplicationsIsRefused() {
        assertRefused([
            "/Applications", "/Applications/Utilities", "/Applications/Utilities/Terminal.app",
            "/Applications/Vendor/Tool.app", "/Applications/Some.app/Contents",
            "/Applications/Some.app/Contents/MacOS/Some", "/Applications/readme.txt",
            "/System/Applications/Calculator.app",
        ])
    }

    // MARK: External disks

    private let disk = "/Volumes/PruneSafetyTest-NoSuchDisk"

    func testFilesOnOtherDisksAreAllowed() {
        assertAllowed([
            "\(disk)/file.mov", "\(disk)/Projects", "\(disk)/Projects/app/node_modules",
            // Only the hidden folders at the top of the disk are protected.
            "\(disk)/Projects/.cache",
        ])
    }

    func testDiskRootsAndTheirHiddenSystemFoldersAreRefused() {
        assertRefused([
            "/Volumes", disk, disk + "/", "\(disk)/.Spotlight-V100", "\(disk)/.Trashes/501/file",
            "\(disk)/.fseventsd/log", "\(disk)/.DocumentRevisions-V100", "\(disk)/folder/..",
        ])
    }

    /// /Volumes/<startup disk> is a link back to "/", so it must not turn system folders into "external" files.
    func testStartupDiskAliasIsTreatedAsTheStartupDisk() throws {
        let aliases = try FileManager.default.contentsOfDirectory(atPath: "/Volumes")
            .map { "/Volumes/" + $0 }
            .filter { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) == "/" }
        try XCTSkipIf(aliases.isEmpty, "no /Volumes link to the startup disk on this Mac")
        for alias in aliases {
            assertRefused([alias, alias + "/System/Library", alias + "/Library/Caches", alias + "/usr/bin",
                           alias + "/private/etc/hosts"])
        }
    }

    // MARK: Symbolic links

    func testLinksAreFollowedBeforeTheCheck() throws {
        try makeFolder("Library/Keychains")
        try makeFile("Library/Keychains/login.keychain-db")
        let system = try makeLink("Documents/system", to: URL(fileURLWithPath: "/System"))
        let keychains = try makeLink("Documents/keys", to: inHome("Library/Keychains"))
        let documents = try makeLink("Library/Caches/escape", to: inHome("Documents"))
        let root = try makeLink("Downloads/root", to: URL(fileURLWithPath: "/"))
        assertRefused([
            system.path, system.path + "/Library", keychains.path, keychains.path + "/login.keychain-db",
            documents.path, root.path, root.path + "/usr/bin",
        ])
    }

    // MARK: Browser code-sign clones

    private let clone = "/private/var/folders/zz/prunesafetytest/X/com.example.prune-safety-test.code_sign_clone"

    func testCodeSignCloneOfAClosedBrowserIsAllowed() {
        assertAllowed([clone, String(clone.dropFirst("/private".count))])
    }

    func testOtherPerUserTemporaryFoldersAreRefused() {
        let base = "/private/var/folders/zz/prunesafetytest"
        let name = "com.example.prune-safety-test.code_sign_clone"
        assertRefused([
            base, "\(base)/X", "\(base)/T/\(name)", "\(base)/C/\(name)", "\(base)/X/com.example.other",
            "\(base)/X/\(name)/Contents", "/private/var/folders/zz/X/\(name)", "/private/var/other/zz/yy/X/\(name)",
        ])
    }

    func testCodeSignCloneOfARunningAppIsRefused() throws {
        try XCTSkipUnless(SystemData.isRunning(bundle: "com.apple.finder"), "Finder is not running (headless session)")
        assertRefused(["/private/var/folders/zz/prunesafetytest/X/com.apple.finder.code_sign_clone"])
    }
}
