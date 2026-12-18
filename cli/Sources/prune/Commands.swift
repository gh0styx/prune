import Foundation
import Darwin

private final class CleanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.prune.cli.history")
    private var pending: HistoryEntry?
    private var queued = false
    private var stopped = false

    var interrupted: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
    }

    func add(_ entry: HistoryEntry) {
        lock.lock()
        pending = entry
        let schedule = !queued
        queued = true
        lock.unlock()
        if schedule { queue.async { self.persist() } }
    }

    private func persist() {
        while true {
            lock.lock()
            let entry = pending
            pending = nil
            if entry == nil { queued = false }
            lock.unlock()
            guard let entry else { return }
            if HistoryFile.save([entry]) == nil {
                lock.lock()
                if pending == nil { pending = entry }
                queued = false
                lock.unlock()
                return
            }
        }
    }

    func flush() -> Bool {
        queue.sync { persist() }
        lock.lock(); defer { lock.unlock() }
        return pending == nil
    }
}

/// The subcommands. Anything that removes files goes to the Trash, and only with --yes.
enum Commands {
    static func scanner(_ o: Options) -> Scanner {
        var s = Scanner()
        s.projectRootOverride = o.roots.isEmpty ? nil : o.roots
        return s
    }

    // MARK: scan

    private static func scanAccess(projectOnly: Bool) -> String {
        guard !projectOnly else { return "scope-only" }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let protected = ["Library/Safari", "Library/Mail", "Library/Messages"]
        var checked = false
        for path in protected {
            // Check whether directory access is available without collecting file names or reading file contents.
            let url = home.appending(path: path, directoryHint: .isDirectory)
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if fd >= 0 {
                checked = true
                close(fd)
            } else if errno == EPERM || errno == EACCES {
                return "limited"
            }
        }
        return checked ? "checked" : "unknown"
    }

    static func scan(_ o: Options) {
        let cats = Groups.resolve(o.names, default: CategoryID.junk)
        if o.json {
            for root in o.roots {
                let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard fd >= 0 else { fail("can't read project folder: \(root.path)") }
                close(fd)
            }
        }
        note("Scanning…")
        let found = Catalog.scan(cats, scanner: scanner(o), localDockerOnly: o.json)
        if o.json {
            struct Entry: Encodable {
                let name: String
                let path: String
                let bytes: Int64
                let kind: String
                let canReveal: Bool
                let canTrash: Bool

                init(_ item: CleanItem) {
                    name = item.name
                    path = item.url.isFileURL ? item.url.path : item.url.absoluteString
                    bytes = item.size
                    kind = item.kind
                    canReveal = item.url.isFileURL && item.command == nil
                    canTrash = canReveal && !item.reportOnly && !item.checkFirst && item.url.pathExtension.lowercased() != "app"
                }
            }
            struct Section: Encodable {
                let id: String
                let count: Int
                let bytes: Int64
                let entries: [Entry]

                init(id: String, items: [CleanItem], limit: Int) {
                    self.id = id
                    count = items.count
                    bytes = items.reduce(0) { $0 + $1.size }
                    entries = items.sorted { $0.size > $1.size }.prefix(limit).map(Entry.init)
                }
            }
            struct Report: Encodable {
                let candidateBytes: Int64
                let access: String
                let sections: [Section]
            }
            let sections = Groups.table.compactMap { group -> Section? in
                let items = group.cats.flatMap { found[$0] ?? [] }.filter { !$0.reportOnly }
                return items.isEmpty ? nil : Section(id: group.name, items: items, limit: o.top)
            }
            let reported = cats.flatMap { found[$0] ?? [] }.filter(\.reportOnly)
            let projectOnly = cats.isSubset(of: [.nodeModules, .buildArtifacts])
            sayJSON(Report(candidateBytes: sections.reduce(0) { $0 + $1.bytes },
                           access: scanAccess(projectOnly: projectOnly),
                           sections: sections + (reported.isEmpty ? [] :
                               [Section(id: "report-only", items: reported, limit: o.top)])))
            return
        }
        var total: Int64 = 0
        say(Style.bold("Reclaimable space"))
        for g in Groups.table where g.cats.contains(where: { cats.contains($0) }) {
            let items = g.cats.flatMap { found[$0] ?? [] }.filter { !$0.reportOnly }
            guard !items.isEmpty else { continue }
            let sum = items.reduce(Int64(0)) { $0 + $1.size }
            total += sum
            let stale = items.filter(\.isStale).count
            var line = "  " + column(g.name, 12) + rightColumn(bytes(sum), 10) + "  "
            line += Style.dim("\(items.count) items" + (stale > 0 ? ", \(stale) not used recently" : ""))
            say(line)
            if o.list {
                for it in items.prefix(300) {
                    say("      " + rightColumn(bytes(it.size), 10) + "  " + it.name + "  " + Style.dim(it.location))
                }
            }
        }
        let reported = cats.flatMap { found[$0] ?? [] }.filter(\.reportOnly).sorted { $0.size > $1.size }
        if !reported.isEmpty {
            say("\n" + Style.bold("Report only") + Style.dim(" (Prune never removes these; the owner does)"))
            for it in reported {
                say("      " + rightColumn(bytes(it.size), 10) + "  " + it.name + "  " + Style.dim(detail(it)))
            }
        }
        if total == 0 {
            say("Nothing to reclaim.")
        } else {
            say("\nTotal " + Style.bold(bytes(total)) + ". Run " + Style.cyan("prune clean") + " to move junk to the Trash.")
        }
    }

