import Foundation
import Observation
import OSLog
import UIKit

@Observable
@MainActor
final class RenderCoordinator {
    static let capacity = 3
    static let photoPermissionDeniedMessage = "需要相册权限才能保存成片；原始照片已保留"
    private(set) var jobs: [CaptureJob] = []
    private(set) var lastEvent: String?
    private let store: JobStore
    private let processor: CaptureProcessing
    private let memory: CaptureMemoryBudgeting
    private struct ActiveOperation: Equatable {
        let id: UUID
        let attempt: Int
    }
    private var pumpTask: Task<Void, Never>?
    private var activeOperation: ActiveOperation?
    private var pumpHasStarted = false
    private var isForeground = true
    private var cameraLive = true
    private var persistenceSuspended = false

    init(store: JobStore, processor: CaptureProcessing, memory: CaptureMemoryBudgeting) {
        self.store = store
        self.processor = processor
        self.memory = memory
    }

    func restore() throws {
        guard pumpTask == nil, !pumpHasStarted else {
            throw CaptureError.failed("只能在冷启动且尚未调度时恢复任务")
        }
        jobs = try store.loadRecovered()
        lastEvent = store.recoveryWarning
    }

    func enqueue(_ source: CapturedSource) throws {
        guard jobs.count < Self.capacity else { throw CaptureError.queueFull }
        let job = try store.adopt(source)
        jobs.append(job)
        pump()
    }

    private func requireSettled(_ id: UUID) throws {
        guard activeOperation?.id == id else { return }
        throw CaptureError.failed("上次处理尚未结束；为避免重复保存，请稍候再重试或移除")
    }

