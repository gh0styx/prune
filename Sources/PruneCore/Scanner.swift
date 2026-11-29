import Foundation
import CoreServices
import Darwin

/// Finds reclaimable files. Everything here is synchronous and meant to run off the main thread.
struct Scanner: Sendable {
    /// Optional live feedback for the scan screen (folders visited, current path).
    var progress: ScanProgress? = nil
    /// Folders to search for projects instead of the Settings choice (the CLI sets this from --root).
    var projectRootOverride: [URL]? = nil

    static var staleAfter: TimeInterval { TimeInterval(Prefs.staleDays) * 60 * 60 * 24 }

    let home = FileManager.default.homeDirectoryForCurrentUser

    // MARK: Projects (node_modules + build artifacts)

    static let defaultRootNames = [
        "Developer", "Projects", "Code", "dev", "src", "repos", "GitHub",
        "Sites", "work", "workspace", "Documents", "Desktop",
    ]

    private static let skipDirs: Set<String> = [
        "Library", "Applications", "Pods", "DerivedData", "vendor", "Movies", "Music", "Pictures",
    ]

    private static let jsArtifacts: Set<String> = [
        ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".angular", ".docusaurus",
    ]

    func projectRoots() -> [URL] {
        if let override = projectRootOverride {
            return override.filter { FileManager.default.fileExists(atPath: $0.path) }
        }
        var seen = Set<String>()
        var roots: [URL] = []
        let candidates = (Prefs.useDefaultFolders ? Self.defaultRootNames.map { home.appending(path: $0) } : [])
            + Prefs.extraFolders.map { URL(fileURLWithPath: $0) }
        for url in candidates {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let key = url.resolvingSymlinksInPath().path.lowercased()
            if seen.insert(key).inserted { roots.append(url) }
        }
        // Drop folders that sit inside another root so nothing is counted twice.
        func key(_ u: URL) -> String { u.resolvingSymlinksInPath().path.lowercased() }
        return roots.filter { r in
            !roots.contains { other in other != r && key(r).hasPrefix(key(other) + "/") }
        }
    }

