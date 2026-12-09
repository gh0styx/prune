import Foundation

extension CategoryID: Codable {}

/// A cleanup the user set up once: when it is due, Prune checks these categories and suggests what can go.
/// A rule never removes anything by itself.
struct CleanupRule: Codable, Hashable, Identifiable, Sendable {
    enum Schedule: String, Codable, Sendable {
        case weekly, monthly

        var defaultName: String { tr(self == .weekly ? "Weekly cleanup" : "Monthly cleanup") }
    }

    /// What the last due check found, kept until the user cleans it or the rule changes.
    struct Suggestion: Codable, Hashable, Sendable {
        let date: Date
        let bytes: Int64
        let itemIDs: [String]
    }

    var id = UUID()
    var name = ""
    var categories: [CategoryID] = []
    var schedule = Schedule.monthly
    /// Prune only speaks up when the rule can free at least this much. 0 means any amount.
    var minimumBytes: Int64 = 0
    var enabled = true
    /// When the rule was last checked (or created): the schedule counts from here.
    var lastCheck = Date()
    var suggestion: Suggestion? = nil

    /// Categories a rule may contain. Large files, iPhone backups, System Data, messenger media, apps and
    /// duplicates hold things Prune never picks for the user, so they can't be part of a rule.
    static let allowedCategories: [CategoryID] = [
        .nodeModules, .buildArtifacts, .xcode, .docker, .packageCaches, .appCaches, .logs, .downloads, .mailAttachments,
    ]

    /// Narrower than the Downloads scan: a zip is as likely to be the user's own files as an installer.
    private static let installerExtensions = Scanner.installerExtensions.subtracting(["zip"])

    /// The rule's categories that can be checked now: developer ones wait while developer mode is off.
    func activeCategories(developerMode: Bool) -> [CategoryID] {
        Self.allowedCategories.filter { categories.contains($0) && (developerMode || $0.group != .developer) }
    }

    /// True when a rule is allowed to suggest this item, whatever categories the rule has.
    static func accepts(_ item: CleanItem) -> Bool {
        guard allowedCategories.contains(item.category), !item.reportOnly, !item.checkFirst,
              !IgnoreList.contains(item.url) else { return false }
        return switch item.category {
        // Choosing app caches for a rule is the user's own tick.
        case .appCaches: true
        // Only installers that have sat untouched; other old downloads may be the user's own files.
        case .downloads: item.isStale && installerExtensions.contains(item.url.pathExtension.lowercased())
        // Everything else follows what a normal scan pre-selects (stale projects, no Xcode Archives,
        // no Docker containers or volumes).
        default: item.category.selectedByDefault(item)
        }
    }

    func matches(_ items: [CleanItem], developerMode: Bool) -> [CleanItem] {
        let active = Set(activeCategories(developerMode: developerMode))
        return items.filter { active.contains($0.category) && Self.accepts($0) }
    }

    /// The suggestion for these scan results, or nil when there is nothing (or too little) to free.
    func suggestion(from items: [CleanItem], developerMode: Bool, now: Date) -> Suggestion? {
        let found = matches(items, developerMode: developerMode)
        let bytes = found.reduce(0) { $0 + $1.size }
        guard bytes > 0, bytes >= minimumBytes else { return nil }
        return Suggestion(date: now, bytes: bytes, itemIDs: found.map(\.id))
    }

    func nextCheck(calendar: Calendar = .current) -> Date {
        let next = switch schedule {
        case .weekly: calendar.date(byAdding: .day, value: 7, to: lastCheck)
        case .monthly: calendar.date(byAdding: .month, value: 1, to: lastCheck)
        }
        return next ?? lastCheck
    }

    func isDue(at now: Date, calendar: Calendar = .current) -> Bool {
        guard enabled else { return false }
        // A last check more than a day ahead of now (the clock was wrong, or the file came from another Mac) would
        // keep the rule quiet until that date: check now instead, which sets the date right again.
        if lastCheck > now.addingTimeInterval(60 * 60 * 24) { return true }
        return now >= nextCheck(calendar: calendar)
    }
}

extension CleanupRule {
    /// Tolerates values this version doesn't know, so one unknown name never loses the whole file.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        categories = try c.decode([String].self, forKey: .categories).compactMap(CategoryID.init(rawValue:))
        schedule = Schedule(rawValue: try c.decode(String.self, forKey: .schedule)) ?? .monthly
        minimumBytes = try c.decodeIfPresent(Int64.self, forKey: .minimumBytes) ?? 0
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        lastCheck = try c.decodeIfPresent(Date.self, forKey: .lastCheck) ?? Date()
        suggestion = try c.decodeIfPresent(Suggestion.self, forKey: .suggestion)
    }
}

/// Reads and writes the cleanup rules (~/Library/Application Support/Prune/rules.json).
enum CleanupRuleFile {
    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Prune/rules.json")
    }

    static func load() -> [CleanupRule] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? decode(data)) ?? []
    }

    static func save(_ rules: [CleanupRule]) {
        guard let data = try? encode(rules) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static func decode(_ data: Data) throws -> [CleanupRule] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([CleanupRule].self, from: data)
    }

    static func encode(_ rules: [CleanupRule]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        return try encoder.encode(rules)
    }
}
