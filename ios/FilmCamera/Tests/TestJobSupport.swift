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
    private var startObserver: CheckedContinuation<Void, Never>?
    private var holdObserver: CheckedContinuation<Void, Never>?
    private var photosObserver: CheckedContinuation<Void, Never>?
    private var cancelObserver: CheckedContinuation<Void, Never>?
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

    func waitUntilFirstHold() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if holdCount > 0 {
                lock.unlock()
                continuation.resume()
            } else {
                holdObserver = continuation
                lock.unlock()
            }
        }
    }

    func waitUntilFirstPhotosSave() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !recordedAssetIDs.isEmpty {
                lock.unlock()
                continuation.resume()
            } else {
                photosObserver = continuation
                lock.unlock()
            }
        }
    }

    func waitUntilCancelled() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if cancelCount > 0 {
                lock.unlock()
                continuation.resume()
            } else {
                cancelObserver = continuation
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

    private func hold(startObserver: CheckedContinuation<Void, Never>? = nil) async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            waiting = continuation
            holdCount += 1
            let observer = holdObserver
            holdObserver = nil
            lock.unlock()
            startObserver?.resume()
            observer?.resume()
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
