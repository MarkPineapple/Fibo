import CryptoKit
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
        recipeID: String,
        bundle: Bundle = .main,
        device: MTLDevice
    ) throws -> PreviewAsset {
        guard let recipeURL = bundle.url(
            forResource: recipeID,
            withExtension: "json",
            subdirectory: "Resources/Recipes"
        ) else {
            throw PreviewAssetError.missingResource("Resources/Recipes/\(recipeID).json")
        }
        guard let manifestURL = bundle.url(
            forResource: recipeID,
            withExtension: "json",
            subdirectory: "Resources/Preview"
        ) else {
            throw PreviewAssetError.missingResource("Resources/Preview/\(recipeID).json")
        }

        let recipeRaw = try Data(contentsOf: recipeURL)
        guard let recipe = try JSONSerialization.jsonObject(with: recipeRaw) as? [String: Any],
              recipe["id"] as? String == recipeID,
              let revision = recipe["revision"] as? NSNumber,
              let preview = recipe["preview"] as? [String: Any],
              let sizeNumber = preview["lut_size"] as? NSNumber,
              let seed = preview["seed"] as? NSNumber,
              let grainStrength = preview["grain_strength"] as? NSNumber,
              let halationThreshold = preview["halation_threshold"] as? NSNumber,
              let halationStrength = preview["halation_strength"] as? NSNumber,
              let halationRadius = preview["halation_radius_px"] as? NSNumber else {
            throw PreviewAssetError.invalidResource("recipe 字段不完整或 recipe ID 不匹配")
        }
        let size = sizeNumber.intValue
        guard size == 33,
              preview["input_color_space"] as? String == "Display P3",
              preview["input_cctf_decoding"] as? Bool == true,
              preview["output_color_space"] as? String == "Display P3",
              preview["output_cctf_encoding"] as? Bool == true else {
            throw PreviewAssetError.invalidResource("recipe preview 必须是 33³ Display P3 契约")
        }

        let manifestData = try Data(contentsOf: manifestURL)
        guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              let engineBuildInfo = manifest["engine_build_info"] as? String,
              !engineBuildInfo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PreviewAssetError.invalidResource("manifest 或 engine_build_info 无效")
        }
        let recipeSHA = sha256(recipeRaw)
        guard manifest["recipe_id"] as? String == recipeID,
              manifest["recipe_revision"] as? NSNumber == revision,
              manifest["recipe_sha256"] as? String == recipeSHA else {
            throw PreviewAssetError.invalidResource("manifest 未绑定规范 recipe 原始字节")
        }

        guard let lutURL = bundle.url(
            forResource: recipeID,
            withExtension: "rgba32f",
            subdirectory: "Resources/Preview"
        ) else {
            throw PreviewAssetError.missingResource("Resources/Preview/\(recipeID).rgba32f")
        }
        let lutData = try Data(contentsOf: lutURL)
        let expectedLength = size * size * size * 3 * MemoryLayout<Float>.size
        guard lutData.count == expectedLength else {
            throw PreviewAssetError.invalidResource(
                "LUT 长度应为 \(expectedLength)，实际为 \(lutData.count)"
            )
        }
        let lutSHA = sha256(lutData)
        guard manifest["lut_sha256"] as? String == lutSHA else {
            throw PreviewAssetError.invalidResource("LUT SHA-256 不匹配")
        }

        let expectedOverrides: [String: Any] = [
            "lut_mode": true,
            "input_color_space": "Display P3",
            "input_cctf_decoding": true,
            "output_color_space": "Display P3",
            "output_cctf_encoding": true,
        ]
        let expectedManifest: [String: Any] = [
            "format": "spektralab.preview.rgb3d.v1",
            "recipe_id": recipeID,
            "recipe_revision": revision,
            "recipe_sha256": recipeSHA,
            "lut_file": "\(recipeID).rgba32f",
            "lut_sha256": lutSHA,
            "lut_size": size,
            "data_type": "float32",
            "endianness": "little",
            "channel_order": "RGB",
            "axis_order": "z=B,y=G,x=R; R fastest",
            "atlas_layout": "x=B*33+R,y=G",
            "bake_tier": "full",
            "bake_overrides": expectedOverrides,
            "preview_seed": seed,
            "grain_strength": grainStrength,
            "halation_threshold": halationThreshold,
            "halation_strength": halationStrength,
            "halation_radius_px": halationRadius,
            "engine_build_info": engineBuildInfo,
            "asset_license": "CC BY-SA 4.0",
        ]
        guard NSDictionary(dictionary: manifest).isEqual(to: expectedManifest) else {
            throw PreviewAssetError.invalidResource(
                "manifest 的轴序、色彩域、bake overrides 或 preview 参数不完整／不一致"
            )
        }

        let rgbaData = try rgbaFloatData(from: lutData, voxelCount: size * size * size)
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
        guard seed.intValue >= 0, halationRadius.intValue >= 0 else {
            throw PreviewAssetError.invalidResource("preview seed 和 halation radius 不得为负数")
        }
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
            recipeID: recipeID,
            previewSeed: seed.uint32Value,
            grainStrength: grainStrength.floatValue,
            halationStrength: halationStrength.floatValue,
            halationThreshold: halationThreshold.floatValue,
            halationRadius: halationRadius.uint32Value,
            lutTexture: texture
        )
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
