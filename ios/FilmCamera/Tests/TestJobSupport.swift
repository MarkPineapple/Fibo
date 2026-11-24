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
    private var active = 0
    private var maximum = 0
    private var recordedSeeds: [Int] = []
    private var nextError: Error?
    private var waiting: CheckedContinuation<Void, Error>?
    private var startObserver: CheckedContinuation<Void, Never>?

    init(holdUntilCancel: Bool = false) { self.holdUntilCancel = holdUntilCancel }

    var maximumConcurrentJobs: Int { lock.lock(); defer { lock.unlock() }; return maximum }
    var seeds: [Int] { lock.lock(); defer { lock.unlock() }; return recordedSeeds }

    func failNext(with error: Error) { lock.lock(); nextError = error; lock.unlock() }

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

    func process(_ source: CapturedSource) async throws -> ProcessedCapture {
        lock.lock()
        active += 1
        maximum = max(maximum, active)
        recordedSeeds.append(source.grainSeed)
        let failure = nextError
        nextError = nil
        let observer = startObserver
        startObserver = nil
        lock.unlock()
        defer { lock.lock(); active -= 1; lock.unlock() }
        if let failure {
            observer?.resume()
            throw failure
        }
        if holdUntilCancel {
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
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume(throwing: EngineError.cancelled)
    }
}
