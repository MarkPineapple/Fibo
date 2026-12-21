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

private final class InvocationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }

    @discardableResult
    func mark() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}

private final class WireProbe: @unchecked Sendable {
    struct Entry {
        let recipeID: String
        let wire: String
    }

    private let lock = NSLock()
    private var stored: Entry?

    var last: Entry? { lock.lock(); defer { lock.unlock() }; return stored }

    func record(recipeID: String, wire: String) {
        lock.lock()
        stored = Entry(recipeID: recipeID, wire: wire)
        lock.unlock()
    }
}

private enum RenderTestError: Error { case timeout }

@MainActor
final class EngineClientTests: XCTestCase {
    func testFullRenderReturnsOpaqueP3AndDoesNotBlockMain() async throws {
        let fixture = try FixtureImages.displayP3HEIC12MP()
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let source = try FixtureSources.make(url: fixture, recipeID: "original.portrait_400")
        let engine = try await Task.detached { try EngineClient(bundle: .main) }.value
        let gate = MainThreadRenderGate()
        let wireProbe = WireProbe()
        engine.engineWorkStartedForTesting = { gate.holdEngineQueueUntilMainMarker() }
        engine.wireCreatedForTesting = { recipeID, wire in
            wireProbe.record(recipeID: recipeID, wire: wire)
        }
        let operation = UUID()
        engine.prepare(operation: operation)
        let render = Task.detached { () throws -> RenderedPhoto in
            let result = try await engine.render(source, operation: operation)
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
        let dispatched = try XCTUnwrap(wireProbe.last)
        XCTAssertEqual(dispatched.recipeID, "original.portrait_400")
        let wire = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(dispatched.wire.utf8)) as? [String: Any]
        )
        XCTAssertEqual(wire.count, 26)
        XCTAssertEqual(wire["film_stock"] as? String, "kodak_portra_400")
        XCTAssertEqual(wire["print_stock"] as? String, "kodak_portra_endura")
        XCTAssertEqual(wire["exposure_compensation_ev"] as? Double, 0.5)
        XCTAssertEqual(wire["grain_active"] as? Bool, true)
        XCTAssertEqual(wire["grain_sublayers_active"] as? Bool, true)
        XCTAssertEqual(wire["grain_seed"] as? Int, 42)
        XCTAssertEqual(wire["halation_active"] as? Bool, true)
        XCTAssertEqual(wire["glare_active"] as? Bool, true)
        XCTAssertNil(wire["lut_mode"])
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

    func testCancelBeforeQueuedWorkStartsCancelsPreparedAndCleansRetry() async throws {
        let fixture = try FixtureImages.displayP3HEIC12MP()
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let source = try FixtureSources.make(url: fixture)
        let engine = try await Task.detached { try EngineClient(bundle: .main) }.value
        let registrations = InvocationProbe()
        let starts = InvocationProbe()
        let gate = MainThreadRenderGate()
        defer { gate.placeMainMarker() }
        engine.operationRegisteredForTesting = { registrations.mark() }
        engine.engineWorkStartedForTesting = {
            if starts.mark() == 1 { gate.holdEngineQueueUntilMainMarker() }
        }
        let firstOperation = UUID(), secondOperation = UUID()
        engine.prepare(operation: firstOperation)
        let first = Task.detached { try await engine.render(source, operation: firstOperation) }
        try await waitUntil { gate.hasEntered }
        engine.prepare(operation: secondOperation)
        let second = Task.detached { try await engine.render(source, operation: secondOperation) }
        try await waitUntil { registrations.count == 2 }
        engine.cancel()
        gate.placeMainMarker()
        try await expectCancelled(first)
        try await expectCancelled(second)
        engine.prepare(operation: secondOperation)
        let next = try await engine.render(source, operation: secondOperation)
        XCTAssertEqual(next.image.width, source.width)
        XCTAssertEqual(next.image.height, source.height)
    }

    func testCancelAtWorkStartStopsBeforeDecode() async throws {
        let fixture = try FixtureImages.displayP3HEIC12MP()
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let source = try FixtureSources.make(url: fixture)
        let engine = try await Task.detached { try EngineClient(bundle: .main) }.value
        let gate = MainThreadRenderGate()
        defer { gate.placeMainMarker() }
        engine.engineWorkStartedForTesting = { gate.holdEngineQueueUntilMainMarker() }
        let operation = UUID()
        engine.prepare(operation: operation)
        let render = Task.detached { try await engine.render(source, operation: operation) }
        try await waitUntil { gate.hasEntered }
        engine.cancel()
        gate.placeMainMarker()
        try await expectCancelled(render)
    }

    func testRepeatedCancelAfterOpenCancelsFullRender() async throws {
        let fixture = try FixtureImages.displayP3HEIC12MP()
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let source = try FixtureSources.make(url: fixture)
        let engine = try await Task.detached { try EngineClient(bundle: .main) }.value
        let gate = MainThreadRenderGate()
        defer { gate.placeMainMarker() }
        engine.engineRenderStartedForTesting = { gate.holdEngineQueueUntilMainMarker() }
        let operation = UUID()
        engine.prepare(operation: operation)
        let render = Task.detached { try await engine.render(source, operation: operation) }
        try await waitUntil { gate.hasEntered }
        engine.cancel()
        engine.cancel()
        gate.placeMainMarker()
        try await expectCancelled(render)
    }

    func testCancelAfterOutputTransformDiscardsResult() async throws {
        let fixture = try FixtureImages.displayP3HEIC12MP()
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let source = try FixtureSources.make(url: fixture)
        let engine = try await Task.detached { try EngineClient(bundle: .main) }.value
        let gate = MainThreadRenderGate()
        defer { gate.placeMainMarker() }
        engine.outputTransformFinishedForTesting = { gate.holdEngineQueueUntilMainMarker() }
        let operation = UUID()
        engine.prepare(operation: operation)
        let render = Task.detached { try await engine.render(source, operation: operation) }
        try await waitUntil { gate.hasEntered }
        engine.cancel()
        gate.placeMainMarker()
        try await expectCancelled(render)
    }

    func testUnknownSourceRecipeFailsAtWireWithoutFallback() async throws {
        let fixture = try FixtureImages.displayP3HEIC12MP()
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let unknown = "original.retired_but_preserved"
        let source = try FixtureSources.make(url: fixture, recipeID: unknown)
        let engine = try await Task.detached { try EngineClient(bundle: .main) }.value
        let wireProbe = WireProbe()
        engine.wireCreatedForTesting = { recipeID, wire in
            wireProbe.record(recipeID: recipeID, wire: wire)
        }
        let operation = UUID()
        engine.prepare(operation: operation)

        do {
            _ = try await engine.render(source, operation: operation)
            XCTFail("an unknown saved recipe must fail instead of using the current selection")
        } catch RecipeError.unknownRecipe(let id) {
            XCTAssertEqual(id, unknown)
        }

        XCTAssertNil(wireProbe.last)
        XCTAssertEqual(source.recipeID, unknown)
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        guard condition() else { throw RenderTestError.timeout }
    }

    private func expectCancelled(_ render: Task<RenderedPhoto, Error>) async throws {
        do {
            _ = try await render.value
            XCTFail("expected the operation to be cancelled")
        } catch EngineError.cancelled {
            // The selected operation alone was cancelled.
        }
    }
}
