import CoreGraphics
import Foundation
import Metal

final class EngineClient: CaptureRendering, @unchecked Sendable {
    private let engine: OpaquePointer
    private let device: MTLDevice
    private let decoder: PhotoDecoder
    private let transformer: OutputTransformer
    private let work = DispatchQueue(label: "org.spektralab.ios.FilmCamera.engine", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelRequested = false
    private var inFlight: OpaquePointer?
#if DEBUG
    var engineWorkStartedForTesting: (@Sendable () -> Void)?
#endif

    init(bundle: Bundle = .main) throws {
        let resources = bundle.resourceURL!.appendingPathComponent("EngineResources")
        guard FileManager.default.fileExists(atPath: resources.appendingPathComponent("spektralab.metallib").path),
              let device = MTLCreateSystemDefaultDevice() else {
            throw EngineError.failed("engine resources or Metal device are unavailable")
        }
        guard let engine = spk_engine_create(resources.path, Unmanaged.passUnretained(device).toOpaque()) else {
            throw EngineError.failed(String(cString: spk_last_error(nil)))
        }
        self.engine = engine
        self.device = device
        decoder = PhotoDecoder(device: device)
        transformer = try OutputTransformer(device: device)
    }

    deinit { spk_engine_destroy(engine) }

    func render(_ source: CapturedSource) async throws -> RenderedPhoto {
        try await withCheckedThrowingContinuation { continuation in
            work.async {
                continuation.resume(with: Result { try autoreleasepool { try self.renderOnQueue(source) } })
            }
        }
    }

    func cancel() {
        lock.lock()
        cancelRequested = true
        let session = inFlight
        lock.unlock()
        if let session { spk_cancel(session, nil) }
    }

    private func renderOnQueue(_ source: CapturedSource) throws -> RenderedPhoto {
        lock.lock(); cancelRequested = false; lock.unlock()
#if DEBUG
        engineWorkStartedForTesting?()
#endif
        let watch = RenderWatch { [weak self] in self?.repeatCancel() }
        defer { watch.stop() }
        var decoded: DecodedFrame?
        var sessionToRelease: OpaquePointer?
        do {
            decoded = try decoder.decode(source.url, cancelled: isCancelled)
            let wire = try Daylight250D.wire(settings: source.settings, grainSeed: source.grainSeed)
            var image = spk_device_image(
                buffer: Unmanaged.passUnretained(decoded!.buffer).toOpaque(),
                width: UInt32(decoded!.size.width), height: UInt32(decoded!.size.height), channels: 4)
            var openReply: UnsafeMutablePointer<CChar>?
            sessionToRelease = spk_open_device(engine, &image, wire, &openReply)
            if let openReply {
                let reply = String(cString: openReply)
                spk_string_free(openReply)
                try Self.assertWorkingSpace(reply)
            }
            guard let session = sessionToRelease else { throw EngineError.failed(String(cString: spk_last_error(engine))) }
            decoded = nil
            lock.lock(); inFlight = session; let alreadyCancelled = cancelRequested; lock.unlock()
            if alreadyCancelled { spk_cancel(session, nil) }
            var result = spk_result()
            let status = spk_render(session, "full", &result)
            lock.lock(); inFlight = nil; lock.unlock()
            guard status == SPK_OK, let texturePointer = result.texture, let rgba = result.rgba16 else {
                spk_result_free(&result)
                if status == SPK_ERR_CANCELLED { throw EngineError.cancelled }
                let message = String(cString: spk_last_error(engine))
                throw status == SPK_ERR_RESOURCE ? EngineError.resource(message) : EngineError.failed(message)
            }
            let texture = Unmanaged<AnyObject>.fromOpaque(texturePointer).takeRetainedValue() as! MTLTexture
            let width = Int(result.width), height = Int(result.height), stride = Int(result.row_stride_px)
            guard stride >= width else { throw EngineError.failed("invalid result row_stride_px") }
            for y in 0..<height {
                for x in 0..<width {
                    guard rgba[(y * stride + x) * 4 + 3] == 65535 else {
                        throw EngineError.failed("non-opaque engine result")
                    }
                }
            }
            spk_session_release(session)
            sessionToRelease = nil
            let pixels = RenderedPixels(texture: texture, rgba16: rgba, size: PixelSize(width: width, height: height),
                                        rowStridePixels: stride)
            let image = try transformer.image(pixels, to: .displayP3, depth: .eight, fetch: outputTransform)
            if isCancelled() { throw EngineError.cancelled }
            guard watch.peak > 0 else { throw EngineError.failed("phys_footprint could not be read") }
            let metrics = RenderMetrics(rowStridePixels: stride, engineMilliseconds: result.elapsed_ms,
                                        peakFootprint: watch.peak, engineHeldBytes: Self.memoryBytes(engine))
            spk_trim_pool(engine, 0)
            return RenderedPhoto(image: image, metrics: metrics)
        } catch {
            if let session = sessionToRelease {
                lock.lock(); inFlight = nil; lock.unlock()
                spk_session_release(session)
            }
            spk_trim_pool(engine, 0)
            throw error
        }
    }

    private func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return cancelRequested }
    private func repeatCancel() {
        lock.lock(); let requested = cancelRequested; let session = inFlight; lock.unlock()
        if requested, let session { spk_cancel(session, nil) }
    }

