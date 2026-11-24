import Foundation
@testable import FilmCamera

func temporaryJobRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

func makeSources(count: Int, inboxRoot: URL) throws -> [CapturedSource] {
    try FileManager.default.createDirectory(at: inboxRoot, withIntermediateDirectories: true)
    return try (0..<count).map { index in
        let id = UUID()
        let url = inboxRoot.appendingPathComponent("\(id.uuidString).heic")
        try Data([UInt8(index)]).write(to: url, options: .atomic)
        return CapturedSource(id: id, url: url, settings: CaptureSettings(), grainSeed: 100 + index,
                              codec: "heic", width: 4032, height: 3024, createdAt: Date())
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

final class ProcessingSpy: CaptureProcessing, @unchecked Sendable {
    private let lock = NSLock()
    private let holdUntilCancel: Bool
    private let holdFirstUntilRelease: Bool
    private let afterPrepare: (() -> Void)?
    private var active = 0
    private var maximum = 0
    private var recordedSeeds: [Int] = []
    private var recordedPreparedIDs: [UUID] = []
    private var preparedOperations = Set<UUID>()
    private var cancelledOperations = Set<UUID>()
    private var nextError: Error?
    private var waiting: CheckedContinuation<Void, Error>?
    private var startObserver: CheckedContinuation<Void, Never>?

    init(holdUntilCancel: Bool = false, holdFirstUntilRelease: Bool = false,
         afterPrepare: (() -> Void)? = nil) {
        self.holdUntilCancel = holdUntilCancel
        self.holdFirstUntilRelease = holdFirstUntilRelease
        self.afterPrepare = afterPrepare
    }

    var maximumConcurrentJobs: Int { lock.lock(); defer { lock.unlock() }; return maximum }
    var seeds: [Int] { lock.lock(); defer { lock.unlock() }; return recordedSeeds }
    var preparedIDs: [UUID] { lock.lock(); defer { lock.unlock() }; return recordedPreparedIDs }

    func failNext(with error: Error) { lock.lock(); nextError = error; lock.unlock() }

    func prepare(operation: UUID) {
        lock.lock()
        preparedOperations.insert(operation)
        recordedPreparedIDs.append(operation)
        lock.unlock()
        afterPrepare?()
    }

    func waitUntilStarted() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if maximum > 0 {
                lock.unlock()
                continuation.resume()
            } else {
                startObserver = continuation
                lock.unlock()
            }
        }
    }

    func releaseFirst() {
        lock.lock()
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume()
    }

    func process(_ source: CapturedSource, operation: UUID) async throws -> ProcessedCapture {
        lock.lock()
        active += 1
        maximum = max(maximum, active)
        let isFirstProcess = recordedSeeds.isEmpty
        recordedSeeds.append(source.grainSeed)
        let failure = nextError
        nextError = nil
        let wasPrepared = preparedOperations.contains(operation)
        let wasCancelled = cancelledOperations.contains(operation)
        let shouldHold = (holdUntilCancel || holdFirstUntilRelease) && isFirstProcess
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
        if shouldHold {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                waiting = continuation
                lock.unlock()
                observer?.resume()
            }
        } else {
            observer?.resume()
        }
        return ProcessedCapture(assetLocalIdentifier: "spy-\(source.id.uuidString)",
                                fileURL: source.url.deletingLastPathComponent().appendingPathComponent("final.heic"),
                                metrics: RenderMetrics(rowStridePixels: source.width, engineMilliseconds: 1,
                                                       peakFootprint: 1, engineHeldBytes: 1))
    }

    func cancel() {
        lock.lock()
        for operation in preparedOperations { cancelledOperations.insert(operation) }
        var continuation: CheckedContinuation<Void, Error>?
        if !holdFirstUntilRelease {
            continuation = waiting
            waiting = nil
        }
        lock.unlock()
        continuation?.resume(throwing: EngineError.cancelled)
    }
}
