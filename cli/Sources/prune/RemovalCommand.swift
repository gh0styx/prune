import CryptoKit
import Foundation

/// Exact-path, reviewed moves. This flow never executes cleanup commands.
enum RemovalCommand {
    private struct Row: Encodable {
        let path: String
        let name: String
        let bytes: Int64
    }

    private struct Preview: Encodable {
        let name: String
        let token: String
        let items: [Row]
    }

    private struct Snapshot: Encodable {
        let path: String
        let identity: FileIdentity
        let modified: Date?
    }

    static func file(_ o: Options) -> Int32 {
        let url = exactPath(o)
        guard !url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") }) else {
            fail("use Uninstall Apps to review an application bundle")
        }
        guard Trasher.isSafe(url), isNotSymlink(url) else {
            fail("Prune does not move protected or excluded paths or symbolic links")
        }
        let item = CleanItem(url: url, category: .largeFiles, name: url.lastPathComponent, kind: "File or folder",
                             location: url.deletingLastPathComponent().path, size: Sizer.allocated(url),
                             lastActivity: nil, isStale: false)
        return review([item], name: item.name, o)
    }

    static func app(_ o: Options) -> Int32 {
        let scanner = Scanner()
        if o.path == nil {
            guard o.json, !o.yes, o.names.isEmpty else {
                fail("list with uninstall --json, or review one app with uninstall --path PATH --json", code: 2)
            }
            sayJSON(scanner.scanApps().filter { isEligibleApp($0) }.map {
                Row(path: $0.item.url.path, name: $0.item.name, bytes: $0.item.size)
            })
            return 0
        }

        let url = exactPath(o)
        guard let app = scanner.scanApp(at: url, includeNameMatches: false),
              isEligibleApp(app), Trasher.isSafe(app.item.url) else {
            fail("not an eligible third-party application at this exact path")
        }
        if o.yes, SystemData.isRunning(bundle: app.bundleID) {
            fail("quit \(app.item.name) and review it again before moving it to the Trash")
        }
        let leftovers = (scanner.hasAnotherInstall(of: app) ? [] : app.leftovers).filter { Trasher.isSafe($0.url, leftover: true) && isNotSymlink($0.url) }
            .sorted { $0.url.path < $1.url.path }
        // App first: if its move fails, the reviewed operation stops before touching its data.
        return review([app.item] + leftovers, name: app.item.name, o)
    }

    private static func isEligibleApp(_ app: AppInfo) -> Bool {
        !["com.raycast.macos", "dev.prune.app"].contains(app.bundleID.lowercased())
    }

    private static func isNotSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
    }

    private static func exactPath(_ o: Options) -> URL {
        guard o.names.isEmpty, let path = o.path, path.hasPrefix("/") else {
            fail("provide one absolute path with --path", code: 2)
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private static func review(_ plan: [CleanItem], name: String, _ o: Options) -> Int32 {
        let snapshots = plan.map { item -> Snapshot in
            guard item.command == nil, !item.reportOnly, let identity = FileIdentity.of(path: item.url.path) else {
                fail("an item is unavailable or not eligible; review the selection again")
            }
            return Snapshot(path: item.url.path, identity: identity,
                            modified: (try? item.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(snapshots) else { fail("can't encode preview") }
        let token = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        guard o.yes else {
            if o.json {
                sayJSON(Preview(name: name, token: token, items: plan.map {
                    Row(path: $0.url.path, name: $0.name, bytes: $0.size)
                }))
            } else {
                Commands.printPlan(plan)
                say("Dry run. To move this exact preview to the Trash: add --yes --expect \(token)")
            }
            return 0
        }
        guard o.expectedPreview == token else { fail("the preview changed or was not confirmed; review it again") }
        let reviewed = Dictionary(uniqueKeysWithValues: zip(plan.map(\.id), snapshots.map(\.identity)))
        return Commands.execute(plan, o, reviewed: reviewed)
    }
}
