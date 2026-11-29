import Foundation

/// `Prune --selftest` runs every scanner once and prints what it found. Read-only: nothing is trashed or pruned.
enum SelfTest {
    /// Tree bookkeeping after deletes (Space map): parents must shrink in every case.
    static func treeTest() -> Bool {
        func n(_ path: String, _ size: Int64, _ kind: NodeKind = .folder, _ kids: [DiskNode] = []) -> DiskNode {
            DiskNode(name: (path as NSString).lastPathComponent, url: URL(fileURLWithPath: path), kind: kind,
                     size: size, fileCount: 1, children: kids)
        }
        let small = DiskNode(name: "small", url: nil, kind: .smallFiles, size: 30, fileCount: 0)
        let app = n("/h/Apps/Big.app", 400, .app)
        let deep = n("/h/a/b", 100, .folder, [n("/h/a/b/file", 100, .other)])
        let a = n("/h/a", 230, .folder, [deep, small])
        let apps = n("/h/Apps", 400, .folder, [app])
        let root = DiskNode(name: "root", url: nil, kind: .folder, size: 630, fileCount: 3,
                            children: [n("/h", 630, .folder, [a, apps])])
        root.remove(deleted: [
            "/h/a/b/file": 100,                 // a mapped node
            "/h/a/tiny.txt": 20,                // folded into "smaller items"
            "/h/Apps/Big.app/Contents/x": 50,   // inside a package (no children)
        ])
        let home = root.children[0]
        let ok = root.size == 460 && home.size == 460 && a.size == 110 && small.size == 10
            && apps.size == 350 && app.size == 350 && a.children.allSatisfy { $0 !== deep }
        print("Tree removal: \(ok ? "ok" : "WRONG") (root \(root.size), a \(a.size), small \(small.size), app \(app.size))")
        return ok
    }

