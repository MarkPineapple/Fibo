import Foundation
@testable import FilmCamera

enum TestWaitError: Error, CustomStringConvertible {
    case timeout(String)

    var description: String {
        switch self {
        case .timeout(let label):
            return "Timed out waiting for \(label)"
        }
    }
}

final class TestTimeoutState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var completed = false

    func add(_ task: Task<Void, Never>) {
        lock.lock()
        if completed {
            lock.unlock()
            task.cancel()
        } else {
            tasks.append(task)
            lock.unlock()
        }
    }

    func complete(with result: Result<Value, Error>) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        if continuation != nil { self.result = nil }
        let tasks = self.tasks
        self.tasks.removeAll()
        lock.unlock()

        tasks.forEach { $0.cancel() }
        continuation?.resume(with: result)
    }

    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                self.result = nil
                lock.unlock()
                continuation.resume(with: result)
            } else if Task.isCancelled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func hasWaiterForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return continuation != nil
    }

    func cancelAllWaitersForPreCancellationTest() {
        complete(with: .failure(CancellationError()))
    }
}

func withTestTimeout<Value: Sendable>(
    _ label: String,
    after timeout: Duration = .seconds(5),
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let state = TestTimeoutState<Value>()
    let operationTask = Task {
        do {
            state.complete(with: .success(try await operation()))
        } catch {
            state.complete(with: .failure(error))
        }
    }
    state.add(operationTask)
    let timeoutTask = Task {
        let clock = ContinuousClock()
        do {
            try await clock.sleep(until: clock.now + timeout)
        } catch {
            return
        }
        state.complete(with: .failure(TestWaitError.timeout(label)))
    }
    state.add(timeoutTask)

    return try await withTaskCancellationHandler(operation: {
        try await state.wait()
    }, onCancel: {
        state.complete(with: .failure(CancellationError()))
    })
}

func temporaryJobRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

func makeSources(count: Int, inboxRoot: URL) throws -> [CapturedSource] {
    try FileManager.default.createDirectory(at: inboxRoot, withIntermediateDirectories: true)
    return try (0..<count).map { index in
        let id = UUID()
        let url = inboxRoot.appendingPathComponent("\(id.uuidString).heic")
        try Data([UInt8(index)]).write(to: url, options: .atomic)
        return CapturedSource(
            id: id, url: url, settings: CaptureSettings(), recipeID: "original.daylight_250d",
            grainSeed: 100 + index, codec: "heic", width: 4032, height: 3024, createdAt: Date()
        )
    }
}

func makeJob(state: CaptureJob.State, store: JobStore, inboxRoot: URL) throws -> CaptureJob {
    var job = try store.adopt(makeSources(count: 1, inboxRoot: inboxRoot)[0])
    job.state = state
    try store.save(job)
    return job
}

final class MemoryPolicySpy: CaptureMemoryBudgeting {
    var allowed: Bool
    init(allowed: Bool) { self.allowed = allowed }
    func fits(cameraLive: Bool) -> Bool { allowed }
}

enum ProcessingHoldStage {
    case render, photos
}

final class ProcessingSpy: CaptureProcessing, @unchecked Sendable {
    private let lock = NSLock()
    private let holdUntilCancel: Bool
    private let holdFirstUntilRelease: Bool
    private let holdFirstAtStage: ProcessingHoldStage?
    private let afterPrepare: (() -> Void)?
    private var active = 0
    private var maximum = 0
    private var recordedSeeds: [Int] = []
    private var recordedRecipeIDs: [String] = []
    private var recordedSettings: [CaptureSettings] = []
    private var recordedSourceIDs: [UUID] = []
    private var recordedPreparedIDs: [UUID] = []
    private var recordedAssetIDs: [String] = []
    private var preparedOperations = Set<UUID>()
    private var cancelledOperations = Set<UUID>()
    private var nextError: Error?
    private var waiting: CheckedContinuation<Void, Error>?
    private var startObserver: CheckedContinuation<Void, Error>?
    private var holdObserver: CheckedContinuation<Void, Error>?
    private var photosObserver: CheckedContinuation<Void, Error>?
    private var cancelObserver: CheckedContinuation<Void, Error>?
    private var holdCount = 0
    private var cancelCount = 0

    init(holdUntilCancel: Bool = false, holdFirstUntilRelease: Bool = false,
         holdFirstAtStage: ProcessingHoldStage? = nil, afterPrepare: (() -> Void)? = nil) {
        self.holdUntilCancel = holdUntilCancel
        self.holdFirstUntilRelease = holdFirstUntilRelease
        self.holdFirstAtStage = holdFirstAtStage
        self.afterPrepare = afterPrepare
    }

    var maximumConcurrentJobs: Int { lock.lock(); defer { lock.unlock() }; return maximum }
    var seeds: [Int] { lock.lock(); defer { lock.unlock() }; return recordedSeeds }
    var recipeIDs: [String] { lock.lock(); defer { lock.unlock() }; return recordedRecipeIDs }
    var settingsSnapshots: [CaptureSettings] { lock.lock(); defer { lock.unlock() }; return recordedSettings }
    var sourceIDs: [UUID] { lock.lock(); defer { lock.unlock() }; return recordedSourceIDs }
    var preparedIDs: [UUID] { lock.lock(); defer { lock.unlock() }; return recordedPreparedIDs }
    var savedAssetIDs: [String] { lock.lock(); defer { lock.unlock() }; return recordedAssetIDs }

    func failNext(with error: Error) { lock.lock(); nextError = error; lock.unlock() }

    func prepare(operation: UUID) {
        lock.lock()
        preparedOperations.insert(operation)
        recordedPreparedIDs.append(operation)
        lock.unlock()
        afterPrepare?()
    }

