import XCTest
@testable import Prune

/// Cleanup rules: what a rule may suggest, when it is due, and how its file is read back.
/// A rule never removes anything, so these tests only check suggestions, never the Trash.
final class CleanupRulesTests: SandboxedTestCase {
    private func item(_ category: CategoryID, _ path: String, kind: String = "", stale: Bool = false,
                      size: Int64 = 600_000_000, checkFirst: Bool = false, reportOnly: Bool = false) -> CleanItem {
        var i = CleanItem(url: home.appending(path: "prune-rules-test/" + path), category: category, name: path,
                          kind: kind, location: "", size: size, lastActivity: nil, isStale: stale)
        i.checkFirst = checkFirst
        i.reportOnly = reportOnly
        return i
    }

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func day(_ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
    }

    // MARK: Which categories a rule may hold

    func testRulesCannotHoldCategoriesThatPruneNeverPicksForTheUser() {
        let forbidden: [CategoryID] = [.largeFiles, .iosBackups, .systemData, .messengerCaches,
                                       .messageAttachments, .macosInstallers, .apps, .duplicates, .security]
        for category in forbidden {
            XCTAssertFalse(CleanupRule.allowedCategories.contains(category), "\(category) must not be in a rule")
        }
    }

    func testDeveloperCategoriesWaitWhileDeveloperModeIsOff() {
        let rule = CleanupRule(name: "Dev", categories: [.nodeModules, .logs])
        XCTAssertEqual(rule.activeCategories(developerMode: false), [.logs])
        XCTAssertEqual(rule.activeCategories(developerMode: true), [.nodeModules, .logs])
    }

    // MARK: What a rule suggests

    func testStaleNodeModulesAreSuggestedButFreshOnesAreNot() {
        let rule = CleanupRule(name: "Dev", categories: [.nodeModules])
        let stale = item(.nodeModules, "old/node_modules", stale: true)
        let fresh = item(.nodeModules, "new/node_modules")
        let found = Set(rule.matches([stale, fresh], developerMode: true).map(\.name))
        XCTAssertEqual(found, [stale.name])
    }

    func testDownloadsOnlyIncludeStaleInstallers() {
        XCTAssertTrue(CleanupRule.accepts(item(.downloads, "Tool.dmg", stale: true)))
        XCTAssertFalse(CleanupRule.accepts(item(.downloads, "New.dmg")))
        XCTAssertFalse(CleanupRule.accepts(item(.downloads, "photos.zip", stale: true)))
        XCTAssertFalse(CleanupRule.accepts(item(.downloads, "report.pdf", stale: true)))
    }

    func testCheckFirstAndReportOnlyItemsAreNeverSuggested() {
        XCTAssertFalse(CleanupRule.accepts(item(.appCaches, "Caches/mine", checkFirst: true)))
        XCTAssertFalse(CleanupRule.accepts(item(.logs, "Logs/system", reportOnly: true)))
    }

    func testIgnoredItemsAreNeverSuggested() {
        let target = item(.logs, "Logs/keep")
        XCTAssertTrue(CleanupRule.accepts(target))
        // The ignore list lives in the sandboxed home folder (see SandboxedTestCase).
        IgnoreList.add(target.url)
        XCTAssertFalse(CleanupRule.accepts(target))
    }

    func testSuggestionNeedsEnoughBytesToBeWorthSaying() {
        var rule = CleanupRule(name: "Big", categories: [.logs, .appCaches], minimumBytes: 1_000_000_000)
        let small = [item(.logs, "Logs/a", size: 100_000_000)]
        XCTAssertNil(rule.suggestion(from: small, developerMode: true, now: Date()))

        let many = small + [item(.appCaches, "Caches/b", size: 2_000_000_000)]
        let suggestion = rule.suggestion(from: many, developerMode: true, now: day(3, 1))
        XCTAssertEqual(suggestion?.itemIDs.count, 2)
        XCTAssertEqual(suggestion?.bytes, 2_100_000_000)

        rule.minimumBytes = 0
        XCTAssertNotNil(rule.suggestion(from: small, developerMode: true, now: Date()))
    }

    func testNothingIsSuggestedWhenTheRuleHasNoMatchingCategory() {
        let rule = CleanupRule(name: "Logs only", categories: [.logs])
        let cache = item(.appCaches, "Caches/app")
        XCTAssertNil(rule.suggestion(from: [cache], developerMode: true, now: Date()))
    }

    // MARK: When a rule is due

    func testMonthlyRuleIsDueOnTheSameDayNextMonth() {
        var rule = CleanupRule(name: "Monthly", categories: [.logs], schedule: .monthly)
        rule.lastCheck = day(1, 31)
        XCTAssertFalse(rule.isDue(at: day(2, 27), calendar: calendar))
        XCTAssertTrue(rule.isDue(at: day(2, 28), calendar: calendar))
    }

    func testWeeklyRuleIsDueSevenDaysAfterTheLastCheck() {
        var rule = CleanupRule(name: "Weekly", categories: [.logs], schedule: .weekly)
        rule.lastCheck = day(1, 31)
        XCTAssertFalse(rule.isDue(at: day(2, 6), calendar: calendar))
        XCTAssertTrue(rule.isDue(at: day(2, 7), calendar: calendar))
    }

    func testDisabledRuleIsNeverDue() {
        var rule = CleanupRule(name: "Off", categories: [.logs], schedule: .weekly)
        rule.lastCheck = day(1, 1)
        rule.enabled = false
        XCTAssertFalse(rule.isDue(at: day(12, 1), calendar: calendar))
    }

    // MARK: Reading the file back

    func testRulesRoundTripThroughTheirFileFormat() throws {
        var rule = CleanupRule(name: "Round trip", categories: [.logs, .xcode], schedule: .weekly, minimumBytes: 5)
        rule.lastCheck = day(2, 1)
        rule.suggestion = .init(date: day(2, 1), bytes: 5, itemIDs: ["a"])
        let decoded = try CleanupRuleFile.decode(try CleanupRuleFile.encode([rule]))
        XCTAssertEqual(decoded, [rule])
    }

    func testUnknownCategoriesAndSchedulesDoNotLoseTheRule() throws {
        let data = Data("""
        [{"id":"\(UUID().uuidString)","name":"x","categories":["logs","fromTheFuture"],"schedule":"yearly"}]
        """.utf8)
        let rule = try XCTUnwrap(CleanupRuleFile.decode(data).first)
        XCTAssertEqual(rule.categories, [.logs])
        XCTAssertEqual(rule.schedule, .monthly)
    }
}
