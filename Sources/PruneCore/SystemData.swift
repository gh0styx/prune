import Foundation

/// The parts of macOS "System Data" that Prune can find.
///
/// Two kinds of items come out of here:
/// - removable items (Time Machine local snapshots, caches inside Group Containers) go through the same
///   rules as every other item: official commands or the Trash, and only after confirmation;
/// - report-only items (VM disks, simulator runtimes, system logs, per-user caches) carry their size so
///   the user can see where the space goes. Prune never removes them: `reportOnly` items are refused by
///   the Trash step, and their size is kept out of the reclaimable total.
enum SystemData {
    static func scan() -> [CleanItem] {
        // Simulator runtimes are removable when Xcode's simctl can list them; otherwise they stay report-only.
        let runtimes = simulatorRuntimeItems()
        return snapshotItems() + groupContainerCaches() + appSupportCaches() + containerCaches() + codeSignCloneItems()
            + runtimes + trashItems() + checkFirstItems() + largeSupportFolders() + leftoverContainerItems()
            + reportOnlyItems(hideSimulatorVolumes: !runtimes.isEmpty)
    }

    // MARK: Trash

    /// The user's Trash as one removable row. Its size only comes back once the Trash is emptied, so the
    /// row shows what Emptying would free. Finder empties it, so items that are still needed stay restorable
    /// until the user confirms. Prune never deletes Trash files itself.
    static func trashItems() -> [CleanItem] {
        let trash = home.appending(path: ".Trash")
        guard FileManager.default.fileExists(atPath: trash.path) else { return [] }
        let m = Sizer.measure(trash)
        let bytes = m.unique + m.shared
        guard bytes > minimumBytes else { return [] }
        return [CleanItem(
            url: trash, category: .systemData, name: tr("Trash"), kind: "Trash",
            location: Fmt.tilde(trash.path),
            size: bytes, lastActivity: nil, isStale: false,
            command: ["/usr/bin/osascript", "-e", "tell application \"Finder\" to empty the trash"],
            reason: tr("Emptied by Finder — this can't be undone"))]
    }

    // MARK: Simulator runtimes

    /// Installed Xcode simulator runtimes from `xcrun simctl runtime list -j`. Each one is removed with
    /// `xcrun simctl runtime delete <identifier>`, which Xcode can download again. Returns nothing when the
    /// JSON is not in the expected shape, so the report-only row stays as the fallback.
    static func simulatorRuntimeItems() -> [CleanItem] {
        guard let out = Shell.run("/usr/bin/xcrun", ["simctl", "runtime", "list", "-j"], timeout: 30),
              let data = out.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return json.compactMap { key, value -> CleanItem? in
            guard let info = value as? [String: Any] else { return nil }
            let identifier = (info["identifier"] as? String) ?? key
            guard let bytes = (info["sizeBytes"] as? NSNumber)?.int64Value, bytes > minimumBytes else { return nil }
            let name = (info["name"] as? String) ?? identifier
            return CleanItem(
                url: URL(fileURLWithPath: "/simulator-runtime/" + identifier), category: .systemData,
                name: name, kind: "Simulator runtime",
                location: "xcrun simctl",
                size: bytes, lastActivity: nil, isStale: false,
                command: ["/usr/bin/xcrun", "simctl", "runtime", "delete", identifier],
                reason: tr("Simulator runtime — Xcode can download it again"))
        }
        .sorted { $0.size > $1.size }
    }

    // MARK: Browser code-sign clones

