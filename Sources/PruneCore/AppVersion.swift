import Foundation

/// The version Prune.app and the `prune` CLI report. Keep it equal to CFBundleShortVersionString in
/// Resources/Info.plist (a test fails when they differ); the CLI has no Info.plist, so it reads this constant.
enum AppVersion {
    static let current = "0.1.14"
}
