import XCTest
@testable import FilmCamera

final class JobStoreTests: XCTestCase {
    func testAdoptRebuildsSourceURLAndSavedRecoveryCleansFolder() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let original = try makeSources(count: 1, inboxRoot: inbox)[0]
        let job = try store.adopt(original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: job.source.url.path))
        XCTAssertEqual(job.source.url.deletingLastPathComponent(), root.appendingPathComponent(job.id.uuidString))
        _ = try store.markSaved(job, asset: "asset-1")
        XCTAssertEqual(try store.loadRecovered(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.source.url.path))
    }

    func testRecoveryRebuildsURLInsteadOfTrustingPersistedAbsolutePath() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let original = try makeSources(count: 1, inboxRoot: inbox)[0]
        let job = try store.adopt(original)
        var persisted = job
        persisted.source.url = original.url
        let stateURL = root.appendingPathComponent(job.id.uuidString).appendingPathComponent("job.json")
        try JSONEncoder().encode(persisted).write(to: stateURL, options: .atomic)

        let recovered = try store.loadRecovered()

        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered.first?.source.url, job.source.url)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(recovered.first?.source.url)), Data([0]))
    }

    func testFinalHEICPathsAreIsolatedPerAdoptedJob() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let jobs = try makeSources(count: 2, inboxRoot: inbox).map { try store.adopt($0) }
        let firstFinal = jobs[0].source.url.deletingLastPathComponent().appendingPathComponent("final.heic")
        let secondFinal = jobs[1].source.url.deletingLastPathComponent().appendingPathComponent("final.heic")
        try Data([1]).write(to: firstFinal, options: .atomic)
        try Data([2]).write(to: secondFinal, options: .atomic)

        XCTAssertNotEqual(firstFinal, secondFinal)
        XCTAssertEqual(firstFinal.deletingLastPathComponent(), root.appendingPathComponent(jobs[0].id.uuidString))
        XCTAssertEqual(secondFinal.deletingLastPathComponent(), root.appendingPathComponent(jobs[1].id.uuidString))
        XCTAssertEqual(try Data(contentsOf: firstFinal), Data([1]))
        XCTAssertEqual(try Data(contentsOf: secondFinal), Data([2]))
    }

    func testUnreadableJSONIsRenamedOnceWithoutDeletingSource() throws {
        let root = temporaryJobRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: folder.appendingPathComponent("job.json"))
        try Data([1]).write(to: folder.appendingPathComponent("source.heic"))
        let store = JobStore(root: root)
        XCTAssertEqual(try store.loadRecovered(), [])
        XCTAssertNotNil(store.recoveryWarning)
        let unreadable = folder.appendingPathExtension("unreadable")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadable.appendingPathComponent("source.heic").path))

        XCTAssertEqual(try store.loadRecovered(), [])
        XCTAssertNotNil(store.recoveryWarning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadable.appendingPathComponent("source.heic").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unreadable.appendingPathExtension("unreadable").path))
    }

    func testRecoveryPreservesTaskFolderMissingJobJSON() throws {
        let root = temporaryJobRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([7]).write(to: folder.appendingPathComponent("source.heic"))
        let store = JobStore(root: root)

        XCTAssertEqual(try store.loadRecovered(), [])

        XCTAssertNotNil(store.recoveryWarning)
        let unreadable = folder.appendingPathExtension("unreadable")
        XCTAssertEqual(try Data(contentsOf: unreadable.appendingPathComponent("source.heic")), Data([7]))
    }

    func testRecoverySkipsEmptyTaskAndNonTaskItemsWithoutDeletingThem() throws {
        let root = temporaryJobRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let nonTask = root.appendingPathComponent("metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nonTask, withIntermediateDirectories: true)
        let nonTaskFile = nonTask.appendingPathComponent("note.txt")
        try Data([3]).write(to: nonTaskFile)
        let store = JobStore(root: root)

        XCTAssertEqual(try store.loadRecovered(), [])

        XCTAssertNil(store.recoveryWarning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: empty.path))
        XCTAssertEqual(try Data(contentsOf: nonTaskFile), Data([3]))
    }

    func testAdoptDiskFailureKeepsOriginalInboxFile() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        try Data([0]).write(to: root)
        let original = try makeSources(count: 1, inboxRoot: inbox)[0]
        let store = JobStore(root: root)
        XCTAssertThrowsError(try store.adopt(original))
        XCTAssertEqual(try Data(contentsOf: original.url), Data([0]))
    }

    func testAdoptSaveFailureAfterMoveRestoresOriginalInboxFile() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let original = try makeSources(count: 1, inboxRoot: inbox)[0]
        let folder = root.appendingPathComponent(original.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("job.json", isDirectory: true), withIntermediateDirectories: true)
        let store = JobStore(root: root)

        XCTAssertThrowsError(try store.adopt(original))

        XCTAssertEqual(try Data(contentsOf: original.url), Data([0]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("source.heic").path))
    }

    func testMarkSavedFailureKeepsAdoptedSource() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let job = try store.adopt(try makeSources(count: 1, inboxRoot: inbox)[0])
        let stateURL = job.source.url.deletingLastPathComponent().appendingPathComponent("job.json")
        try FileManager.default.removeItem(at: stateURL)
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.markSaved(job, asset: "asset-failure"))

        XCTAssertEqual(try Data(contentsOf: job.source.url), Data([0]))
    }

    func testDeleteFailureIsPropagatedWithoutTouchingInboxSource() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let source = try makeSources(count: 1, inboxRoot: inbox)[0]
        let store = JobStore(root: root)

        XCTAssertThrowsError(try store.delete(CaptureJob(source: source)))

        XCTAssertEqual(try Data(contentsOf: source.url), Data([0]))
    }

    func testRunningAndSavingJobsCannotBeDeleted() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let running = try makeJob(state: .running, store: store, inboxRoot: inbox)
        XCTAssertThrowsError(try store.delete(running))
        XCTAssertTrue(FileManager.default.fileExists(atPath: running.source.url.path))
        var saving = running
        saving.state = .saving
        try store.save(saving)
        XCTAssertThrowsError(try store.delete(saving))
        XCTAssertTrue(FileManager.default.fileExists(atPath: saving.source.url.path))
    }
}
