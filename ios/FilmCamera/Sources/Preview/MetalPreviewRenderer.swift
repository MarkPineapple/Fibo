import CoreVideo
import Foundation
import Metal
import MetalKit

enum PreviewRendererError: Error, CustomStringConvertible {
    case missingLibrary
    case missingEntryPoint
    case metalFailure(String)

    var description: String {
        switch self {
        case .missingLibrary:
            return "缺少正式 preview.metallib"
        case .missingEntryPoint:
            return "preview.metallib 缺少 previewVertex／previewFragment"
        case .metalFailure(let reason):
            return "Metal 预览失败：\(reason)"
        }
    }
}

final class MetalPreviewRenderer: NSObject, PreviewFrameConsuming, MTKViewDelegate, @unchecked Sendable {
    private final class LatestFrame {
        let pixelBuffer: CVPixelBuffer
        let yReference: CVMetalTexture
        let chromaReference: CVMetalTexture
        let yTexture: MTLTexture
        let chromaTexture: MTLTexture
        let format: PreviewInputFormat
        let sourceSize: CGSize

        init(
            pixelBuffer: CVPixelBuffer,
            yReference: CVMetalTexture,
            chromaReference: CVMetalTexture,
            yTexture: MTLTexture,
            chromaTexture: MTLTexture,
            format: PreviewInputFormat
        ) {
            self.pixelBuffer = pixelBuffer
            self.yReference = yReference
            self.chromaReference = chromaReference
            self.yTexture = yTexture
            self.chromaTexture = chromaTexture
            self.format = format
            sourceSize = CGSize(
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer)
            )
        }
    }

    private struct PlaneTexture {
        let reference: CVMetalTexture
        let texture: MTLTexture
    }

    private struct RenderState {
        let frame: LatestFrame
        let asset: PreviewAsset
        let uniforms: PreviewUniforms
        let generation: UInt64
    }

    private struct RejectionDelivery {
        let token: UInt64
        let reason: String
        let handler: @Sendable (UInt64, String) -> Void
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let previewQueue = DispatchQueue(label: "org.spektralab.preview.texture-cache")
    private let lock = NSLock()
    private var latest: LatestFrame?
    private var asset: PreviewAsset?
    private var uniforms: PreviewUniforms?
    private var drawableScale: Double = 1
    private weak var view: MTKView?
    private var generation: UInt64 = 0
    private var lastRejection: String?
    private var rejectionToken: UInt64 = 0
    private var renderingEnabled = true
    private var rejectionStorage: (@Sendable (UInt64, String) -> Void)?
    private var validFrameStorage: (@Sendable (UInt64) -> Void)?
#if DEBUG
    private var deliveryCommitGateForTesting: (
        entered: DispatchSemaphore,
        resume: DispatchSemaphore
    )?
    private var cameraEventSignalForTesting: DispatchSemaphore?
#endif

    var rejectionHandler: (@Sendable (UInt64, String) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return rejectionStorage
        }
        set {
            lock.lock()
            rejectionStorage = newValue
            lock.unlock()
        }
    }

    var validFrameHandler: (@Sendable (UInt64) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return validFrameStorage
        }
        set {
            lock.lock()
            validFrameStorage = newValue
            lock.unlock()
        }
    }

    @MainActor
    @discardableResult
    func commitRejectionDelivery(
        token: UInt64,
        reason: String,
        model: CameraPreviewModel
    ) -> Bool {
        lock.lock()
        guard rejectionToken == token, lastRejection == reason else {
            lock.unlock()
            return false
        }
#if DEBUG
        pauseDeliveryCommitForTesting()
#endif
        model.rejectInput(reason: reason)
        let shouldDraw = applyRenderingEnabledLocked(model.metalRendererEnabled)
        lock.unlock()
        if shouldDraw { requestDraw() }
        return true
    }

    @MainActor
    @discardableResult
    func commitValidFrameDelivery(
        token: UInt64,
        model: CameraPreviewModel
    ) -> Bool {
        lock.lock()
        guard rejectionToken == token, lastRejection == nil else {
            lock.unlock()
            return false
        }
#if DEBUG
        pauseDeliveryCommitForTesting()
#endif
        model.recoverInput()
        let shouldDraw = applyRenderingEnabledLocked(model.metalRendererEnabled)
        lock.unlock()
        if shouldDraw { requestDraw() }
        return true
    }

    func setRenderingEnabled(_ enabled: Bool) {
        lock.lock()
        let shouldDraw = applyRenderingEnabledLocked(enabled)
        lock.unlock()
        if shouldDraw { requestDraw() }
    }

    private func applyRenderingEnabledLocked(_ enabled: Bool) -> Bool {
        guard renderingEnabled != enabled else { return false }
        renderingEnabled = enabled
        latest = nil
        generation += 1
        rejectionToken += 1
        return enabled
    }

    // Explicit housekeeping only; no per-frame async closure or frame-state reset.
    func flushTextureCache() {
        previewQueue.async {
            CVMetalTextureCacheFlush(self.textureCache, 0)
        }
    }

    init(device: MTLDevice, bundle: Bundle = .main) throws {
        guard let commandQueue = device.makeCommandQueue() else {
            throw PreviewRendererError.metalFailure("无法创建预览 command queue")
        }
        guard let libraryURL = bundle.url(forResource: "preview", withExtension: "metallib") else {
            throw PreviewRendererError.missingLibrary
        }
        let library = try device.makeLibrary(URL: libraryURL)
        guard let vertexFunction = library.makeFunction(name: "previewVertex"),
              let fragmentFunction = library.makeFunction(name: "previewFragment") else {
            throw PreviewRendererError.missingEntryPoint
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        var cache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(
            kCFAllocatorDefault,
            nil,
            device,
            nil,
            &cache
        )
        guard cacheStatus == kCVReturnSuccess, let cache else {
            throw PreviewRendererError.metalFailure("CVMetalTextureCacheCreate 返回 \(cacheStatus)")
        }

        self.device = device
        self.commandQueue = commandQueue
        self.pipelineState = pipelineState
        textureCache = cache
        super.init()
    }

    func attach(to view: MTKView) {
        if let previewView = view as? MetalCameraPreviewView {
            previewView.configure(device: device)
        } else {
            view.device = device
        }
        view.delegate = self
        lock.lock()
        self.view = view
        lock.unlock()
        updateDrawableSize(for: view)
    }

    func activate(_ asset: PreviewAsset) {
        lock.lock()
        guard self.asset !== asset else {
            lock.unlock()
            return
        }
        self.asset = asset
        generation += 1
        rejectionToken += 1
        lastRejection = nil
        lock.unlock()
        requestDraw()
    }

    func update(uniforms: PreviewUniforms) {
        lock.lock()
        self.uniforms = uniforms
        generation += 1
        lock.unlock()
        requestDraw()
    }

    func update(quality: PreviewQuality) {
        lock.lock()
        drawableScale = quality.drawableScale
        let view = self.view
        lock.unlock()
        DispatchQueue.main.async { [weak self, weak view] in
            guard let self, let view else { return }
            self.updateDrawableSize(for: view)
            self.requestDraw()
        }
    }

    private func updateDrawableSize(for view: MTKView) {
        lock.lock()
        let scale = CGFloat(drawableScale)
        lock.unlock()
        let size = CGSize(
            width: (view.bounds.width * view.contentScaleFactor * scale).rounded(),
            height: (view.bounds.height * view.contentScaleFactor * scale).rounded()
        )
        if view.drawableSize != size { view.drawableSize = size }
    }

    func consume(_ frame: PreviewFrame) {
        lock.lock()
        let renderingEnabled = self.renderingEnabled
        lock.unlock()
        guard renderingEnabled else {
            // PreviewFrame is already validated; recovery does not require retaining GPU mappings.
            acceptValidFrame(nil)
            return
        }
        do {
            let incoming = try makeLatestFrame(frame)
            acceptValidFrame(incoming)
        } catch {
            rejectPreviewFrame(reason: String(describing: error))
        }
    }

    private func acceptValidFrame(_ incoming: LatestFrame?) {
#if DEBUG
        signalCameraEventForTesting()
#endif
        lock.lock()
        if renderingEnabled, let incoming {
            latest = incoming
            generation += 1
        }
        let recovered = lastRejection != nil
        if recovered {
            rejectionToken += 1
            lastRejection = nil
        }
        let shouldDraw = renderingEnabled && incoming != nil
        lock.unlock()
        if recovered { notifyValidFrame() }
        if shouldDraw { requestDraw() }
    }

    func rejectPreviewFrame(reason: String) {
#if DEBUG
        signalCameraEventForTesting()
#endif
        lock.lock()
        generation += 1
        latest = nil
        let delivery = rejectionDeliveryLocked(reason: reason)
        lock.unlock()
        notifyRejection(delivery)
    }

    private func handleCommandFailure(reason: String, commandGeneration: UInt64) {
        lock.lock()
        guard renderingEnabled, commandGeneration == generation else {
            lock.unlock()
            return
        }
        latest = nil
        let delivery = rejectionDeliveryLocked(reason: reason)
        lock.unlock()
        notifyRejection(delivery)
    }

    private func rejectionDeliveryLocked(reason: String) -> RejectionDelivery? {
        if lastRejection == reason { return nil }
        lastRejection = reason
        rejectionToken += 1
        guard let handler = rejectionStorage else { return nil }
        return RejectionDelivery(token: rejectionToken, reason: reason, handler: handler)
    }

    private func notifyRejection(_ delivery: RejectionDelivery?) {
        guard let delivery else { return }
        DispatchQueue.main.async {
            self.lock.lock()
            guard self.rejectionToken == delivery.token else {
                self.lock.unlock()
                return
            }
            self.lock.unlock()
            delivery.handler(delivery.token, delivery.reason)
        }
    }

    private func notifyValidFrame() {
        lock.lock()
        guard lastRejection == nil, validFrameStorage != nil else {
            lock.unlock()
            return
        }
        let token = rejectionToken
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.rejectionToken == token,
                  self.lastRejection == nil,
                  let handler = self.validFrameStorage else {
                self.lock.unlock()
                return
            }
            self.lock.unlock()
            handler(token)
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        requestDraw()
    }

    func draw(in view: MTKView) {
        lock.lock()
        let renderingEnabled = self.renderingEnabled
        lock.unlock()
        guard renderingEnabled else { return }
        updateDrawableSize(for: view)
        guard let state = snapshot(),
              view.drawableSize.width > 0,
              view.drawableSize.height > 0,
              let drawable = view.currentDrawable,
              let renderPass = view.currentRenderPassDescriptor else { return }
        let orientation = (view as? MetalCameraPreviewView)?.videoOrientation
            ?? view.window?.windowScene?.interfaceOrientation
                .flatMap { CaptureOrientation.videoOrientation(for: $0) }
            ?? .landscapeRight
        do {
            _ = try encode(
                state: state,
                renderPass: renderPass,
                orientation: orientation,
                outputSize: view.drawableSize,
                drawable: drawable
            )
        } catch {
            handleCommandFailure(
                reason: String(describing: error),
                commandGeneration: state.generation
            )
        }
    }

    private func snapshot() -> RenderState? {
        lock.lock()
        defer { lock.unlock() }
        guard renderingEnabled, let latest, let asset else { return nil }
        var uniforms = self.uniforms ?? Self.defaultUniforms(asset: asset)
        uniforms.grainStrength = asset.grainStrength
        uniforms.halationStrength = asset.halationStrength
        uniforms.halationThreshold = asset.halationThreshold
        uniforms.seed = asset.previewSeed
        uniforms.halationRadius = asset.halationRadius
        uniforms.transferMode = latest.format.transfer.rawValue
        return RenderState(
            frame: latest,
            asset: asset,
            uniforms: uniforms,
            generation: generation
        )
    }

    private static func defaultUniforms(asset: PreviewAsset) -> PreviewUniforms {
        PreviewUniforms(
            exposureEV: 0,
            grainStrength: asset.grainStrength,
            halationStrength: asset.halationStrength,
            halationThreshold: asset.halationThreshold,
            seed: asset.previewSeed,
            transferMode: 0,
            flags: 0,
            halationRadius: asset.halationRadius
        )
    }

    private func requestDraw() {
        lock.lock()
        let view = self.view
        let renderingEnabled = self.renderingEnabled
        lock.unlock()
        guard renderingEnabled else { return }
        DispatchQueue.main.async { [weak self, weak view] in
            guard let self, let view else { return }
            self.lock.lock()
            let renderingEnabled = self.renderingEnabled
            self.lock.unlock()
            guard renderingEnabled else { return }
            view.setNeedsDisplay()
        }
    }

    private func makeLatestFrame(_ frame: PreviewFrame) throws -> LatestFrame {
        try previewQueue.sync {
            let y = try makePlane(
                frame.pixelBuffer,
                plane: 0,
                format: .r8Unorm
            )
            let chroma = try makePlane(
                frame.pixelBuffer,
                plane: 1,
                format: .rg8Unorm
            )
            return LatestFrame(
                pixelBuffer: frame.pixelBuffer,
                yReference: y.reference,
                chromaReference: chroma.reference,
                yTexture: y.texture,
                chromaTexture: chroma.texture,
                format: frame.format
            )
        }
    }

    private func makePlane(
        _ pixelBuffer: CVPixelBuffer,
        plane: Int,
        format: MTLPixelFormat
    ) throws -> PlaneTexture {
        var reference: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            format,
            CVPixelBufferGetWidthOfPlane(pixelBuffer, plane),
            CVPixelBufferGetHeightOfPlane(pixelBuffer, plane),
            plane,
            &reference
        )
        guard status == kCVReturnSuccess, let reference,
              let texture = CVMetalTextureGetTexture(reference) else {
            throw PreviewRendererError.metalFailure(
                "plane \(plane) \(format) 映射失败，CVReturn=\(status)"
            )
        }
        return PlaneTexture(reference: reference, texture: texture)
    }

    private func encode(
        state: RenderState,
        renderPass: MTLRenderPassDescriptor,
        orientation: AVCaptureVideoOrientation,
        outputSize: CGSize,
        drawable: MTLDrawable?
    ) throws -> MTLCommandBuffer {
        let vertices = PreviewGeometry.vertices(
            sourceSize: state.frame.sourceSize,
            outputSize: outputSize,
            orientation: orientation
        )
        guard vertices.count == 4,
              let commands = commandQueue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: renderPass) else {
            throw PreviewRendererError.metalFailure("无法建立预览 render pass")
        }
        encoder.setRenderPipelineState(pipelineState)
        vertices.withUnsafeBytes { bytes in
            encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
        }
        encoder.setFragmentTexture(state.frame.yTexture, index: 0)
        encoder.setFragmentTexture(state.frame.chromaTexture, index: 1)
        encoder.setFragmentTexture(state.asset.lutTexture, index: 2)
        var uniforms = state.uniforms
        withUnsafeBytes(of: &uniforms) { bytes in
            encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        let retainedFrame = state.frame
        let retainedAsset = state.asset
        let commandGeneration = state.generation
        commands.addCompletedHandler { [weak self] commands in
            withExtendedLifetime(retainedFrame) {}
            withExtendedLifetime(retainedAsset) {}
            guard commands.status == .error || commands.error != nil else { return }
            let detail = commands.error?.localizedDescription
                ?? "command buffer status=\(commands.status.rawValue)"
            self?.handleCommandFailure(
                reason: String(describing: PreviewRendererError.metalFailure(detail)),
                commandGeneration: commandGeneration
            )
        }
        if let drawable { commands.present(drawable) }
        commands.commit()
        return commands
    }
}

