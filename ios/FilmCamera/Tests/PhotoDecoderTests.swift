import Metal
import XCTest
@testable import FilmCamera

final class PhotoDecoderTests: XCTestCase {
    func testOrientationTopRowsAndLinearProPhoto() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let decoder = PhotoDecoder(device: device)
        let fixture = try FixtureImages.twoPixelJPEG(orientation: 6)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let decoded = try decoder.decode(fixture, require12MP: false)
        XCTAssertEqual(decoded.channels, 4)
        XCTAssertEqual(decoded.size, PixelSize(width: 1, height: 2))
        let pixels = decoded.buffer.contents().bindMemory(to: Float.self, capacity: 8)
        for channel in 0..<3 {
            XCTAssertGreaterThan(pixels[channel], 0.9)
            XCTAssertLessThan(pixels[4 + channel], 0.01)
            XCTAssertTrue(pixels[channel].isFinite && pixels[4 + channel].isFinite)
        }
        XCTAssertEqual(pixels[3], 1, accuracy: 0.0001)
        XCTAssertEqual(pixels[7], 1, accuracy: 0.0001)
    }

    func testOrientationOneKeepsLeftWhiteAsFirstTopRowPixel() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let decoder = PhotoDecoder(device: device)
        let fixture = try FixtureImages.twoPixelJPEG(orientation: 1)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let decoded = try decoder.decode(fixture, require12MP: false)
        XCTAssertEqual(decoded.size, PixelSize(width: 2, height: 1))
        let pixels = decoded.buffer.contents().bindMemory(to: Float.self, capacity: 8)
        XCTAssertGreaterThan(pixels[0], 0.9)
        XCTAssertLessThan(pixels[4], 0.01)
    }
}
