import CryptoKit
import Foundation

enum RecipeError: Error, CustomStringConvertible {
    case invalidSeed
    case unknownRecipe(String)
    case missingResource(String)
    case invalidResource(String)

    var description: String {
        switch self {
        case .invalidSeed:
            return "grain seed 必须在 1...Int32.max"
        case .unknownRecipe(let id):
            return "未知 recipe ID：\(id)"
        case .missingResource(let path):
            return "缺少固定 recipe 资源：\(path)"
        case .invalidResource(let reason):
            return "recipe 资源校验失败：\(reason)"
        }
    }
}

struct RecipePreview: Decodable, Sendable, Equatable {
    let grainStrength: Float
    let halationRadiusPx: UInt32
    let halationStrength: Float
    let halationThreshold: Float
    let inputCCTFDecoding: Bool
    let inputColorSpace: String
    let lutSize: Int
    let outputCCTFEncoding: Bool
    let outputColorSpace: String
    let seed: UInt32

    private enum CodingKeys: String, CodingKey, CaseIterable, Hashable {
        case grainStrength = "grain_strength"
        case halationRadiusPx = "halation_radius_px"
        case halationStrength = "halation_strength"
        case halationThreshold = "halation_threshold"
        case inputCCTFDecoding = "input_cctf_decoding"
        case inputColorSpace = "input_color_space"
        case lutSize = "lut_size"
        case outputCCTFEncoding = "output_cctf_encoding"
        case outputColorSpace = "output_color_space"
        case seed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try Self.requireExactKeys(container)
        grainStrength = try container.decode(Float.self, forKey: .grainStrength)
        halationRadiusPx = try container.decode(UInt32.self, forKey: .halationRadiusPx)
        halationStrength = try container.decode(Float.self, forKey: .halationStrength)
        halationThreshold = try container.decode(Float.self, forKey: .halationThreshold)
        inputCCTFDecoding = try container.decode(Bool.self, forKey: .inputCCTFDecoding)
        inputColorSpace = try container.decode(String.self, forKey: .inputColorSpace)
        lutSize = try container.decode(Int.self, forKey: .lutSize)
        outputCCTFEncoding = try container.decode(Bool.self, forKey: .outputCCTFEncoding)
        outputColorSpace = try container.decode(String.self, forKey: .outputColorSpace)
        seed = try container.decode(UInt32.self, forKey: .seed)
    }
}

struct RecipeWire: Codable, Sendable, Equatable {
    var productDefaults: Bool
    var filmStock: String
    var printStock: String
    var filmFormatMM: Double
    var inputColorSpace: String
    var inputCCTFDecoding: Bool
    var outputColorSpace: String
    var outputCCTFEncoding: Bool
    var autoExposure: Bool
    var autoExposureMethod: String
    var exposureCompensationEV: Double
    var grainActive: Bool
    var grainSublayersActive: Bool
    var grainAmount: Double
    var grainSeed: Int
    var halationActive: Bool
    var halationAmount: Double
    var halationScatterAmount: Double
    var antihalationRemoved: Bool
    var glareActive: Bool
    var glareAmount: Double
    var printExposure: Double
    var filterShiftScale: Double
    var preflashExposure: Double
    var scanFilm: Bool
    var extendedDynamicRange: Bool

