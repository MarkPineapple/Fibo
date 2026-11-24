import AVFoundation
import SwiftUI
import UIKit

struct NativeCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let onInterfaceOrientationChange: (UIInterfaceOrientation) -> Void

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.onInterfaceOrientationChange = onInterfaceOrientationChange
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        view.syncInterfaceOrientation()
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.onInterfaceOrientationChange = onInterfaceOrientationChange
        uiView.syncInterfaceOrientation()
    }

    final class PreviewView: UIView {
        override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onInterfaceOrientationChange: ((UIInterfaceOrientation) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            syncInterfaceOrientation()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            syncInterfaceOrientation()
        }

        func syncInterfaceOrientation() {
            let interfaceOrientation = window?.windowScene?.interfaceOrientation ?? .unknown
            onInterfaceOrientationChange?(interfaceOrientation)
            guard let videoOrientation = CaptureOrientation.videoOrientation(for: interfaceOrientation),
                  let connection = videoPreviewLayer.connection,
                  connection.isVideoOrientationSupported else { return }
            connection.videoOrientation = videoOrientation
        }
    }
}
