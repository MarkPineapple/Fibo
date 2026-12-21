import AVFoundation
import Foundation
import Observation
import UIKit

@Observable
@MainActor
final class CameraViewModel {
    let settings: SettingsStore
    var recipeStore: RecipeStore { settings.recipeStore }
    let coordinator: RenderCoordinator
    private let camera: CameraDriving
    private let previewModel: CameraPreviewModel?
    private(set) var ready = false
    private(set) var capturing = false
    var banner: String?
    var showSettings = false
    private var hasRestored = false
    private var lifecycleGeneration: UInt = 0
    private var lifecycleTail: Task<Void, Never>?
    private var wantsCamera = false

    init(
        settings: SettingsStore,
        camera: CameraDriving,
        coordinator: RenderCoordinator,
        previewModel: CameraPreviewModel? = nil
    ) {
        self.settings = settings
        self.camera = camera
        self.coordinator = coordinator
        self.previewModel = previewModel
    }

    func selectRecipe(_ recipeID: String) {
        do {
            try settings.selectRecipe(recipeID)
            previewModel?.select(recipeID)
        } catch {
            banner = String(describing: error)
        }
    }

    func start() async {
        await activate()
    }

    func foreground() async {
        await activate()
    }

    private func activate() async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        wantsCamera = true
        ready = false
        do {
            try restoreOnceIfNeeded()
        } catch {
            banner = String(describing: error)
            showSettings = false
            return
        }
        await enqueueLifecycle(generation: generation, shouldStart: true)
    }

    private func restoreOnceIfNeeded() throws {
        guard !hasRestored else { return }
        try coordinator.restore()
        hasRestored = true
    }

    private func enqueueLifecycle(generation: UInt, shouldStart: Bool) async {
        let previous = lifecycleTail
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if shouldStart {
                await self.startCamera(generation: generation)
            } else {
                await self.stopCamera(generation: generation)
            }
        }
        lifecycleTail = task
        await task.value
    }

    private func startCamera(generation: UInt) async {
        guard generation == lifecycleGeneration, wantsCamera else { return }
        do {
            try await camera.start()
            guard generation == lifecycleGeneration, wantsCamera else {
                await camera.stop()
                return
            }
            ready = true
            banner = nil
            showSettings = false
            coordinator.resume(cameraIsLive: true)
        } catch {
            guard generation == lifecycleGeneration, wantsCamera else {
                await camera.stop()
                return
            }
            ready = false
            banner = (error as? CaptureError) == .cameraPermissionDenied ? "需要相机权限才能拍摄" : String(describing: error)
            showSettings = (error as? CaptureError) == .cameraPermissionDenied
            coordinator.resume(cameraIsLive: false)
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
        let settingsSnapshot = settings.settings
        let recipeSnapshot = settings.selectedRecipeID
        let seed = Int.random(in: 1...Int(Int32.max))
        do {
            let source = try await camera.capture(settings: settingsSnapshot, recipeID: recipeSnapshot, grainSeed: seed,
                                                  orientation: orientation)
            try coordinator.enqueue(source)
            banner = nil
        } catch {
            banner = (error as? CaptureError) == .queueFull ? "已有 3 张照片等待处理，请先重试或移除任务" : String(describing: error)
            showSettings = (error as? CaptureError) == .photoPermissionDenied
            throw error
        }
    }

    func background() async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        wantsCamera = false
        ready = false
        coordinator.interrupt()
        await enqueueLifecycle(generation: generation, shouldStart: false)
    }

    private func stopCamera(generation: UInt) async {
        await camera.stop()
        guard generation == lifecycleGeneration, !wantsCamera else { return }
        ready = false
    }
}
