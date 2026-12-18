import Foundation

// MARK: Downloads, iPhone backups, simulators

extension Scanner {
    static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "zip", "xip", "iso", "app"]
    static let downloadsStaleAfter: TimeInterval = 60 * 60 * 24 * 90

    /// Top-level items in ~/Downloads: installers of any age, and anything untouched for 90+ days.
    func scanDownloads() -> [CleanItem] {
        let downloads = home.appending(path: "Downloads")
        let keys: [URLResourceKey] = [.contentModificationDateKey, .addedToDirectoryDateKey, .contentAccessDateKey]
        let children = (try? FileManager.default.contentsOfDirectory(
            at: downloads, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        var items: [CleanItem] = []
        for url in children {
            let v = try? url.resourceValues(forKeys: Set(keys))
            // The most recent of added / modified / opened: a file you opened last week isn't stale.
            let last = [v?.addedToDirectoryDate, v?.contentModificationDate, v?.contentAccessDate].compactMap { $0 }.max()
            let age = last.map { Date().timeIntervalSince($0) } ?? 0
            let ext = url.pathExtension.lowercased()
            let installer = Self.installerExtensions.contains(ext)
            guard installer || age > Self.downloadsStaleAfter else { continue }
            let m = Sizer.measure(url)
            guard m.unique + m.shared > 0 else { continue }
            items.append(CleanItem(
                url: url, category: .downloads, name: url.lastPathComponent,
                kind: installer ? tr("Installer") + " · \(ext)" : (ext.isEmpty ? tr("Folder") : ext.uppercased()),
                location: "~/Downloads", size: m.unique, lastActivity: last,
                isStale: age > Self.downloadsStaleAfter, shared: m.shared,
                reason: Self.downloadReason(ext: ext, age: age)))
        }
        return items
    }

    /// Prune can't tell whether an installer was used, so the line only says what to check.
    private static func downloadReason(ext: String, age: TimeInterval) -> String {
        let installer = installerExtensions.contains(ext)
        if age > downloadsStaleAfter {
            let days = Int(age / (60 * 60 * 24))
            return installer ? trf("Installer, untouched for %lld days", days) : trf("Untouched for %lld days", days)
        }
        return ext == "zip" ? tr("Archive — check you have unpacked it")
                            : tr("Installer — not needed once the app is installed")
    }

    /// Local iPhone / iPad backups. Needs Full Disk Access; empty without it.
    func scanIOSBackups() -> [CleanItem] {
        let root = home.appending(path: "Library/Application Support/MobileSync/Backup")
        let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return children.compactMap { url in
            let info = NSDictionary(contentsOf: url.appending(path: "Info.plist"))
            let device = info?["Device Name"] as? String ?? "Unknown device"
            let product = info?["Product Type"] as? String ?? ""
            let date = info?["Last Backup Date"] as? Date
                ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let m = Sizer.measure(url)
            guard m.unique > 0 else { return nil }
            return CleanItem(url: url, category: .iosBackups, name: device,
                             kind: product.isEmpty ? tr("Backup") : tr("Backup") + " · \(product)",
                             location: "~/Library/Application Support/MobileSync/Backup", size: m.unique,
                             lastActivity: date,
                             isStale: date.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? false,
                             reason: date.map { trf("Backed up %@ — check you have a newer one", Fmt.relative($0)) }
                                 ?? tr("Device backup — check you have a newer one"))
        }
    }

    /// Simulators whose iOS runtime is gone (`simctl list devices unavailable`).
    func scanUnavailableSimulators() -> [CleanItem] {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun"),
              let json = Shell.run("/usr/bin/xcrun", ["simctl", "list", "devices", "unavailable", "-j"], timeout: 20),
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let byRuntime = obj["devices"] as? [String: [[String: Any]]] else { return [] }
        let devices = home.appending(path: "Library/Developer/CoreSimulator/Devices")
        var items: [CleanItem] = []
        for (runtime, list) in byRuntime {
            let os = runtime.split(separator: ".").last.map { $0.replacingOccurrences(of: "-", with: " ") } ?? runtime
            for d in list {
                guard let udid = d["udid"] as? String else { continue }
                let url = devices.appending(path: udid)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let m = Sizer.measure(url)
                items.append(CleanItem(url: url, category: .xcode, name: d["name"] as? String ?? udid,
                                       kind: tr("Unavailable simulator") + " · \(os)", location: Fmt.tilde(devices.path),
                                       size: m.unique, lastActivity: nil, isStale: true, shared: m.shared,
                                       reason: tr("Unavailable simulator — its system version is gone")))
            }
        }
        return items
    }
}

// MARK: Apps

struct AppInfo: Identifiable, Sendable {
    let item: CleanItem          // the .app bundle
    let leftovers: [CleanItem]   // files it keeps in ~/Library
    let bundleID: String
    let version: String
    let lastUsed: Date?

    var id: String { item.id }
    var leftoverSize: Int64 { leftovers.reduce(0) { $0 + $1.size } }
    var totalSize: Int64 { item.size + leftoverSize }
}

extension Scanner {
    /// Folders inside ~/Library where apps keep data, and how the entry is named there.
    private static let leftoverPlaces: [(dir: String, byID: [String], byName: [String])] = [
        ("Application Support", ["%@"], ["%@"]),
        ("Caches", ["%@"], []),
        ("Containers", ["%@"], []),
        ("Preferences", ["%@.plist"], []),
        ("Saved Application State", ["%@.savedState"], []),
        ("HTTPStorages", ["%@", "%@.binarycookies"], []),
        ("WebKit", ["%@"], []),
        ("Logs", ["%@"], ["%@"]),
        ("Application Scripts", ["%@"], []),
    ]

    static var leftoverDirs: [String] { leftoverPlaces.map(\.dir) }

    private var installedAppRoots: [URL] {
        [URL(fileURLWithPath: "/Applications"), home.appending(path: "Applications")]
    }

    /// Third-party apps in /Applications and ~/Applications, with their leftovers.
    func scanApps() -> [AppInfo] {
        installedAppRoots.flatMap { root in
            let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return children.compactMap { scanApp(at: $0) }
        }.sorted { $0.totalSize > $1.totalSize }
    }

    func hasAnotherInstall(of app: AppInfo) -> Bool {
        installedAppRoots.contains { root in
            let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return children.contains { candidate in
                candidate.pathExtension == "app" && candidate.standardizedFileURL.path != app.item.url.standardizedFileURL.path &&
                    Bundle(url: candidate)?.bundleIdentifier?.caseInsensitiveCompare(app.bundleID) == .orderedSame
            }
        }
    }

    func scanApp(at url: URL, includeNameMatches: Bool = true) -> AppInfo? {
        let root = url.deletingLastPathComponent()
        let ownID = Bundle.main.bundleIdentifier ?? "dev.prune.app"
        guard installedAppRoots.contains(where: { $0.standardizedFileURL.path == root.standardizedFileURL.path }),
              url.pathExtension == "app", !IgnoreList.protects(url),
              (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              !id.lowercased().hasPrefix("com.apple."), id != ownID else { return nil }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let lastUsed = NSMetadataItem(url: url)?.value(forAttribute: "kMDItemLastUsedDate") as? Date
        let app = CleanItem(url: url, category: .apps, name: name, kind: version.isEmpty ? tr("App") : "v\(version)",
                            location: Fmt.tilde(root.path), size: Sizer.allocated(url), lastActivity: lastUsed,
                            isStale: lastUsed.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? false,
                            reason: lastUsed.map { trf("Opened %@", Fmt.relative($0)) } ?? tr("No record of it being opened"))
        return AppInfo(item: app, leftovers: leftovers(bundleID: id, name: name, includeNameMatches: includeNameMatches),
                       bundleID: id, version: version, lastUsed: lastUsed)
    }

    func leftovers(bundleID: String, name: String, includeNameMatches: Bool = true) -> [CleanItem] {
        let library = home.appending(path: "Library")
        var seen = Set<String>()
        var items: [CleanItem] = []
        for place in Self.leftoverPlaces {
            let names = place.byID.map { String(format: $0, bundleID) } + (includeNameMatches ? place.byName.map { String(format: $0, name) } : [])
            for entry in names where !entry.isEmpty && entry != "." && entry != ".." && !entry.contains("/") {
                let url = library.appending(path: place.dir).appending(path: entry)
                guard seen.insert(url.path).inserted, FileManager.default.fileExists(atPath: url.path),
                      !IgnoreList.protects(url) else { continue }
                var item = CleanItem(url: url, category: .apps, name: entry, kind: place.dir,
                                     location: "~/Library/\(place.dir)", size: Sizer.allocated(url),
                                     lastActivity: nil, isStale: false,
                                     reason: tr("This app's data — removed only when you uninstall it"))
                item.isLeftover = true
                items.append(item)
            }
        }
        return items
    }
}

extension Sizer {
    /// Plain allocated size, without the per-file clone check (fast enough for whole app bundles).
    static func allocated(_ url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        func size(_ v: URLResourceValues) -> Int64 { Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0) }
        if let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true { return size(v) }
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [],
                                                     errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        while let f = e.nextObject() as? URL {
            if let v = try? f.resourceValues(forKeys: keys), v.isRegularFile == true { total += size(v) }
        }
        return total
    }
}

// MARK: Mail & Photos

extension Scanner {
    /// Attachments Mail saved to disk when you opened them (Mail fetches them again from the server).
    /// Needs Full Disk Access; empty without it.
    func scanMailAttachments() -> [CleanItem] {
        let roots = [home.appending(path: "Library/Containers/com.apple.mail/Data/Library/Mail Downloads"),
                     home.appending(path: "Library/Mail Downloads")]
        var items: [CleanItem] = []
        for root in roots {
            let children = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
            for url in children {
                let m = Sizer.measure(url)
                guard m.unique > 0 else { continue }
                // Each entry is a folder named by a UUID; show the attachment file inside when there is one.
                let inner = (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.first { !$0.hasPrefix(".") }
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                items.append(CleanItem(url: url, category: .mailAttachments, name: inner ?? url.lastPathComponent,
                                       kind: tr("Attachment"), location: Fmt.tilde(root.path), size: m.unique,
                                       lastActivity: modified,
                                       isStale: modified.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? false,
                                       reason: tr("Saved copy — Mail downloads it again if needed")))
            }
        }
        return items
    }

    /// Attachments inside ~/Library/Messages/Attachments. Needs Full Disk Access; empty without it.
    /// Report-only: deleting files here removes them from Messages chats, so Prune never trashes them.
    func scanMessageAttachments() -> [CleanItem] {
        let root = home.appending(path: "Library/Messages/Attachments")
        guard FileManager.default.fileExists(atPath: root.path), !IgnoreList.contains(root) else { return [] }
        progress?.tick(1, root.path)
        let m = Sizer.measure(root)
        let total = m.unique + m.shared
        guard total > 0 else { return [] }
        let modified = (try? root.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return [CleanItem(
            url: root,
            category: .messageAttachments,
            name: tr("Messages attachments"),
            kind: tr("Report only"),
            location: "~/Library/Messages/Attachments · " + tr("Removing files here removes them from your chats."),
            size: total,
            lastActivity: modified,
            isStale: false,
            reportOnly: true)]
    }

    /// "Install macOS *.app" bundles in /Applications. Pre-selected only when older than the running macOS.
    func scanMacOSInstallers() -> [CleanItem] {
        let applications = URL(fileURLWithPath: "/Applications")
        let children = (try? FileManager.default.contentsOfDirectory(
            at: applications, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let running = ProcessInfo.processInfo.operatingSystemVersion
        var items: [CleanItem] = []
        for url in children {
            let fileName = url.lastPathComponent
            guard fileName.hasPrefix("Install macOS "), url.pathExtension == "app", !IgnoreList.contains(url) else { continue }
            progress?.tick(1, url.path)
            let m = Sizer.measure(url)
            guard m.unique + m.shared > 0 else { continue }
            let version = Self.macOSInstallerVersion(at: url)
            let isOlder = version.map { v in
                if v.exact {
                    return (v.major, v.minor, v.patch) < (running.majorVersion, running.minorVersion, running.patchVersion)
                }
                return v.major < running.majorVersion
            } ?? false
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            let kind: String = if let v = version {
                isOlder ? trf("macOS %@ · older", v.display) : trf("macOS %@", v.display)
            } else {
                tr("Installer")
            }
            let note = isOlder
                ? tr("Older than the macOS you run. Apple offers it again for download.")
                : tr("Apple offers it again for download.")
            let lastUsed = NSMetadataItem(url: url)?.value(forAttribute: "kMDItemLastUsedDate") as? Date
                ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            items.append(CleanItem(
                url: url,
                category: .macosInstallers,
                name: name,
                kind: kind,
                location: "/Applications · \(note)",
                size: m.unique,
                lastActivity: lastUsed,
                isStale: isOlder,
                shared: m.shared))
        }
        return items
    }

    /// Best-effort macOS version an `Install macOS *.app` installs.
    /// Legacy installers expose `Contents/SharedSupport/InstallInfo.plist`; modern installers encode the
    /// InstallAssistant major version in `CFBundleShortVersionString` (16 -> 11 Big Sur, …, 20 -> 15 Sequoia, 21 -> 26 Tahoe).
    static func macOSInstallerVersion(at appURL: URL) -> (major: Int, minor: Int, patch: Int, display: String, exact: Bool)? {
        let installInfoURL = appURL.appending(path: "Contents/SharedSupport/InstallInfo.plist")
        if let dict = NSDictionary(contentsOf: installInfoURL),
           let sysInfo = dict["System Image Info"] as? [String: Any],
           let raw = sysInfo["version"] as? String {
            let parts = raw.split(separator: ".").compactMap { Int($0) }
            if !parts.isEmpty {
                let maj = parts[0]
                let min = parts.count > 1 ? parts[1] : 0
                let pat = parts.count > 2 ? parts[2] : 0
                return (maj, min, pat, raw, true)
            }
        }
        if let short = Bundle(url: appURL)?.infoDictionary?["CFBundleShortVersionString"] as? String,
           let assistantMajor = short.split(separator: ".").first.flatMap({ Int($0) }) {
            let mappedMajor: Int? = switch assistantMajor {
            case 15: 10
            case 16...20: assistantMajor - 5
            case 21...: assistantMajor + 5
            default: nil
            }
            if let mappedMajor {
                let display = mappedMajor == 10 ? "10.15" : "\(mappedMajor)"
                let minor = mappedMajor == 10 ? 15 : 0
                return (mappedMajor, minor, 0, display, false)
            }
        }
        let lower = appURL.lastPathComponent.lowercased()
        let namedVersions: [(needle: String, major: Int, minor: Int, display: String)] = [
            ("high sierra", 10, 13, "10.13"),
            ("sierra", 10, 12, "10.12"),
            ("mojave", 10, 14, "10.14"),
            ("catalina", 10, 15, "10.15"),
            ("big sur", 11, 0, "11"),
            ("monterey", 12, 0, "12"),
            ("ventura", 13, 0, "13"),
            ("sonoma", 14, 0, "14"),
            ("sequoia", 15, 0, "15"),
            ("tahoe", 26, 0, "26"),
        ]
        if let hit = namedVersions.first(where: { lower.contains($0.needle) }) {
            return (hit.major, hit.minor, 0, hit.display, false)
        }
        return nil
    }
}
