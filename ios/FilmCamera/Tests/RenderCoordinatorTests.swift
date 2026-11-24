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

    func testInterruptCancelsAndDoesNotAutomaticallyRetryAfterResume() async throws {
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let processor = ProcessingSpy(holdUntilCancel: true)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        try coordinator.enqueue(try makeSources(count: 1, inboxRoot: inbox)[0])
        coordinator.interrupt()
        await coordinator.drainForTesting()

        let interrupted = try XCTUnwrap(coordinator.jobs.first)
        XCTAssertEqual(interrupted.state, .needsRetry)
        XCTAssertTrue(interrupted.failureMessage?.contains("进入后台") == true)
        XCTAssertEqual(processor.maximumConcurrentJobs, 1)

        coordinator.resume(cameraIsLive: true)
        await coordinator.drainForTesting()
        XCTAssertEqual(processor.seeds.count, 1)
        XCTAssertEqual(coordinator.jobs.first?.state, .needsRetry)
    }
}
