import AVFoundation
import CoreGraphics

struct PreviewUniforms: Equatable, Sendable {
    var exposureEV: Float
    var grainStrength: Float
    var halationStrength: Float
    var halationThreshold: Float
    var seed: UInt32
    var transferMode: UInt32
    var flags: UInt32
    var halationRadius: UInt32
}

struct PreviewVertex: Equatable {
    var position: SIMD2<Float>
    var uv: SIMD2<Float>
}

enum PreviewGeometry {
    static func vertices(
        sourceSize: CGSize,
        outputSize: CGSize,
        orientation: AVCaptureVideoOrientation
    ) -> [PreviewVertex] {
        guard sourceSize.width > 0, sourceSize.height > 0,
              outputSize.width > 0, outputSize.height > 0 else { return [] }

        let positions = [
            SIMD2<Float>(-1, -1),
            SIMD2<Float>(1, -1),
            SIMD2<Float>(-1, 1),
            SIMD2<Float>(1, 1),
        ]
        let landscapeUV = [
            SIMD2<Float>(0, 1),
            SIMD2<Float>(1, 1),
            SIMD2<Float>(0, 0),
            SIMD2<Float>(1, 0),
        ]
        let uv = landscapeUV.map { value in
            switch orientation {
            case .portrait:
                return SIMD2(value.y, 1 - value.x)
            case .portraitUpsideDown:
                return SIMD2(1 - value.y, value.x)
            case .landscapeLeft:
                return SIMD2(1 - value.x, 1 - value.y)
            case .landscapeRight:
                return value
            @unknown default:
                return value
            }
        }

        let quarterTurn = orientation == .portrait || orientation == .portraitUpsideDown
        let sourceAspect = quarterTurn
            ? sourceSize.height / sourceSize.width
            : sourceSize.width / sourceSize.height
        let outputAspect = outputSize.width / outputSize.height
        var scale = SIMD2<Double>(1, 1)
        if sourceAspect > outputAspect {
            scale.x = sourceAspect / outputAspect
        } else if sourceAspect < outputAspect {
            scale.y = outputAspect / sourceAspect
        }

        return positions.indices.map { index in
            PreviewVertex(
                position: SIMD2(
                    Float(Double(positions[index].x) * scale.x),
                    Float(Double(positions[index].y) * scale.y)
                ),
                uv: uv[index]
            )
        }
    }
}
