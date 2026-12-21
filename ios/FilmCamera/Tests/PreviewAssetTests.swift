import CryptoKit
import Metal
import XCTest
@testable import FilmCamera

private enum PreviewAssetFixtureError: Error {
    case invalidBundle, invalidRecipe
}

final class PreviewAssetFixture {
    let temporaryRoot: URL
    let bundle: Bundle
    let recipeID = "original.daylight_250d"
    let recipeRaw: Data
    let lutData: Data
    let manifest: [String: Any]
    let recipeURL: URL
    let manifestURL: URL
    let lutURL: URL
    let engineResourcesURL: URL

    init(lutValues: [Float]? = nil) throws {
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleRoot = temporaryRoot.appendingPathComponent(
            "PreviewAssetFixture.bundle",
            isDirectory: true
        )
        let recipeDirectory = bundleRoot
            .appendingPathComponent("Resources/Recipes", isDirectory: true)
        let previewDirectory = bundleRoot
            .appendingPathComponent("Resources/Preview", isDirectory: true)
        let engineResources = bundleRoot.appendingPathComponent("EngineResources", isDirectory: true)
        engineResourcesURL = engineResources
        for directory in [recipeDirectory, previewDirectory, engineResources] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let info: [String: Any] = [
            "CFBundleIdentifier": "org.spektralab.tests.PreviewAssetFixture.\(UUID().uuidString)",
            "CFBundleName": "PreviewAssetFixture",
            "CFBundlePackageType": "BNDL",
        ]
        let infoData = try PropertyListSerialization.data(
            fromPropertyList: info,
            format: .xml,
            options: 0
        )
        try infoData.write(to: bundleRoot.appendingPathComponent("Info.plist"))
        guard let bundle = Bundle(url: bundleRoot),
              let mainRoot = Bundle.main.resourceURL else {
            throw PreviewAssetFixtureError.invalidBundle
        }
        self.bundle = bundle

        let sourceRecipes = mainRoot.appendingPathComponent("Resources/Recipes", isDirectory: true)
        let recipeFiles = [
            "catalog.json", "materials.lock.json",
            "original.daylight_250d.json", "original.portrait_400.json",
            "original.tungsten_500t.json",
        ]
        for name in recipeFiles {
            try FileManager.default.copyItem(
                at: sourceRecipes.appendingPathComponent(name),
                to: recipeDirectory.appendingPathComponent(name)
            )
        }
        let lockData = try Data(contentsOf: recipeDirectory.appendingPathComponent("materials.lock.json"))
        guard let lock = try JSONSerialization.jsonObject(with: lockData) as? [String: Any],
              let files = lock["files"] as? [String: String] else {
            throw PreviewAssetFixtureError.invalidRecipe
        }
        let sourceEngineResources = mainRoot.appendingPathComponent("EngineResources", isDirectory: true)
        for path in files.keys.sorted() {
            let destination = engineResources.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(
                at: sourceEngineResources.appendingPathComponent(path),
                to: destination
            )
        }

        recipeURL = recipeDirectory.appendingPathComponent("\(recipeID).json")
        recipeRaw = try Data(contentsOf: recipeURL)
        guard let recipe = try JSONSerialization.jsonObject(with: recipeRaw) as? [String: Any],
              let preview = recipe["preview"] as? [String: Any],
              let revision = recipe["revision"],
              let lutSize = preview["lut_size"],
              let seed = preview["seed"],
              let grainStrength = preview["grain_strength"],
              let halationThreshold = preview["halation_threshold"],
              let halationStrength = preview["halation_strength"],
              let halationRadius = preview["halation_radius_px"] else {
            throw PreviewAssetFixtureError.invalidRecipe
        }

        // Synthetic bytes are temporary XCTest inputs only, never formal Preview resources.
        let expectedValueCount = 33 * 33 * 33 * 3
        let floats: [Float]
        if let lutValues {
            guard lutValues.count == expectedValueCount else {
                throw PreviewAssetError.invalidResource(
                    "test fixture requires exactly \(expectedValueCount) RGB floats"
                )
            }
            floats = lutValues
        } else {
            var generated: [Float] = []
            generated.reserveCapacity(expectedValueCount)
            for index in 0..<expectedValueCount {
                generated.append(Float((index * 37) % 1009) / 1009)
            }
            floats = generated
        }
        var lutData = Data()
        lutData.reserveCapacity(floats.count * MemoryLayout<Float>.size)
        for value in floats {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { lutData.append(contentsOf: $0) }
        }
        self.lutData = lutData

        manifestURL = previewDirectory.appendingPathComponent("\(recipeID).json")
        lutURL = previewDirectory.appendingPathComponent("\(recipeID).rgba32f")
        manifest = [
            "format": "spektralab.preview.rgb3d.v1",
            "recipe_id": recipeID,
            "recipe_revision": revision,
            "recipe_sha256": Self.sha256(recipeRaw),
            "lut_file": "\(recipeID).rgba32f",
            "lut_sha256": Self.sha256(lutData),
            "lut_size": lutSize,
            "data_type": "float32",
            "endianness": "little",
            "channel_order": "RGB",
            "axis_order": "z=B,y=G,x=R; R fastest",
            "atlas_layout": "x=B*33+R,y=G",
            "bake_tier": "full",
            "bake_overrides": [
                "lut_mode": true,
                "input_color_space": "Display P3",
                "input_cctf_decoding": true,
                "output_color_space": "Display P3",
                "output_cctf_encoding": true,
            ],
            "preview_seed": seed,
            "grain_strength": grainStrength,
            "halation_threshold": halationThreshold,
            "halation_strength": halationStrength,
            "halation_radius_px": halationRadius,
            "engine_build_info": "test-only-engine-build",
            "asset_license": "CC BY-SA 4.0",
        ]
        try restore()
    }

