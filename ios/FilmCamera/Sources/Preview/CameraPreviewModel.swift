import Foundation
import Metal
import Observation
import UIKit

protocol PreviewAssetPreparing: Sendable {
    func load(recipeID: String) async throws -> PreviewAsset
}

struct BundlePreviewAssetPreparer: PreviewAssetPreparing {
    let store: RecipeStore
    let device: MTLDevice

    init(store: RecipeStore, device: MTLDevice) {
        self.store = store
        self.device = device
    }

    func load(recipeID: String) async throws -> PreviewAsset {
        try await Task.detached(priority: .userInitiated) { [store, device] in
            let validated = try store.validatedPreview(recipeID: recipeID)
            return try PreviewAsset.load(validated: validated, device: device)
        }.value
    }
}

struct FailedPreviewAssetPreparer: PreviewAssetPreparing {
    let reason: String

    func load(recipeID: String) async throws -> PreviewAsset {
        throw RecipeError.invalidResource(reason)
    }
}

enum CameraPreviewStatus: Equatable {
    case idle
    case preparing(recipeID: String, showingRecipeID: String?)
    case ready(recipeID: String)
    case nativeFallback(reason: String)
    case prepareFailed(recipeID: String, showingRecipeID: String, reason: String)
}

@MainActor
@Observable
final class CameraPreviewModel {
    private(set) var activeAsset: PreviewAsset?
    private(set) var requestedRecipeID: String
    var recipeDisplayName: String { displayName(for: requestedRecipeID) }
    private(set) var quality: PreviewQuality
    private(set) var isForeground = true

    var status: CameraPreviewStatus {
        if let rendererUnavailableReason { return .nativeFallback(reason: rendererUnavailableReason) }
        if let inputRejection { return .nativeFallback(reason: inputRejection) }
        return contentStatus
    }

    var showsNativePreview: Bool {
        rendererUnavailableReason != nil || activeAsset == nil || inputRejection != nil
    }

    var metalRendererEnabled: Bool {
        sceneDrawingAllowed && isForeground && !showsNativePreview
    }

    var previewMessage: String {
        if let rendererUnavailableReason { return "原生取景：\(rendererUnavailableReason)" }
        if let inputRejection { return "原生取景：\(inputRejection)" }
        switch contentStatus {
        case .idle:
            return "原生取景：尚未准备预览资源"
        case .preparing(let recipeID, let showingRecipeID):
            let newName = displayName(for: recipeID)
            if let showingRecipeID {
                let oldName = displayName(for: showingRecipeID)
                return "正在准备\(newName)，当前仍显示\(oldName)；新拍摄使用\(newName)；胶片近似预览，成片以完整精算为准"
            }
            return "原生取景：正在准备\(newName)；新拍摄使用\(newName)"
        case .ready:
            return "胶片近似预览，成片以完整精算为准"
        case .prepareFailed(let recipeID, let showingRecipeID, let reason):
            let newName = displayName(for: recipeID)
            let oldName = displayName(for: showingRecipeID)
            return "\(newName)预览准备失败，当前仍显示\(oldName)；新拍摄使用\(newName)：\(reason)；胶片近似预览，成片以完整精算为准"
        case .nativeFallback(let reason):
            return "原生取景：\(reason)"
        }
    }

    var canReloadPreview: Bool {
        guard rendererUnavailableReason == nil, isForeground else { return false }
        if inputRejection != nil { return true }
        if case .nativeFallback = contentStatus { return true }
        return false
    }

    private let rendererUnavailableReason: String?
    private var contentStatus: CameraPreviewStatus = .idle
    private var inputRejection: String?
    private var generation: UInt64 = 0
    private var needsForegroundReload = false
    private var sceneDrawingAllowed = true
    private var memoryWarning = false

    @ObservationIgnored private let preparer: any PreviewAssetPreparing
    @ObservationIgnored private let recipeStore: RecipeStore?
    @ObservationIgnored private let initialRecipeID: String
    @ObservationIgnored private let initialRecipeDisplayName: String
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let thermalState: @Sendable () -> ProcessInfo.ThermalState
    @ObservationIgnored private let qualityHandler: (@Sendable (PreviewQuality) -> Void)?
    @ObservationIgnored private let memoryWarningHandler: (@Sendable () -> Void)?
    @ObservationIgnored private let reloadHandler: (@Sendable () -> Void)?
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []

