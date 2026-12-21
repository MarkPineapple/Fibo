import AVFoundation
import MetalKit
import SwiftUI
import UIKit

final class MetalCameraPreviewView: MTKView {
    private(set) var videoOrientation: AVCaptureVideoOrientation = .landscapeRight
    private weak var observedScene: UIWindowScene?
    private var coordinateSpaceObserver: NSObjectProtocol?

    func configure(device: MTLDevice?) {
        let view = self
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        view.framebufferOnly = true
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.isOpaque = true
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateCoordinateSpaceObserver()
        syncInterfaceOrientation()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncInterfaceOrientation()
        setNeedsDisplay()
    }

    deinit {
        if let coordinateSpaceObserver {
            NotificationCenter.default.removeObserver(coordinateSpaceObserver)
        }
    }

    func syncInterfaceOrientation() {
        guard let interfaceOrientation = window?.windowScene?.interfaceOrientation,
              let orientation = CaptureOrientation.videoOrientation(for: interfaceOrientation),
              orientation != videoOrientation else { return }
        videoOrientation = orientation
        setNeedsDisplay()
    }

    private func updateCoordinateSpaceObserver() {
        let scene = window?.windowScene
        guard scene !== observedScene else { return }
        if let coordinateSpaceObserver {
            NotificationCenter.default.removeObserver(coordinateSpaceObserver)
        }
        coordinateSpaceObserver = nil
        observedScene = scene
        guard let scene else { return }
        coordinateSpaceObserver = NotificationCenter.default.addObserver(
            forName: UIWindowScene.didUpdateCoordinateSpaceNotification,
            object: scene,
            queue: .main
        ) { [weak self] _ in
            self?.syncInterfaceOrientation()
        }
    }
}

struct MetalCameraPreview: UIViewRepresentable {
    let renderer: MetalPreviewRenderer
    let asset: PreviewAsset
    let uniforms: PreviewUniforms
    let quality: PreviewQuality
    let renderingEnabled: Bool
    let orientationSource: CameraPreviewOrientationSource

    func makeUIView(context: Context) -> MetalCameraPreviewView {
        let view = MetalCameraPreviewView(frame: .zero, device: nil)
        renderer.attach(to: view)
        renderer.activate(asset)
        renderer.update(uniforms: uniforms)
        renderer.update(quality: quality)
        renderer.setRenderingEnabled(renderingEnabled)
        orientationSource.attach(to: view)
        view.syncInterfaceOrientation()
        return view
    }

    func updateUIView(_ uiView: MetalCameraPreviewView, context: Context) {
        renderer.attach(to: uiView)
        renderer.activate(asset)
        renderer.update(uniforms: uniforms)
        renderer.update(quality: quality)
        renderer.setRenderingEnabled(renderingEnabled)
        orientationSource.attach(to: uiView)
        uiView.syncInterfaceOrientation()
    }
}
