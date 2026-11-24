import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class CameraPreviewOrientationSource {
    private weak var previewView: NativeCameraPreview.PreviewView?
    private let reader: (() -> UIInterfaceOrientation?)?

    init(reader: (() -> UIInterfaceOrientation?)? = nil) {
        self.reader = reader
    }

    func attach(to previewView: NativeCameraPreview.PreviewView) {
        self.previewView = previewView
    }

    var currentInterfaceOrientation: UIInterfaceOrientation? {
        if let reader { return reader() }
        return previewView?.window?.windowScene?.interfaceOrientation
    }
}

struct NativeCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let orientationSource: CameraPreviewOrientationSource

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        orientationSource.attach(to: view)
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        view.syncInterfaceOrientation()
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        orientationSource.attach(to: uiView)
        uiView.syncInterfaceOrientation()
    }

    final class PreviewView: UIView {
        override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private weak var observedScene: UIWindowScene?
        private var coordinateSpaceObserver: NSObjectProtocol?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateCoordinateSpaceObserver()
            syncInterfaceOrientation()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            syncInterfaceOrientation()
        }

        deinit {
            if let coordinateSpaceObserver {
                NotificationCenter.default.removeObserver(coordinateSpaceObserver)
            }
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

        func syncInterfaceOrientation() {
            guard let interfaceOrientation = window?.windowScene?.interfaceOrientation,
                  let videoOrientation = CaptureOrientation.videoOrientation(for: interfaceOrientation),
                  let connection = videoPreviewLayer.connection,
                  connection.isVideoOrientationSupported else { return }
            connection.videoOrientation = videoOrientation
        }
    }
}
