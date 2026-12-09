import Foundation

/// Folders and items the user asked Prune to never touch. Scans skip them and removals refuse them.
///
/// The list lives in a JSON file rather than UserDefaults, because the app and the CLI are separate
/// processes with separate defaults domains. Both read and write the same file.
///
/// An entry is a standardized absolute path, or the whole URL for items that are not files
/// (`docker://images`, `snapshot://…`).
enum IgnoreList {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Prune/ignored.json")
    }

    private static let lock = NSLock()
    private static var cache: [String]?

    /// Entries in the order they were added.
    static var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        if let cache { return cache }
        let loaded = load()
        cache = loaded
        return loaded
    }

    /// Forgets the cached list, so changes made by the other front end (app or CLI) are picked up.
    static func reload() {
        lock.lock()
        defer { lock.unlock() }
        cache = nil
    }

    /// The entry stored for a URL. Non-file URLs have an empty path, so they are kept whole.
    static func key(for url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
    }

    private static func normalize(_ entry: String) -> String {
        entry.contains("://") ? entry : URL(fileURLWithPath: entry).standardizedFileURL.path
    }

    /// True when the URL is an excluded entry or sits inside an excluded folder. Scans use this to skip.
    static func contains(_ url: URL) -> Bool {
        matches(url, entries: paths)
    }

    /// True when removing the URL would touch something excluded: it is excluded, sits inside an excluded
    /// folder, or holds an excluded item somewhere inside it. Removals use this to refuse.
    static func protects(_ url: URL) -> Bool {
        protects(url, entries: paths)
    }

    /// Paths are compared ignoring case: on a case-insensitive disk (the default) "~/work" is "~/Work", and an
    /// entry typed with the other case must still protect it. On a case-sensitive disk this errs on the side of
    /// leaving more alone. Unicode spellings of one name (é as one or two code points) compare equal too.
    static func matches(_ url: URL, entries: [String]) -> Bool {
        // Scans ask this for every file, so an empty list costs nothing.
        guard !entries.isEmpty else { return false }
        let k = key(for: url).lowercased()
        return entries.contains { entry in
            let e = entry.lowercased()
            return k == e || (url.isFileURL && !entry.contains("://") && k.hasPrefix(folder(e)))
        }
    }

    static func protects(_ url: URL, entries: [String]) -> Bool {
        if matches(url, entries: entries) { return true }
        guard url.isFileURL, !entries.isEmpty else { return false }
        // Compare with symlinks resolved too, so another route to the same folder is refused as well.
        func variants(_ u: URL) -> [String] {
            [u.standardizedFileURL.path, u.resolvingSymlinksInPath().standardizedFileURL.path].map { $0.lowercased() }
        }
        let own = variants(url)
        return entries.contains { entry in
            guard !entry.contains("://") else { return false }
            return variants(URL(fileURLWithPath: entry)).contains { e in
                own.contains { o in o == e || o.hasPrefix(folder(e)) || e.hasPrefix(folder(o)) }
            }
        }
    }

    private static func folder(_ path: String) -> String { path.hasSuffix("/") ? path : path + "/" }

    /// How an entry reads in Settings.
    static func title(for entry: String) -> String {
        if entry.hasPrefix("docker://") {
            let names = ["images": "Unused images", "build-cache": "Build cache",
                         "containers": "Stopped containers", "volumes": "Unused anonymous volumes"]
            let kind = String(entry.dropFirst("docker://".count))
            return "Docker · " + (names[kind].map { tr($0) } ?? kind)
        }
        if entry.hasPrefix("snapshot://") {
            return trf("Time Machine snapshot %@", String(entry.dropFirst("snapshot://".count)))
        }
        if entry.hasPrefix("/simulator-runtime/") {
            return tr("Simulator runtime") + " · " + entry.dropFirst("/simulator-runtime/".count)
        }
        return Fmt.tilde(entry)
    }

    static func add(_ url: URL) {
        let entry = key(for: url)
        guard !entry.isEmpty else { return }
        update { list in
            if !list.contains(entry) { list.append(entry) }
        }
    }

    static func remove(_ entry: String) {
        let entry = normalize(entry)
        update { list in list.removeAll { $0 == entry } }
    }

    private static func update(_ change: (inout [String]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        // Start from the file, so an entry added by the other front end is not overwritten.
        var list = load()
        change(&list)
        cache = list
        save(list)
    }

    /// Reads the file. The first time, imports the list the app kept in UserDefaults before this file existed.
    /// Empty entries are dropped: older versions saved one for Docker items, which matched every path.
    private static func load() -> [String] {
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([String].self, from: data) {
            return cleaned(list)
        }
        return cleaned(UserDefaults.standard.stringArray(forKey: Prefs.Key.ignoredPaths) ?? [])
    }

    /// Entries in their standard form ("/a/b/" and "/a/./b" read as "/a/b"), without empty ones or repeats.
    private static func cleaned(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { !$0.isEmpty }.map(normalize).filter { seen.insert($0).inserted }
    }

    private static func save(_ list: [String]) {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(list).write(to: fileURL, options: .atomic)
    }
}

extension String {
    /// Equal when compared without regard to case (and with Unicode-equivalent spellings equal).
    func caseInsensitiveEquals(_ other: String) -> Bool { lowercased() == other.lowercased() }
}
