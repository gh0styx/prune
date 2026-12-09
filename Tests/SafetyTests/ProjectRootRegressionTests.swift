import XCTest
@testable import Prune

final class ProjectRootRegressionTests: SandboxedTestCase {
    func testOverlappingAndAliasedRootsDoNotDuplicateResults() throws {
        try makeFile("Code/project/node_modules/pkg/index.js", bytes: 4096)
        let alias = try makeLink("alias", to: inHome("Code"))
        var scanner = Scanner()
        scanner.projectRootOverride = [inHome("Code"), alias, inHome("Code/project"), inHome("Code")]

        let found = scanner.scanProjects()
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.url.resolvingSymlinksInPath().path,
                       inHome("Code/project/node_modules").resolvingSymlinksInPath().path)
    }

    func testNestedExplicitRootCanReachBeyondParentDepthLimit() throws {
        let deep = "Code/a/b/c/d/e/f/g/h/i"
        try makeFile("\(deep)/project/node_modules/pkg/index.js", bytes: 4096)
        var scanner = Scanner()
        scanner.projectRootOverride = [inHome("Code"), inHome(deep)]

        XCTAssertEqual(scanner.scanProjects().map(\.name), ["project"])
    }

    func testCaseVariantsResolveToOneRootOnCaseInsensitiveVolume() throws {
        let root = try makeFolder("Code")
        let variant = inHome("code")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: variant.path), "case-sensitive volume")
        var scanner = Scanner()
        scanner.projectRootOverride = [root, variant]
        XCTAssertEqual(scanner.projectRoots().count, 1)
    }

    func testNestedArtifactIsNotCountedWhenParentIsAlreadyFound() throws {
        try makeFile("Code/project/node_modules/pkg/package.json")
        try makeFile("Code/project/node_modules/pkg/.next/cache", bytes: 4096)
        var scanner = Scanner()
        scanner.projectRootOverride = [inHome("Code"), inHome("Code/project/node_modules/pkg")]

        XCTAssertEqual(scanner.scanProjects().map(\.url.lastPathComponent), ["node_modules"])
    }
}