    static func run() {
        _ = treeTest()
        messengerSafetyTest()
        rulesTest()
        exclusionTest()
        let scanner = Scanner()
        print("Prune self-test (read-only)\n")
        print("Project roots: " + scanner.projectRoots().map { Fmt.tilde($0.path) }.joined(separator: ", "))
        print("")

        report("projects (node_modules + build artifacts)") { scanner.scanProjects() }
        report("xcode") { scanner.scanXcode() }
        report("package caches") { scanner.scanPackageCaches() }
        report("app caches") { scanner.scanAppCaches() }
        report("messenger caches") { scanner.scanMessengerCaches() }
        report("messages attachments") { scanner.scanMessageAttachments() }
        report("macOS installers") { scanner.scanMacOSInstallers() }
        report("logs") { scanner.scanLogs() }
        report("downloads") { scanner.scanDownloads() }
        report("iPhone backups") { scanner.scanIOSBackups() }
        report("unavailable simulators") { scanner.scanUnavailableSimulators() }

        let appsStart = Date()
        let apps = scanner.scanApps()
        let leftovers = apps.flatMap(\.leftovers)
        print(String(format: "%-42@ %3d apps  %10@  (%.1fs)  leftovers=%d (%@)", "apps" as NSString, apps.count,
                     Fmt.bytes(apps.reduce(0) { $0 + $1.item.size }) as NSString, Date().timeIntervalSince(appsStart),
                     leftovers.count, Fmt.bytes(leftovers.reduce(0) { $0 + $1.size }) as NSString))
        for a in apps.prefix(3) {
            print("    \(Fmt.bytes(a.totalSize))  \(a.item.name) [\(a.leftovers.count) leftovers] last used \(Fmt.relative(a.lastUsed))")
        }
        let badLeftovers = leftovers.filter { !Trasher.isSafe($0.url, leftover: true) }
        print("    leftovers refused by Trasher: \(badLeftovers.count)")

        let start = Date()
        let docker = scanner.scanDocker()
        print(String(format: "%-42@ status=%@ items=%d (%.1fs)", "docker" as NSString,
                     "\(docker.status)", docker.items.count, Date().timeIntervalSince(start)))
        for i in docker.items { print("    \(i.name): \(Fmt.bytes(i.size))  cmd: \(i.command?.dropFirst().joined(separator: " ") ?? "-")") }

        let lfStart = Date()
        let quickLarge = LargeFileScanner.scan(root: FileManager.default.homeDirectoryForCurrentUser, progress: ScanProgress())
        print(String(format: "%-42@ %3d files  %10@  (%.1fs)", "large files (quick scan)" as NSString, quickLarge.count,
                     Fmt.bytes(quickLarge.reduce(0) { $0 + $1.size }) as NSString, Date().timeIntervalSince(lfStart)))

        let servers = DevServerScanner.scan()
        print("dev servers: \(servers.filter(\.isLikelyDevServer).count) likely, \(servers.count) listening processes")
        for sv in servers.prefix(6) {
            print("    pid \(sv.pid) \(sv.processName) ports \(sv.ports) \(Fmt.bytes(sv.memoryBytes)) [\(sv.kind.rawValue)] dev=\(sv.isLikelyDevServer)")
        }
        print("volumes: " + Volume.all().map { "\($0.name) (\(Fmt.bytes($0.free)) free of \(Fmt.bytes($0.total)))" }.joined(separator: ", "))
        print("\nDisk map…")
        let mapStart = Date()
        let progress = ScanProgress()
        let result = DiskScanner(progress: progress).scan(diskUsed: DiskInfo.current().used)
        print(String(format: "  mapped %@ in %d files, %.1fs", Fmt.bytes(result.root.size), result.root.fileCount,
                     Date().timeIntervalSince(mapStart)))
        for c in result.root.children { print("    \(c.name): \(Fmt.bytes(c.size))") }
        let largeTotal = result.largeFiles.reduce(0) { $0 + $1.size }
        print("  large files: \(result.largeFiles.count), \(Fmt.bytes(largeTotal))")
        for f in result.largeFiles.prefix(5) { print("    \(Fmt.bytes(f.size))  \(f.location)/\(f.name)") }

        // Sanity: every item a scanner offers must pass the trash safety check (Docker items excepted).
        let all = scanner.scanProjects() + scanner.scanXcode() + scanner.scanPackageCaches()
            + scanner.scanAppCaches() + scanner.scanMessengerCaches() + scanner.scanLogs()
            + scanner.scanMacOSInstallers() + result.largeFiles
        let unsafe = all.filter { $0.command == nil && !$0.checkFirst && !Trasher.isSafe($0.url) }
        print("\nSafety: \(all.count) file items checked, \(unsafe.count) would be refused by Trasher")
        for u in unsafe.prefix(5) { print("    refused: \(u.url.path)") }

        // Path rules: what may and may not go to the Trash.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let cases: [(String, Bool)] = [
            ("\(home)/Library/Mobile Documents/com~apple~CloudDocs", false),
            ("\(home)/Library/Mail/V10", false),
            ("\(home)/Library/Containers/com.apple.Notes", false),
            ("\(home)/Library/Preferences/com.apple.finder.plist", false),
            ("\(home)/Library/Caches", false),
            ("\(home)/Library/Caches/com.google.Chrome", true),
            ("\(home)/Library/Developer/Xcode/DerivedData/App-abc", true),
            ("\(home)/Library/pnpm/store", true),
            ("\(home)/Documents", false),
            ("\(home)/Documents/dev/app/node_modules", true),
            ("\(home)/.npm/_cacache", true),
            ("/Applications/Some.app", true),
            ("/Applications/Utilities/Terminal.app", false),
            ("/System/Library", false),
            ("\(home)/Library/Application Support/MobileSync/Backup/00008-ABC", true),
            ("\(home)/Library/Application Support/Slack", false), // only allowed as an uninstall leftover
            ("\(home)/Library/Messages/Attachments", false),
            ("/Applications/Install macOS Sonoma.app", true),
            ("/Applications/Install macOS Sonoma.app/Contents", false),
        ]
        var bad = 0
        for (path, expected) in cases where Trasher.isSafe(URL(fileURLWithPath: path)) != expected {
            bad += 1
            print("    WRONG: \(Fmt.tilde(path)) expected \(expected ? "allowed" : "refused")")
        }
        print("Path rules: \(cases.count - bad)/\(cases.count) correct")
    }

    /// Messenger caches may be trashed; their databases, local storage, IndexedDB, login data and downloaded user files never may.
    private static func messengerSafetyTest() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let tg = "\(home)/Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/appstore/"
        let mustAllow = [
            tg + "account-1/postbox/media",
            tg + "account-1/postbox/media/",
            tg + "trlottie-animations",
            "\(home)/Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/stable/account-1/postbox/media",
            "\(home)/Library/Containers/net.whatsapp.WhatsApp/Data/Library/Caches",
            "\(home)/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Library/Caches",
            "\(home)/Library/Containers/desktop.WhatsApp/Data/Library/Application Support/WhatsApp/Cache",
            "\(home)/Library/Containers/desktop.WhatsApp/Data/Library/Application Support/WhatsApp/Service Worker/CacheStorage",
            "\(home)/Library/Application Support/WhatsApp/Code Cache",
            "\(home)/Library/Application Support/Slack/Cache",
            "\(home)/Library/Application Support/Slack/Code Cache",
            "\(home)/Library/Application Support/Slack/GPUCache",
            "\(home)/Library/Application Support/Slack/Service Worker/CacheStorage",
            "\(home)/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack/Cache",
            "\(home)/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Caches",
            "\(home)/Library/Application Support/discord/Cache",
            "\(home)/Library/Application Support/discord/Code Cache",
            "\(home)/Library/Application Support/discord/GPUCache",
            "\(home)/Library/Application Support/discord/Service Worker/CacheStorage",
            "\(home)/Library/Caches/com.hnc.Discord",
            "\(home)/Library/Containers/com.microsoft.teams2/Data/Library/Caches",
            "\(home)/Library/Containers/com.microsoft.teams2/Data/Library/Application Support/Microsoft/MSTeams/EBWebView/Default/Cache",
            "\(home)/Library/Containers/com.microsoft.teams2/Data/Library/Application Support/Microsoft/MSTeams/EBWebView/Default/Service Worker/CacheStorage",
            "\(home)/Library/Group Containers/UBF8T346G9.com.microsoft.teams/Library/Caches",
            "\(home)/Library/Application Support/Microsoft/Teams/Cache",
            "\(home)/Library/Caches/us.zoom.xos",
            "\(home)/Library/Group Containers/BJ4HAAB9B3.ZoomClient3rd/Library/Caches",
            "\(home)/Library/Application Support/zoom.us/data/UnifyWebView_Cache",
            "\(home)/Library/Application Support/zoom.us/AutoUpdater",
        ]
        let mustRefuse = [
            tg + "account-1/postbox/db",
            tg + "account-1/postbox",
            tg + "accounts-metadata",
            tg + ".tempkeyEncrypted",
            tg + "account-1/postbox/media/../db",
            tg + "account-1/postbox/mediaX",
            "\(home)/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite",
            "\(home)/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media",
            "\(home)/Library/Containers/net.whatsapp.WhatsApp/Data/Library/Application Support/WhatsApp",
            "\(home)/Library/Containers/desktop.WhatsApp/Data/Library/Application Support/WhatsApp/IndexedDB",
            "\(home)/Library/Application Support/WhatsApp/Local Storage",
            "\(home)/Library/Application Support/Slack",
            "\(home)/Library/Application Support/Slack/Local Storage",
            "\(home)/Library/Application Support/Slack/IndexedDB",
            "\(home)/Library/Application Support/Slack/Cookies",
            "\(home)/Library/Application Support/Slack/Service Worker/Database",
            "\(home)/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack/Local Storage",
            "\(home)/Library/Application Support/discord",
            "\(home)/Library/Application Support/discord/Local Storage",
            "\(home)/Library/Application Support/discord/IndexedDB",
            "\(home)/Library/Application Support/discord/Cookies",
            "\(home)/Library/Application Support/discord/Service Worker/Database",
            "\(home)/Library/Containers/com.microsoft.teams2",
            "\(home)/Library/Containers/com.microsoft.teams2/Data/Library/Application Support/Microsoft/MSTeams/EBWebView/Default/Local Storage",
            "\(home)/Library/Containers/com.microsoft.teams2/Data/Library/Application Support/Microsoft/MSTeams/EBWebView/Default/IndexedDB",
            "\(home)/Library/Containers/com.microsoft.teams2/Data/Library/Application Support/Microsoft/MSTeams/EBWebView/Default/Login Data",
            "\(home)/Library/Group Containers/UBF8T346G9.com.microsoft.teams",
            "\(home)/Library/Application Support/zoom.us",
            "\(home)/Library/Application Support/zoom.us/data/zoomus.enc.db",
            "\(home)/Library/Application Support/zoom.us/data/users",
            "\(home)/Library/Group Containers/BJ4HAAB9B3.ZoomClient3rd",
        ]
        let badAllow = mustAllow.filter { !Trasher.isSafe(URL(fileURLWithPath: $0)) }
        let badRefuse = mustRefuse.filter { Trasher.isSafe(URL(fileURLWithPath: $0)) }
        let ok = badAllow.isEmpty && badRefuse.isEmpty
        print("Messenger cache safety: \(ok ? "ok" : "WRONG") (allowed \(mustAllow.count - badAllow.count)/\(mustAllow.count), refused \(mustRefuse.count - badRefuse.count)/\(mustRefuse.count))\n")
        for p in badAllow { print("    refused unexpectedly: \(Fmt.tilde(p))") }
        for p in badRefuse { print("    allowed unexpectedly: \(Fmt.tilde(p))") }
    }

    /// What a cleanup rule may suggest, when it is due and how it is stored. In memory only.
    private static func rulesTest() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        func item(_ category: CategoryID, _ path: String, kind: String = "", stale: Bool = false,
                  checkFirst: Bool = false, reportOnly: Bool = false) -> CleanItem {
            var i = CleanItem(url: home.appending(path: "prune-selftest/" + path), category: category, name: path, kind: kind,
                              location: "", size: 600_000_000, lastActivity: nil, isStale: stale)
            i.checkFirst = checkFirst
            i.reportOnly = reportOnly
            return i
        }
        let allowed = [
            item(.nodeModules, "a/node_modules", stale: true), item(.xcode, "Xcode/DerivedData/App"),
            item(.appCaches, "Caches/app"), item(.logs, "Logs/app"), item(.downloads, "Tool.dmg", stale: true),
            item(.docker, "images", kind: "images"),
        ]
        let refused = [
            item(.nodeModules, "b/node_modules"), item(.xcode, "Xcode/Archives"), item(.downloads, "New.dmg"),
            item(.downloads, "photos.zip", stale: true), item(.downloads, "report.pdf", stale: true),
            item(.docker, "volumes", kind: "volumes"), item(.largeFiles, "movie.mov", stale: true),
            item(.iosBackups, "Backup/phone", stale: true), item(.systemData, "snapshot"),
            item(.messengerCaches, "media"), item(.appCaches, "Caches/mine", checkFirst: true),
            item(.logs, "Logs/system", reportOnly: true),
        ]
        var rule = CleanupRule(name: "Test", categories: CategoryID.allCases, minimumBytes: 1_000_000_000)
        let matched = Set(rule.matches(allowed + refused, developerMode: true).map(\.name))
        let filter = matched == Set(allowed.map(\.name))
        let developer = rule.matches(allowed, developerMode: false).allSatisfy { $0.category.group != .developer }
        let minimum = rule.suggestion(from: [allowed[0]], developerMode: true, now: Date()) == nil
            && rule.suggestion(from: allowed, developerMode: true, now: Date())?.itemIDs.count == allowed.count

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func day(_ month: Int, _ day: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: month, day: day))! }
        rule.lastCheck = day(1, 31)
        var due = !rule.isDue(at: day(2, 27), calendar: calendar) && rule.isDue(at: day(2, 28), calendar: calendar)
        rule.schedule = .weekly
        due = due && !rule.isDue(at: day(2, 6), calendar: calendar) && rule.isDue(at: day(2, 7), calendar: calendar)
        rule.enabled = false
        due = due && !rule.isDue(at: day(12, 1), calendar: calendar)

        rule.categories = [.logs]
        rule.suggestion = .init(date: day(2, 1), bytes: 5, itemIDs: ["a"])
        let saved = (try? CleanupRuleFile.encode([rule])).flatMap { try? CleanupRuleFile.decode($0) }
        let unknown = Data("""
        [{"id":"\(UUID().uuidString)","name":"x","categories":["logs","fromTheFuture"],"schedule":"yearly"}]
        """.utf8)
        let lenient = (try? CleanupRuleFile.decode(unknown))?.first
        let stored = saved == [rule] && lenient?.categories == [.logs] && lenient?.enabled == false

        let ok = filter && developer && minimum && due && stored
        print("Cleanup rules: \(ok ? "ok" : "WRONG") (filter \(filter), developer \(developer), minimum \(minimum), due \(due), storage \(stored))\n")
    }

    /// Never-clean matching, on made-up lists: the user's own file is not read or written.
    private static func exclusionTest() {
        let list = ["/prune-test/a/b", "docker://images"]
        func file(_ path: String) -> URL { URL(fileURLWithPath: path) }
        func docker(_ kind: String) -> URL { URL(string: "docker://\(kind)")! }
        let cases: [(url: URL, skipped: Bool, refused: Bool)] = [
            (file("/prune-test/a/b"), true, true),
            (file("/prune-test/a/b/c"), true, true),
            (file("/prune-test/a"), false, true),          // holds an excluded folder
            (file("/prune-test/a/bc"), false, false),
            (docker("images"), true, true),
            (docker("volumes"), false, false),
        ]
        var ok = cases.allSatisfy {
            IgnoreList.matches($0.url, entries: list) == $0.skipped && IgnoreList.protects($0.url, entries: list) == $0.refused
        }
        // A command item must be stored as its own URL: an empty entry would cover the whole disk.
        let key = IgnoreList.key(for: docker("images"))
        ok = ok && key == "docker://images" && !IgnoreList.protects(file("/prune-test/x"), entries: [key])
        print("Exclusion rules: \(ok ? "ok" : "WRONG")\n")
    }

    private static func report(_ name: String, _ scan: () -> [CleanItem]) {
        let start = Date()
        let items = scan()
        let total = items.reduce(0) { $0 + $1.size }
        let byCat = Dictionary(grouping: items, by: \.category).map { "\($0.key.rawValue)=\($0.value.count)" }.sorted()
        print(String(format: "%-42@ %3d items  %10@  (%.1fs)  %@", name as NSString, items.count,
                     Fmt.bytes(total) as NSString, Date().timeIntervalSince(start), byCat.joined(separator: " ") as NSString))
        for i in items.sorted(by: { $0.size > $1.size }).prefix(3) {
            print("    \(Fmt.bytes(i.size))  \(i.name) [\(i.kind)]\(i.isStale ? " stale" : "")")
        }
    }
}
