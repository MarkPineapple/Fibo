import Darwin
import Foundation
import Metal
import XCTest

final class EngineHarnessTests: XCTestCase {
    private func withEngine(_ body: (OpaquePointer) throws -> Void) throws {
        setenv("SPK_V2_REFERENCE_OPTICAL", "1", 1)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let resources = Bundle(for: Self.self).resourceURL?
            .appendingPathComponent("EngineResources")
        let directory = try XCTUnwrap(resources)
        let metallibURL = directory.appendingPathComponent("spektralab.metallib")
        let metallibData = try Data(contentsOf: metallibURL)
        XCTAssertFalse(metallibData.isEmpty, metallibURL.path)
        let engine = try XCTUnwrap(spk_engine_create(
            directory.path,
            Unmanaged.passUnretained(device).toOpaque()))
        defer { spk_engine_destroy(engine) }
        try body(engine)
    }

    func testResourcesAndSafeMath() throws {
        try withEngine { engine in
            let infoPointer = try XCTUnwrap(spk_build_info())
            print("build: \(String(cString: infoPointer))")
            let capabilitiesPointer = try XCTUnwrap(spk_capabilities(engine))
            let data = Data(String(cString: capabilitiesPointer).utf8)
            let object = try JSONSerialization.jsonObject(with: data)
            let root = try XCTUnwrap(object as? [String: Any])
            let backend = try XCTUnwrap(root["backend"] as? [String: Any])
            let math = try XCTUnwrap(backend["math_mode"] as? String)
            XCTAssertTrue(math.localizedCaseInsensitiveContains("safe"), math)
            XCTAssertFalse(math.localizedCaseInsensitiveContains("fast"), math)
            let bundle = try XCTUnwrap(Bundle(for: Self.self).resourceURL)
            for name in [
                "GPL-3.0.txt", "NOTICE.md",
                "SPEKTRAFILM_LICENSE.txt", "METAL_CPP_LICENSE.txt"
            ] {
                let url = bundle
                    .appendingPathComponent("EngineResources/Licenses")
                    .appendingPathComponent(name)
                let licenseData = try Data(contentsOf: url)
                XCTAssertFalse(licenseData.isEmpty, url.path)
            }
        }
    }

    private func fixture(_ name: String) throws -> URL {
        let bundle = try XCTUnwrap(Bundle(for: Self.self).resourceURL)
        return bundle.appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    func testReference864() throws {
        let width = 1152
        let height = 864
        let channels = 3
        let input = try Data(contentsOf: fixture("input_864.rgb32"))
        let reference = try Data(contentsOf: fixture("reference_864.rgb32"))
        let expectedBytes = width * height * channels * MemoryLayout<Float>.size
        XCTAssertEqual(input.count, expectedBytes)
        XCTAssertEqual(reference.count, expectedBytes)

        try withEngine { engine in
            var session: OpaquePointer?
            var openReply: UnsafeMutablePointer<CChar>?
            let delta = #"{"grain_active":false,"glare_active":false,"auto_exposure":false}"#
            input.withUnsafeBytes { raw in
                var image = spk_image(
                    data: raw.bindMemory(to: Float.self).baseAddress,
                    width: UInt32(width), height: UInt32(height),
                    channels: UInt32(channels))
                session = spk_open(engine, &image, delta, &openReply)
            }
            if let openReply { spk_string_free(openReply) }
            if session == nil {
                XCTFail(spk_last_error(engine).map { String(cString: $0) } ?? "engine call failed")
                return
            }
            defer { spk_session_release(session) }

            var result = spk_result()
            let status = spk_render(session, "full", &result)
            if status != 0 {
                XCTFail(spk_last_error(engine).map { String(cString: $0) } ?? "engine call failed")
                return
            }
            defer { spk_result_free(&result) }
            XCTAssertEqual(Int(result.width), width)
            XCTAssertEqual(Int(result.height), height)
            let pixels = try XCTUnwrap(result.rgba16)
            let stride = Int(result.row_stride_px)
            var maxAbs = 0.0
            var maxCounts = 0
            var outliers = 0

            reference.withUnsafeBytes { raw in
                let expected = raw.bindMemory(to: Float.self)
                for y in 0..<height {
                    for x in 0..<width {
                        for c in 0..<channels {
                            let actualCount = Int(pixels[(y * stride + x) * 4 + c])
                            let wanted = expected[(y * width + x) * channels + c]
                            let clipped = min(max(wanted, 0.0), 1.0)
                            let actual = Float(actualCount) / 65535.0
                            maxAbs = max(maxAbs, Double(abs(actual - clipped)))
                            let wantedCount = Int((Double(clipped) * 65535.0 + 0.5)
                                .rounded(.down))
                            let countDelta = abs(actualCount - wantedCount)
                            maxCounts = max(maxCounts, countDelta)
                            if countDelta > 1 { outliers += 1 }
                        }
                    }
                }
            }

            let fraction = Double(outliers) / Double(width * height * channels)
            print("reference864 max_abs=\(maxAbs) max_counts=\(maxCounts) " +
                  "outlier_fraction=\(fraction) elapsed_ms=\(result.elapsed_ms)")
            XCTAssertLessThanOrEqual(maxAbs, 3e-5)
            XCTAssertLessThanOrEqual(fraction, 1e-5)
        }
    }
}