    func scanProjects() -> [CleanItem] {
        var found: [(url: URL, category: CategoryID, kind: String)] = []
        for root in projectRoots() { walk(root, depth: 0, into: &found) }

        var sizes = [(unique: Int64, shared: Int64)](repeating: (0, 0), count: found.count)
        sizes.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: found.count) { i in
                buf[i] = Sizer.measure(found[i].url)
            }
        }

        // Each project's last git commit is a separate `git log` process. Run them in parallel instead of one
        // after another; the shared cache inside GitActivity is locked, so repos with several projects still ask once.
        let git = GitActivity(home: home)
        let wanted = found.indices.filter { sizes[$0].unique + sizes[$0].shared > 0 }
        var activity = [GitActivity.Activity](repeating: .init(date: nil, fromGit: false), count: found.count)
        activity.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: wanted.count) { k in
                let i = wanted[k]
                buf[i] = git.lastActivity(for: found[i].url.deletingLastPathComponent())
            }
        }
        var items: [CleanItem] = []
        for (i, f) in found.enumerated() where sizes[i].unique + sizes[i].shared > 0 {
            let project = f.url.deletingLastPathComponent()
            let last = activity[i].date
            let stale = last.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? false
            items.append(CleanItem(
                url: f.url, category: f.category, name: project.lastPathComponent, kind: f.kind,
                location: Fmt.tilde(project.path), size: sizes[i].unique, lastActivity: last,
                isStale: stale, shared: sizes[i].shared, reason: Self.projectReason(activity[i], stale: stale)))
        }
        return items
    }

    private static func projectReason(_ activity: GitActivity.Activity, stale: Bool) -> String {
        guard let date = activity.date else { return tr("No activity date — check before removing") }
        let when = Fmt.relative(date)
        if activity.fromGit {
            return stale ? trf("Last commit %@", when) : trf("Last commit %@ — still active", when)
        }
        return stale ? trf("No git commits — folder changed %@", when)
                     : trf("Folder changed %@ — still active", when)
    }

    private func walk(_ dir: URL, depth: Int, into found: inout [(url: URL, category: CategoryID, kind: String)]) {
        guard depth <= 8 else { return }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
        guard let children = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        progress?.tick(1, dir.path)
        let siblings = Set(children.map(\.lastPathComponent))

        for child in children {
            guard let v = try? child.resourceValues(forKeys: Set(keys)),
                  v.isDirectory == true, v.isSymbolicLink != true, v.isPackage != true else { continue }
            if IgnoreList.contains(child) { continue }
            let name = child.lastPathComponent

            if name == "node_modules" {
                found.append((child, .nodeModules, "node_modules" + Self.packageManager(siblings)))
                continue
            }
            if let kind = artifactKind(name: name, url: child, siblings: siblings) {
                found.append((child, .buildArtifacts, kind))
                continue
            }
            if name.hasPrefix(".") || Self.skipDirs.contains(name) { continue }
            walk(child, depth: depth + 1, into: &found)
        }
    }

    /// Which package manager installed a node_modules, judged by the lockfile next to it.
    static func packageManager(_ siblings: Set<String>) -> String {
        if siblings.contains("pnpm-lock.yaml") { return " · pnpm" }
        if siblings.contains("bun.lockb") || siblings.contains("bun.lock") { return " · bun" }
        if siblings.contains("yarn.lock") { return " · yarn" }
        if siblings.contains("package-lock.json") { return " · npm" }
        return ""
    }

    private func artifactKind(name: String, url: URL, siblings: Set<String>) -> String? {
        let gradle = siblings.contains("build.gradle") || siblings.contains("build.gradle.kts")
            || siblings.contains("settings.gradle") || siblings.contains("settings.gradle.kts")
        switch name {
        case _ where Self.jsArtifacts.contains(name) && siblings.contains("package.json"):
            return name
        case "target" where siblings.contains("Cargo.toml"):
            return "target · Rust"
        case let n where (n == ".venv" || n == "venv")
            && FileManager.default.fileExists(atPath: url.appending(path: "pyvenv.cfg").path):
            return "\(name) · Python"
        case "build" where gradle:
            return "build · Gradle"
        case ".gradle" where gradle:
            return ".gradle"
        default:
            return nil
        }
    }

    // MARK: Fixed locations

    func scanXcode() -> [CleanItem] {
        let dev = home.appending(path: "Library/Developer")
        var items: [CleanItem] = []
        for url in subdirectories(of: dev.appending(path: "Xcode/DerivedData")) {
            var parts = url.lastPathComponent.split(separator: "-")
            if parts.count > 1 { parts.removeLast() }
            items.append(item(url, .xcode, name: parts.joined(separator: "-"), kind: "DerivedData",
                              reason: tr("Build data — Xcode rebuilds it")))
        }
        for platform in ["iOS", "watchOS", "tvOS", "visionOS"] {
            for url in subdirectories(of: dev.appending(path: "Xcode/\(platform) DeviceSupport")) {
                items.append(item(url, .xcode, name: url.lastPathComponent, kind: "\(platform) DeviceSupport",
                                  reason: tr("Debug symbols — copied again when you connect the device")))
            }
        }
        items.append(item(dev.appending(path: "Xcode/Archives"), .xcode, name: tr("Archives"), kind: "Xcode",
                          reason: tr("Your build archives — check before removing")))
        items.append(item(dev.appending(path: "CoreSimulator/Caches"), .xcode, name: tr("Simulator caches"), kind: "CoreSimulator",
                          reason: tr("Cache — rebuilt when needed")))
        items.append(item(home.appending(path: "Library/Caches/com.apple.dt.Xcode"), .xcode, name: tr("Xcode cache"), kind: "Caches",
                          reason: tr("Cache — rebuilt when needed")))
        return items.filter { $0.size + $0.shared > 0 }
    }

    static let packageCachePaths: [(name: String, path: String)] = [
        ("npm", ".npm/_cacache"),
        ("pnpm store", "Library/pnpm/store"),
        ("pnpm cache", "Library/Caches/pnpm"),
        ("Yarn", "Library/Caches/Yarn"),
        ("Bun", ".bun/install/cache"),
        ("pip", "Library/Caches/pip"),
        ("uv", ".cache/uv"),
        ("Homebrew", "Library/Caches/Homebrew"),
        ("Cargo registry", ".cargo/registry/cache"),
        ("Gradle", ".gradle/caches"),
        ("CocoaPods", "Library/Caches/CocoaPods"),
        ("Go build", "Library/Caches/go-build"),
        ("Playwright browsers", "Library/Caches/ms-playwright"),
        ("Puppeteer browsers", ".cache/puppeteer"),
        ("Electron", "Library/Caches/electron"),
        ("node-gyp", "Library/Caches/node-gyp"),
        ("Deno", "Library/Caches/deno"),
    ]

    func scanPackageCaches() -> [CleanItem] {
        Self.packageCachePaths
            .map { item(home.appending(path: $0.path), .packageCaches, name: $0.name, kind: "~/" + $0.path,
                        reason: $0.name == "Go build" ? tr("Cache — rebuilt when needed") : tr("Cache — downloads again when needed")) }
            .filter { $0.size + $0.shared > 0 }
    }

    func scanAppCaches() -> [CleanItem] {
        let caches = home.appending(path: "Library/Caches")
        let excluded = Set(Self.packageCachePaths.compactMap { p -> String? in
            p.path.hasPrefix("Library/Caches/") ? String(p.path.dropFirst("Library/Caches/".count)) : nil
        })
        return subdirectories(of: caches)
            .filter { !excluded.contains($0.lastPathComponent) && !$0.lastPathComponent.hasPrefix("com.apple.") && !Messengers.claims($0) }
            .map { item($0, .appCaches, name: appName(for: $0.lastPathComponent), kind: $0.lastPathComponent,
                        reason: tr("Cache — the app rebuilds it")) }
            .filter { $0.size > 5_000_000 }
    }

    func scanLogs() -> [CleanItem] {
        let logs = home.appending(path: "Library/Logs")
        let children = (try? FileManager.default.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? []
        return children
            .map { item($0, .logs, name: $0.lastPathComponent, kind: "~/Library/Logs",
                        reason: tr("Diagnostic log — apps write new ones")) }
            .filter { $0.size > 1_000_000 }
    }

    // MARK: Docker

    static let dockerPaths = [
        "/opt/homebrew/bin/docker", "/usr/local/bin/docker", "~/.docker/bin/docker", "~/.orbstack/bin/docker",
        "/Applications/Docker.app/Contents/Resources/bin/docker",
    ]

    static func dockerBinary() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return dockerPaths.map { $0.replacingOccurrences(of: "~", with: home) }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func scanDocker() -> (status: DockerStatus, items: [CleanItem]) {
        guard let docker = Self.dockerBinary() else { return (.notInstalled, []) }
        guard let out = Shell.run(docker, ["system", "df", "--format", "{{.Type}}\t{{.TotalCount}}\t{{.Reclaimable}}"]) else {
            return (.notRunning, [])
        }
        let actions: [String: (name: String, kind: String, args: [String], reason: String)] = [
            "Images": ("Unused images", "images", ["image", "prune", "-a", "-f"],
                       "No container uses them — pulled again when needed"),
            "Build Cache": ("Build cache", "build cache", ["builder", "prune", "-a", "-f"],
                            "Cache — rebuilt on the next build"),
            "Containers": ("Stopped containers", "containers", ["container", "prune", "-f"],
                           "May hold data — check before removing"),
            // No -a: only anonymous volumes. Named volumes (databases!) are never pruned.
            "Local Volumes": ("Unused anonymous volumes", "volumes", ["volume", "prune", "-f"],
                              "Volumes can hold databases — check before removing"),
        ]
        var items: [CleanItem] = []
        for line in out.split(separator: "\n") {
            let cols = line.split(separator: "\t").map(String.init)
            guard cols.count == 3, let a = actions[cols[0]] else { continue }
            let size = Self.parseDockerSize(cols[2])
            guard size > 0 else { continue }
            items.append(CleanItem(
                url: URL(string: "docker://\(a.kind.replacingOccurrences(of: " ", with: "-"))")!,
                category: .docker, name: tr(a.name), kind: a.kind, location: trf("%@ total", cols[1]) + " · docker \(a.args.prefix(2).joined(separator: " "))",
                size: size, lastActivity: nil, isStale: false, command: [docker] + a.args, reason: tr(a.reason)))
        }
        return (.running, items)
    }

    /// "4.21GB (85%)" -> 4_210_000_000
    static func parseDockerSize(_ s: String) -> Int64 {
        let token = s.split(separator: " ").first.map(String.init) ?? ""
        let digits = token.prefix { "0123456789.".contains($0) }
        let unit = token.dropFirst(digits.count).uppercased()
        let mult: Double = switch unit {
        case "KB": 1e3
        case "MB": 1e6
        case "GB": 1e9
        case "TB": 1e12
        default: 1
        }
        return Int64((Double(digits) ?? 0) * mult)
    }

    // MARK: Helpers

    private func item(_ url: URL, _ category: CategoryID, name: String, kind: String, reason: String) -> CleanItem {
        progress?.tick(1, url.path)
        let m = FileManager.default.fileExists(atPath: url.path) ? Sizer.measure(url) : (unique: Int64(0), shared: Int64(0))
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return CleanItem(url: url, category: category, name: name, kind: kind,
                         location: Fmt.tilde(url.deletingLastPathComponent().path), size: m.unique,
                         lastActivity: modified,
                         isStale: modified.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? false,
                         shared: m.shared, reason: reason)
    }

    private func subdirectories(of url: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
    }

    private func appName(for bundleID: String) -> String {
        guard bundleID.contains("."),
              let app = (LSCopyApplicationURLsForBundleIdentifier(bundleID as CFString, nil)?
                  .takeRetainedValue() as? [URL])?.first else { return bundleID }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }
}

