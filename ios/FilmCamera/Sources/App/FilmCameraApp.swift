import Metal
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
        switch phase {
        case .background:
            enterBackground()
        case .inactive:
            enterInactive()
        case .active:
            break
        @unknown default:
            enterInactive()
        }
        guard let model else { return }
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
            enterBackground()
            await model.background()
            guard latestPhase == .background else { return }
            synchronizeRendering()
        case .inactive:
            enterInactive()
        case .active:
            guard latestPhase == .active else { return }
            if let previewModel { previewModel.foreground() }
            await model.foreground()
            guard latestPhase == .active else {
                synchronizeRendering()
                return
            }
            synchronizeRendering()
        @unknown default:
            enterInactive()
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
        renderer?.setRenderingEnabled(false)
        switch latestPhase {
        case .active:
            if let previewModel { previewModel.foreground() }
            await model.start()
            guard latestPhase == .active else {
                synchronizeRendering()
                return
            }
            synchronizeRendering()
        case .background:
            enterBackground()
            await model.background()
            guard latestPhase == .background else { return }
            synchronizeRendering()
        case .inactive:
            enterInactive()
            await model.background()
            guard latestPhase == .inactive else { return }
            synchronizeRendering()
        @unknown default:
            enterBackground()
            await model.background()
            guard latestPhase == .background else { return }
            synchronizeRendering()
        }
    }

    func synchronizeRendering() {
        guard latestPhase == .active else {
            renderer?.setRenderingEnabled(false)
            return
        }
        renderer?.setRenderingEnabled(previewModel?.metalRendererEnabled ?? false)
    }

    private func enterInactive() {
        if let previewModel { previewModel.inactive() }
        synchronizeRendering()
    }

    private func enterBackground() {
        if let previewModel { previewModel.background() }
        synchronizeRendering()
    }
}

@MainActor
func connectPreviewInputCallbacks(
    renderer: MetalPreviewRenderer,
    previewModel: CameraPreviewModel
) {
    // Renderer delivers on the main queue. Commit validation and both state changes atomically.
    renderer.rejectionHandler = { [weak previewModel, weak renderer] token, reason in
        MainActor.assumeIsolated {
            guard let previewModel, let renderer else { return }
            renderer.commitRejectionDelivery(token: token, reason: reason, model: previewModel)
        }
    }
    renderer.validFrameHandler = { [weak previewModel, weak renderer] token in
        MainActor.assumeIsolated {
            guard let previewModel, let renderer else { return }
            renderer.commitValidFrameDelivery(token: token, model: previewModel)
        }
    }
}

struct CameraPreviewAssembly {
    let model: CameraPreviewModel
    let renderer: MetalPreviewRenderer?
}

@MainActor
func assembleCameraPreview(
    device: MTLDevice,
    bundle: Bundle = .main,
    recipeStore: RecipeStore? = nil,
    selectedRecipeID: String? = nil,
    rendererFactory: (MTLDevice, Bundle) throws -> MetalPreviewRenderer = { device, bundle in
        try MetalPreviewRenderer(device: device, bundle: bundle)
    }
) -> CameraPreviewAssembly {
    let resolvedStore: RecipeStore?
    let preparer: any PreviewAssetPreparing
    let storeFailureReason: String?
    do {
        let store = try recipeStore ?? RecipeStore(bundle: bundle)
        resolvedStore = store
        preparer = BundlePreviewAssetPreparer(store: store, device: device)
        storeFailureReason = nil
    } catch {
        let reason = String(describing: error)
        resolvedStore = nil
        preparer = FailedPreviewAssetPreparer(reason: reason)
        storeFailureReason = reason
    }

    let renderer: MetalPreviewRenderer?
    let rendererFailureReason: String?
    do {
        renderer = try rendererFactory(device, bundle)
        rendererFailureReason = nil
    } catch {
        renderer = nil
        rendererFailureReason = String(describing: error)
    }
    let unavailableReason = rendererFailureReason ?? storeFailureReason
    let initialRecipeID = selectedRecipeID ?? resolvedStore?.defaultRecipeID ?? RecipeStore.historicalDaylightRecipeID
    let initialRecipe = resolvedStore.flatMap { try? $0.recipe(id: initialRecipeID) }
    let initialDisplayName = initialRecipe?.displayName ??
        (initialRecipeID == RecipeStore.historicalDaylightRecipeID ? "日光 250D" : initialRecipeID)

    let model = CameraPreviewModel(
        requestedRecipeID: initialRecipeID,
        recipeDisplayName: initialDisplayName,
        recipeStore: resolvedStore,
        preparer: preparer,
        qualityHandler: { [weak renderer] quality in
            renderer?.update(quality: quality)
        },
        memoryWarningHandler: { [weak renderer] in
            renderer?.flushTextureCache()
        },
        rendererUnavailableReason: unavailableReason,
        reloadHandler: { [weak renderer] in
            renderer?.prepareForReload()
        }
    )
    if let renderer {
        connectPreviewInputCallbacks(renderer: renderer, previewModel: model)
        renderer.update(quality: model.quality)
        renderer.setRenderingEnabled(model.metalRendererEnabled)
    }
    return CameraPreviewAssembly(model: model, renderer: renderer)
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
            if let model, let camera, let previewModel {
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
        let engine: EngineClient
        let recipeStore: RecipeStore
        let settings: SettingsStore
        do {
            recipeStore = try await Task.detached {
                try RecipeStore(bundle: .main)
            }.value
            settings = SettingsStore(defaults: .standard, recipeStore: recipeStore)
            engine = try await Task.detached {
                try EngineClient(bundle: .main, recipeStore: recipeStore)
            }.value
        } catch {
            startupError = "胶片引擎启动失败，无法拍摄：\(error)"
            return
        }

        let camera = CameraController()
        let preview = assembleCameraPreview(
            device: engine.metalDevice,
            recipeStore: recipeStore,
            selectedRecipeID: settings.selectedRecipeID
        )
        let previewModel = preview.model
        if let renderer = preview.renderer {
            camera.previewSink = renderer
            previewModel.select(settings.selectedRecipeID)
        }

        let photos = SystemPhotoLibrary()
        let processor = CaptureProcessor(renderer: engine, photos: photos)
        let coordinator = RenderCoordinator(store: JobStore(), processor: processor, memory: CaptureMemoryPolicy())
        let model = CameraViewModel(
            settings: settings,
            camera: camera,
            coordinator: coordinator, previewModel: previewModel
        )
        self.camera = camera
        self.model = model
        self.previewModel = previewModel
        self.renderer = preview.renderer
        await phases.attach(model, previewModel: previewModel, renderer: preview.renderer)
    }
}
