import AVFoundation
import Foundation
import Observation
import UIKit

@Observable
@MainActor
final class CameraViewModel {
    let settings: SettingsStore
    let coordinator: RenderCoordinator
    private let camera: CameraDriving
    private(set) var ready = false
    private(set) var capturing = false
    var banner: String?
    var showSettings = false

    init(settings: SettingsStore, camera: CameraDriving, coordinator: RenderCoordinator) {
        self.settings = settings
        self.camera = camera
        self.coordinator = coordinator
    }

    func start() async {
        ready = false
        do {
            try await camera.start()
            try coordinator.restore()
            ready = true
            banner = nil
            showSettings = false
            coordinator.resume(cameraIsLive: true)
        } catch {
            ready = false
            banner = (error as? CaptureError) == .cameraPermissionDenied ? "需要相机权限才能拍摄" : String(describing: error)
            showSettings = (error as? CaptureError) == .cameraPermissionDenied
        }
    }

    func shutter(orientation: AVCaptureVideoOrientation) async throws {
        guard ready, !capturing else { return }
        if coordinator.jobs.count >= RenderCoordinator.capacity {
            banner = "已有 3 张照片等待处理，请先重试或移除任务"
            throw CaptureError.queueFull
        }
        capturing = true
        defer { capturing = false }
        let snapshot = settings.settings
        let seed = Int.random(in: 1...Int(Int32.max))
        do {
            let source = try await camera.capture(settings: snapshot, grainSeed: seed, orientation: orientation)
            try coordinator.enqueue(source)
            banner = nil
        } catch {
            banner = (error as? CaptureError) == .queueFull ? "已有 3 张照片等待处理，请先重试或移除任务" : String(describing: error)
            showSettings = (error as? CaptureError) == .photoPermissionDenied
            throw error
        }
    }

    func background() async {
        ready = false
        coordinator.interrupt()
        await camera.stop()
    }

    func foreground() async {
        await start()
    }
}
