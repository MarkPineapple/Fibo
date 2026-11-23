import CryptoKit
import Darwin
import Foundation
import Metal
import XCTest

final class EngineHarnessTests: XCTestCase {
    private enum HarnessContractError: Error {
        case invalidOpenReply(String)
    }

    private struct ReferenceMetadata: Decodable {
        let width: Int
        let height: Int
        let channels: Int
        let encoding: String
        let params: [String: Bool]
        let outputColorSpace: String
        let inputSha256: String
        let referenceSha256: String
        let floatTolerance: Double
        let countTolerance: Double
        let countOutlierFraction: Double
    }

    private func withEngine(_ body: (OpaquePointer) throws -> Void) throws {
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

    private func withReferenceEngine(_ body: (OpaquePointer) throws -> Void) throws {
        let key = "SPK_V2_REFERENCE_OPTICAL"
        let previous = getenv(key).map { String(cString: $0) }
        setenv(key, "1", 1)
        defer {
            if let previous {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }
        // Engine creation and destruction both occur before the environment is restored.
        try withEngine(body)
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

    private func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased() &&
            value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    private func validateOpenReply(
        _ openReply: UnsafeMutablePointer<CChar>?, metadata: ReferenceMetadata
    ) throws {
        let openReply = try XCTUnwrap(openReply)
        let data = Data(String(cString: openReply).utf8)
        let object = try JSONSerialization.jsonObject(with: data)
        let reply = try XCTUnwrap(object as? [String: Any])
        let params = try XCTUnwrap(reply["params"] as? [String: Any])
        let actual = try XCTUnwrap(params["output_color_space"] as? String)
        guard actual == metadata.outputColorSpace else {
            let message = "open output_color_space \(actual) != \(metadata.outputColorSpace)"
            XCTFail(message)
            throw HarnessContractError.invalidOpenReply(message)
        }
    }

    func testReference864() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let metadata = try decoder.decode(
            ReferenceMetadata.self,
            from: Data(contentsOf: fixture("reference_864.json")))
        let deterministicParams = ["grain_active", "glare_active", "auto_exposure"]
        guard metadata.encoding == "little-endian float32, row-major RGB",
              metadata.width == 1152, metadata.height == 864, metadata.channels == 3,
              metadata.params.count == deterministicParams.count,
              deterministicParams.allSatisfy({ metadata.params[$0] == false }),
              !metadata.outputColorSpace.isEmpty else {
            XCTFail("invalid reference_864.json fixture contract")
            return
        }
        guard metadata.floatTolerance.isFinite, metadata.floatTolerance == 3e-5,
              metadata.countTolerance.isFinite, metadata.countTolerance == 1.0,
              metadata.countOutlierFraction.isFinite, metadata.countOutlierFraction == 1e-5 else {
            XCTFail("reference tolerances differ from the approved comparison contract")
            return
        }
        guard isSHA256(metadata.inputSha256), isSHA256(metadata.referenceSha256) else {
            XCTFail("invalid reference SHA-256 metadata")
            return
        }

        let width = metadata.width
        let height = metadata.height
        let channels = metadata.channels
        let input = try Data(contentsOf: fixture("input_864.rgb32"))
        let reference = try Data(contentsOf: fixture("reference_864.rgb32"))
        let expectedBytes = width * height * channels * MemoryLayout<Float>.size
        guard expectedBytes == 11_943_936,
              input.count == expectedBytes, reference.count == expectedBytes else {
            XCTFail("fixtures must each contain exactly 11943936 bytes")
            return
        }
        let inputDigest = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        let referenceDigest = SHA256.hash(data: reference).map { String(format: "%02x", $0) }.joined()
        guard inputDigest == metadata.inputSha256,
              referenceDigest == metadata.referenceSha256 else {
            XCTFail("fixture SHA-256 differs from reference_864.json")
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let deltaData = try encoder.encode(metadata.params)
        let delta = String(decoding: deltaData, as: UTF8.self)

        try withReferenceEngine { engine in
            var session: OpaquePointer?
            var openReply: UnsafeMutablePointer<CChar>?
            try input.withUnsafeBytes { raw in
                let baseAddress = try XCTUnwrap(raw.bindMemory(to: Float.self).baseAddress)
                var image = spk_image(
                    data: baseAddress,
                    width: UInt32(width), height: UInt32(height),
                    channels: UInt32(channels))
                session = spk_open(engine, &image, delta, &openReply)
            }
            defer {
                if let openReply { spk_string_free(openReply) }
            }
            defer {
                if let session { spk_session_release(session) }
            }
            guard let openedSession = session else {
                XCTFail(spk_last_error(engine).map { String(cString: $0) } ?? "engine call failed")
                return
            }
            try validateOpenReply(openReply, metadata: metadata)

            var result = spk_result()
            let status = spk_render(openedSession, "full", &result)
            if status != 0 {
                XCTFail(spk_last_error(engine).map { String(cString: $0) } ?? "engine call failed")
                return
            }
            defer { spk_result_free(&result) }
            let stride = Int(result.row_stride_px)
            guard Int(result.width) == width, Int(result.height) == height,
                  stride >= width else {
                XCTFail("invalid render dimensions or row stride")
                return
            }
            let pixels = try XCTUnwrap(result.rgba16)
            var maxAbs = 0.0
            var maxCounts = 0
            var outliers = 0

            try reference.withUnsafeBytes { raw in
                let expected = try XCTUnwrap(raw.bindMemory(to: Float.self).baseAddress)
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
                            if Double(countDelta) > metadata.countTolerance { outliers += 1 }
                        }
                    }
                }
            }

            let fraction = Double(outliers) / Double(width * height * channels)
            print("reference864 max_abs=\(maxAbs) max_counts=\(maxCounts) " +
                  "outlier_fraction=\(fraction) elapsed_ms=\(result.elapsed_ms)")
            XCTAssertLessThanOrEqual(maxAbs, metadata.floatTolerance)
            XCTAssertLessThanOrEqual(fraction, metadata.countOutlierFraction)
        }
    }
}