enum Shell {
    /// Runs a command and reports its exit status and stderr, so a failure can say what went wrong.
    static func capture(_ path: String, _ args: [String], timeout: TimeInterval = 600) -> (status: Int32, error: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (p.terminationStatus, text)
    }

    /// Runs a binary and returns stdout, or nil on a non-zero exit or after `timeout` seconds
    /// (a stuck `docker` must never freeze scanning or cleaning).
    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 30) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
    }
}

enum Sizer {
    private static let linkCountKey = URLResourceKey("NSURLLinkCountKey")
    private static let keys: Set<URLResourceKey> = [
        .isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, linkCountKey, .fileResourceIdentifierKey,
    ]

    /// Total allocated size.
    static func size(of url: URL) -> Int64 { let m = measure(url); return m.unique + m.shared }

    /// Bytes of an APFS file that are not shared with a clone (pnpm on macOS clones from its store,
    /// so most of node_modules is shared). Nil when the volume can't tell.
    static func privateSize(_ path: String) -> Int64? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buf = [UInt8](repeating: 0, count: 32)
        guard getattrlist(path, &list, &buf, buf.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0 else { return nil }
        return buf.withUnsafeBytes { raw in
            raw.load(as: UInt32.self) >= 12 ? raw.loadUnaligned(fromByteOffset: 4, as: Int64.self) : nil
        }
    }