    private func outputTransform(_ source: String, _ target: String, _ compression: String?) throws -> OutputTransformData {
        var json: UnsafeMutablePointer<CChar>?
        var table: UnsafePointer<Float>?
        var count: UInt32 = 0
        let status = spk_output_transform(engine, source, target, compression, &json, &table, &count)
        defer { if let json { spk_string_free(json) } }
        guard status == SPK_OK, let json, let table else { throw EngineError.failed(String(cString: spk_last_error(engine))) }
        let root = try Self.object(String(cString: json))
        let compress = root["gamut_compress"] as? [String: Any] ?? [:]
        func floats(_ value: Any?, _ count: Int) throws -> [Float] {
            guard let values = value as? [NSNumber], values.count == count else {
                throw EngineError.failed("invalid output transform array")
            }
            return values.map(\.floatValue)
        }
        func int(_ value: Any?) -> Int { (value as? NSNumber)?.intValue ?? 0 }
        let rows = int(compress["cmax_rows"]), columns = int(compress["cmax_cols"])
        guard rows > 0, columns > 0, rows * columns == Int(count) else {
            throw EngineError.failed("invalid C_max dimensions")
        }
        return OutputTransformData(
            matrix: try floats(root["matrix"], 9),
            sourceCctfMode: UInt32(int(root["source_cctf_mode"])),
            targetCctfMode: UInt32(int(root["target_cctf_mode"])),
            toXYZ: try floats(compress["m_to_xyz"], 9), toRGB: try floats(compress["m_to_rgb"], 9),
            k: try floats(compress["k"], 22), compresses: (compress["algorithm"] as? String) != "off",
            compressesLightness: (compress["lightness_compression_active"] as? Bool) ?? false,
            cmaxRows: rows, cmaxColumns: columns,
            cmax: Array(UnsafeBufferPointer(start: table, count: Int(count))))
    }

    private static func object(_ text: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw EngineError.failed("invalid engine JSON")
        }
        return object
    }

    private static func assertWorkingSpace(_ text: String) throws {
        let params = try object(text)["params"] as? [String: Any] ?? [:]
        guard params["output_color_space"] as? String == "ProPhoto RGB",
              params["output_cctf_encoding"] as? Bool == true,
              params["input_color_space"] as? String == "ProPhoto RGB",
              params["input_cctf_decoding"] as? Bool == false else {
            throw EngineError.failed("unexpected engine input/output colour contract")
        }
    }

    private static func memoryBytes(_ engine: OpaquePointer) -> UInt64 {
        guard let report = try? object(String(cString: spk_memory_report(engine))),
              let bytes = report["total_bytes"] as? NSNumber else { return 0 }
        return bytes.uint64Value
    }
}

private final class RenderWatch {
    private let lock = NSLock()
    private var running = true
    private var maximum: UInt64
    private let ended = DispatchSemaphore(value: 0)
    private var joined = false

    var peak: UInt64 { lock.lock(); defer { lock.unlock() }; return maximum }

    init(tick: @escaping () -> Void) {
        maximum = Self.footprint()
        let thread = Thread { [self] in
            var iteration = 0
            while isRunning {
                tick()
                if iteration.isMultiple(of: 5) { sample() }
                iteration += 1
                usleep(4000)
            }
            ended.signal()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func sample() {
        let current = Self.footprint()
        guard current > 0 else { return }
        lock.lock(); maximum = max(maximum, current); lock.unlock()
    }

    func stop() {
        sample()
        lock.lock(); running = false; lock.unlock()
        if !joined { ended.wait(); joined = true }
    }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }
}