#if DEBUG
final class PreviewOffscreenRender {
    let commandBuffer: MTLCommandBuffer
    let texture: MTLTexture
    let width: Int
    let height: Int
    let bytesPerRow: Int

    init(
        commandBuffer: MTLCommandBuffer,
        texture: MTLTexture,
        width: Int,
        height: Int
    ) {
        self.commandBuffer = commandBuffer
        self.texture = texture
        self.width = width
        self.height = height
        bytesPerRow = width * 4
    }
}

extension MetalPreviewRenderer {
    func renderOffscreenForTesting(
        frame: PreviewFrame,
        asset: PreviewAsset,
        uniforms: PreviewUniforms,
        orientation: AVCaptureVideoOrientation,
        outputSize: CGSize
    ) throws -> PreviewOffscreenRender {
        let width = Int(outputSize.width.rounded())
        let height = Int(outputSize.height.rounded())
        guard width > 0, height > 0 else {
            throw PreviewRendererError.metalFailure("offscreen 输出尺寸无效")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw PreviewRendererError.metalFailure("无法创建 offscreen 输出")
        }
        let renderPass = MTLRenderPassDescriptor()
        renderPass.colorAttachments[0].texture = texture
        renderPass.colorAttachments[0].loadAction = .clear
        renderPass.colorAttachments[0].storeAction = .store
        renderPass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)

