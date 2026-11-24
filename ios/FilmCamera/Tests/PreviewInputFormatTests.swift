import CoreVideo
import XCTest
@testable import FilmCamera

private let primariesKey = kCVImageBufferColorPrimariesKey as String
private let matrixKey = kCVImageBufferYCbCrMatrixKey as String
private let transferKey = kCVImageBufferTransferFunctionKey as String

private func validAttachments(
    primaries: String = kCVImageBufferColorPrimaries_P3_D65 as String,
    matrix: String = kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String,
    transfer: String = kCVImageBufferTransferFunction_sRGB as String
) -> [String: Any] {
    [primariesKey: primaries, matrixKey: matrix, transferKey: transfer]
}

final class PreviewInputFormatTests: XCTestCase {
    func testP3BT709SRGBAndBT709TransfersMapToEngineModes() throws {
        let sRGB = try PreviewInputFormat.inspect(
            pixelFormat: PreviewInputFormat.fullRange420,
            attachments: validAttachments()
        )
        XCTAssertEqual(sRGB.pixelFormat, PreviewInputFormat.fullRange420)
        XCTAssertEqual(sRGB.transfer, .sRGB)
        XCTAssertEqual(sRGB.transfer.rawValue, 0)

        let bt709 = try PreviewInputFormat.inspect(
            pixelFormat: PreviewInputFormat.fullRange420,
            attachments: validAttachments(
                transfer: kCVImageBufferTransferFunction_ITU_R_709_2 as String
            )
        )
        XCTAssertEqual(bt709.transfer, .bt709)
        XCTAssertEqual(bt709.transfer.rawValue, 3)
    }

    func testMissingRequiredAttachmentsAreRejected() {
        for key in [primariesKey, matrixKey, transferKey] {
            var attachments = validAttachments()
            attachments.removeValue(forKey: key)
            XCTAssertThrowsError(try PreviewInputFormat.inspect(
                pixelFormat: PreviewInputFormat.fullRange420,
                attachments: attachments
            )) { error in
                guard let formatError = error as? PreviewInputFormatError,
                      case .missingAttachment(let actualKey) = formatError else {
                    return XCTFail("expected missing attachment \(key), got \(error)")
                }
                XCTAssertEqual(actualKey, key)
            }
        }
    }

    func testUnsupportedPrimariesMatrixAndTransferAreRejected() {
        let invalidValues = [
            (primariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2 as String),
            (primariesKey, kCVImageBufferColorPrimaries_ITU_R_2020 as String),
            (matrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String),
            (transferKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG as String),
            (transferKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String),
        ]
        for (key, value) in invalidValues {
            var attachments = validAttachments()
            attachments[key] = value
            XCTAssertThrowsError(try PreviewInputFormat.inspect(
                pixelFormat: PreviewInputFormat.fullRange420,
                attachments: attachments
            ), "accepted unsupported attachment \(key)=\(value)")
        }
    }

    func testOnlyFullRangeBiplanar420IsAccepted() {
        XCTAssertEqual(
            PreviewInputFormat.fullRange420,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        )
        XCTAssertNotEqual(
            PreviewInputFormat.fullRange420,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )
        let rejectedFormats = [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_32BGRA,
        ]
        for pixelFormat in rejectedFormats {
            XCTAssertThrowsError(try PreviewInputFormat.inspect(
                pixelFormat: pixelFormat,
                attachments: validAttachments()
            )) { error in
                guard let formatError = error as? PreviewInputFormatError,
                      case .unsupportedPixelFormat(let actualFormat) = formatError else {
                    return XCTFail("expected unsupported pixel format, got \(error)")
                }
                XCTAssertEqual(actualFormat, pixelFormat)
            }
        }
    }
}
