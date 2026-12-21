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

    func testLegacyV1JobMigratesToDaylightSchemaV2AndPersistsMigration() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let settings = CaptureSettings(
            exposureCompensationEV: 1.25,
            grainEnabled: false,
            halationEnabled: true
        )
        let job = try persistJob(
            store: store,
            inboxRoot: inbox,
            recipeID: "original.portrait_400",
            settings: settings,
            seed: 4567,
            state: .needsRetry
        )
        try rewritePersistedSource(of: job, root: root) { source in
            source.removeValue(forKey: "schemaVersion")
            source.removeValue(forKey: "recipeID")
        }

        let recovered = try store.loadRecovered()

        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered.first?.source.schemaVersion, 2)
        XCTAssertEqual(recovered.first?.source.recipeID, "original.daylight_250d")
        XCTAssertEqual(recovered.first?.source.settings, settings)
        XCTAssertEqual(recovered.first?.source.grainSeed, 4567)
        let persisted = try XCTUnwrap(
            try persistedJobObject(of: job, root: root)["source"] as? [String: Any]
        )
        XCTAssertEqual(persisted["schemaVersion"] as? Int, 2)
        XCTAssertEqual(persisted["recipeID"] as? String, "original.daylight_250d")
        XCTAssertEqual(persisted["grainSeed"] as? Int, 4567)
    }

    func testColdRecoveryPreservesThreeRecipesSettingsSeedsAndInterruptedStates() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let recipeIDs = [
            "original.daylight_250d",
            "original.portrait_400",
            "original.tungsten_500t",
        ]
        let states: [CaptureJob.State] = [.running, .saving, .needsRetry]
        var expected: [CaptureJob] = []
        for (index, recipeID) in recipeIDs.enumerated() {
            let settings = CaptureSettings(
                exposureCompensationEV: Double(index) - 1,
                grainEnabled: index != 1,
                halationEnabled: index != 2
            )
            expected.append(try persistJob(
                store: store,
                inboxRoot: inbox,
                recipeID: recipeID,
                settings: settings,
                seed: 1000 + index,
                state: states[index],
                createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            ))
        }

        let recovered = try store.loadRecovered()

        XCTAssertEqual(recovered.map(\.source.recipeID), recipeIDs)
        XCTAssertEqual(recovered.map(\.source.settings), expected.map(\.source.settings))
        XCTAssertEqual(recovered.map(\.source.grainSeed), [1000, 1001, 1002])
        XCTAssertEqual(recovered.map(\.source.schemaVersion), [2, 2, 2])
        XCTAssertEqual(recovered.map(\.state), [.needsRetry, .needsRetry, .needsRetry])
        XCTAssertEqual(recovered.first?.failureMessage, "精算被中断，原始照片已保留")
        XCTAssertEqual(recovered.dropFirst().first?.failureMessage, "相册保存未确认，请先检查相册；重试可能产生重复")
        for job in recovered {
            let persisted = try XCTUnwrap(
                try persistedJobObject(of: job, root: root)["source"] as? [String: Any]
            )
            XCTAssertEqual(persisted["schemaVersion"] as? Int, 2)
            XCTAssertEqual(persisted["recipeID"] as? String, job.source.recipeID)
            XCTAssertEqual(persisted["grainSeed"] as? Int, job.source.grainSeed)
        }
    }

    func testColdRecoveryPreservesUnknownNonemptyRecipeID() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let unknown = "original.retired_but_preserved"
        let settings = CaptureSettings(exposureCompensationEV: -0.5, grainEnabled: true, halationEnabled: false)
        let job = try persistJob(
            store: store,
            inboxRoot: inbox,
            recipeID: unknown,
            settings: settings,
            seed: 9876,
            state: .needsRetry
        )

        let recovered = try store.loadRecovered()

        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered.first?.source.recipeID, unknown)
        XCTAssertEqual(recovered.first?.source.settings, settings)
        XCTAssertEqual(recovered.first?.source.grainSeed, 9876)
        XCTAssertEqual(recovered.first?.source.schemaVersion, 2)
        XCTAssertNil(store.recoveryWarning)
    }

    func testEmptyRecipeIDAndFutureSchemaBecomeUnreadableWithoutDeletingSources() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let empty = try persistJob(
            store: store,
            inboxRoot: inbox,
            recipeID: "original.daylight_250d",
            settings: CaptureSettings(),
            seed: 1,
            state: .needsRetry
        )
        let future = try persistJob(
            store: store,
            inboxRoot: inbox,
            recipeID: "original.portrait_400",
            settings: CaptureSettings(),
            seed: 2,
            state: .needsRetry
        )
        try rewritePersistedSource(of: empty, root: root) { source in
            source["schemaVersion"] = 2
            source["recipeID"] = ""
        }
        try rewritePersistedSource(of: future, root: root) { source in
            source["schemaVersion"] = CapturedSource.currentSchemaVersion + 1
        }

        XCTAssertEqual(try store.loadRecovered(), [])

        XCTAssertNotNil(store.recoveryWarning)
        for job in [empty, future] {
            let folder = root.appendingPathComponent(job.id.uuidString, isDirectory: true)
            let unreadable = folder.appendingPathExtension("unreadable")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            XCTAssertEqual(try Data(contentsOf: unreadable.appendingPathComponent("source.heic")), Data([0]))
            XCTAssertTrue(FileManager.default.fileExists(atPath: unreadable.appendingPathComponent("job.json").path))
        }
    }

    func testExplicitNullSchemaAndLegacyRecipeBecomeUnreadableWithoutRewritingOriginals() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let nullSchema = try persistJob(
            store: store,
            inboxRoot: inbox,
            recipeID: "original.portrait_400",
            settings: CaptureSettings(),
            seed: 3,
            state: .needsRetry
        )
        let nullRecipe = try persistJob(
            store: store,
            inboxRoot: inbox,
            recipeID: "original.daylight_250d",
            settings: CaptureSettings(),
            seed: 4,
            state: .needsRetry
        )
        try rewritePersistedSource(of: nullSchema, root: root) { source in
            source["schemaVersion"] = NSNull()
        }
        try rewritePersistedSource(of: nullRecipe, root: root) { source in
            source["schemaVersion"] = 1
            source["recipeID"] = NSNull()
        }
        let jobs = [nullSchema, nullRecipe]
        var originalJobJSON: [UUID: Data] = [:]
        for job in jobs {
            let file = root.appendingPathComponent(job.id.uuidString, isDirectory: true)
                .appendingPathComponent("job.json")
            originalJobJSON[job.id] = try Data(contentsOf: file)
        }

        let recovered = try store.loadRecovered()

        XCTAssertTrue(recovered.isEmpty)
        XCTAssertNotNil(store.recoveryWarning)
        for job in jobs {
            let folder = root.appendingPathComponent(job.id.uuidString, isDirectory: true)
            let unreadable = folder.appendingPathExtension("unreadable")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            guard FileManager.default.fileExists(atPath: unreadable.path) else {
                XCTFail("explicit null must preserve the original task as unreadable")
                continue
            }
            XCTAssertEqual(
                try Data(contentsOf: unreadable.appendingPathComponent("source.heic")),
                Data([0])
            )
            XCTAssertEqual(
                try Data(contentsOf: unreadable.appendingPathComponent("job.json")),
                originalJobJSON[job.id]
            )
        }
    }

    private func persistJob(
        store: JobStore,
        inboxRoot: URL,
        recipeID: String,
        settings: CaptureSettings,
        seed: Int,
        state: CaptureJob.State,
        createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> CaptureJob {
        try FileManager.default.createDirectory(at: inboxRoot, withIntermediateDirectories: true)
        let id = UUID()
        let url = inboxRoot.appendingPathComponent("\(id.uuidString).heic")
        try Data([0]).write(to: url, options: .atomic)
        let source = CapturedSource(
            id: id,
            url: url,
            settings: settings,
            recipeID: recipeID,
            grainSeed: seed,
            codec: "heic",
            width: 4032,
            height: 3024,
            createdAt: createdAt
        )
        var job = try store.adopt(source)
        job.state = state
        try store.save(job)
        return job
    }

    private func rewritePersistedSource(
        of job: CaptureJob,
        root: URL,
        mutation: (inout [String: Any]) throws -> Void
    ) throws {
        let file = root.appendingPathComponent(job.id.uuidString, isDirectory: true)
            .appendingPathComponent("job.json")
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        )
        var source = try XCTUnwrap(object["source"] as? [String: Any])
        try mutation(&source)
        object["source"] = source
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            .write(to: file, options: .atomic)
    }

    private func persistedJobObject(of job: CaptureJob, root: URL) throws -> [String: Any] {
        let file = root.appendingPathComponent(job.id.uuidString, isDirectory: true)
            .appendingPathComponent("job.json")
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        )
    }
}