    /// Splits a folder's size into bytes removing it would actually free (`unique`) and bytes that stay
    /// because they are shared (`shared`): hard links that also live elsewhere, and APFS clone blocks
    /// shared with another file (pnpm's node_modules and its store). A hard-linked file whose every
    /// link sits inside `url` still counts as unique.
    static func measure(_ url: URL) -> (unique: Int64, shared: Int64) {
        func size(_ v: URLResourceValues) -> Int64 { Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0) }
        func links(_ v: URLResourceValues) -> Int { (v.allValues[linkCountKey] as? Int) ?? 1 }

        if let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true {
            if links(v) > 1 { return (0, size(v)) }
            let own = min(privateSize(url.path) ?? size(v), size(v))
            return (own, size(v) - own)
        }
        guard let e = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: Array(keys), options: [],
            errorHandler: { _, _ in true }) else { return (0, 0) }
        var unique: Int64 = 0
        var shared: Int64 = 0
        var linked: [AnyHashable: (seen: Int, links: Int, size: Int64)] = [:]
        while let f = e.nextObject() as? URL {
            guard let v = try? f.resourceValues(forKeys: keys), v.isRegularFile == true else { continue }
            let n = links(v)
            if n > 1, let id = v.fileResourceIdentifier as? AnyHashable {
                let prev = linked[id]
                linked[id] = ((prev?.seen ?? 0) + 1, n, size(v))
            } else {
                let total = size(v)
                let own = min(privateSize(f.path) ?? total, total)
                unique += own
                shared += total - own
            }
        }
        for entry in linked.values {
            if entry.seen >= entry.links { unique += entry.size } else { shared += entry.size }
        }
        return (unique, shared)
    }
}

/// Last commit time of the git repo a project lives in, falling back to the folder's modification date.
final class GitActivity: @unchecked Sendable {
    /// When a project last changed, and whether that is its last commit or only the folder's date.
    struct Activity: Sendable {
        let date: Date?
        let fromGit: Bool
    }

    private let home: URL
    private var cache: [String: Activity] = [:]
    private let lock = NSLock()

