import CoreVideo
import Foundation

enum PreviewTransfer: UInt32 {
    case sRGB = 0
    case bt709 = 3
}

struct PreviewInputFormat: Equatable {
    let pixelFormat: OSType
    let transfer: PreviewTransfer

    static let fullRange420: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

    static func inspect(_ pixelBuffer: CVPixelBuffer) throws -> PreviewInputFormat {
        let attachments = CVBufferGetAttachments(
            pixelBuffer,
            .shouldPropagate
        ) as? [String: Any] ?? [:]
        return try inspect(
            pixelFormat: CVPixelBufferGetPixelFormatType(pixelBuffer),
            attachments: attachments
        )
    }

    static func inspect(
        pixelFormat: OSType,
        attachments: [String: Any]
    ) throws -> PreviewInputFormat {
        guard pixelFormat == fullRange420 else {
            throw PreviewInputFormatError.unsupportedPixelFormat(pixelFormat)
        }

        let primariesKey = kCVImageBufferColorPrimariesKey as String
        let matrixKey = kCVImageBufferYCbCrMatrixKey as String
        let transferKey = kCVImageBufferTransferFunctionKey as String
        let primaries = try attachment(primariesKey, in: attachments)
        let matrix = try attachment(matrixKey, in: attachments)
        let transferName = try attachment(transferKey, in: attachments)

        guard primaries == kCVImageBufferColorPrimaries_P3_D65 as String else {
            throw PreviewInputFormatError.unsupportedAttachment(key: primariesKey, value: primaries)
        }
        guard matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String else {
            throw PreviewInputFormatError.unsupportedAttachment(key: matrixKey, value: matrix)
        }

        let transfer: PreviewTransfer
        if transferName == kCVImageBufferTransferFunction_sRGB as String {
            transfer = .sRGB
        } else if transferName == kCVImageBufferTransferFunction_ITU_R_709_2 as String {
            transfer = .bt709
        } else {
            throw PreviewInputFormatError.unsupportedAttachment(key: transferKey, value: transferName)
        }
        return PreviewInputFormat(pixelFormat: pixelFormat, transfer: transfer)
    }

    private static func attachment(
        _ key: String,
        in attachments: [String: Any]
    ) throws -> String {
        guard let raw = attachments[key] else {
            throw PreviewInputFormatError.missingAttachment(key)
        }
        guard let value = raw as? NSString else {
            throw PreviewInputFormatError.unsupportedAttachment(
                key: key,
                value: String(describing: raw)
            )
        }
        return value as String
    }
}

enum PreviewInputFormatError: Error, Equatable, CustomStringConvertible {
    case unsupportedPixelFormat(OSType)
    case missingAttachment(String)
    case unsupportedAttachment(key: String, value: String)

    var description: String {
        switch self {
        case .unsupportedPixelFormat(let format):
            return "预览仅支持 full-range 420 biplanar 输入，实际格式为 \(format)"
        case .missingAttachment(let key):
            return "预览帧缺少必需色彩附件：\(key)"
        case .unsupportedAttachment(let key, let value):
            return "预览帧色彩附件不受支持：\(key)=\(value)"
        }
    }
}