    private enum CodingKeys: String, CodingKey, CaseIterable, Hashable {
        case productDefaults = "product_defaults"
        case filmStock = "film_stock"
        case printStock = "print_stock"
        case filmFormatMM = "film_format_mm"
        case inputColorSpace = "input_color_space"
        case inputCCTFDecoding = "input_cctf_decoding"
        case outputColorSpace = "output_color_space"
        case outputCCTFEncoding = "output_cctf_encoding"
        case autoExposure = "auto_exposure"
        case autoExposureMethod = "auto_exposure_method"
        case exposureCompensationEV = "exposure_compensation_ev"
        case grainActive = "grain_active"
        case grainSublayersActive = "grain_sublayers_active"
        case grainAmount = "grain_amount"
        case grainSeed = "grain_seed"
        case halationActive = "halation_active"
        case halationAmount = "halation_amount"
        case halationScatterAmount = "halation_scatter_amount"
        case antihalationRemoved = "antihalation_removed"
        case glareActive = "glare_active"
        case glareAmount = "glare_amount"
        case printExposure = "print_exposure"
        case filterShiftScale = "filter_shift_scale"
        case preflashExposure = "preflash_exposure"
        case scanFilm = "scan_film"
        case extendedDynamicRange = "extended_dynamic_range"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try Self.requireExactKeys(container)
        productDefaults = try container.decode(Bool.self, forKey: .productDefaults)
        filmStock = try container.decode(String.self, forKey: .filmStock)
        printStock = try container.decode(String.self, forKey: .printStock)
        filmFormatMM = try container.decode(Double.self, forKey: .filmFormatMM)
        inputColorSpace = try container.decode(String.self, forKey: .inputColorSpace)
        inputCCTFDecoding = try container.decode(Bool.self, forKey: .inputCCTFDecoding)
        outputColorSpace = try container.decode(String.self, forKey: .outputColorSpace)
        outputCCTFEncoding = try container.decode(Bool.self, forKey: .outputCCTFEncoding)
        autoExposure = try container.decode(Bool.self, forKey: .autoExposure)
        autoExposureMethod = try container.decode(String.self, forKey: .autoExposureMethod)
        exposureCompensationEV = try container.decode(Double.self, forKey: .exposureCompensationEV)
        grainActive = try container.decode(Bool.self, forKey: .grainActive)
        grainSublayersActive = try container.decode(Bool.self, forKey: .grainSublayersActive)
        grainAmount = try container.decode(Double.self, forKey: .grainAmount)
        grainSeed = try container.decode(Int.self, forKey: .grainSeed)
        halationActive = try container.decode(Bool.self, forKey: .halationActive)
        halationAmount = try container.decode(Double.self, forKey: .halationAmount)
        halationScatterAmount = try container.decode(Double.self, forKey: .halationScatterAmount)
        antihalationRemoved = try container.decode(Bool.self, forKey: .antihalationRemoved)
        glareActive = try container.decode(Bool.self, forKey: .glareActive)
        glareAmount = try container.decode(Double.self, forKey: .glareAmount)
        printExposure = try container.decode(Double.self, forKey: .printExposure)
        filterShiftScale = try container.decode(Double.self, forKey: .filterShiftScale)
        preflashExposure = try container.decode(Double.self, forKey: .preflashExposure)
        scanFilm = try container.decode(Bool.self, forKey: .scanFilm)
        extendedDynamicRange = try container.decode(Bool.self, forKey: .extendedDynamicRange)
    }
}

struct RecipeDefinition: Decodable, Sendable, Equatable {
    let changeLog: String
    let displayName: String
    let id: String
    let notice: String
    let preview: RecipePreview
    let profileLicense: String
    let profileModification: String
    let recipeLicense: String
    let recipeOrigin: String
    let revision: Int
    let schemaVersion: Int
    let wire: RecipeWire

    private enum CodingKeys: String, CodingKey, CaseIterable, Hashable {
        case changeLog = "change_log"
        case displayName = "display_name"
        case id
        case notice
        case preview
        case profileLicense = "profile_license"
        case profileModification = "profile_modification"
        case recipeLicense = "recipe_license"
        case recipeOrigin = "recipe_origin"
        case revision
        case schemaVersion = "schema_version"
        case wire
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try Self.requireExactKeys(container)
        changeLog = try container.decode(String.self, forKey: .changeLog)
        displayName = try container.decode(String.self, forKey: .displayName)
        id = try container.decode(String.self, forKey: .id)
        notice = try container.decode(String.self, forKey: .notice)
        preview = try container.decode(RecipePreview.self, forKey: .preview)
        profileLicense = try container.decode(String.self, forKey: .profileLicense)
        profileModification = try container.decode(String.self, forKey: .profileModification)
        recipeLicense = try container.decode(String.self, forKey: .recipeLicense)
        recipeOrigin = try container.decode(String.self, forKey: .recipeOrigin)
        revision = try container.decode(Int.self, forKey: .revision)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        wire = try container.decode(RecipeWire.self, forKey: .wire)
    }
}

