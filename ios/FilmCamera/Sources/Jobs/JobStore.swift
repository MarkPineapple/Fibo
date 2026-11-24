import Foundation

final class JobStore {
    let root: URL
    private(set) var recoveryWarning: String?
    private let removeItem: (URL) throws -> Void

    init(root: URL? = nil, removeItem: @escaping (URL) throws -> Void = {
        try FileManager.default.removeItem(at: $0)
    }) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FilmCamera/Jobs", isDirectory: true)
        self.removeItem = removeItem
    }

    func adopt(_ source: CapturedSource) throws -> CaptureJob {
        let folder = root.appendingPathComponent(source.id.uuidString, isDirectory: true)
        let ext = source.codec == "jpg" ? "jpg" : "heic"
        let destination = folder.appendingPathComponent("source.\(ext)")
        var job = CaptureJob(source: source)
        var createdFolder = false
        var moved = false
        do {
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                createdFolder = true
            }
            try FileManager.default.moveItem(at: source.url, to: destination)
            moved = true
            job.source.url = destination
            try save(job)
            return job
        } catch {
            if moved {
                do {
                    try FileManager.default.moveItem(at: destination, to: source.url)
                } catch {
                    throw CaptureError.failed("任务落盘失败，原片保留在 \(destination.path)：\(error)")
                }
            }
            if createdFolder {
                try? FileManager.default.removeItem(at: folder)
            }
            throw error
        }
    }

    func save(_ job: CaptureJob) throws {
        let folder = root.appendingPathComponent(job.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(job).write(to: folder.appendingPathComponent("job.json"), options: .atomic)
    }

    @discardableResult
    func markSaved(_ job: CaptureJob, asset: String) throws -> CaptureJob {
        var saved = job
        saved.state = .saved
        saved.assetLocalIdentifier = asset
        saved.failureMessage = nil
        try save(saved)
        return saved
    }

    func delete(_ job: CaptureJob) throws {
        guard job.state != .running && job.state != .saving else {
            throw CaptureError.failed("运行中的任务不能删除")
        }
        try removeItem(at: root.appendingPathComponent(job.id.uuidString, isDirectory: true))
    }

    private func isUnreadable(_ folder: URL) -> Bool {
        let name = folder.lastPathComponent
        return name.hasSuffix(".unreadable") || name.contains(".unreadable-")
    }

    private func preserveUnreadable(_ folder: URL) throws {
        var destination = folder.appendingPathExtension("unreadable")
        if FileManager.default.fileExists(atPath: destination.path) {
            destination = folder.appendingPathExtension("unreadable-\(UUID().uuidString)")
        }
        try FileManager.default.moveItem(at: folder, to: destination)
        recoveryWarning = "发现无法恢复的任务；原始文件已保留在 .unreadable 目录"
    }

    func loadRecovered() throws -> [CaptureJob] {
        recoveryWarning = nil
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let folders = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var jobs: [CaptureJob] = []
        for folder in folders {
            if isUnreadable(folder) {
                recoveryWarning = "发现无法恢复的任务；原始文件已保留在 .unreadable 目录"
                continue
            }
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else { continue }
            let file = folder.appendingPathComponent("job.json")
            if !FileManager.default.fileExists(atPath: file.path) {
                guard UUID(uuidString: folder.lastPathComponent) != nil else { continue }
                let contents = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                if !contents.isEmpty { try preserveUnreadable(folder) }
                continue
            }
            var job: CaptureJob
            do {
                job = try JSONDecoder().decode(CaptureJob.self, from: Data(contentsOf: file))
            } catch {
                try preserveUnreadable(folder)
                continue
            }
            guard folder.lastPathComponent == job.id.uuidString else {
                try preserveUnreadable(folder)
                continue
            }
            let ext = job.source.codec == "jpg" ? "jpg" : "heic"
            job.source.url = folder.appendingPathComponent("source.\(ext)")
            guard FileManager.default.fileExists(atPath: job.source.url.path) else {
                try preserveUnreadable(folder)
                continue
            }
            switch job.state {
            case .running:
                job.state = .needsRetry
                job.failureMessage = "精算被中断，原始照片已保留"
            case .saving:
                job.state = .needsRetry
                job.failureMessage = "相册保存未确认，请先检查相册；重试可能产生重复"
            case .saved:
                try removeItem(at: folder)
                continue
            case .queued, .waitingMemory, .needsRetry, .failed:
                break
            }
            try save(job)
            jobs.append(job)
        }
        return jobs.sorted {
            if $0.source.createdAt == $1.source.createdAt { return $0.id.uuidString < $1.id.uuidString }
            return $0.source.createdAt < $1.source.createdAt
        }
    }
}