    func retry(_ id: UUID) throws {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].state == .failed || jobs[index].state == .needsRetry else { return }
        try requireSettled(id)
        persistenceSuspended = false
        jobs[index].state = .queued
        jobs[index].failureMessage = nil
        jobs[index].attempt += 1
        if let error = persistAfterMutation(index) {
            throw error
        }
        pump()
    }

    func discard(_ id: UUID) throws {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].state != .running && jobs[index].state != .saving else { return }
        try requireSettled(id)
        try store.delete(jobs[index])
        jobs.remove(at: index)
    }

    func interrupt() {
        isForeground = false
        cameraLive = false
        processor.cancel()
        for index in jobs.indices where jobs[index].state == .running || jobs[index].state == .saving {
            let wasSaving = jobs[index].state == .saving
            jobs[index].state = .needsRetry
            jobs[index].failureMessage = wasSaving
                ? "相册保存未确认，请先检查相册；重试可能产生重复"
                : "进入后台，精算已停止；原始照片已保留"
            persistAfterMutation(index)
        }
    }

    func resume(cameraIsLive: Bool) {
        isForeground = true
        cameraLive = cameraIsLive
        pump()
    }

    private func isCancellation(_ error: Error) -> Bool {
        if let engineError = error as? EngineError, case .cancelled = engineError { return true }
        if let captureError = error as? CaptureError, case .cancelled = captureError { return true }
        return false
    }

    private static func machineIdentifier() -> String {
        var systemInfo = utsname()
        guard uname(&systemInfo) == 0 else { return "unknown" }
        let machineCapacity = MemoryLayout.size(ofValue: systemInfo.machine)
        return withUnsafePointer(to: &systemInfo.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: machineCapacity) { machine in
                guard let identifier = String(validatingCString: machine), !identifier.isEmpty else { return "unknown" }
                return identifier
            }
        }
    }

    @discardableResult
    private func persistAfterMutation(_ index: Int) -> Error? {
        do {
            try store.save(jobs[index])
            return nil
        } catch {
            jobs[index].state = .failed
            jobs[index].failureMessage = "任务状态保存失败：\(error)"
            lastEvent = jobs[index].failureMessage
            do {
                try store.save(jobs[index])
            } catch {
                persistenceSuspended = true
                lastEvent = "任务与失败状态均未能落盘；已停止自动调度，请保留原片并显式重试：\(error)"
            }
            return error
        }
    }

    private func pump() {
        pumpHasStarted = true
        guard isForeground, !persistenceSuspended, pumpTask == nil,
              let index = jobs.firstIndex(where: { $0.state == .queued || $0.state == .waitingMemory }) else { return }
        guard memory.fits(cameraLive: cameraLive) else {
            jobs[index].state = .waitingMemory
            jobs[index].failureMessage = "等待足够内存；不会降低成片质量"
            persistAfterMutation(index)
            return
        }
        jobs[index].state = .running
        jobs[index].failureMessage = nil
        guard persistAfterMutation(index) == nil else { return }
        let job = jobs[index]
        let operation = ActiveOperation(id: job.id, attempt: job.attempt)
        activeOperation = operation
        pumpTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeOperation == operation { self.activeOperation = nil }
                self.pumpTask = nil
                self.pump()
            }
            do {
                guard let current = self.jobs.firstIndex(where: {
                    $0.id == job.id && $0.attempt == job.attempt
                }), self.jobs[current].state == .running, self.isForeground else { return }
                self.jobs[current].state = .saving
                if self.persistAfterMutation(current) != nil { return }
                self.processor.prepare(job.id)
                let result = try await self.processor.process(job.source, operation: job.id)
                guard let completedCurrent = self.jobs.firstIndex(where: {
                    $0.id == job.id && $0.attempt == job.attempt
                }) else { return }
                let saved = try self.store.markSaved(self.jobs[completedCurrent], asset: result.assetLocalIdentifier)
                self.jobs[completedCurrent] = saved
                self.lastEvent = "已存入相册"
                do {
                    try self.store.delete(saved)
                } catch {
                    self.lastEvent = "已存入相册；临时文件清理失败，将在下次启动重试：\(error)"
                }
                self.jobs.remove(at: completedCurrent)
                let outputWidth = result.outputMetrics.map { String($0.width) } ?? "unknown"
                let outputHeight = result.outputMetrics.map { String($0.height) } ?? "unknown"
                os_log("capture=%{public}@ width=%{public}@ height=%{public}@ model=%{public}@ system=%{public}@ elapsed_ms=%{public}.3f peak=%{public}llu engine=%{public}llu",
                       log: .default, type: .info, job.id.uuidString, outputWidth, outputHeight,
                       Self.machineIdentifier(), UIDevice.current.systemVersion,
                       result.metrics.engineMilliseconds, result.metrics.peakFootprint, result.metrics.engineHeldBytes)
            } catch {
                guard let current = self.jobs.firstIndex(where: {
                    $0.id == job.id && $0.attempt == job.attempt
                }) else { return }
                if self.jobs[current].state != .needsRetry {
                    let wasSaving = self.jobs[current].state == .saving || self.jobs[current].state == .saved
                    let cancelled = self.isCancellation(error)
                    let photoPermissionDenied = (error as? CaptureError) == .photoPermissionDenied
                    self.jobs[current].state = cancelled ? .needsRetry : .failed
                    if photoPermissionDenied {
                        self.jobs[current].failureMessage = Self.photoPermissionDeniedMessage
                    } else {
                        self.jobs[current].failureMessage = wasSaving && !cancelled
                            ? "保存可能已开始，请先检查相册；\(error)"
                            : String(describing: error)
                    }
                    self.persistAfterMutation(current)
                }
                if !self.persistenceSuspended {
                    self.lastEvent = self.jobs[current].failureMessage ?? String(describing: error)
                }
            }
        }
    }

#if DEBUG
    func drainForTesting() async {
        while true {
            if let task = pumpTask {
                await task.value
                continue
            }
            if jobs.contains(where: { $0.state == .queued || $0.state == .waitingMemory }) {
                pump()
                if pumpTask != nil { continue }
            }
            break
        }
    }
#endif
}