        let latest = try makeLatestFrame(frame)
        var frameUniforms = uniforms
        frameUniforms.transferMode = latest.format.transfer.rawValue
        let state = RenderState(
            frame: latest,
            asset: asset,
            uniforms: frameUniforms,
            generation: currentGenerationForTesting()
        )
        let commands = try encode(
            state: state,
            renderPass: renderPass,
            orientation: orientation,
            outputSize: outputSize,
            drawable: nil
        )
        return PreviewOffscreenRender(
            commandBuffer: commands,
            texture: texture,
            width: width,
            height: height
        )
    }

    var commandQueueForTesting: MTLCommandQueue { commandQueue }

    func flushTextureCacheForTesting() {
        previewQueue.sync {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
    }

    func snapshotUniformsForTesting() -> PreviewUniforms? {
        snapshot()?.uniforms
    }

    func currentGenerationForTesting() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func activeAssetForTesting() -> PreviewAsset? {
        lock.lock()
        defer { lock.unlock() }
        return asset
    }

    func hasLatestFrameForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return latest != nil
    }

    func currentRejectionTokenForTesting() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return rejectionToken
    }

    var isRenderingEnabledForTesting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return renderingEnabled
    }

    func installDeliveryCommitGateForTesting() -> (
        entered: DispatchSemaphore,
        resume: DispatchSemaphore
    ) {
        let gate = (
            entered: DispatchSemaphore(value: 0),
            resume: DispatchSemaphore(value: 0)
        )
        lock.lock()
        deliveryCommitGateForTesting = gate
        lock.unlock()
        return gate
    }

    func installCameraEventSignalForTesting() -> DispatchSemaphore {
        let signal = DispatchSemaphore(value: 0)
        cameraEventSignalForTesting = signal
        return signal
    }

    private func pauseDeliveryCommitForTesting() {
        guard let gate = deliveryCommitGateForTesting else { return }
        deliveryCommitGateForTesting = nil
        gate.entered.signal()
        gate.resume.wait()
    }

    private func signalCameraEventForTesting() {
        let signal = cameraEventSignalForTesting
        cameraEventSignalForTesting = nil
        signal?.signal()
    }

    func simulateValidFrameForTesting() {
        acceptValidFrame(nil)
    }

    func simulateCommandFailureForTesting(reason: String, generation: UInt64) {
        handleCommandFailure(reason: reason, commandGeneration: generation)
    }
}
#endif
