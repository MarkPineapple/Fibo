import XCTest
@testable import FilmCamera

@MainActor
final class RenderCoordinatorTests: XCTestCase {
    func testQueueIsSingleFlightBoundedAndRetryKeepsSeed() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let processor = ProcessingSpy()
        let coordinator = RenderCoordinator(store: store, processor: processor, memory: MemoryPolicySpy(allowed: true))
        for source in try makeSources(count: 3, inboxRoot: inbox) { try coordinator.enqueue(source) }
        XCTAssertThrowsError(try coordinator.enqueue(try makeSources(count: 1, inboxRoot: inbox)[0])) { error in
            XCTAssertEqual(error as? CaptureError, .queueFull)
        }
        processor.failNext(with: CaptureError.failed("injected GPU failure"))
        await coordinator.drainForTesting()
        XCTAssertEqual(processor.maximumConcurrentJobs, 1)
        let failed = try XCTUnwrap(coordinator.jobs.first { $0.state == .failed })
        let seed = failed.source.grainSeed
        XCTAssertEqual(processor.seeds.filter { $0 == seed }.count, 1)
        try coordinator.retry(failed.id)
        await coordinator.drainForTesting()
        XCTAssertEqual(processor.seeds.last, seed)
        XCTAssertEqual(processor.seeds.filter { $0 == seed }.count, 2)
        XCTAssertEqual(processor.maximumConcurrentJobs, 1)
    }

    func testRecoveryDoesNotAutomaticallyDuplicateUncertainSave() throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        let running = try makeJob(state: .running, store: store, inboxRoot: inbox)
        let saving = try makeJob(state: .saving, store: store, inboxRoot: inbox)
        let queued = try makeJob(state: .queued, store: store, inboxRoot: inbox)
        let restored = try store.loadRecovered()
        XCTAssertEqual(restored.first { $0.id == running.id }?.state, .needsRetry)
        XCTAssertEqual(restored.first { $0.id == saving.id }?.state, .needsRetry)
        XCTAssertTrue(restored.first { $0.id == saving.id }?.failureMessage?.contains("检查相册") == true)
        XCTAssertEqual(restored.first { $0.id == queued.id }?.state, .queued)
    }

    func testMemoryAdmissionNeverReducesQuality() {
        let required = CaptureMemoryPolicy.requiredFullBytes
        XCTAssertEqual(required, 1004 << 20)
        XCTAssertFalse(CaptureMemoryPolicy.fits(appAvailable: required, phoneHeadroom: required, cameraLive: true))
        XCTAssertTrue(CaptureMemoryPolicy.fits(appAvailable: 6 << 30, phoneHeadroom: 6 << 30, cameraLive: true))
    }

    func testMemoryWaitPreservesRecipeAndSeedUntilAdmission() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy()
        let store = JobStore(root: root)
        let blocked = RenderCoordinator(store: store, processor: processor, memory: MemoryPolicySpy(allowed: false))
        let source = try makeSources(count: 1, inboxRoot: inbox)[0]
        try blocked.enqueue(source)
        await blocked.drainForTesting()
        let waiting = try XCTUnwrap(blocked.jobs.first)
        XCTAssertEqual(waiting.state, .waitingMemory)
        XCTAssertEqual(waiting.source.settings, source.settings)
        XCTAssertEqual(waiting.source.grainSeed, source.grainSeed)
        XCTAssertTrue(processor.seeds.isEmpty)

        let admitted = RenderCoordinator(store: store, processor: processor, memory: MemoryPolicySpy(allowed: true))
        try admitted.restore()
        await admitted.drainForTesting()
        XCTAssertEqual(processor.seeds, [source.grainSeed])
        XCTAssertTrue(admitted.jobs.isEmpty)
    }

    func testWaitingMemoryReadmitsOnForegroundWithoutManualRetry() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy()
        let memory = MemoryPolicySpy(allowed: false)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor, memory: memory)
        try coordinator.enqueue(try makeSources(count: 1, inboxRoot: inbox)[0])
        await coordinator.drainForTesting()
        XCTAssertEqual(coordinator.jobs.first?.state, .waitingMemory)
        XCTAssertTrue(coordinator.jobs.first?.failureMessage?.contains("不会降低成片质量") == true)
        XCTAssertTrue(processor.seeds.isEmpty)

        coordinator.interrupt()
        XCTAssertEqual(coordinator.jobs.first?.state, .waitingMemory)
        memory.allowed = true
        coordinator.resume(cameraIsLive: true)
        await coordinator.drainForTesting()

        XCTAssertEqual(processor.savedAssetIDs.count, 1)
        XCTAssertEqual(processor.seeds.count, 1)
        XCTAssertTrue(coordinator.jobs.isEmpty)
    }

    func testInterruptBeforePumpTaskStartsNeverCallsProcessor() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy()
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        try coordinator.enqueue(try makeSources(count: 1, inboxRoot: inbox)[0])

        coordinator.interrupt()
        await coordinator.drainForTesting()

        let interrupted = try XCTUnwrap(coordinator.jobs.first)
        XCTAssertEqual(interrupted.state, .needsRetry)
        XCTAssertTrue(interrupted.failureMessage?.contains("进入后台") == true)
        XCTAssertTrue(processor.seeds.isEmpty)
        XCTAssertEqual(processor.maximumConcurrentJobs, 0)

        coordinator.resume(cameraIsLive: true)
        await coordinator.drainForTesting()
        XCTAssertTrue(processor.seeds.isEmpty)
        XCTAssertEqual(coordinator.jobs.first?.state, .needsRetry)
    }

    func testInterruptAfterProcessStartedCancelsWithoutAutomaticRetry() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy(holdUntilCancel: true)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        try coordinator.enqueue(try makeSources(count: 1, inboxRoot: inbox)[0])
        try await processor.waitUntilStarted()

        coordinator.interrupt()
        await coordinator.drainForTesting()

        let interrupted = try XCTUnwrap(coordinator.jobs.first)
        XCTAssertEqual(interrupted.state, .needsRetry)
        XCTAssertTrue(interrupted.failureMessage?.contains("检查相册") == true)
        XCTAssertEqual(processor.seeds.count, 1)
        XCTAssertEqual(processor.maximumConcurrentJobs, 1)

        coordinator.resume(cameraIsLive: true)
        await coordinator.drainForTesting()
        XCTAssertEqual(processor.seeds.count, 1)
        XCTAssertEqual(coordinator.jobs.first?.state, .needsRetry)
    }

    func testInterruptAfterPrepareBeforeProcessCancelsAtProcessorEntry() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        var coordinator: RenderCoordinator?
        let processor = ProcessingSpy(afterPrepare: { coordinator?.interrupt() })
        let created = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                        memory: MemoryPolicySpy(allowed: true))
        coordinator = created
        let source = try makeSources(count: 1, inboxRoot: inbox)[0]
        try created.enqueue(source)

        await created.drainForTesting()

        let interrupted = try XCTUnwrap(created.jobs.first)
        XCTAssertEqual(interrupted.id, source.id)
        XCTAssertEqual(interrupted.state, .needsRetry)
        XCTAssertEqual(processor.preparedIDs, [source.id])
        XCTAssertEqual(processor.seeds, [source.grainSeed])
        XCTAssertTrue(interrupted.failureMessage?.contains("检查相册") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: interrupted.source.url.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: interrupted.source.url.deletingLastPathComponent().appendingPathComponent("final.heic").path))
    }

    func testInterruptDuringRenderBlocksRetryUntilOldProcessSettlesAndKeepsSingleAsset() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy(holdFirstAtStage: .render)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let source = try makeSources(count: 1, inboxRoot: inbox)[0]
        try coordinator.enqueue(source)
        try await processor.waitUntilStarted()
        try await processor.waitUntilFirstHold()

        coordinator.interrupt()
        XCTAssertThrowsError(try coordinator.retry(source.id)) { error in
            XCTAssertTrue(String(describing: error).contains("上次处理尚未结束"))
        }
        XCTAssertEqual(coordinator.jobs.first?.attempt, 0)
        XCTAssertEqual(coordinator.jobs.first?.state, .needsRetry)
        coordinator.resume(cameraIsLive: true)
        processor.releaseFirst()
        await coordinator.drainForTesting()

        XCTAssertEqual(processor.savedAssetIDs.count, 1)
        XCTAssertEqual(processor.preparedIDs, [source.id])
        XCTAssertEqual(processor.seeds, [source.grainSeed])
        XCTAssertEqual(processor.maximumConcurrentJobs, 1)
        XCTAssertTrue(coordinator.jobs.isEmpty)
        XCTAssertEqual(coordinator.lastEvent, "已存入相册")
    }

    func testInterruptAfterPhotosWriteBlocksRetryUntilOldProcessSettlesAndKeepsSingleAsset() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy(holdFirstAtStage: .photos)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let source = try makeSources(count: 1, inboxRoot: inbox)[0]
        try coordinator.enqueue(source)
        try await processor.waitUntilStarted()
        try await processor.waitUntilFirstPhotosSave()
        try await processor.waitUntilFirstHold()

        coordinator.interrupt()
        XCTAssertThrowsError(try coordinator.retry(source.id)) { error in
            XCTAssertTrue(String(describing: error).contains("上次处理尚未结束"))
        }
        XCTAssertEqual(coordinator.jobs.first?.attempt, 0)
        coordinator.resume(cameraIsLive: true)
        processor.releaseFirst()
        await coordinator.drainForTesting()

        XCTAssertEqual(processor.savedAssetIDs.count, 1)
        XCTAssertEqual(processor.preparedIDs, [source.id])
        XCTAssertEqual(processor.seeds, [source.grainSeed])
        XCTAssertTrue(coordinator.jobs.isEmpty)
    }

    func testInterruptWhileSavingBlocksDiscardUntilOldProcessSettlesAndKeepsSingleAsset() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy(holdFirstAtStage: .photos)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let source = try makeSources(count: 1, inboxRoot: inbox)[0]
        try coordinator.enqueue(source)
        try await processor.waitUntilStarted()
        try await processor.waitUntilFirstPhotosSave()
        try await processor.waitUntilFirstHold()

        coordinator.interrupt()
        XCTAssertThrowsError(try coordinator.discard(source.id)) { error in
            XCTAssertTrue(String(describing: error).contains("上次处理尚未结束"))
        }
        XCTAssertNotNil(coordinator.jobs.first)
        coordinator.resume(cameraIsLive: true)
        processor.releaseFirst()
        await coordinator.drainForTesting()

        XCTAssertEqual(processor.savedAssetIDs.count, 1)
        XCTAssertEqual(processor.preparedIDs, [source.id])
        XCTAssertEqual(processor.seeds, [source.grainSeed])
        XCTAssertTrue(coordinator.jobs.isEmpty)
    }

    func testDeleteFailureAfterSavedDoesNotOfferRetryAndDefersCleanup() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        var failCleanup = true
        let store = JobStore(root: root, removeItem: { url in
            if failCleanup { throw CaptureError.failed("injected cleanup failure") }
            try FileManager.default.removeItem(at: url)
        })
        let processor = ProcessingSpy()
        let coordinator = RenderCoordinator(store: store, processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let source = try makeSources(count: 1, inboxRoot: inbox)[0]
        try coordinator.enqueue(source)
        await coordinator.drainForTesting()

        XCTAssertEqual(processor.savedAssetIDs.count, 1)
        XCTAssertTrue(coordinator.jobs.isEmpty)
        XCTAssertTrue(coordinator.lastEvent?.contains("已存入相册") == true)
        XCTAssertTrue(coordinator.lastEvent?.contains("清理失败") == true)
        XCTAssertTrue(coordinator.lastEvent?.contains("下次启动") == true)
        let folder = root.appendingPathComponent(source.id.uuidString, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))

        try coordinator.retry(source.id)
        await coordinator.drainForTesting()
        XCTAssertEqual(processor.savedAssetIDs.count, 1)

        failCleanup = false
        XCTAssertEqual(try store.loadRecovered(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(processor.savedAssetIDs.count, 1)
    }

    func testPhotosFailureDoesNotAutomaticallyRetry() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy()
        processor.failNext(with: CaptureError.failed("injected Photos failure"))
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        try coordinator.enqueue(try makeSources(count: 1, inboxRoot: inbox)[0])

        await coordinator.drainForTesting()
        await coordinator.drainForTesting()

        let failed = try XCTUnwrap(coordinator.jobs.first)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertTrue(failed.failureMessage?.contains("保存可能已开始") == true)
        XCTAssertTrue(failed.failureMessage?.contains("injected Photos failure") == true)
        XCTAssertEqual(processor.seeds, [failed.source.grainSeed])
    }

    func testRestoreRefusesToOverwriteAnActivePump() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy(holdFirstUntilRelease: true)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        try coordinator.enqueue(try makeSources(count: 1, inboxRoot: inbox)[0])
        try await processor.waitUntilStarted()
        try await processor.waitUntilFirstHold()
        let before = try XCTUnwrap(coordinator.jobs.first)

        XCTAssertThrowsError(try coordinator.restore())

        let after = try XCTUnwrap(coordinator.jobs.first)
        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(after.attempt, before.attempt)
        XCTAssertEqual(after.state, before.state)
        processor.releaseFirst()
        await coordinator.drainForTesting()
        XCTAssertEqual(processor.savedAssetIDs.count, 1)
    }

    func testPersistenceDoubleWriteFailureSuspendsUntilExplicitRetry() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy()
        let memory = MemoryPolicySpy(allowed: false)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor, memory: memory)
        let source = try makeSources(count: 1, inboxRoot: inbox)[0]
        try coordinator.enqueue(source)
        await coordinator.drainForTesting()
        let waiting = try XCTUnwrap(coordinator.jobs.first)
        let stateURL = waiting.source.url.deletingLastPathComponent().appendingPathComponent("job.json")
        try FileManager.default.removeItem(at: stateURL)
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: true)

        coordinator.resume(cameraIsLive: true)

        XCTAssertEqual(coordinator.jobs.first?.state, .failed)
        XCTAssertTrue(coordinator.lastEvent?.contains("已停止自动调度") == true)
        memory.allowed = true
        coordinator.resume(cameraIsLive: true)
        await coordinator.drainForTesting()
        XCTAssertTrue(processor.seeds.isEmpty)

        try FileManager.default.removeItem(at: stateURL)
        try coordinator.retry(waiting.id)
        await coordinator.drainForTesting()
        XCTAssertEqual(processor.seeds, [source.grainSeed])
        XCTAssertTrue(coordinator.jobs.isEmpty)
    }
}
