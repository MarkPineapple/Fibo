import AVFoundation
import SwiftUI

@MainActor
struct CameraScreen: View {
    let model: CameraViewModel
    let session: AVCaptureSession
    let previewModel: CameraPreviewModel
    let renderer: MetalPreviewRenderer?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var previewOrientation = CameraPreviewOrientationSource()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Text(previewModel.recipeDisplayName).font(.headline)
                    Spacer()
                    Text("12 MP · P3 HEIC").font(.caption)
                }
                .foregroundStyle(.white)
                .padding(.horizontal)
                .frame(minHeight: 44)

                if let renderer, let asset = previewModel.activeAsset, !previewModel.showsNativePreview {
                    MetalCameraPreview(
                        renderer: renderer,
                        asset: asset,
                        uniforms: PreviewUniforms.make(
                            settings: model.settings.settings,
                            quality: previewModel.quality,
                            seed: asset.previewSeed
                        ),
                        quality: previewModel.quality,
                        renderingEnabled: previewModel.metalRendererEnabled,
                        orientationSource: previewOrientation
                    )
                    .clipShape(Rectangle())
                    .accessibilityLabel("胶片近似预览")
                    .frame(maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
                } else {
                    NativeCameraPreview(session: session, orientationSource: previewOrientation)
                        .clipShape(Rectangle())
                        .accessibilityLabel("原生相机取景")
                        .frame(maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
                }

                Text(previewModel.previewMessage)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(.black)

                if previewModel.canReloadPreview {
                    Button("重新加载预览资源") { previewModel.reloadPreview() }
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .frame(minHeight: 44)
                }

                ScrollView {
                    VStack(spacing: 8) {
                        recipeSelector

                        HStack {
                            Text("胶片曝光")
                            Slider(value: Binding(
                                get: { model.settings.settings.exposureCompensationEV },
                                set: { model.settings.update(exposureCompensationEV: $0) }),
                                in: -2...2, step: 0.5)
                            .frame(minHeight: 44)
                            .accessibilityLabel("胶片曝光补偿")
                            Text("\(model.settings.settings.exposureCompensationEV, specifier: "%+.1f") EV")
                                .frame(minWidth: 64)
                        }
                        .frame(minHeight: 44)

                        HStack {
                            Toggle("颗粒", isOn: Binding(
                                get: { model.settings.settings.grainEnabled },
                                set: { model.settings.update(grainEnabled: $0) }))
                            .frame(minHeight: 44)
                            Toggle("光晕", isOn: Binding(
                                get: { model.settings.settings.halationEnabled },
                                set: { model.settings.update(halationEnabled: $0) }))
                            .frame(minHeight: 44)
                        }
                        .foregroundStyle(.white)

                        statusAndActions

                        Button {
                            Task {
                                do {
                                    try await model.shutter(orientation: currentOrientation())
                                } catch {
                                    if model.banner == nil { model.banner = String(describing: error) }
                                }
                            }
                        } label: {
                            Circle().stroke(.white, lineWidth: 4).frame(width: 68, height: 68)
                                .overlay(Circle().fill(.white).frame(width: 56, height: 56))
                        }
                        .frame(width: 76, height: 76)
                        .disabled(!model.ready || model.capturing)
                        .accessibilityLabel("拍摄并精算")
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }
                .background(.black)
                .foregroundStyle(.white)
            }
        }
    }

    @ViewBuilder
    private var recipeSelector: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 8) { recipeButtons }
        } else {
            HStack(spacing: 8) { recipeButtons }
        }
    }

    @ViewBuilder
    private var recipeButtons: some View {
        ForEach(model.recipeStore.orderedRecipes, id: \.id) { recipe in
            let selected = model.settings.selectedRecipeID == recipe.id
            Button { model.selectRecipe(recipe.id) } label: {
                Text(recipe.displayName).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .tint(selected ? .white : .gray)
            .accessibilityLabel(recipe.displayName)
            .accessibilityHint("选择后，新拍摄使用\(recipe.displayName)")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    @ViewBuilder
    private var statusAndActions: some View {
        VStack {
            if model.capturing || model.coordinator.jobs.contains(where: { $0.state == .running || $0.state == .saving }) {
                Label("正在精算，可继续取景", systemImage: "hourglass")
            } else if let event = model.coordinator.lastEvent {
                Label(event, systemImage: event == "已存入相册" ? "checkmark.circle" : "exclamationmark.triangle")
            }
            if let banner = model.banner { Text(banner).multilineTextAlignment(.center) }
            ForEach(model.coordinator.jobs) { job in
                if job.state == .failed || job.state == .needsRetry || job.state == .waitingMemory {
                    jobRow(job)
                }
            }
            if needsSettings {
                Button("打开系统设置") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                    .frame(minHeight: 44)
            }
        }
        .font(.footnote)
        .foregroundStyle(.white)
    }

    private var needsSettings: Bool {
        model.showSettings || model.coordinator.jobs.contains {
            $0.failureMessage == RenderCoordinator.photoPermissionDeniedMessage
        }
    }

    private func jobMessage(_ job: CaptureJob) -> String {
        if job.state == .waitingMemory {
            return "等待足够内存；不会降低成片质量。回到前台后自动重试"
        }
        return job.failureMessage ?? "照片尚未保存"
    }

    @ViewBuilder
    private func jobRow(_ job: CaptureJob) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                Text(jobMessage(job))
                HStack {
                    if job.state != .waitingMemory {
                        Button("重试") { retry(job.id) }
                            .frame(minWidth: 64, minHeight: 44)
                    }
                    Button("移除") { discard(job.id) }
                        .frame(minWidth: 64, minHeight: 44)
                }
            }
        } else {
            HStack {
                Text(jobMessage(job))
                if job.state != .waitingMemory {
                    Button("重试") { retry(job.id) }
                        .frame(minWidth: 64, minHeight: 44)
                }
                Button("移除") { discard(job.id) }
                    .frame(minWidth: 64, minHeight: 44)
            }
        }
    }

    private func retry(_ id: UUID) {
        do { try model.coordinator.retry(id) } catch { model.banner = String(describing: error) }
    }

    private func discard(_ id: UUID) {
        do { try model.coordinator.discard(id) } catch { model.banner = String(describing: error) }
    }

    private func currentOrientation() throws -> AVCaptureVideoOrientation {
        guard let interfaceOrientation = previewOrientation.currentInterfaceOrientation,
              let orientation = CaptureOrientation.videoOrientation(for: interfaceOrientation) else {
            throw CaptureError.failed("无法确认拍摄方向，请保持设备方向稳定后重试")
        }
        return orientation
    }
}