    func makeStore() throws -> RecipeStore {
        try RecipeStore(bundle: bundle)
    }

    func restore() throws {
        try recipeRaw.write(to: recipeURL)
        try lutData.write(to: lutURL)
        try writeManifest(manifest)
    }

    func writeManifest(_ value: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        try data.write(to: manifestURL)
    }

    func load(device: MTLDevice) throws -> PreviewAsset {
        let validated = try makeStore().validatedPreview(recipeID: recipeID)
        return try PreviewAsset.load(validated: validated, device: device)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

final class PreviewAssetTests: XCTestCase {
    func testValidFixtureLoadsExact33CubeAndRecipeParameters() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }

        let asset = try fixture.load(device: device)
        XCTAssertEqual(asset.recipeID, fixture.recipeID)
        XCTAssertEqual(asset.previewSeed, 250003)
        XCTAssertEqual(asset.grainStrength, 0.025)
        XCTAssertEqual(asset.halationStrength, 0.08)
        XCTAssertEqual(asset.halationThreshold, 0.72)
        XCTAssertEqual(asset.halationRadius, 2)
        XCTAssertEqual(asset.lutTexture.pixelFormat, .rgba32Float)
        XCTAssertEqual(asset.lutTexture.width, 33)
        XCTAssertEqual(asset.lutTexture.height, 33)
        XCTAssertEqual(asset.lutTexture.depth, 33)
        XCTAssertEqual(asset.lutTexture.textureType, .type3D)
    }

    func testRecipeRawBytesAndManifestRecipeSHAAreBothRejectedWhenChanged() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }

        var changedRecipe = fixture.recipeRaw
        changedRecipe.append(0x0a)
        try changedRecipe.write(to: fixture.recipeURL)
        XCTAssertThrowsError(try fixture.load(device: device))

        try fixture.restore()
        var changedManifest = fixture.manifest
        changedManifest["recipe_sha256"] = String(repeating: "0", count: 64)
        try fixture.writeManifest(changedManifest)
        XCTAssertThrowsError(try fixture.load(device: device))
    }

    func testEveryManifestFieldAxisColorSpaceAndBakeOverrideIsStrict() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }

        let corruptions: [(String, Any)] = [
            ("format", "other"),
            ("recipe_id", "other.recipe"),
            ("recipe_revision", 3),
            ("lut_file", "other.rgba32f"),
            ("lut_size", 32),
            ("data_type", "float16"),
            ("endianness", "big"),
            ("channel_order", "BGR"),
            ("axis_order", "z=R,y=G,x=B; B fastest"),
            ("atlas_layout", "wrong"),
            ("bake_tier", "preview"),
            ("preview_seed", 1),
            ("grain_strength", 0.5),
            ("halation_threshold", 0.5),
            ("halation_strength", 0.5),
            ("halation_radius_px", 9),
            ("asset_license", "unknown"),
        ]
        for (key, value) in corruptions {
            try fixture.restore()
            var changed = fixture.manifest
            changed[key] = value
            try fixture.writeManifest(changed)
            XCTAssertThrowsError(
                try fixture.load(device: device),
                "manifest accepted corrupt \(key)"
            )
        }

        let overrideCorruptions: [(String, Any)] = [
            ("lut_mode", false),
            ("input_color_space", "sRGB"),
            ("input_cctf_decoding", false),
            ("output_color_space", "ProPhoto RGB"),
            ("output_cctf_encoding", false),
        ]
        for (key, value) in overrideCorruptions {
            try fixture.restore()
            var changed = fixture.manifest
            var overrides = try XCTUnwrap(changed["bake_overrides"] as? [String: Any])
            overrides[key] = value
            changed["bake_overrides"] = overrides
            try fixture.writeManifest(changed)
            XCTAssertThrowsError(
                try fixture.load(device: device),
                "manifest accepted corrupt bake override \(key)"
            )
        }

        try fixture.restore()
        var extraField = fixture.manifest
        extraField["unexpected"] = true
        try fixture.writeManifest(extraField)
        XCTAssertThrowsError(try fixture.load(device: device))

        try fixture.restore()
        var missingField = fixture.manifest
        missingField.removeValue(forKey: "grain_strength")
        try fixture.writeManifest(missingField)
        XCTAssertThrowsError(try fixture.load(device: device))
    }

    func testLUTLengthHashAndSingleByteCorruptionAreRejected() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }

        try Data([0, 1, 2]).write(to: fixture.lutURL)
        XCTAssertThrowsError(try fixture.load(device: device))

        try fixture.restore()
        var changed = fixture.lutData
        changed[100] ^= 1
        try changed.write(to: fixture.lutURL)
        XCTAssertThrowsError(try fixture.load(device: device))
    }

    func testMissingFormalResourcesThrowInsteadOfIdentityFallback() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }

        try FileManager.default.removeItem(at: fixture.manifestURL)
        XCTAssertThrowsError(try fixture.load(device: device))

        try fixture.restore()
        try FileManager.default.removeItem(at: fixture.lutURL)
        XCTAssertThrowsError(try fixture.load(device: device))

        try fixture.restore()
        try FileManager.default.removeItem(at: fixture.recipeURL)
        XCTAssertThrowsError(try fixture.load(device: device))
    }
}
