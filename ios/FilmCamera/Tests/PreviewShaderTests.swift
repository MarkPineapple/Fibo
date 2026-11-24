import XCTest
import Metal

struct PreviewUniforms: Equatable {
    var exposureEV: Float
    var grainStrength: Float
    var halationStrength: Float
    var halationThreshold: Float
    var seed: UInt32
    var transferMode: UInt32
    var flags: UInt32
    var halationRadius: UInt32
}

final class PreviewShaderTests: XCTestCase {
    func testOfflinePreviewLibraryHasEntryPointsAndSafeUniformLayout() throws {
        let uniforms = PreviewUniforms(
            exposureEV: 0,
            grainStrength: 0.025,
            halationStrength: 0.08,
            halationThreshold: 0.72,
            seed: 250003,
            transferMode: 0,
            flags: 0,
            halationRadius: 2
        )
        XCTAssertEqual(uniforms.flags, 0)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.size, 32)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.stride, 32)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.alignment, 4)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.offset(of: \.exposureEV), 0)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.offset(of: \.grainStrength), 4)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.offset(of: \.halationStrength), 8)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.offset(of: \.halationThreshold), 12)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.offset(of: \.seed), 16)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.offset(of: \.transferMode), 20)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.offset(of: \.flags), 24)
        XCTAssertEqual(MemoryLayout<PreviewUniforms>.offset(of: \.halationRadius), 28)

        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let url = try XCTUnwrap(Bundle.main.url(forResource: "preview", withExtension: "metallib"))
        let library = try device.makeLibrary(URL: url)
        XCTAssertNotNil(library.makeFunction(name: "previewVertex"))
        XCTAssertNotNil(library.makeFunction(name: "previewFragment"))
    }
}
