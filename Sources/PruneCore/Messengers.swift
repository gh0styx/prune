import Darwin
import Foundation

/// Regenerable cache folders that messengers keep under ~/Library. Only caches that re-download
/// (media, web/code/GPU caches, Service Worker CacheStorage, updater staging) are listed here.
/// Message databases, local storage, IndexedDB, login data, account keys and downloaded user files
/// are never matched.
struct MessengerSpec: Sendable {
    let name: String
    /// Cache locations relative to the home folder (`~/`), as glob patterns. `*` matches one path component only.
    let cacheGlobs: [(glob: String, label: String)]
}

enum Messengers {
    private static let chromiumCaches: [(suffix: String, label: String)] = [
        ("Cache", "Cache"),
        ("Code Cache", "Code Cache"),
        ("GPUCache", "GPUCache"),
        ("DawnCache", "GPU shader cache"),
        ("DawnGraphiteCache", "GPU shader cache"),
        ("DawnWebGPUCache", "GPU shader cache"),
        ("Service Worker/CacheStorage", "Service Worker cache"),
    ]

    private static func electronCaches(under base: String) -> [(glob: String, label: String)] {
        chromiumCaches.map { ("\(base)/\($0.suffix)", $0.label) }
    }

    static let specs: [MessengerSpec] = [
        MessengerSpec(
            name: "Telegram",
            cacheGlobs: [
                // Downloaded photos, videos and files, one folder per account. Telegram fetches them again on demand.
                ("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/appstore/account-*/postbox/media", "Media"),
                ("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/stable/account-*/postbox/media", "Media"),
                // Rendered animated stickers and emoji.
                ("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/appstore/trlottie-animations", "Animations"),
                ("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/stable/trlottie-animations", "Animations"),
            ]),
        MessengerSpec(
            name: "WhatsApp",
            cacheGlobs: [
                // Mac App Store / Mac Catalyst caches (never ChatStorage.sqlite or Message/Media user files).
                ("Library/Containers/net.whatsapp.WhatsApp/Data/Library/Caches", "Caches"),
                ("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Library/Caches", "Caches"),
                ("Library/Caches/net.whatsapp.WhatsApp", "Caches"),
                // Desktop Electron container & direct builds.
                ("Library/Containers/desktop.WhatsApp/Data/Library/Caches", "Caches"),
                ("Library/Caches/desktop.WhatsApp", "Caches"),
                ("Library/Caches/WhatsApp", "Caches"),
            ]
                + electronCaches(under: "Library/Containers/desktop.WhatsApp/Data/Library/Application Support/WhatsApp")
                + electronCaches(under: "Library/Application Support/WhatsApp")),
        MessengerSpec(
            name: "Slack",
            cacheGlobs: [
                ("Library/Caches/com.tinyspeck.slackmacgap", "Caches"),
                ("Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Caches", "Caches"),
            ]
                + electronCaches(under: "Library/Application Support/Slack")
                + electronCaches(under: "Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack")),
        MessengerSpec(
            name: "Discord",
            cacheGlobs: [
                ("Library/Caches/com.hnc.Discord", "Caches"),
            ] + electronCaches(under: "Library/Application Support/discord")),
        MessengerSpec(
            name: "Microsoft Teams",
            cacheGlobs: [
                // New Teams (com.microsoft.teams2, EBWebView) and group container caches.
                ("Library/Containers/com.microsoft.teams2/Data/Library/Caches", "Caches"),
                ("Library/Group Containers/UBF8T346G9.com.microsoft.teams/Library/Caches", "Caches"),
                ("Library/Caches/com.microsoft.teams2", "Caches"),
                // Classic Teams caches.
                ("Library/Application Support/Microsoft/Teams/Application Cache/Cache", "Application cache"),
                ("Library/Caches/com.microsoft.teams", "Caches"),
            ]
                + electronCaches(under: "Library/Containers/com.microsoft.teams2/Data/Library/Application Support/Microsoft/MSTeams/EBWebView/Default")
                + electronCaches(under: "Library/Application Support/Microsoft/Teams")),
        MessengerSpec(
            name: "Zoom",
            cacheGlobs: [
                ("Library/Caches/us.zoom.xos", "Caches"),
                ("Library/Group Containers/BJ4HAAB9B3.ZoomClient3rd/Library/Caches", "Caches"),
                ("Library/Application Support/zoom.us/data/UnifyWebView_Cache", "WebView cache"),
                ("Library/Application Support/zoom.us/AutoUpdater", "Update cache"),
            ]),
    ]

    private static var home: URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    /// True when `relativePath` (relative to the home folder, e.g. `Library/Group Containers/…`)
    /// is exactly one of the cache folders above.
    static func isCachePath(_ relativePath: String) -> Bool {
        let trimmed = relativePath.hasSuffix("/") ? String(relativePath.dropLast()) : relativePath
        return specs.contains { spec in
            spec.cacheGlobs.contains { glob in
                fnmatch(glob.glob, trimmed, FNM_PATHNAME) == 0
            }
        }
    }

    /// True when `url` is one of the messenger cache folders covered by the Messenger caches category.
    static func claims(_ url: URL) -> Bool {
        let homePath = home.standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix(homePath + "/") else { return false }
        return isCachePath(String(path.dropFirst(homePath.count + 1)))
    }

    /// Expands a home-relative glob into existing directories.
    static func expand(_ pattern: String) -> [URL] {
        var current = [home]
        for part in pattern.split(separator: "/").map(String.init) {
            var next: [URL] = []
            for base in current {
                if part.contains("*") {
                    let children = (try? FileManager.default.contentsOfDirectory(
                        at: base, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
                    next += children.filter { child in
                        fnmatch(part, child.lastPathComponent, 0) == 0
                            && (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                    }
                } else {
                    let url = base.appending(path: part)
                    if FileManager.default.fileExists(atPath: url.path) { next.append(url) }
                }
            }
            current = next
        }
        return current
    }
}

// MARK: Scanner

extension Scanner {
    /// Messenger media and render caches under ~/Library.
    /// Items are cleaned by moving them to the Trash; the app downloads what it still needs again.
    func scanMessengerCaches() -> [CleanItem] {
        var items: [CleanItem] = []
        var seen = Set<String>()
        for spec in Messengers.specs {
            let note = trf("Quit %@ before cleaning", spec.name)
            for cache in spec.cacheGlobs {
                for url in Messengers.expand(cache.glob) {
                    let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                    guard seen.insert(resolved).inserted, !IgnoreList.contains(url) else { continue }
                    let m = Sizer.measure(url)
                    guard m.unique + m.shared > 0 else { continue }
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    let account = url.pathComponents.first { $0.hasPrefix("account-") }
                    let label = tr(cache.label)
                    let kind = account.map { "\(label) · \($0)" } ?? label
                    items.append(CleanItem(
                        url: url, category: .messengerCaches, name: spec.name, kind: kind,
                        location: "\(Fmt.tilde(url.deletingLastPathComponent().path)) · \(note)",
                        size: m.unique, lastActivity: modified,
                        isStale: modified.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? false,
                        shared: m.shared,
                        reason: cache.label == "Media" ? tr("Cache — downloads again when you open a chat") : tr("Cache — rebuilt when needed")))
                }
            }
        }
        return items
    }
}