    func waitUntilStarted() async throws {
        try await withTestTimeout("ProcessingSpy.waitUntilStarted") {
            try await self.awaitStart()
        }
    }

    func awaitStart() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if maximum > 0 {
                    lock.unlock()
                    continuation.resume()
                } else {
                    startObserver = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelStartObserver()
        })
    }

    private func cancelStartObserver() {
        lock.lock()
        let continuation = startObserver
        startObserver = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func waitUntilFirstHold() async throws {
        try await withTestTimeout("ProcessingSpy.waitUntilFirstHold") {
            try await self.awaitHoldObserver()
        }
    }

    func awaitHoldObserver() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if holdCount > 0 {
                    lock.unlock()
                    continuation.resume()
                } else {
                    holdObserver = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelHoldObserver()
        })
    }

    private func cancelHoldObserver() {
        lock.lock()
        let continuation = holdObserver
        holdObserver = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func waitUntilFirstPhotosSave() async throws {
        try await withTestTimeout("ProcessingSpy.waitUntilFirstPhotosSave") {
            try await self.awaitPhotosSave()
        }
    }

    func awaitPhotosSave() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if !recordedAssetIDs.isEmpty {
                    lock.unlock()
                    continuation.resume()
                } else {
                    photosObserver = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelPhotosObserver()
        })
    }

    private func cancelPhotosObserver() {
        lock.lock()
        let continuation = photosObserver
        photosObserver = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func waitUntilCancelled() async throws {
        try await withTestTimeout("ProcessingSpy.waitUntilCancelled") {
            try await self.awaitCancellation()
        }
    }

    func awaitCancellation() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if cancelCount > 0 {
                    lock.unlock()
                    continuation.resume()
                } else {
                    cancelObserver = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelCancellationObserver()
        })
    }

    private func cancelCancellationObserver() {
        lock.lock()
        let continuation = cancelObserver
        cancelObserver = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func releaseFirst() {
        lock.lock()
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume()
    }

    private func hold(startObserver: CheckedContinuation<Void, Error>? = nil) async throws {
        try await withTestTimeout("ProcessingSpy.hold") {
            try await self.awaitHold(startObserver: startObserver)
        }
    }

    func awaitHold(startObserver: CheckedContinuation<Void, Error>?) async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    startObserver?.resume()
                } else {
                    waiting = continuation
                    holdCount += 1
                    let observer = holdObserver
                    holdObserver = nil
                    lock.unlock()
                    startObserver?.resume()
                    observer?.resume()
                }
            }
        }, onCancel: {
            self.cancelHold()
        })
    }

    private func cancelHold() {
        lock.lock()
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func hasWaitersForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return waiting != nil || startObserver != nil || holdObserver != nil
            || photosObserver != nil || cancelObserver != nil
    }

    func cancelAllWaitersForPreCancellationTest() {
        lock.lock()
        let continuations = [waiting, startObserver, holdObserver, photosObserver, cancelObserver]
        waiting = nil
        startObserver = nil
        holdObserver = nil
        photosObserver = nil
        cancelObserver = nil
        lock.unlock()
        for continuation in continuations {
            continuation?.resume(throwing: CancellationError())
        }
    }

    func process(_ source: CapturedSource, operation: UUID) async throws -> ProcessedCapture {
        lock.lock()
        active += 1
        maximum = max(maximum, active)
        let isFirstProcess = recordedSeeds.isEmpty
        recordedSeeds.append(source.grainSeed)
        recordedRecipeIDs.append(source.recipeID)
        recordedSettings.append(source.settings)
        recordedSourceIDs.append(source.id)
        let failure = nextError
        nextError = nil
        let wasPrepared = preparedOperations.contains(operation)
        let wasCancelled = cancelledOperations.contains(operation)
        let shouldHold = (holdUntilCancel || holdFirstUntilRelease || holdFirstAtStage != nil) && isFirstProcess
        let stage = holdFirstAtStage ?? .render
        let observer = startObserver
        startObserver = nil
        lock.unlock()
        defer {
            lock.lock()
            active -= 1
            preparedOperations.remove(operation)
            cancelledOperations.remove(operation)
            lock.unlock()
        }
        if !wasPrepared {
            observer?.resume()
            throw EngineError.failed("operation was not prepared")
        }
        if wasCancelled {
            observer?.resume()
            throw EngineError.cancelled
        }
        if let failure {
            observer?.resume()
            throw failure
        }
        if shouldHold && stage == .render {
            try await hold(startObserver: observer)
        } else {
            observer?.resume()
        }
        let asset = "spy-\(source.id.uuidString)"
        lock.lock()
        recordedAssetIDs.append(asset)
        let photosObserver = self.photosObserver
        self.photosObserver = nil
        lock.unlock()
        photosObserver?.resume()
        if shouldHold && stage == .photos {
            try await hold()
        }
        return ProcessedCapture(assetLocalIdentifier: asset,
                                fileURL: source.url.deletingLastPathComponent().appendingPathComponent("final.heic"),
                                metrics: RenderMetrics(rowStridePixels: source.width, engineMilliseconds: 1,
                                                       peakFootprint: 1, engineHeldBytes: 1),
                                outputMetrics: nil)
    }

    func cancel() {
        lock.lock()
        cancelCount += 1
        for operation in preparedOperations { cancelledOperations.insert(operation) }
        var continuation: CheckedContinuation<Void, Error>?
        if !holdFirstUntilRelease && holdFirstAtStage == nil {
            continuation = waiting
            waiting = nil
        }
        let observer = cancelObserver
        cancelObserver = nil
        lock.unlock()
        observer?.resume()
        continuation?.resume(throwing: EngineError.cancelled)
    }
}