    // MARK: clean / purge

    static func clean(_ o: Options) -> Int32 {
        let cats = Groups.resolve(o.names, default: CategoryID.junk)
        note("Scanning…")
        let found = Catalog.scan(cats, scanner: scanner(o))
        var plan: [CleanItem] = []
        for c in CategoryID.allCases where cats.contains(c) {
            let items = found[c] ?? []
            // Without --all only what Prune pre-selects: caches and stale project folders, never Docker volumes.
            // Even with --all, never: report-only rows, check-first folders (the user ticks those one by one
            // in the app), and the Trash row, whose command empties the Trash for good.
            plan += (o.all ? items : items.filter { c.selectedByDefault($0) })
                .filter { !$0.reportOnly && !$0.checkFirst && !isTrashRow($0) }
        }
        return execute(plan, o)
    }

    static func isTrashRow(_ item: CleanItem) -> Bool {
        item.url.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash").standardizedFileURL.path
    }

    static func purge(_ o: Options) -> Int32 {
        note("Looking for project folders…")
        let found = Catalog.scan([.nodeModules, .buildArtifacts], scanner: scanner(o))
        var plan = (found[.nodeModules] ?? []) + (found[.buildArtifacts] ?? [])
        if o.stale { plan = plan.filter(\.isStale) }
        plan.sort { $0.size > $1.size }
        if plan.isEmpty {
            say("No node_modules or build folders found. Use --root DIR to point at your projects.")
            return 0
        }
        return execute(plan, o)
    }

    // MARK: removal