struct ValidatedPreviewAsset: Sendable, Equatable {
    let recipeID: String
    let recipeSHA256: String
    let lutSHA256: String
    let lutSize: Int
    let previewSeed: UInt32
    let grainStrength: Float
    let halationStrength: Float
    let halationThreshold: Float
    let halationRadius: UInt32
    let lutData: Data
}

private struct RecipeCatalog: Decodable {
    let defaultRecipeID: String
    let recipeIDs: [String]
    let schemaVersion: Int

    private enum CodingKeys: String, CodingKey, CaseIterable, Hashable {
        case defaultRecipeID = "default_recipe_id"
        case recipeIDs = "recipe_ids"
        case schemaVersion = "schema_version"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try Self.requireExactKeys(container)
        defaultRecipeID = try container.decode(String.self, forKey: .defaultRecipeID)
        recipeIDs = try container.decode([String].self, forKey: .recipeIDs)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
    }
}

private struct MaterialsLock: Decodable {
    let files: [String: String]
    let schemaVersion: Int

    private enum CodingKeys: String, CodingKey, CaseIterable, Hashable {
        case files
        case schemaVersion = "schema_version"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try Self.requireExactKeys(container)
        files = try container.decode([String: String].self, forKey: .files)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
    }
}

private struct PreviewBakeOverrides: Decodable {
    let lutMode: Bool
    let inputColorSpace: String
    let inputCCTFDecoding: Bool
    let outputColorSpace: String
    let outputCCTFEncoding: Bool

    private enum CodingKeys: String, CodingKey, CaseIterable, Hashable {
        case lutMode = "lut_mode"
        case inputColorSpace = "input_color_space"
        case inputCCTFDecoding = "input_cctf_decoding"
        case outputColorSpace = "output_color_space"
        case outputCCTFEncoding = "output_cctf_encoding"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try Self.requireExactKeys(container)
        lutMode = try container.decode(Bool.self, forKey: .lutMode)
        inputColorSpace = try container.decode(String.self, forKey: .inputColorSpace)
        inputCCTFDecoding = try container.decode(Bool.self, forKey: .inputCCTFDecoding)
        outputColorSpace = try container.decode(String.self, forKey: .outputColorSpace)
        outputCCTFEncoding = try container.decode(Bool.self, forKey: .outputCCTFEncoding)
    }
}

private struct PreviewManifest: Decodable {
    let format: String
    let recipeID: String
    let recipeRevision: Int
    let recipeSHA256: String
    let lutFile: String
    let lutSHA256: String
    let lutSize: Int
    let dataType: String
    let endianness: String
    let channelOrder: String
    let axisOrder: String
    let atlasLayout: String
    let bakeTier: String
    let bakeOverrides: PreviewBakeOverrides
    let previewSeed: UInt32
    let grainStrength: Float
    let halationThreshold: Float
    let halationStrength: Float
    let halationRadiusPx: UInt32
    let engineBuildInfo: String
    let assetLicense: String

