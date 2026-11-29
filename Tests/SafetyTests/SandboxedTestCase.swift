import XCTest
@testable import Prune

/// The home folder the tests run against: an empty temporary directory, never the real one.
///
/// Prune finds everything through `FileManager.default.homeDirectoryForCurrentUser`, and `IgnoreList` writes
/// to ~/Library/Application Support/Prune/ignored.json. Foundation honours `CFFIXED_USER_HOME`, so pointing it
/// at a temporary directory before any test body runs keeps the real home folder out of reach.
private enum FakeHome {
    static let path: String? = {
        var template = Array((NSTemporaryDirectory() + "prune-safety-home.XXXXXX").utf8CString)
        guard let made = template.withUnsafeMutableBufferPointer({ buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }) else { return nil }
        setenv("CFFIXED_USER_HOME", made, 1)
        setenv("HOME", made, 1)
        createdHome = made
        atexit { if let createdHome { try? FileManager.default.removeItem(atPath: createdHome) } }
        // Foundation's own spelling of the folder (it may drop the /private prefix).
        return URL(fileURLWithPath: made).standardizedFileURL.path
    }()
}

nonisolated(unsafe) private var createdHome: String?

struct HomeNotSandboxed: Error, CustomStringConvertible {
    let found: String
    var description: String { "Refusing to run: the home folder is \(found), not a temporary directory." }
}

/// Base class for every test here. A test body never runs unless the home folder is the temporary one,
/// and each test starts with an empty home folder and an empty ignore list.
class SandboxedTestCase: XCTestCase {
    private(set) var home = URL(fileURLWithPath: "/nonexistent")
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        let current = { FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path }
        guard let expected = FakeHome.path, current() == expected,
              expected.contains("/prune-safety-home.") else { throw HomeNotSandboxed(found: current()) }
        home = URL(fileURLWithPath: expected)
        try emptyHome()
    }

    override func tearDownWithError() throws {
        if home.path.contains("/prune-safety-home.") { try emptyHome() }
        try super.tearDownWithError()
    }

    private func emptyHome() throws {
        for path in IgnoreList.paths { IgnoreList.remove(path) }
        for name in try fm.contentsOfDirectory(atPath: home.path) {
            try fm.removeItem(at: home.appending(path: name))
        }
    }

    // MARK: Fixtures

    /// Absolute path of `relative` inside the temporary home folder.
    func inHome(_ relative: String) -> URL { URL(fileURLWithPath: home.path + "/" + relative) }

    @discardableResult
    func makeFolder(_ relative: String) throws -> URL {
        let url = inHome(relative)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func makeFile(_ relative: String, bytes: Int = 16) throws -> URL {
        let url = inHome(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: url)
        return url
    }

    @discardableResult
    func makeLink(_ relative: String, to destination: URL) throws -> URL {
        let url = inHome(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: url, withDestinationURL: destination)
        return url
    }

    func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

    func item(_ url: URL, category: CategoryID = .appCaches, command: [String]? = nil,
              leftover: Bool = false, reportOnly: Bool = false, checkFirst: Bool = false) -> CleanItem {
        CleanItem(url: url, category: category, name: url.lastPathComponent, kind: "test",
                  location: url.deletingLastPathComponent().path, size: 1000, lastActivity: nil, isStale: false,
                  command: command, isLeftover: leftover, reportOnly: reportOnly, checkFirst: checkFirst)
    }

    // MARK: Assertions

    func assertAllowed(_ paths: [String], leftover: Bool = false, checkFirst: Bool = false,
                       file: StaticString = #filePath, line: UInt = #line) {
        for path in paths {
            XCTAssertTrue(Trasher.isSafe(URL(fileURLWithPath: path), leftover: leftover, checkFirst: checkFirst),
                          "expected allowed: \(path)", file: file, line: line)
        }
    }

    func assertRefused(_ paths: [String], leftover: Bool = false, checkFirst: Bool = false,
                       file: StaticString = #filePath, line: UInt = #line) {
        for path in paths {
            XCTAssertFalse(Trasher.isSafe(URL(fileURLWithPath: path), leftover: leftover, checkFirst: checkFirst),
                           "expected refused: \(path)", file: file, line: line)
        }
    }
}
