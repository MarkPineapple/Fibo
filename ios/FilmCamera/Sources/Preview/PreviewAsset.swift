import Foundation
import Metal

enum PreviewAssetError: Error, CustomStringConvertible {
    case missingResource(String)
    case invalidResource(String)
    case metalFailure(String)

    var description: String {
        switch self {
        case .missingResource(let name):
            return "缺少正式预览资源：\(name)"
        case .invalidResource(let reason):
            return "预览资源校验失败：\(reason)"
        case .metalFailure(let reason):
            return "无法准备 Metal 预览资源：\(reason)"
        }
    }
}

final class PreviewAsset: @unchecked Sendable {
    let recipeID: String
    let previewSeed: UInt32
    let grainStrength: Float
    let halationStrength: Float
    let halationThreshold: Float
    let halationRadius: UInt32
    let lutTexture: MTLTexture

    init(
        recipeID: String,
        previewSeed: UInt32,
        grainStrength: Float,
        halationStrength: Float,
        halationThreshold: Float,
        halationRadius: UInt32,
        lutTexture: MTLTexture
    ) {
        self.recipeID = recipeID
        self.previewSeed = previewSeed
        self.grainStrength = grainStrength
        self.halationStrength = halationStrength
        self.halationThreshold = halationThreshold
        self.halationRadius = halationRadius
        self.lutTexture = lutTexture
    }

    static func load(
        validated: ValidatedPreviewAsset,
        device: MTLDevice
    ) throws -> PreviewAsset {
        let size = validated.lutSize
        let expectedLength = size * size * size * 3 * MemoryLayout<Float>.size
        guard size == 33, validated.lutData.count == expectedLength else {
            throw PreviewAssetError.invalidResource("已验证 LUT 的尺寸或长度不匹配")
        }
        let rgbaData = try rgbaFloatData(from: validated.lutData, voxelCount: size * size * size)
        let descriptor = MTLTextureDescriptor.texture3DDescriptor(
            pixelFormat: .rgba32Float,
            width: size,
            height: size,
            depth: size,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor),
              let commandQueue = device.makeCommandQueue() else {
            throw PreviewAssetError.metalFailure("无法创建 33³ rgba32Float LUT 或上传队列")
        }
        let staging = rgbaData.withUnsafeBytes { bytes in
            device.makeBuffer(
                bytes: bytes.baseAddress!,
                length: bytes.count,
                options: .storageModeShared
            )
        }
        guard let staging, let commands = commandQueue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder() else {
            throw PreviewAssetError.metalFailure("无法创建 LUT staging buffer 或 blit 命令")
        }

        let bytesPerRow = size * 4 * MemoryLayout<Float>.size
        let bytesPerImage = size * bytesPerRow
        blit.copy(
            from: staging,
            sourceOffset: 0,
            sourceBytesPerRow: bytesPerRow,
            sourceBytesPerImage: bytesPerImage,
            sourceSize: MTLSize(width: size, height: size, depth: size),
            to: texture,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        // Resource preparation joins only this one upload. No frame draw waits on the GPU.
        let uploadCompleted = DispatchSemaphore(value: 0)
        commands.addCompletedHandler { _ in
            withExtendedLifetime(rgbaData) {}
            withExtendedLifetime(staging) {}
            uploadCompleted.signal()
        }
        commands.commit()
        uploadCompleted.wait()
        guard commands.status == .completed else {
            throw PreviewAssetError.metalFailure(
                commands.error?.localizedDescription ?? "LUT blit 未完成"
            )
        }
        return PreviewAsset(
            recipeID: validated.recipeID,
            previewSeed: validated.previewSeed,
            grainStrength: validated.grainStrength,
            halationStrength: validated.halationStrength,
            halationThreshold: validated.halationThreshold,
            halationRadius: validated.halationRadius,
            lutTexture: texture
        )
    }

    private static func rgbaFloatData(from lutData: Data, voxelCount: Int) throws -> Data {
        var result = Data()
        result.reserveCapacity(voxelCount * 4 * MemoryLayout<Float>.size)
        try lutData.withUnsafeBytes { bytes in
            for voxel in 0..<voxelCount {
                for channel in 0..<3 {
                    let offset = (voxel * 3 + channel) * MemoryLayout<Float>.size
                    let rawBits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    var nativeBits = UInt32(littleEndian: rawBits)
                    guard Float(bitPattern: nativeBits).isFinite else {
                        throw PreviewAssetError.invalidResource("LUT 包含 NaN 或 Inf")
                    }
                    withUnsafeBytes(of: &nativeBits) { result.append(contentsOf: $0) }
                }
                var alpha = Float(1).bitPattern
                withUnsafeBytes(of: &alpha) { result.append(contentsOf: $0) }
            }
        }
        return result
    }
}