    private enum CodingKeys: String, CodingKey, CaseIterable, Hashable {
        case format
        case recipeID = "recipe_id"
        case recipeRevision = "recipe_revision"
        case recipeSHA256 = "recipe_sha256"
        case lutFile = "lut_file"
        case lutSHA256 = "lut_sha256"
        case lutSize = "lut_size"
        case dataType = "data_type"
        case endianness
        case channelOrder = "channel_order"
        case axisOrder = "axis_order"
        case atlasLayout = "atlas_layout"
        case bakeTier = "bake_tier"
        case bakeOverrides = "bake_overrides"
        case previewSeed = "preview_seed"
        case grainStrength = "grain_strength"
        case halationThreshold = "halation_threshold"
        case halationStrength = "halation_strength"
        case halationRadiusPx = "halation_radius_px"
        case engineBuildInfo = "engine_build_info"
        case assetLicense = "asset_license"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try Self.requireExactKeys(container)
        format = try container.decode(String.self, forKey: .format)
        recipeID = try container.decode(String.self, forKey: .recipeID)
        recipeRevision = try container.decode(Int.self, forKey: .recipeRevision)
        recipeSHA256 = try container.decode(String.self, forKey: .recipeSHA256)
        lutFile = try container.decode(String.self, forKey: .lutFile)
        lutSHA256 = try container.decode(String.self, forKey: .lutSHA256)
        lutSize = try container.decode(Int.self, forKey: .lutSize)
        dataType = try container.decode(String.self, forKey: .dataType)
        endianness = try container.decode(String.self, forKey: .endianness)
        channelOrder = try container.decode(String.self, forKey: .channelOrder)
        axisOrder = try container.decode(String.self, forKey: .axisOrder)
        atlasLayout = try container.decode(String.self, forKey: .atlasLayout)
        bakeTier = try container.decode(String.self, forKey: .bakeTier)
        bakeOverrides = try container.decode(PreviewBakeOverrides.self, forKey: .bakeOverrides)
        previewSeed = try container.decode(UInt32.self, forKey: .previewSeed)
        grainStrength = try container.decode(Float.self, forKey: .grainStrength)
        halationThreshold = try container.decode(Float.self, forKey: .halationThreshold)
        halationStrength = try container.decode(Float.self, forKey: .halationStrength)
        halationRadiusPx = try container.decode(UInt32.self, forKey: .halationRadiusPx)
        engineBuildInfo = try container.decode(String.self, forKey: .engineBuildInfo)
        assetLicense = try container.decode(String.self, forKey: .assetLicense)
    }
}

private extension Decodable {
    static func requireExactKeys<Key: CodingKey & CaseIterable & Hashable>(
        _ container: KeyedDecodingContainer<Key>
    ) throws where Key.AllCases == [Key] {
        guard Set(container.allKeys) == Set(Key.allCases) else {
            throw RecipeError.invalidResource("JSON 字段集不匹配：\(container.allKeys.map(\.stringValue).sorted())")
        }
    }
}

struct RecipeStore: Sendable {
    static let historicalDaylightRecipeID = "original.daylight_250d"

    private static let expectedRecipeIDs = [
        "original.daylight_250d",
        "original.portrait_400",
        "original.tungsten_500t",
    ]
    private static let expectedMaterialPaths: Set<String> = [
        "minilab/index.json",
        "minilab/kodak_portra_400__kodak_portra_endura.lut3d",
        "minilab/kodak_portra_400__kodak_portra_endura_pp.lut3d",
        "neutral_print_filters.json",
        "neutral_print_filters_colour.json",
        "print_luts.json",
        "profiles/kodak_2383.json",
        "profiles/kodak_portra_400.json",
        "profiles/kodak_portra_endura.json",
        "profiles/kodak_vision3_250d.json",
        "profiles/kodak_vision3_500t.json",
        "spektralab_constants.bin",
    ]

    let defaultRecipeID: String
    let orderedRecipes: [RecipeDefinition]

    private let resourceRoot: URL
    private let recipes: [String: RecipeDefinition]
    private let recipeRawData: [String: Data]

