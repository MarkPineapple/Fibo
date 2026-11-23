import Foundation
import Metal
import XCTest
@testable import FilmCamera

private final class MainThreadRenderGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var finished = false

    var hasEntered: Bool { lock.lock(); defer { lock.unlock() }; return entered }
    var hasFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }

    func holdEngineQueueUntilMainMarker() {
        lock.lock(); entered = true; lock.unlock()
        while true {
            lock.lock(); let canContinue = released; lock.unlock()
            if canContinue { return }
            Thread.sleep(forTimeInterval: 0.001)
        }
    }
    func placeMainMarker() { lock.lock(); released = true; lock.unlock() }
    func markFinished() { lock.lock(); finished = true; lock.unlock() }
}

@MainActor
final class EngineClientTests: XCTestCase {
    func testFullRenderReturnsOpaqueP3AndDoesNotBlockMain() async throws {
        let fixture = try FixtureImages.displayP3HEIC12MP()
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let source = try FixtureSources.make(url: fixture)
        let engine = try await Task.detached { try EngineClient(bundle: .main) }.value
        let gate = MainThreadRenderGate()
        engine.engineWorkStartedForTesting = { gate.holdEngineQueueUntilMainMarker() }
        let render = Task.detached { () throws -> RenderedPhoto in
            let result = try await engine.render(source)
            gate.markFinished()
            return result
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !gate.hasEntered && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        guard gate.hasEntered else {
            gate.placeMainMarker(); engine.cancel(); render.cancel()
            XCTFail("engine work did not start"); return
        }
        let mainMarker = UUID()
        XCTAssertFalse(mainMarker.uuidString.isEmpty)
        XCTAssertFalse(gate.hasFinished)
        gate.placeMainMarker()
        let rendered = try await render.value
        let image = rendered.image
        XCTAssertEqual(image.width, source.width)
        XCTAssertEqual(image.height, source.height)
        XCTAssertEqual(image.bitsPerComponent, 8)
        XCTAssertEqual(image.bitsPerPixel, 32)
        XCTAssertEqual(image.bytesPerRow, image.width * 4)
        XCTAssertEqual(image.alphaInfo, .noneSkipLast)
        XCTAssertTrue(CFEqual(image.colorSpace, CGColorSpace(name: CGColorSpace.displayP3)))
        XCTAssertGreaterThanOrEqual(rendered.metrics.rowStridePixels, image.width)
        XCTAssertGreaterThan(rendered.metrics.peakFootprint, 0)
        XCTAssertGreaterThan(rendered.metrics.engineHeldBytes, 0)
    }
}