    /// Prints the plan, then moves the items to the Trash when --yes was given.
    static func execute(_ plan: [CleanItem], _ o: Options,
                        reviewed: [String: FileIdentity]? = nil) -> Int32 {
        guard !plan.isEmpty else {
            say("Nothing to remove.")
            return 0
        }
        if !o.json || reviewed == nil { printPlan(plan) }
        let total = plan.reduce(Int64(0)) { $0 + $1.size }
        guard o.yes else {
            say("\nDry run: nothing was removed. Would free " + Style.bold(bytes(total)) + ".")
            let permanent = plan.filter { $0.command != nil }
            say("Re-run with " + Style.cyan("--yes") + (permanent.isEmpty ? " to move these to the Trash." : " to clean them."))
            if !permanent.isEmpty {
                say(Style.yellow("Removed for good, not via the Trash: ") + permanent.map(\.name).joined(separator: ", "))
            }
            return 0
        }
        let progress = CleanProgress()
        let signalQueue = DispatchQueue(label: "app.prune.cli.signals")
        let oldInterrupt = signal(SIGINT, SIG_IGN)
        let oldTerminate = signal(SIGTERM, SIG_IGN)
        let signals = [SIGINT, SIGTERM].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
            source.setEventHandler { progress.stop() }
            source.resume()
            return source
        }
        defer {
            signals.forEach { $0.cancel() }
            signal(SIGINT, oldInterrupt)
            signal(SIGTERM, oldTerminate)
        }
        let result = Trasher.trash(plan, shouldStop: { progress.interrupted }, reviewed: reviewed) { progress.add($0) }
        let historySaved = progress.flush()
        if o.json, reviewed != nil {
            struct Outcome: Encodable {
                let moved: Int
                let skipped: Int
                let failures: [String]
                let historySaved: Bool
            }
            sayJSON(Outcome(moved: result.trashed.count, skipped: plan.count - result.trashed.count,
                            failures: result.failures.map { "\($0.name): \($0.reason)" }, historySaved: historySaved))
            return progress.interrupted ? 130 : (result.trashed.count == plan.count ? 0 : 1)
        }
        if !historySaved {
            say(Style.yellow("Could not save history. Check the Prune application support folder."))
        }
        let notReached = progress.interrupted ? plan.count - result.trashed.count - result.failures.count : 0
        let failed = plan.count - result.trashed.count - notReached
        let permanent = plan.filter { $0.command != nil && result.trashed.contains($0.id) }
        say("\n" + Style.green(permanent.isEmpty ? "Moved to Trash: " : "Cleaned: ") + bytes(result.freed) + (failed > 0 ? Style.yellow("  skipped \(failed)") : ""))
        if progress.interrupted {
            say(Style.yellow("Stopped: ") + "\(notReached) items were not touched. Run the same command again to continue.")
        }
        if !permanent.isEmpty {
            say(Style.yellow("Removed for good (cannot be restored): ") + permanent.map(\.name).joined(separator: ", "))
        }
        say(Style.dim("Files moved to the Trash can be restored; empty the Trash to free the space. `prune history` lists them."))
        for f in result.failures {
            say(Style.yellow("Not removed: ") + f.name + " — " + f.reason)
            if let hint = f.hint { say(Style.dim("  " + hint)) }
        }
        return progress.interrupted ? 130 : (failed > 0 ? 1 : 0)
    }

    /// Where an item is, plus its reason when that is a warning or the only explanation there is.
    static func detail(_ item: CleanItem) -> String {
        let explain = item.checkFirst || item.reportOnly || item.command != nil
        return explain && !item.reason.isEmpty ? item.location + " · " + item.reason : item.location
    }

    static func printPlan(_ plan: [CleanItem]) {
        let limit = 300
        for it in plan.prefix(limit) {
            // Show the kind only when it says something the location does not.
            let kind = it.kind == it.location ? "" : it.kind + "  "
            say("  " + rightColumn(bytes(it.size), 10) + "  " + column(it.name, 34) + Style.dim(kind + detail(it)))
        }
        if plan.count > limit { say(Style.dim("  … and \(plan.count - limit) more")) }
    }

    // MARK: analyze

    static func analyze(_ o: Options) {
        // The folder can be given as `--path DIR` or as a plain argument: `prune analyze ~/Downloads`.
        if o.path != nil, !o.names.isEmpty { fail("give the folder once: either --path DIR or a plain PATH") }
        if o.names.count > 1 { fail("analyze takes one folder, got \(o.names.count): \(o.names.joined(separator: " "))") }
        let raw = (o.path ?? o.names.first ?? "~") as NSString
        let requested = URL(fileURLWithPath: raw.expandingTildeInPath).standardizedFileURL
        let root = o.json ? requested.withUnsafeFileSystemRepresentation { path in
            guard let path, let resolved = realpath(path, nil) else { return requested }
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        } : requested
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            fail("not a folder: \(root.path)")
        }
        note("Measuring \(Fmt.tilde(root.path)). This can take a while on big folders…")
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                   options: [.skipsHiddenFiles])
        } catch {
            fail("can't read folder: \(root.path): \(error.localizedDescription)")
        }
        var sizes: [(URL, Int64)] = children.map { ($0, Sizer.size(of: $0)) }
        sizes.sort { $0.1 > $1.1 }
        let total = sizes.reduce(Int64(0)) { $0 + $1.1 }

        if o.json {
            struct Entry: Encodable {
                let path: String
                let bytes: Int64
            }
            struct Report: Encodable {
                let root: String
                let totalBytes: Int64
                let entries: [Entry]
                let largeFiles: [Entry]
            }
            note("Looking for large files…")
            let large = LargeFileScanner.scan(root: root, progress: ScanProgress()).sorted { $0.size > $1.size }
            let report = Report(
                root: root.path,
                totalBytes: total,
                entries: sizes.prefix(o.top).filter { $0.1 > 0 }.map { Entry(path: $0.0.path, bytes: $0.1) },
                largeFiles: large.prefix(o.top).map { Entry(path: $0.url.path, bytes: $0.size) }
            )
            sayJSON(report)
            return
        }

        say(Style.bold("Folders in \(Fmt.tilde(root.path))") + Style.dim("  (total \(bytes(total)))"))
        for (url, size) in sizes.prefix(o.top) where size > 0 {
            let share = total > 0 ? Double(size) / Double(total) : 0
            say("  " + rightColumn(bytes(size), 10) + "  " + bar(share, width: 16) + "  " + column(url.lastPathComponent, 30)
                + Style.dim(String(format: "%3.0f%%", share * 100)))
        }

        note("Looking for large files…")
        let large = LargeFileScanner.scan(root: root, progress: ScanProgress()).sorted { $0.size > $1.size }
        say("")
        say(Style.bold("Large files (over \(Prefs.largeFileMB) MB)"))
        if large.isEmpty { say("  None.") }
        for it in large.prefix(o.top) {
            say("  " + rightColumn(bytes(it.size), 10) + "  " + Style.dim(it.location + "/") + it.name)
        }
    }

    // MARK: duplicates

    static func duplicates(_ o: Options) -> Int32 {
        note(o.photos ? "Comparing photos. This is slow on big libraries…" : "Hashing files of 1 MB and up…")
        let progress = DupProgress()
        let folders = o.roots.isEmpty ? nil : o.roots
        let groups = o.photos ? DuplicateFinder.similarPhotos(progress: progress, in: folders)
                              : DuplicateFinder.identical(progress: progress, in: folders)
        let sorted = groups.sorted { $0.wasted > $1.wasted }
        if o.json {
            struct Copy: Encodable {
                let path: String
                let bytes: Int64
            }
            struct Group: Encodable {
                let id: UUID
                let wastedBytes: Int64
                let copies: [Copy]
            }
            struct Report: Encodable {
                let groupCount: Int
                let groups: [Group]
            }
            sayJSON(Report(groupCount: sorted.count, groups: sorted.prefix(o.top).map { group in
                Group(id: group.id, wastedBytes: group.wasted, copies: group.files.map {
                    Copy(path: $0.url.path, bytes: $0.size)
                })
            }))
            return 0
        }
        guard !sorted.isEmpty else {
            say("No duplicates found.")
            return 0
        }
        let total = sorted.reduce(Int64(0)) { $0 + $1.wasted }
        say(Style.bold("Duplicates: \(sorted.count) groups, \(bytes(total)) could be freed"))
        if !o.photos {
            say(Style.yellow("Identical copies are sometimes needed on purpose. A project may expect its own copy, so check each path before --yes."))
        }
        for g in sorted.prefix(o.top) {
            say(Style.bold(bytes(g.wasted)) + Style.dim("  \(g.files.count) copies, keeping the \(o.keep.rawValue)"))
            let keeper = o.keep.keeper(in: g.files)?.url
            for f in g.files.sorted(by: { $0.size > $1.size }) {
                let tag = f.url == keeper ? Style.green("keep ") : Style.yellow("trash")
                say("    " + tag + "  " + Style.dim(f.location + "/") + f.name)
            }
        }
        // Move every copy that the keep rule does not pick.
        let plan: [CleanItem] = sorted.flatMap { g -> [CleanItem] in
            g.trashed(keeping: o.keep).map { f in
                CleanItem(url: f.url, category: .duplicates, name: f.name, kind: "duplicate",
                          location: f.location, size: f.size, lastActivity: f.modified, isStale: false)
            }
        }
        return execute(plan, o)
    }

    // MARK: uninstall

    static func uninstall(_ o: Options) -> Int32 {
        if o.path != nil || o.json { return RemovalCommand.app(o) }
        note("Reading installed apps…")
        let apps = Scanner().scanApps().sorted { $0.totalSize > $1.totalSize }
        if o.names.isEmpty {
            say(Style.bold("Apps, largest first") + Style.dim("  (remove one with prune uninstall <name> [--yes])"))
            for a in apps.prefix(o.limit) {
                say("  " + rightColumn(bytes(a.totalSize), 10) + "  " + column(a.item.name, 30)
                    + Style.dim("app \(bytes(a.item.size)), leftovers \(bytes(a.leftoverSize)) in \(a.leftovers.count) places"))
            }
            return 0
        }
        let query = o.names.joined(separator: " ").lowercased()
        let matches = apps.filter { $0.item.name.lowercased().contains(query) }
        guard !matches.isEmpty else { fail("no installed app matches '\(query)'") }
        let app: AppInfo
        if let exact = matches.first(where: { $0.item.name.lowercased() == query }) {
            app = exact
        } else if matches.count == 1 {
            app = matches[0]
        } else {
            say("Several apps match. Be more specific:")
            for m in matches.prefix(20) { say("  " + m.item.name) }
            return 1
        }
        say(Style.bold(app.item.name) + "  " + Style.dim(app.bundleID))
        var plan = [app.item] + app.leftovers
        for l in app.leftovers.prefix(40) {
            say("  " + rightColumn(bytes(l.size), 10) + "  " + column(l.kind, 24) + Style.dim(l.location))
        }
        plan = plan.sorted { $0.size > $1.size }
        return execute(plan, o)
    }

    // MARK: status

    static func status(_ o: Options) {
        let disk = DiskInfo.current()
        let mem = memory()
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        if o.json {
            struct Capacity: Encodable {
                let used: Int64
                let total: Int64
            }
            struct Report: Encodable {
                let disk: Capacity
                let freeDiskBytes: Int64
                let memory: Capacity
                let load: [Double]
                let uptimeSeconds: Double
            }
            sayJSON(Report(disk: Capacity(used: disk.used, total: disk.total), freeDiskBytes: disk.free,
                           memory: Capacity(used: mem.used, total: mem.total), load: loads,
                           uptimeSeconds: ProcessInfo.processInfo.systemUptime))
            return
        }
        let memFraction = mem.total > 0 ? Double(mem.used) / Double(mem.total) : 0
        say(column(Style.bold("Disk"), 10) + bar(disk.usedFraction) + "  " + bytes(disk.used) + " of " + bytes(disk.total)
            + Style.dim(", " + bytes(disk.free) + " free"))
        say(column(Style.bold("Memory"), 10) + bar(memFraction) + "  " + bytes(mem.used) + " of " + bytes(mem.total))
        say(column(Style.bold("Load"), 10) + loads.map { String(format: "%.2f", $0) }.joined(separator: "  ")
            + Style.dim("  (1, 5, 15 min)"))
        say(column(Style.bold("Uptime"), 10) + uptimeText(ProcessInfo.processInfo.systemUptime))
    }

    static func memory() -> (used: Int64, total: Int64) {
        let total = Int64(ProcessInfo.processInfo.physicalMemory)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, total) }
        let page = Int64(vm_kernel_page_size)
        let used = (Int64(stats.active_count) + Int64(stats.wire_count) + Int64(stats.compressor_page_count)) * page
        return (used, total)
    }

    static func uptimeText(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        return d > 0 ? "\(d)d \(h)h \(m)m" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    // MARK: optimize

    static func optimize(_ o: Options) -> Int32 {
        let tasks = MaintenanceTask.all.filter(\.isAvailable)
        for t in tasks {
            say(column(t.title, 32) + Style.dim(t.detail) + (t.needsAdmin ? Style.yellow("  (asks for your password)") : ""))
        }
        guard o.yes else {
            say("\nDry run: nothing ran. Re-run with " + Style.cyan("--yes") + " to run them all.")
            return 0
        }
        var failed = 0
        for t in tasks {
            switch MaintenanceRunner.execute(t) {
            case .done:
                MaintenanceRunner.markRun(t.id)
                say(Style.green("done     ") + t.title)
            case .cancelled:
                say(Style.yellow("skipped  ") + t.title)
            case .failed(let why):
                failed += 1
                say(Style.red("failed   ") + t.title + Style.dim(" — " + why))
            }
        }
        return failed == 0 ? 0 : 1
    }
}