    /// Temp copies of browser apps that Chromium makes for update checks, in /private/var/folders/xx/yyy/X.
    /// Chromium cleans them up itself; they are regenerated when needed. Prune removes one only when its
    /// browser is not running, and moves it to the Trash, so it can be restored.
    static func codeSignCloneItems() -> [CleanItem] {
        let suffix = ".code_sign_clone"
        guard let cache = darwinDirectory("DARWIN_USER_CACHE_DIR") else { return [] }
        let x = URL(fileURLWithPath: cache).deletingLastPathComponent().appending(path: "X")
        return children(of: x).compactMap { clone -> CleanItem? in
            let name = clone.lastPathComponent
            guard name.hasSuffix(suffix) else { return nil }
            let bundle = String(name.dropLast(suffix.count))
            let running = isRunning(bundle: bundle)
            // The clone's files are hard-linked to each other, so Sizer would count most of them as shared.
            // du counts each file once, which is what the clone takes up (a few executables also live in the app).
            guard let bytes = duSize(clone.path), bytes > minimumBytes else { return nil }
            let modified = (try? clone.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return CleanItem(
                url: clone, category: .systemData, name: bundle, kind: "Browser code-sign clone",
                location: "/private/var/folders/…/X",
                size: bytes, lastActivity: modified,
                isStale: modified.map { Date().timeIntervalSince($0) > Scanner.staleAfter } ?? false,
                reportOnly: running,
                reason: running ? trf("Quit %@ first", bundle) : tr("Temporary browser copy — made again when needed"))
        }
    }

    /// True when `lsappinfo` knows a running app with this bundle identifier.
    static func isRunning(bundle: String) -> Bool {
        guard let out = Shell.run("/usr/bin/lsappinfo", ["find", "bundleid=\(bundle)"], timeout: 10) else { return false }
        return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Ignore floor for items that are too small to be worth a row.
    private static let minimumBytes: Int64 = 5_000_000

    // MARK: Time Machine local snapshots

    /// `tmutil listlocalsnapshots /` prints lines such as `com.apple.TimeMachine.2026-11-22-120000.local`.
    /// macOS does not report their size, so the row shows none and the freed space is not added up.
    static func snapshotItems() -> [CleanItem] {
        guard let out = Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"]) else { return [] }
        let prefix = "com.apple.TimeMachine."
        let suffix = ".local"
        return out.split(separator: "\n").compactMap { line -> CleanItem? in
            let name = line.trimmingCharacters(in: .whitespaces)
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
            let stamp = String(name.dropFirst(prefix.count).dropLast(suffix.count))
            guard !stamp.isEmpty, let url = URL(string: "snapshot://\(stamp)") else { return nil }
            return CleanItem(
                url: url, category: .systemData,
                name: trf("Time Machine snapshot %@", stamp), kind: "snapshot",
                location: "tmutil",
                size: 0, lastActivity: nil, isStale: false,
                command: ["/usr/bin/tmutil", "deletelocalsnapshots", stamp],
                reason: tr("Size unknown. macOS also removes snapshots when it needs space."))
        }
    }

    // MARK: Group Container caches

    /// Caches apps keep in ~/Library/Group Containers/<id>/Library/Caches. Messenger caches are
    /// skipped here because the messenger category already covers them.
    static func groupContainerCaches() -> [CleanItem] {
        children(of: home.appending(path: "Library/Group Containers")).compactMap { container -> CleanItem? in
            let id = container.lastPathComponent
            let caches = container.appending(path: "Library/Caches")
            guard !Messengers.claims(caches), FileManager.default.fileExists(atPath: caches.path) else { return nil }
            let item = measured(caches, name: id, kind: "Group Container cache",
                                location: "~/Library/Group Containers", reason: tr("Cache — the app rebuilds it"))
            return item.size > minimumBytes ? item : nil
        }
    }

    // MARK: Electron and Chromium caches

    /// Cache folders Electron, Chromium and VS Code apps keep directly under ~/Library/Application Support/<app>/.
    /// Each one is rebuilt when the app next starts. Only these exact names are ever removed.
    static let appCacheFolders: Set<String> = [
        "Cache", "Code Cache", "GPUCache", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache",
        // VS Code and Cursor: compiled extension data and downloaded extension packages, fetched again on demand.
        "CachedData", "CachedExtensionVSIXs",
    ]

    /// Virtual machine images that an app downloads again when it needs them (Claude's sandbox images).
    static let rebuildableVMFolders: [String: [String]] = ["Claude": ["vm_bundles"]]

    /// Caches that sandboxed apps keep in their own container (~/Library/Containers/<id>/Data/Library/Caches).
    /// Each app rebuilds them when it needs them.
    static func containerCaches() -> [CleanItem] {
        let root = home.appending(path: "Library/Containers")
        var items: [CleanItem] = []
        for container in children(of: root) {
            let caches = container.appending(path: "Data/Library/Caches")
            guard !Messengers.claims(caches), FileManager.default.fileExists(atPath: caches.path) else { continue }
            let item = measured(caches, name: "\(container.lastPathComponent) · Caches", kind: "App cache",
                                location: "~/Library/Containers/\(container.lastPathComponent)",
                                reason: tr("Cache — the app rebuilds it"))
            if item.size > minimumBytes { items.append(item) }
        }
        return items
    }

    static func appSupportCaches() -> [CleanItem] {
        let root = home.appending(path: "Library/Application Support")
        var items: [CleanItem] = []
        for app in children(of: root) {
            let appName = app.lastPathComponent
            for folder in appCacheFolders.sorted() {
                let url = app.appending(path: folder)
                guard !Messengers.claims(url), FileManager.default.fileExists(atPath: url.path) else { continue }
                let item = measured(url, name: "\(appName) · \(folder)", kind: "App cache",
                                    location: "~/Library/Application Support/\(appName)",
                                    reason: tr("Cache — the app rebuilds it"))
                if item.size > minimumBytes { items.append(item) }
            }
            for folder in rebuildableVMFolders[appName] ?? [] {
                let url = app.appending(path: folder)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let item = measured(url, name: "\(appName) · \(folder)", kind: tr("VM images"),
                                    location: "~/Library/Application Support/\(appName)",
                                    reason: tr("Cache — downloads again when needed"))
                if item.size > minimumBytes { items.append(item) }
            }
        }
        return items
    }


    // MARK: Check first

    /// Folders the user may choose to remove, unselected by default. The paths are the only ones Prune allows
    /// for these items, so nothing else under the home folder is touched through this list.
    static let checkFirstPlaces: [(path: String, name: String, kind: String, hint: String)] = [
        (".cursor", "Cursor data", "App data", "Check before removing: Cursor extensions and settings"),
        (".claude", "Claude Code data", "App data", "Check before removing: Claude Code sessions and settings"),
        (".vscode/extensions", "VS Code extensions", "App data", "Check before removing: extensions come back from the marketplace"),
        (".local", "Local tools", "Tools", "Check before removing: tools installed with pipx or uv"),
        (".ollama/models", "Ollama models", "AI models", "Check before removing: models come back with ollama pull"),
        (".cache/codex-runtimes", "Codex runtimes", "Tool runtimes", "Check before removing: the Codex tool downloads them again"),
        ("Library/Developer/Xcode/Archives", "Xcode archives", "Archives", "Check before removing: your build archives"),
        ("Library/Application Support/Cursor/snapshots", "Cursor snapshots", "App data", "Check before removing: may hold edits you can still undo"),
        ("Library/Application Support/Claude/scratch-workspaces", "Claude scratch workspaces", "App data", "Check before removing: may hold work from agent sessions"),
    ]

    /// Absolute paths the check-first items may be removed from: the fixed places above, and the folders
    /// of apps in Application Support, Containers and Group Containers (for large folders and leftovers).
    static var checkFirstRoots: [String] {
        checkFirstPlaces.map { home.appending(path: $0.path).path }
            + ["Library/Application Support", "Library/Containers", "Library/Group Containers", "Library/Caches",
               "Library/Preferences", "Library/Saved Application State", "Library/HTTPStorages", "Library/WebKit",
               "Library/Logs"]
                .map { home.appending(path: $0).path }
    }

    /// Folders in Application Support that are big (over 500 MB) and hold no cache the cleaner already offers.
    /// Shown as check-first: an app's data may be settings or sessions.
    static func largeSupportFolders() -> [CleanItem] {
        let root = home.appending(path: "Library/Application Support")
        let known = checkFirstPlaces.map { home.appending(path: $0.path).path }
        var items: [CleanItem] = []
        for app in children(of: root) {
            let path = app.path
            // Skip folders that hold one of the fixed places, or that hold caches already offered above.
            if known.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) { continue }
            let holdsCache = appCacheFolders.contains { FileManager.default.fileExists(atPath: app.appending(path: $0).path) }
            if holdsCache { continue }
            let item0 = measured(app, name: app.lastPathComponent, kind: tr("App data"),
                                 location: "~/Library/Application Support",
                                 reason: tr("Check before removing: this app's data, settings or sessions"))
            var item = item0
            item.checkFirst = true
            if item.size > 500 * 1024 * 1024 { items.append(item) }
        }
        return items
    }

    /// Installed apps' bundle identifiers, read from the apps in the usual folders.
    static func installedBundleIDs() -> Set<String> {
        var ids = Set<String>()
        let folders = ["/Applications", "/System/Applications", home.appending(path: "Applications").path, "/Applications/Utilities"]
        for folder in folders {
            for app in children(of: URL(fileURLWithPath: folder)) where app.pathExtension == "app" {
                if let id = Bundle(url: app)?.bundleIdentifier { ids.insert(id.lowercased()) }
            }
        }
        return ids
    }

    /// Leftovers of apps that are no longer installed, found by their bundle identifier in the places apps
    /// leave data: Containers, Group Containers, Caches, Preferences, Saved Application State, HTTPStorages,
    /// WebKit and Logs. Grouped by identifier, so one app's leftovers show together. Check-first.
    static func leftoverContainerItems() -> [CleanItem] {
        let installed = installedBundleIDs()
        let places: [(folder: String, kind: String)] = [
            ("Library/Containers", tr("Container")),
            ("Library/Group Containers", tr("Group container")),
            ("Library/Caches", tr("Cache")),
            ("Library/Preferences", tr("Preferences")),
            ("Library/Saved Application State", tr("Saved state")),
            ("Library/HTTPStorages", tr("Web storage")),
            ("Library/WebKit", tr("WebKit data")),
            ("Library/Logs", tr("Logs")),
        ]
        // Bundle identifier from a file or folder name: drops "group.", a ".plist" or ".savedState" suffix.
        func identifier(_ name: String) -> String {
            var id = name.lowercased()
            if id.hasPrefix("group.") { id = String(id.dropFirst(6)) }
            for suffix in [".plist", ".savedstate"] where id.hasSuffix(suffix) { id = String(id.dropLast(suffix.count)) }
            return id
        }
        var groups: [String: [(url: URL, kind: String)]] = [:]
        for place in places {
            for entry in children(of: home.appending(path: place.folder)) {
                let raw = entry.lastPathComponent
                let id = identifier(raw)
                guard id.contains("."), !id.hasPrefix("com.apple."), !id.contains(".apple."),
                      !id.hasPrefix("apple.") else { continue }
                // Still installed: the identifier, or a name that contains it, belongs to an app on this Mac.
                if installed.contains(where: { id == $0 || id.contains($0) || $0.contains(id) }) { continue }
                groups[id, default: []].append((entry, place.kind))
            }
        }
        var items: [CleanItem] = []
        for (id, members) in groups {
            let measuredMembers = members.map { member -> CleanItem in
                measured(member.url, name: "\(id) · \(member.kind)", kind: tr("Leftover from an app"),
                         location: Fmt.tilde(member.url.deletingLastPathComponent().path),
                         reason: tr("Check before removing: the app is no longer installed"))
            }
            // A group is shown only when it is worth it; its members are removed together when ticked.
            guard measuredMembers.reduce(0, { $0 + $1.size }) > 50 * 1024 * 1024 else { continue }
            for var item in measuredMembers {
                item.checkFirst = true
                if item.size > 0 { items.append(item) }
            }
        }
        return items.sorted { $0.name < $1.name }
    }

    static func checkFirstItems() -> [CleanItem] {
        checkFirstPlaces.compactMap { place -> CleanItem? in
            let url = home.appending(path: place.path)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            var item = measured(url, name: place.name, kind: place.kind, location: Fmt.tilde(url.path), reason: tr(place.hint))
            item.checkFirst = true
            return item.size > minimumBytes ? item : nil
        }
    }

    // MARK: Report only

    /// Big System Data pieces Prune shows but never removes. The hint says who owns the removal.
    static func reportOnlyItems(hideSimulatorVolumes: Bool = false) -> [CleanItem] {
        let darwinCache = darwinDirectory("DARWIN_USER_CACHE_DIR")
        let darwinTemp = darwinDirectory("DARWIN_USER_TEMP_DIR")
        let places: [(path: String?, name: String, kind: String, hint: String)] = [
            (home.appending(path: "Library/Containers/com.docker.docker").path, "Docker Desktop disk", "VM disk",
             "Clean inside Docker Desktop (Troubleshoot)"),
            (home.appending(path: ".orbstack").path, "OrbStack data", "VM disk", "Remove inside OrbStack"),
            (home.appending(path: "OrbStack").path, "OrbStack files", "VM disk", "Remove inside OrbStack"),
            (home.appending(path: "Parallels").path, "Parallels VMs", "VM disk", "Remove VMs in Parallels Desktop"),
            (home.appending(path: "Library/Containers/com.utmapp.UTM/Data/Documents").path, "UTM VMs", "VM disk",
             "Remove VMs in UTM"),
            (home.appending(path: "VirtualBox VMs").path, "VirtualBox VMs", "VM disk", "Remove VMs in VirtualBox"),
            (home.appending(path: "Virtual Machines.localized").path, "VMware Fusion VMs", "VM disk",
             "Remove VMs in VMware Fusion"),
            ("/Library/Developer/CoreSimulator/Volumes", "Simulator runtimes", "CoreSimulator",
             "Remove in Xcode › Settings › Platforms"),
            ("/Library/Developer/CoreSimulator/Caches", "Simulator system caches", "CoreSimulator",
             "Needs admin. Xcode rebuilds them."),
            ("/Library/Updates", "macOS update leftovers", "Software Update", "Installers left by macOS updates. Needs admin."),
            ("/private/var/log", "System logs", "Logs", "Needs admin"),
            ("/Library/Logs", "System library logs", "Logs", "Needs admin"),
            (darwinCache, "Per-user system caches", "System caches",
             "macOS rebuilds these. Prune does not remove them."),
            (darwinTemp, "Per-user temporary files", "System temp",
             "Temporary files of running apps. Prune does not remove them."),
        ]
        return places.compactMap { place -> CleanItem? in
            if hideSimulatorVolumes, place.name == "Simulator runtimes" { return nil }
            guard let path = place.path, FileManager.default.fileExists(atPath: path) else { return nil }
            let item = measured(URL(fileURLWithPath: path), name: place.name, kind: place.kind,
                                location: Fmt.tilde(path), reason: tr(place.hint), reportOnly: true)
            return item.size > minimumBytes ? item : nil
        }
    }

    // MARK: Helpers

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    private static func children(of url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
    }

    /// `getconf DARWIN_USER_CACHE_DIR` and friends: the per-user folders under /private/var/folders.
    private static func darwinDirectory(_ key: String) -> String? {
        guard let out = Shell.run("/usr/bin/getconf", [key]) else { return nil }
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    private static func measured(_ url: URL, name: String, kind: String, location: String, reason: String,
                                 reportOnly: Bool = false) -> CleanItem {
        var m = Sizer.measure(url)
        // Sizer walks file by file and can come back empty for disk-image volumes; du counts them.
        if reportOnly, m.unique + m.shared == 0, let bytes = duSize(url.path) { m = (bytes, 0) }
        // Report rows show what the folder takes up, hard-linked files included (Sizer counts those as shared).
        if reportOnly { m = (m.unique + m.shared, 0) }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return CleanItem(url: url, category: .systemData, name: name, kind: kind, location: location,
                         size: m.unique, lastActivity: modified,
                         isStale: modified.map { Date().timeIntervalSince($0) > Scanner.staleAfter } ?? false,
                         shared: m.shared, reportOnly: reportOnly, reason: reason)
    }

    /// Allocated size in bytes from `du -sk`, or nil when du prints nothing. du exits non-zero when it
    /// meets a folder it may not read, but its total is still right, so the exit status is ignored.
    private static func duSize(_ path: String) -> Int64? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        p.arguments = ["-sk", path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        guard let kb = text.split(whereSeparator: { $0 == "\t" || $0 == " " }).first.flatMap({ Int64($0) }) else { return nil }
        return kb * 1024
    }
}
