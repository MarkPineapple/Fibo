import CoreGraphics
import Foundation
import Metal

enum EngineError: Error {
    case failed(String), resource(String), cancelled
}

struct PixelSize: Codable, Equatable, Sendable {
    var width: Int
    var height: Int
}

struct DecodedFrame {
    let buffer: MTLBuffer
    let size: PixelSize
    let channels: Int
}

struct RenderedPixels {
    let texture: MTLTexture
    let rgba16: UnsafePointer<UInt16>
    let size: PixelSize
    let rowStridePixels: Int
}

struct RenderMetrics: Codable, Equatable, Sendable {
    var rowStridePixels: Int
    var engineMilliseconds: Double
    var peakFootprint: UInt64
    var engineHeldBytes: UInt64
}

struct RenderedPhoto {
    let image: CGImage
    let metrics: RenderMetrics
}

protocol CaptureRendering: AnyObject {
    func prepare(operation: UUID)
    func render(_ source: CapturedSource, operation: UUID) async throws -> RenderedPhoto
    func cancel()
}

struct OutputTransformData {
    var matrix: [Float]
    var sourceCctfMode: UInt32
    var targetCctfMode: UInt32
    var toXYZ: [Float]
    var toRGB: [Float]
    var k: [Float]
    var compresses: Bool
    var compressesLightness: Bool
    var cmaxRows: Int
    var cmaxColumns: Int
    var cmax: [Float]
}