    init(home: URL) { self.home = home }

    func lastActivity(for project: URL) -> Activity {
        var dir = project
        while dir.path.count > home.path.count {
            if FileManager.default.fileExists(atPath: dir.appending(path: ".git").path) {
                lock.lock()
                let known = cache[dir.path]
                lock.unlock()
                if let cached = known { return cached }
                let commit = commitDate(dir)
                let result = Activity(date: commit ?? modified(project), fromGit: commit != nil)
                lock.lock()
                cache[dir.path] = result
                lock.unlock()
                return result
            }
            dir = dir.deletingLastPathComponent()
        }
        return Activity(date: modified(project), fromGit: false)
    }

    private func modified(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private func commitDate(_ repo: URL) -> Date? {
        guard let out = Shell.run("/usr/bin/git", ["-C", repo.path, "log", "-1", "--format=%ct"], timeout: 5),
              let s = Optional(out.trimmingCharacters(in: .whitespacesAndNewlines)),
              let t = TimeInterval(s) else { return nil }
        return Date(timeIntervalSince1970: t)
    }
}

enum Trasher {
    /// Refuses anything outside the home folder or too close to its root.
    /// `leftover` additionally allows a single entry directly inside one of the ~/Library folders where
    /// apps keep data; only the uninstall flow sets it, for files it matched to that app.
    static func isSafe(_ url: URL, leftover: Bool = false, checkFirst: Bool = false) -> Bool {
        // Excluded items, and folders that hold one, are never removed, by either front end.
        if IgnoreList.protects(url) { return false }
        // Check-first folders (editor extensions, app archives, models) are allowed only inside their own folders.
        if checkFirst {
            let p = url.resolvingSymlinksInPath().standardizedFileURL.path
            return SystemData.checkFirstRoots.contains { p == $0 || p.hasPrefix($0 + "/") }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        // Resolve symlinks first: /Volumes/Macintosh HD points back at the startup disk.
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        // Files on other disks (external SSDs, USB sticks), but never their hidden system folders.
        if path.hasPrefix("/Volumes/") {
            let parts = path.dropFirst("/Volumes/".count).split(separator: "/")
            return parts.count >= 2 && !parts[1].hasPrefix(".")
        }
        // Whole apps in /Applications can go to the Trash too.
        if path.hasPrefix("/Applications/") && path.hasSuffix(".app")
            && path.dropFirst("/Applications/".count).split(separator: "/").count == 1 { return true }
        // Browser code-sign clones in the per-user temp folder: /private/var/folders/xx/yyy/X/<bundle>.code_sign_clone
        // /var is a firmlink, so symlink resolution can leave it as /var; compare the same way either way.
        let comps = (path.hasPrefix("/var/") ? "/private" + path : path).split(separator: "/").map(String.init)
        if comps.count == 7, comps[0] == "private", comps[1] == "var", comps[2] == "folders", comps[5] == "X",
           comps[6].hasSuffix(".code_sign_clone") {
            return !SystemData.isRunning(bundle: String(comps[6].dropLast(".code_sign_clone".count)))
        }
        guard path.hasPrefix(home + "/") else { return false }
        let rel = String(path.dropFirst(home.count + 1))
        let parts = rel.split(separator: "/")
        guard parts.count >= 2 else { return false }
        // Inside ~/Library only rebuildable places are allowed. iCloud Drive (Mobile Documents),
        // Mail, Messages, Containers, Preferences, Keychains… are refused unless uninstalling.
        if parts[0] == "Library" {
            if leftover, parts.count == 3, Scanner.leftoverDirs.contains(String(parts[1])) { return true }
            // A user launch agent (one plist) flagged by the security check.
            if parts.count == 3, parts[1] == "LaunchAgents", rel.hasSuffix(".plist") { return true }
            let allowed = ["Library/Caches/", "Library/Logs/", "Library/Developer/", "Library/pnpm/",
                           "Library/Application Support/MobileSync/Backup/",
                           "Library/Containers/com.apple.mail/Data/Library/Mail Downloads/",
                           "Library/Mail Downloads/"]
            if Messengers.isCachePath(rel) { return true }
            // Caches an app keeps in its own group container: Library/Group Containers/<id>/Library/Caches/…
            if parts.count >= 5, parts[1] == "Group Containers", parts[3] == "Library", parts[4] == "Caches" { return true }
            // Electron and Chromium caches directly under ~/Library/Application Support/<app>/.
            if parts.count == 4, parts[1] == "Application Support", SystemData.appCacheFolders.contains(String(parts[3])) { return true }
            return allowed.contains { rel.hasPrefix($0) } && parts.count >= 3
        }
        return true
    }

    struct Result: Sendable {
        var freed: Int64 = 0
        var trashed = Set<String>()
        var entry: HistoryEntry
        /// Command items that did not run, with the reason and what the user can do about it.
        var failures: [Failure] = []
    }

    struct Failure: Sendable {
        let name: String
        let reason: String
        var hint: String? = nil
        /// The item's id, so the UI can mark the row that was not removed.
        var id: String? = nil
        /// The file system refused (permissions, not a protected system item): the cleaner may retry with
        /// administrator rights.
        var needsAdmin = false
        /// A System Settings pane that fixes the refusal, shown as a button next to the message.
        var settingsURL: String? = nil
    }

    /// The command that clears one command item, and a hint when the failure is about permissions.
    static func commandHint(for item: CleanItem) -> String? {
        guard let command = item.command, command.contains("deletelocalsnapshots"), let stamp = command.last else { return nil }
        return trf("Needs an administrator. Run in Terminal: %@", "sudo tmutil deletelocalsnapshots \(stamp)")
    }

    /// True when macOS refused the move because of file permissions (not a missing file or a full disk).
    static func isPermissionDenied(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let e = current {
            if e.domain == NSCocoaErrorDomain && e.code == NSFileWriteNoPermissionError { return true }
            if e.domain == NSPOSIXErrorDomain && (e.code == Int(EACCES) || e.code == Int(EPERM)) { return true }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    static func trash(_ items: [CleanItem]) -> Result {
        var result = Result(entry: HistoryEntry(date: Date(), items: []))
        // The list may have changed in the other front end since this one read it.
        IgnoreList.reload()
        for item in items {
            // Checked first, because command items never reach `isSafe`.
            if !item.reportOnly && IgnoreList.protects(item.url) {
                result.failures.append(Failure(name: item.name, reason: tr("In your never-clean list, or holds something that is."),
                                               hint: tr("Change the list in Settings › Scanning."), id: item.id))
                continue
            }
            if let command = item.command, let bin = command.first {
                let run = Shell.capture(bin, Array(command.dropFirst()), timeout: 600)
                if run.status == 0 {
                    result.freed += item.size
                    result.trashed.insert(item.id)
                    result.entry.items.append(HistoryItem(name: item.name, kind: item.kind, originalPath: "docker",
                                                          trashPath: nil, size: item.size, state: .pruned))
                } else {
                    let reason = run.error.isEmpty ? trf("command exited with code %lld", Int64(run.status)) : run.error
                    result.failures.append(Failure(name: item.name, reason: reason, hint: commandHint(for: item), id: item.id))
                }
                continue
            }
            // Report-only items show their size and nothing more; Prune never removes them, and says so
            // instead of skipping them silently. The reason line already says where they are removed.
            guard !item.reportOnly else {
                result.failures.append(Failure(name: item.name, reason: tr("Prune only reports this. It is not removed."),
                                               hint: item.reason.isEmpty ? item.location : item.reason, id: item.id))
                continue
            }
            guard isSafe(item.url, leftover: item.isLeftover, checkFirst: item.checkFirst) else {
                result.failures.append(Failure(name: item.name, reason: tr("Outside the folders Prune cleans."), id: item.id))
                continue
            }
            do {
                var moved: NSURL?
                try FileManager.default.trashItem(at: item.url, resultingItemURL: &moved)
                result.freed += item.size
                result.trashed.insert(item.id)
                result.entry.items.append(HistoryItem(name: item.name, kind: item.kind, originalPath: item.url.path,
                                                      trashPath: (moved as URL?)?.path, size: item.size, state: .inTrash))
            } catch {
                NSLog("Prune: could not trash \(item.url.path): \(error)")
                // Permission denied: the caller retries this item with administrator rights (AdminTrash).
                let denied = isPermissionDenied(error)
                result.failures.append(Failure(name: item.name,
                                               reason: denied ? tr("Needs an administrator to remove.") : error.localizedDescription,
                                               hint: denied ? tr("Prune will ask for your administrator password to try again.") : nil,
                                               id: item.id,
                                               needsAdmin: denied))
            }
        }
        return result
    }
}