    init(
        requestedRecipeID: String = RecipeStore.historicalDaylightRecipeID,
        recipeDisplayName: String = "日光 250D",
        recipeStore: RecipeStore? = nil,
        preparer: any PreviewAssetPreparing,
        notificationCenter: NotificationCenter = .default,
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = {
            ProcessInfo.processInfo.thermalState
        },
        qualityHandler: (@Sendable (PreviewQuality) -> Void)? = nil,
        memoryWarningHandler: (@Sendable () -> Void)? = nil,
        rendererUnavailableReason: String? = nil,
        reloadHandler: (@Sendable () -> Void)? = nil
    ) {
        self.requestedRecipeID = requestedRecipeID
        self.initialRecipeID = requestedRecipeID
        self.initialRecipeDisplayName = recipeDisplayName
        self.recipeStore = recipeStore
        self.preparer = preparer
        self.notificationCenter = notificationCenter
        self.thermalState = thermalState
        self.qualityHandler = qualityHandler
        self.memoryWarningHandler = memoryWarningHandler
        self.rendererUnavailableReason = rendererUnavailableReason
        self.reloadHandler = reloadHandler
        quality = PreviewQualityPolicy.resolve(
            thermalState: thermalState(),
            memoryWarning: false
        )

        let thermalToken = notificationCenter.addObserver(
            forName: ProcessInfo.processInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applyThermalState()
            }
        }
        let memoryToken = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applyMemoryWarning()
            }
        }
        notificationTokens = [thermalToken, memoryToken]
    }

    deinit {
        for token in notificationTokens {
            notificationCenter.removeObserver(token)
        }
    }

    @discardableResult
    func select(_ recipeID: String) -> Task<Void, Never> {
        requestedRecipeID = recipeID
        generation &+= 1
        let expected = generation
        needsForegroundReload = !isForeground
        contentStatus = .preparing(
            recipeID: recipeID,
            showingRecipeID: activeAsset?.recipeID
        )

        return Task { [weak self, preparer] in
            do {
                let asset = try await preparer.load(recipeID: recipeID)
                guard !Task.isCancelled,
                      let self,
                      self.generation == expected,
                      self.requestedRecipeID == recipeID,
                      self.isForeground else { return }
                self.activeAsset = asset
                self.contentStatus = .ready(recipeID: recipeID)
            } catch {
                guard !Task.isCancelled,
                      let self,
                      self.generation == expected,
                      self.requestedRecipeID == recipeID,
                      self.isForeground else { return }
                let reason = String(describing: error)
                if let activeAsset = self.activeAsset {
                    self.contentStatus = .prepareFailed(
                        recipeID: recipeID,
                        showingRecipeID: activeAsset.recipeID,
                        reason: reason
                    )
                } else {
                    self.contentStatus = .nativeFallback(reason: reason)
                }
            }
        }
    }

    func inactive() {
        sceneDrawingAllowed = false
    }

    func background() {
        sceneDrawingAllowed = false
        guard isForeground else { return }
        isForeground = false
        needsForegroundReload = true
        generation &+= 1
    }

    @discardableResult
    func foreground() -> Task<Void, Never>? {
        sceneDrawingAllowed = true
        guard !isForeground else { return nil }
        isForeground = true
        guard needsForegroundReload else { return nil }
        return select(requestedRecipeID)
    }

    func rejectInput(reason: String) {
        guard inputRejection != reason else { return }
        inputRejection = reason
    }

    func recoverInput() {
        guard inputRejection != nil else { return }
        inputRejection = nil
    }

    @discardableResult
    func reloadPreview() -> Task<Void, Never> {
        guard rendererUnavailableReason == nil else { return Task {} }
        let recipeID = requestedRecipeID
        // Reload is an explicit new GPU attempt, not proof that the old command recovered.
        reloadHandler?()
        activeAsset = nil
        inputRejection = nil
        return select(recipeID)
    }

    private func displayName(for recipeID: String) -> String {
        if let recipeStore, let recipe = try? recipeStore.recipe(id: recipeID) {
            return recipe.displayName
        }
        if recipeID == initialRecipeID { return initialRecipeDisplayName }
        return recipeID
    }

    private func applyThermalState() {
        // A memory warning is a one-shot override; the next thermal update recomputes policy.
        memoryWarning = false
        updateQuality()
    }

    private func applyMemoryWarning() {
        memoryWarning = true
        updateQuality()
        memoryWarningHandler?()
    }

    private func updateQuality() {
        let resolved = PreviewQualityPolicy.resolve(
            thermalState: thermalState(),
            memoryWarning: memoryWarning
        )
        guard quality != resolved else { return }
        quality = resolved
        qualityHandler?(resolved)
    }
}