    init(bundle: Bundle = .main) throws {
        guard let root = bundle.resourceURL else {
            throw RecipeError.missingResource("bundle resource root")
        }
        resourceRoot = root

        let catalog: RecipeCatalog = try Self.decode(
            RecipeCatalog.self,
            data: Self.read(root: root, relativePath: "Resources/Recipes/catalog.json"),
            label: "catalog"
        )
        guard catalog.schemaVersion == 1,
              catalog.defaultRecipeID == Self.historicalDaylightRecipeID,
              catalog.recipeIDs == Self.expectedRecipeIDs else {
            throw RecipeError.invalidResource("catalog 必须保持固定顺序、schema v1 和日光默认项")
        }

        var loadedRecipes: [String: RecipeDefinition] = [:]
        var loadedRawData: [String: Data] = [:]
        for id in catalog.recipeIDs {
            let relativePath = "Resources/Recipes/\(id).json"
            let raw = try Self.read(root: root, relativePath: relativePath)
            let recipe = try Self.decode(RecipeDefinition.self, data: raw, label: id)
            try Self.validate(recipe, id: id)
            loadedRecipes[id] = recipe
            loadedRawData[id] = raw
        }

        let lock: MaterialsLock = try Self.decode(
            MaterialsLock.self,
            data: Self.read(root: root, relativePath: "Resources/Recipes/materials.lock.json"),
            label: "materials.lock"
        )
        guard lock.schemaVersion == 1, Set(lock.files.keys) == Self.expectedMaterialPaths else {
            throw RecipeError.invalidResource("materials.lock 必须精确覆盖十二个固定材料")
        }
        for path in Self.expectedMaterialPaths.sorted() {
            try Self.validateRelativeMaterialPath(path)
            let expectedSHA = lock.files[path]!
            let data = try Self.read(root: root, relativePath: "EngineResources/\(path)")
            guard Self.sha256(data) == expectedSHA else {
                throw RecipeError.invalidResource("材料 SHA-256 不匹配：\(path)")
            }
        }

        defaultRecipeID = catalog.defaultRecipeID
        orderedRecipes = catalog.recipeIDs.map { loadedRecipes[$0]! }
        recipes = loadedRecipes
        recipeRawData = loadedRawData
    }

    func recipe(id: String) throws -> RecipeDefinition {
        guard let recipe = recipes[id] else { throw RecipeError.unknownRecipe(id) }
        return recipe
    }

    func validatedPreview(recipeID: String) throws -> ValidatedPreviewAsset {
        let definition = try recipe(id: recipeID)
        let recipeRaw = recipeRawData[recipeID]!
        let recipeSHA = Self.sha256(recipeRaw)
        let manifest: PreviewManifest = try Self.decode(
            PreviewManifest.self,
            data: Self.read(
                root: resourceRoot,
                relativePath: "Resources/Preview/\(recipeID).json"
            ),
            label: "preview manifest \(recipeID)"
        )
        let lutData = try Self.read(
            root: resourceRoot,
            relativePath: "Resources/Preview/\(recipeID).rgba32f"
        )
        let lutSHA = Self.sha256(lutData)
        let preview = definition.preview
        let overrides = manifest.bakeOverrides

        guard lutData.count == 431244,
              manifest.format == "spektralab.preview.rgb3d.v1",
              manifest.recipeID == recipeID,
              manifest.recipeRevision == definition.revision,
              manifest.recipeSHA256 == recipeSHA,
              manifest.lutFile == "\(recipeID).rgba32f",
              manifest.lutSHA256 == lutSHA,
              manifest.lutSize == 33,
              manifest.dataType == "float32",
              manifest.endianness == "little",
              manifest.channelOrder == "RGB",
              manifest.axisOrder == "z=B,y=G,x=R; R fastest",
              manifest.atlasLayout == "x=B*33+R,y=G",
              manifest.bakeTier == "full",
              overrides.lutMode,
              overrides.inputColorSpace == "Display P3",
              overrides.inputCCTFDecoding,
              overrides.outputColorSpace == "Display P3",
              overrides.outputCCTFEncoding,
              manifest.previewSeed == preview.seed,
              manifest.grainStrength == preview.grainStrength,
              manifest.halationThreshold == preview.halationThreshold,
              manifest.halationStrength == preview.halationStrength,
              manifest.halationRadiusPx == preview.halationRadiusPx,
              !manifest.engineBuildInfo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              manifest.assetLicense == "CC BY-SA 4.0" else {
            throw RecipeError.invalidResource(
                "preview manifest、recipe 原始 SHA、LUT SHA 或 431244-byte 契约不匹配"
            )
        }

        return ValidatedPreviewAsset(
            recipeID: recipeID,
            recipeSHA256: recipeSHA,
            lutSHA256: lutSHA,
            lutSize: manifest.lutSize,
            previewSeed: preview.seed,
            grainStrength: preview.grainStrength,
            halationStrength: preview.halationStrength,
            halationThreshold: preview.halationThreshold,
            halationRadius: preview.halationRadiusPx,
            lutData: lutData
        )
    }

