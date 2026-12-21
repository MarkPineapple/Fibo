import SwiftUI

@main
struct FilmCameraApp: App {
    var body: some Scene {
        WindowGroup { CameraRootView() }
    }
}

@MainActor
final class CameraPhaseController {
    private var latestPhase: ScenePhase
    private var model: CameraViewModel?
    private var previewModel: CameraPreviewModel?
    private var renderer: MetalPreviewRenderer?
    private var phaseTail: Task<Void, Never>?

    init(initialPhase: ScenePhase = .active) {
        latestPhase = initialPhase
    }

    func update(_ phase: ScenePhase) {
        latestPhase = phase
        guard let model else { return }
        // Disable drawing on the scene callback itself, before an async camera stop can wait.
        if phase == .background, let previewModel { previewModel.background() }
        if phase == .background || phase == .inactive, let renderer {
            renderer.setRenderingEnabled(false)
        }
        let previous = phaseTail
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.apply(phase, to: model)
        }
        phaseTail = task
    }

    private func apply(_ phase: ScenePhase, to model: CameraViewModel) async {
        switch phase {
        case .background:
            if let previewModel { previewModel.background() }
            if let renderer { renderer.setRenderingEnabled(false) }
            await model.background()
        case .active:
            if let previewModel { previewModel.foreground() }
            await model.foreground()
            if let renderer {
                renderer.setRenderingEnabled(previewModel?.metalRendererEnabled ?? false)
            }
        default:
            if let renderer { renderer.setRenderingEnabled(false) }
        }
    }

    func attach(
        _ model: CameraViewModel,
        previewModel: CameraPreviewModel? = nil,
        renderer: MetalPreviewRenderer? = nil
    ) async {
        guard self.model == nil else { return }
        self.model = model
        self.previewModel = previewModel
        self.renderer = renderer
        switch latestPhase {
        case .active:
            if let previewModel { previewModel.foreground() }
            await model.start()
            if let renderer {
                renderer.setRenderingEnabled(previewModel?.metalRendererEnabled ?? false)
            }
        case .background, .inactive:
            if let previewModel { previewModel.background() }
            if let renderer { renderer.setRenderingEnabled(false) }
            await model.background()
        @unknown default:
            if let previewModel { previewModel.background() }
            if let renderer { renderer.setRenderingEnabled(false) }
            await model.background()
        }
    }
}

@MainActor
private struct CameraRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var camera: CameraController?
    @State private var model: CameraViewModel?
    @State private var previewModel: CameraPreviewModel?
    @State private var renderer: MetalPreviewRenderer?
    @State private var startupError: String?
    @State private var phases = CameraPhaseController()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model, let camera, let previewModel, let renderer {
                CameraScreen(
                    model: model,
                    session: camera.session,
                    previewModel: previewModel,
                    renderer: renderer
                )
            } else {
                startupContent
            }
        }
        .task {
            phases.update(scenePhase)
            await assembleCamera()
        }
        .onChange(of: scenePhase) { _, phase in
            phases.update(phase)
        }
    }

    @ViewBuilder
    private var startupContent: some View {
        VStack(spacing: 16) {
            if let startupError {
                Text(startupError)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
            } else {
                ProgressView().tint(.white)
                Text("正在启动胶片引擎")
                    .foregroundStyle(.white)
            }
            Button {} label: {
                Circle().stroke(.white.opacity(0.4), lineWidth: 4).frame(width: 68, height: 68)
            }
            .frame(width: 76, height: 76)
            .disabled(true)
            .accessibilityLabel("拍摄并精算")
        }
        .padding()
    }

    private func assembleCamera() async {
        guard model == nil, startupError == nil else { return }
        do {
            let engine = try await Task.detached { try EngineClient(bundle: .main) }.value
            let camera = CameraController()
            let renderer = try MetalPreviewRenderer(device: engine.metalDevice)
            let previewModel = CameraPreviewModel(
                preparer: BundlePreviewAssetPreparer(device: engine.metalDevice),
                qualityHandler: { [weak renderer] quality in
                    guard let renderer else { return }
                    renderer.update(quality: quality)
                },
                memoryWarningHandler: { [weak renderer] in
                    guard let renderer else { return }
                    renderer.flushTextureCache()
                }
            )
            renderer.rejectionHandler = { [weak previewModel, weak renderer] reason in
                Task { @MainActor in
                    guard let previewModel, let renderer else { return }
                    previewModel.rejectInput(reason: reason)
                    renderer.setRenderingEnabled(previewModel.metalRendererEnabled)
                }
            }
            renderer.validFrameHandler = { [weak previewModel, weak renderer] in
                Task { @MainActor in
                    guard let previewModel, let renderer else { return }
                    previewModel.recoverInput()
                    renderer.setRenderingEnabled(previewModel.metalRendererEnabled)
                }
            }
            camera.previewSink = renderer
            renderer.update(quality: previewModel.quality)
            renderer.setRenderingEnabled(previewModel.metalRendererEnabled)

            let photos = SystemPhotoLibrary()
            let processor = CaptureProcessor(renderer: engine, photos: photos)
            let coordinator = RenderCoordinator(store: JobStore(), processor: processor, memory: CaptureMemoryPolicy())
            let model = CameraViewModel(settings: SettingsStore(defaults: .standard), camera: camera, coordinator: coordinator)
            self.camera = camera
            self.model = model
            self.previewModel = previewModel
            self.renderer = renderer
            previewModel.select(Daylight250D.id)
            await phases.attach(model, previewModel: previewModel, renderer: renderer)
        } catch {
            startupError = "胶片引擎启动失败，无法拍摄：\(error)"
        }
    }
}
