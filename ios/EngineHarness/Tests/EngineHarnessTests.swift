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
}
