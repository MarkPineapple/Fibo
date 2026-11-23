import Foundation
import Photos

protocol PhotoSaving: AnyObject {
    func saveHEIC(at url: URL) async throws -> String
}

final class SystemPhotoLibrary: PhotoSaving {
    private let requestAuthorization: () async -> PHAuthorizationStatus
    private let performSave: (URL) async throws -> String?

    init(requestAuthorization: @escaping () async -> PHAuthorizationStatus = {
        await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    }, performSave: @escaping (URL) async throws -> String? = { url in
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            guard let request = PHAssetCreationRequest.creationRequestForAssetFromImage(atFileURL: url) else { return }
            identifier = request.placeholderForCreatedAsset?.localIdentifier
        }
        return identifier
    }) {
        self.requestAuthorization = requestAuthorization
        self.performSave = performSave
    }

    func saveHEIC(at url: URL) async throws -> String {
        let status = await requestAuthorization()
        guard status == .authorized || status == .limited else { throw CaptureError.photoPermissionDenied }
        guard let identifier = try await performSave(url) else {
            throw CaptureError.failed("Photos returned no asset identifier")
        }
        return identifier
    }
}
