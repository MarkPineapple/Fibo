import SwiftUI

@main
struct FilmCameraApp: App {
    var body: some Scene {
        WindowGroup { CameraRootView() }
    }
}

@MainActor
private struct CameraRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var camera: CameraController?
    @State private var model: CameraViewModel?
    @State private var startupError: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model, let camera {
                CameraScreen(model: model, session: camera.session)
            } else {
                startupContent
            }
        }
        .task { await assembleCamera() }
        .onChange(of: scenePhase) { _, phase in
            guard let model else { return }
            switch phase {
            case .background:
                Task { await model.background() }
            case .active:
                Task { await model.foreground() }
            default:
                break
            }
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
            let photos = SystemPhotoLibrary()
            let processor = CaptureProcessor(renderer: engine, photos: photos)
            let coordinator = RenderCoordinator(store: JobStore(), processor: processor, memory: CaptureMemoryPolicy())
            let model = CameraViewModel(settings: SettingsStore(defaults: .standard), camera: camera, coordinator: coordinator)
            self.camera = camera
            self.model = model
            await model.start()
        } catch {
            startupError = "胶片引擎启动失败，无法拍摄：\(error)"
        }
    }
}