    func wire(recipeID: String, settings: CaptureSettings, grainSeed: Int) throws -> String {
        guard (1...Int(Int32.max)).contains(grainSeed) else { throw RecipeError.invalidSeed }
        var wire = try recipe(id: recipeID).wire
        wire.exposureCompensationEV = settings.exposureCompensationEV
        wire.grainActive = settings.grainEnabled
        wire.grainSublayersActive = settings.grainEnabled
        wire.grainSeed = grainSeed
        wire.halationActive = settings.halationEnabled
        wire.glareActive = settings.halationEnabled

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(wire)
        return String(decoding: data, as: UTF8.self)
    }

    private static func read(root: URL, relativePath: String) throws -> Data {
        let url = root.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RecipeError.missingResource(relativePath)
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw RecipeError.invalidResource("无法读取 \(relativePath)：\(error)")
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, data: Data, label: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw RecipeError.invalidResource("\(label) 类型化解码失败：\(error)")
        }
    }

    private static func validate(_ recipe: RecipeDefinition, id: String) throws {
        let spec: (displayName: String, revision: Int, film: String, print: String, seed: UInt32)
        switch id {
        case "original.daylight_250d":
            spec = ("日光 250D", 2, "kodak_vision3_250d", "kodak_2383", 250003)
        case "original.portrait_400":
            spec = ("人像 400", 1, "kodak_portra_400", "kodak_portra_endura", 400003)
        case "original.tungsten_500t":
            spec = ("灯光 500T", 1, "kodak_vision3_500t", "kodak_2383", 500003)
        default:
            throw RecipeError.unknownRecipe(id)
        }
        let preview = recipe.preview
        let wire = recipe.wire
        guard recipe.schemaVersion == 2,
              recipe.id == id,
              recipe.displayName == spec.displayName,
              recipe.revision == spec.revision,
              recipe.changeLog == "CHANGELOG.md",
              recipe.notice == "NOTICE.md",
              recipe.profileLicense == "CC BY-SA 4.0",
              recipe.profileModification == "none",
              recipe.recipeLicense == "CC BY-SA 4.0",
              recipe.recipeOrigin == "SpektraLab Phase 4 original LookRecipe",
              preview.grainStrength == 0.025,
              preview.halationRadiusPx == 2,
              preview.halationStrength == 0.08,
              preview.halationThreshold == 0.72,
              preview.inputCCTFDecoding,
              preview.inputColorSpace == "Display P3",
              preview.lutSize == 33,
              preview.outputCCTFEncoding,
              preview.outputColorSpace == "Display P3",
              preview.seed == spec.seed,
              wire.productDefaults,
              wire.filmStock == spec.film,
              wire.printStock == spec.print,
              wire.filmFormatMM == 36,
              wire.inputColorSpace == "ProPhoto RGB",
              !wire.inputCCTFDecoding,
              wire.outputColorSpace == "ProPhoto RGB",
              wire.outputCCTFEncoding,
              wire.autoExposure,
              wire.autoExposureMethod == "balanced",
              wire.exposureCompensationEV == 0,
              wire.grainActive,
              wire.grainSublayersActive,
              wire.grainAmount == 1,
              wire.grainSeed == 1,
              wire.halationActive,
              wire.halationAmount == 1,
              wire.halationScatterAmount == 1,
              !wire.antihalationRemoved,
              wire.glareActive,
              wire.glareAmount == 1,
              wire.printExposure == 1,
              wire.filterShiftScale == 40,
              wire.preflashExposure == 0,
              !wire.scanFilm,
              !wire.extendedDynamicRange else {
            throw RecipeError.invalidResource("\(id) 不再是固定 schema-v2 recipe")
        }
    }

    private static func validateRelativeMaterialPath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains("\0"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw RecipeError.invalidResource("materials.lock 包含不安全路径：\(path)")
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
