import XCTest
@testable import Prune

final class DockerTargetTests: SandboxedTestCase {
    private func mockDocker() throws -> String {
        let script = """
        #!/bin/sh
        dir="${0%/*}"
        if [ "$1 $2" = "context inspect" ]; then
            cat "$dir/context"
            exit $?
        fi
        if [ "$3" = "builder" ]; then
            printf '%s %s %s %s %s\\n' "$1" "$2" "$3" "$4" "$DOCKER_BUILDKIT" >> "$dir/calls"
        else
            printf '%s %s %s %s\\n' "$1" "$2" "$3" "$4" >> "$dir/calls"
        fi
        if [ "$3 $4" = "system df" ]; then
            printf 'Images\\t4\\t1GB (100%%)\\nBuild Cache\\t2\\t1GB (100%%)\\n'
        fi
        """
        let url = inHome("docker")
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    private func setTarget(_ name: String, _ endpoint: String) throws {
        try Data("\(name)\t\(endpoint)\n".utf8).write(to: inHome("context"))
    }

    private func calls() throws -> [String] {
        try String(contentsOf: inHome("calls"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func testScanAndPruneUseTheSameExplicitContext() throws {
        let docker = try mockDocker()
        try setTarget("desktop-linux", "unix:///test.sock")
        let scan = Scanner().scanDocker(using: docker)

        XCTAssertEqual(scan.status, .running)
        XCTAssertEqual(scan.items.count, 2)
        XCTAssertTrue(scan.items.allSatisfy { $0.dockerTarget == DockerTarget(name: "desktop-linux", endpoint: "unix:///test.sock") })
        XCTAssertEqual(Trasher.trash(scan.items).trashed, Set(scan.items.map(\.id)))
        XCTAssertEqual(try calls(), ["--context desktop-linux system df", "--context desktop-linux image prune",
                                     "--context desktop-linux builder prune 0"])
    }

    func testPruneRefusesChangedContextOrEndpoint() throws {
        let docker = try mockDocker()
        try setTarget("desktop-linux", "unix:///test.sock")
        let scan = Scanner().scanDocker(using: docker)
        let item = try XCTUnwrap(scan.items.first)

        for (name, endpoint) in [("other", "unix:///other.sock"), ("desktop-linux", "unix:///other.sock")] {
            try setTarget(name, endpoint)
            let result = Trasher.trash([item])
            XCTAssertEqual(result.failures.map(\.id), [item.id])
            XCTAssertTrue(result.trashed.isEmpty)
        }
        XCTAssertEqual(try calls().count, 1)
    }

    func testDefaultContextPinsEffectiveHost() throws {
        let docker = try mockDocker()
        try setTarget("default", "tcp://test:2376")
        let item = try XCTUnwrap(Scanner().scanDocker(using: docker).items.first)

        XCTAssertEqual(Trasher.trash([item]).trashed, [item.id])
        try setTarget("default", "tcp://other:2376")
        XCTAssertEqual(Trasher.trash([item]).failures.first?.id, item.id)
        XCTAssertEqual(try calls(), ["--host tcp://test:2376 system df", "--host tcp://test:2376 image prune"])
    }
}

final class DuplicateHashTests: SandboxedTestCase {
    func testFullHashRejectsTruncatedAndGrownFiles() throws {
        let size: Int64 = 1_048_580
        let file = try makeFile("file", bytes: Int(size))

        XCTAssertNotNil(DuplicateFinder.hash(file, byteCount: size, requireEOF: true))
        XCTAssertNil(DuplicateFinder.hash(file, byteCount: size + 1, requireEOF: true))
        XCTAssertNil(DuplicateFinder.hash(file, byteCount: size - 1, requireEOF: true))
        XCTAssertNotNil(DuplicateFinder.hash(file, byteCount: 65_536, requireEOF: false))
    }

    func testHashRejectsReadErrorsAndShortPrefixes() throws {
        let directory = try makeFolder("directory")
        let file = try makeFile("short-file")

        XCTAssertNil(DuplicateFinder.hash(directory, byteCount: 65_536, requireEOF: false))
        XCTAssertNil(DuplicateFinder.hash(file, byteCount: 65_536, requireEOF: false))
    }
}

final class DiskScanGenerationTests: SandboxedTestCase {
    @MainActor
    func testVolumeSwitchDuringEitherScanMapsTheNewVolume() async throws {
        try makeFolder("Library/Safari")
        let old = try volume("Old Disk")
        let new = try volume("New Disk")
        let file = try makeFile("Old Disk/old-file")

        for findOnly in [false, true] {
            let store = Store()
            store.mapVolume = old
            store.items[.largeFiles] = [item(file, category: .largeFiles)]
            if findOnly { store.findLargeFiles() } else { store.mapDisk() }
            XCTAssertTrue(store.isMappingDisk || store.isFindingLargeFiles)
            store.selectVolume(new)
            XCTAssertEqual(store.mapVolume, new)
            XCTAssertNil(store.tree)
            XCTAssertNil(store.items[.largeFiles])

            let deadline = ContinuousClock.now + .seconds(3)
            while (store.isMappingDisk || store.isFindingLargeFiles) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(store.tree?.url, new.url)
            XCTAssertEqual(store.spaceFocus?.url, new.url)
            XCTAssertEqual(store.items[.largeFiles], [])
            XCTAssertFalse(store.pending.contains(.largeFiles))
        }
    }

    private func volume(_ name: String) throws -> Volume {
        Volume(url: try makeFolder(name), name: name, total: 100_000, free: 90_000,
               isBoot: false, isInternal: false, isRemovable: true)
    }
}
