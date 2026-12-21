import AVFoundation
import CoreVideo
import Metal
import MetalKit
import simd
import XCTest
@testable import FilmCamera

private enum PreviewRendererTestError: Error {
    case pixelBuffer, pixelPlane, gpu(String)
}

final class MetalPreviewRendererTests: XCTestCase {
    private let cornerColors: [SIMD3<Float>] = [
        SIMD3(0.10, 0.20, 0.30),
        SIMD3(0.90, 0.10, 0.20),
        SIMD3(0.20, 0.80, 0.30),
        SIMD3(0.70, 0.60, 0.10),
        SIMD3(0.15, 0.25, 0.85),
        SIMD3(0.85, 0.30, 0.65),
        SIMD3(0.25, 0.75, 0.70),
        SIMD3(0.95, 0.90, 0.85),
    ]

    func testEightLUTCornersPreserveRAxisFastestLayout() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let fixture = try PreviewAssetFixture(lutValues: makeCornerLUTValues())
        defer { fixture.cleanup() }
        let asset = try fixture.load(device: device)
        let uniforms = makeUniforms()

        let inputs = [
            SIMD3<Float>(0, 0, 0), SIMD3(1, 0, 0),
            SIMD3(0, 1, 0), SIMD3(1, 1, 0),
            SIMD3(0, 0, 1), SIMD3(1, 0, 1),
            SIMD3(0, 1, 1), SIMD3(1, 1, 1),
        ]
        for (input, expected) in zip(inputs, cornerColors) {
            let frame = try makeFrame(width: 8, height: 8) { _, _ in input }
            let data = try renderAndRead(
                renderer: renderer,
                frame: frame,
                asset: asset,
                uniforms: uniforms,
                outputSize: CGSize(width: 1, height: 1)
            )
            assertRGB(data, x: 0, y: 0, width: 1, expected: expected, accuracy: 2)
        }
    }

    func testIntermediateLUTPointMatchesCPUTrilinearWithinTwoBytes() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let fixture = try PreviewAssetFixture(lutValues: makeCornerLUTValues())
        defer { fixture.cleanup() }
        let asset = try fixture.load(device: device)
        let neutral = Float(128) / 255
        let expected = cpuTrilinear(
            colors: cornerColors,
            coordinate: SIMD3(repeating: neutral)
        )
        let frame = try makeFrame(width: 8, height: 8) { _, _ in
            SIMD3(repeating: neutral)
        }
        let data = try renderAndRead(
            renderer: renderer,
            frame: frame,
            asset: asset,
            uniforms: makeUniforms(),
            outputSize: CGSize(width: 1, height: 1)
        )
        assertRGB(data, x: 0, y: 0, width: 1, expected: expected, accuracy: 2)
    }

    func testNeutralP3InputAndIdentityLUTStayNeutralWithoutExtraReadbackGamma() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let neutral = Float(128) / 255
        let frame = try makeFrame(width: 8, height: 8) { _, _ in
            SIMD3(repeating: neutral)
        }
        let data = try renderAndRead(
            renderer: renderer,
            frame: frame,
            asset: asset,
            uniforms: makeUniforms(),
            outputSize: CGSize(width: 8, height: 8)
        )
        assertRGB(data, x: 4, y: 4, width: 8, expected: SIMD3(repeating: neutral), accuracy: 1)
        let index = (4 * 8 + 4) * 4
        XCTAssertEqual(data[index], data[index + 1])
        XCTAssertEqual(data[index + 1], data[index + 2])
    }

    func testReal33CubeRGBA32FloatUsesLinearSampling() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 33)
        XCTAssertEqual(asset.lutTexture.pixelFormat, .rgba32Float)
        XCTAssertEqual(asset.lutTexture.width, 33)
        XCTAssertEqual(asset.lutTexture.height, 33)
        XCTAssertEqual(asset.lutTexture.depth, 33)

        // 84/255 maps to 10.54 grid cells. Nearest-neighbour would return
        // 11/32 and differ from linear interpolation by more than 2/255.
        let neutral = Float(84) / 255
        let frame = try makeFrame(width: 8, height: 8) { _, _ in
            SIMD3(repeating: neutral)
        }
        let data = try renderAndRead(
            renderer: renderer,
            frame: frame,
            asset: asset,
            uniforms: makeUniforms(),
            outputSize: CGSize(width: 1, height: 1)
        )
        assertRGB(data, x: 0, y: 0, width: 1, expected: SIMD3(repeating: neutral), accuracy: 2)
    }

    func testSameFrameAndUniformsRenderIdenticallyTwice() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeAsset(device: device, size: 2, colors: cornerColors)
        let frame = try makeFrame(width: 8, height: 8) { x, y in
            SIMD3(Float(x) / 7, Float(y) / 7, Float(x + y) / 14)
        }
        let uniforms = makeUniforms()
        let first = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset, uniforms: uniforms,
            outputSize: CGSize(width: 8, height: 8)
        )
        let second = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset, uniforms: uniforms,
            outputSize: CGSize(width: 8, height: 8)
        )
        XCTAssertEqual(first, second)
    }

    func testFixedSeedEffectsRenderIdenticallyTwice() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeAsset(
            device: device, size: 2, colors: cornerColors,
            previewSeed: 250003, grainStrength: 0.20, halationStrength: 0.35,
            halationThreshold: 0.20, halationRadius: 1
        )
        let frame = try makeFrame(width: 16, height: 16) { x, y in
            SIMD3(Float(x) / 15, Float(y) / 15, Float(x + y) / 30)
        }
        let uniforms = makeEffectUniforms(seed: asset.previewSeed, flags: 0b11)
        let first = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset, uniforms: uniforms,
            outputSize: CGSize(width: 16, height: 16)
        )
        let second = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset, uniforms: uniforms,
            outputSize: CGSize(width: 16, height: 16)
        )
        XCTAssertEqual(first, second)
    }

    func testSeedChangesGrainButNotBaseLUTOrHalation() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeAsset(
            device: device, size: 2, colors: cornerColors,
            previewSeed: 250003, grainStrength: 0.20, halationStrength: 0.35,
            halationThreshold: 0.20, halationRadius: 1
        )
        let frame = try makeFrame(width: 16, height: 16) { x, y in
            SIMD3(Float(x) / 15, Float(y) / 15, Float(x + y) / 30)
        }
        let size = CGSize(width: 16, height: 16)

        let grainA = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset,
            uniforms: makeEffectUniforms(seed: 250003, flags: 0b01), outputSize: size
        )
        let grainB = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset,
            uniforms: makeEffectUniforms(seed: 250004, flags: 0b01), outputSize: size
        )
        XCTAssertNotEqual(grainA, grainB)

        let baseA = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset,
            uniforms: makeEffectUniforms(seed: 250003, flags: 0), outputSize: size
        )
        let baseB = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset,
            uniforms: makeEffectUniforms(seed: 250004, flags: 0), outputSize: size
        )
        XCTAssertEqual(baseA, baseB)

        let halationA = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset,
            uniforms: makeEffectUniforms(seed: 250003, flags: 0b10), outputSize: size
        )
        let halationB = try renderAndRead(
            renderer: renderer, frame: frame, asset: asset,
            uniforms: makeEffectUniforms(seed: 250004, flags: 0b10), outputSize: size
        )
        XCTAssertEqual(halationA, halationB)
    }

    func testQuarterTurnsAndAspectFillMatchExpectedVertices() throws {
        let source = CGSize(width: 16, height: 8)
        let landscape = PreviewGeometry.vertices(
            sourceSize: source,
            outputSize: CGSize(width: 64, height: 32),
            orientation: .landscapeRight
        )
        XCTAssertEqual(landscape.count, 4)
        XCTAssertEqual(landscape[0].uv, SIMD2(0, 1))
        XCTAssertEqual(landscape[1].uv, SIMD2(1, 1))
        XCTAssertEqual(landscape[2].uv, SIMD2(0, 0))
        XCTAssertEqual(landscape[3].uv, SIMD2(1, 0))

        let portrait = PreviewGeometry.vertices(
            sourceSize: source,
            outputSize: CGSize(width: 32, height: 64),
            orientation: .portrait
        )
        XCTAssertEqual(portrait[0].uv, SIMD2(1, 1))
        XCTAssertEqual(portrait[1].uv, SIMD2(1, 0))
        XCTAssertEqual(portrait[2].uv, SIMD2(0, 1))
        XCTAssertEqual(portrait[3].uv, SIMD2(0, 0))

        let wide = PreviewGeometry.vertices(
            sourceSize: CGSize(width: 400, height: 100),
            outputSize: CGSize(width: 100, height: 100),
            orientation: .landscapeRight
        )
        XCTAssertEqual(wide[0].position.x, -4, accuracy: 0.0001)
        XCTAssertEqual(wide[0].position.y, -1, accuracy: 0.0001)

        let tall = PreviewGeometry.vertices(
            sourceSize: CGSize(width: 100, height: 400),
            outputSize: CGSize(width: 100, height: 100),
            orientation: .landscapeRight
        )
        XCTAssertEqual(tall[0].position.x, -1, accuracy: 0.0001)
        XCTAssertEqual(tall[0].position.y, -4, accuracy: 0.0001)
    }

    func testFourColourSourceOrientationsHaveNoFlipOrDoubleRotation() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let red = SIMD3<Float>(1, 0, 0)
        let green = SIMD3<Float>(0, 1, 0)
        let blue = SIMD3<Float>(0, 0, 1)
        let white = SIMD3<Float>(1, 1, 1)
        let frame = try makeFrame(width: 16, height: 8) { x, y in
            if y < 4 { return x < 8 ? red : green }
            return x < 8 ? blue : white
        }
        let cases: [(AVCaptureVideoOrientation, CGSize, [SIMD3<Float>])] = [
            (.landscapeRight, CGSize(width: 64, height: 32), [red, green, blue, white]),
            (.landscapeLeft, CGSize(width: 64, height: 32), [white, blue, green, red]),
            (.portrait, CGSize(width: 32, height: 64), [blue, red, white, green]),
            (.portraitUpsideDown, CGSize(width: 32, height: 64), [green, white, red, blue]),
        ]
        for (orientation, outputSize, expected) in cases {
            let data = try renderAndRead(
                renderer: renderer,
                frame: frame,
                asset: asset,
                uniforms: makeUniforms(),
                orientation: orientation,
                outputSize: outputSize
            )
            let width = Int(outputSize.width)
            let height = Int(outputSize.height)
            let points = [
                (width / 4, height / 4),
                (width * 3 / 4, height / 4),
                (width / 4, height * 3 / 4),
                (width * 3 / 4, height * 3 / 4),
            ]
            for ((x, y), color) in zip(points, expected) {
                assertRGB(data, x: x, y: y, width: width, expected: color, accuracy: 4)
            }
        }
    }

    func testActivatingNewAssetReplacesAllAssetUniformsAndPreservesUserControls() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let first = try makeAsset(
            device: device, size: 2, colors: cornerColors,
            previewSeed: 11, grainStrength: 0.1, halationStrength: 0.2,
            halationThreshold: 0.3, halationRadius: 4
        )
        let second = try makeAsset(
            device: device, size: 2, colors: cornerColors,
            previewSeed: 22, grainStrength: 0.5, halationStrength: 0.6,
            halationThreshold: 0.7, halationRadius: 8
        )
        let frame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0.2, 0.4, 0.6) }
        var controls = makeUniforms()
        controls.exposureEV = 1.25
        controls.flags = 9
        renderer.activate(first)
        renderer.update(uniforms: controls)
        renderer.consume(frame)
        renderer.activate(second)

        let actual = try XCTUnwrap(renderer.snapshotUniformsForTesting())
        XCTAssertEqual(actual.exposureEV, 1.25)
        XCTAssertEqual(actual.flags, 9)
        XCTAssertEqual(actual.grainStrength, second.grainStrength)
        XCTAssertEqual(actual.halationStrength, second.halationStrength)
        XCTAssertEqual(actual.halationThreshold, second.halationThreshold)
        XCTAssertEqual(actual.seed, second.previewSeed)
        XCTAssertEqual(actual.halationRadius, second.halationRadius)
        XCTAssertEqual(actual.transferMode, frame.format.transfer.rawValue)
    }

    func testStaleCommandFailureCannotClearNewFrameOrAsset() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let oldAsset = try makeIdentityAsset(device: device, size: 2)
        let newAsset = try makeAsset(device: device, size: 2, colors: cornerColors)
        let oldFrame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(1, 0, 0) }
        let newFrame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0, 1, 0) }
        let unexpected = expectation(description: "stale command rejection")
        unexpected.isInverted = true
        renderer.rejectionHandler = { _, _ in unexpected.fulfill() }

        renderer.activate(oldAsset)
        renderer.consume(oldFrame)
        let staleCommandID = renderer.makeCommandIDForTesting()
        renderer.activate(newAsset)
        renderer.consume(newFrame)
        renderer.simulateCommandFailureForTesting(
            reason: "stale injected command failure",
            asset: oldAsset,
            commandID: staleCommandID
        )

        XCTAssertTrue(renderer.activeAssetForTesting() === newAsset)
        XCTAssertTrue(renderer.hasLatestFrameForTesting())
        XCTAssertNil(renderer.currentGPURejectionForTesting())
        wait(for: [unexpected], timeout: 0.2)
    }

    @MainActor
    func testQueuedRejectionIsInvalidatedByActivationBeforeMainDelivery() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let oldAsset = try makeIdentityAsset(device: device, size: 2)
        let newAsset = try makeAsset(device: device, size: 2, colors: cornerColors)
        let frame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(1, 0, 0) }
        renderer.activate(oldAsset)
        renderer.consume(frame)
        let failedCommandID = renderer.makeCommandIDForTesting()
        let unexpected = expectation(description: "stale rejection after activation")
        unexpected.isInverted = true
        renderer.rejectionHandler = { _, _ in unexpected.fulfill() }

        renderer.simulateCommandFailureForTesting(
            reason: "queued before activation", asset: oldAsset, commandID: failedCommandID
        )
        renderer.activate(newAsset)
        let drained = expectation(description: "activation main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [unexpected, drained], timeout: 0.2)
        XCTAssertTrue(renderer.activeAssetForTesting() === newAsset)
        XCTAssertNil(renderer.currentGPURejectionForTesting())
    }

    @MainActor
    func testQueuedGPURejectionSurvivesNewFrameBeforeMainDelivery() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let oldFrame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(1, 0, 0) }
        let newFrame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0, 1, 0) }
        renderer.activate(asset)
        renderer.consume(oldFrame)
        let failedCommandID = renderer.makeCommandIDForTesting()
        let received = expectation(description: "GPU rejection survives new frame")
        renderer.rejectionHandler = { _, reason in
            XCTAssertEqual(reason, "queued before new frame")
            received.fulfill()
        }

        renderer.simulateCommandFailureForTesting(
            reason: "queued before new frame", asset: asset, commandID: failedCommandID
        )
        renderer.consume(newFrame)
        let drained = expectation(description: "new frame main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [received, drained], timeout: 1)
        XCTAssertTrue(renderer.hasLatestFrameForTesting())
        XCTAssertEqual(renderer.currentGPURejectionForTesting()?.reason, "queued before new frame")
    }

    @MainActor
    func testSameGPURejectionAcrossNewFramesIsDeliveredExactlyOnce() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let oldFrame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(1, 0, 0) }
        let newFrame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0, 1, 0) }
        renderer.activate(asset)
        renderer.consume(oldFrame)
        let firstFailedCommandID = renderer.makeCommandIDForTesting()
        let received = expectation(description: "exactly one current F rejection")
        received.expectedFulfillmentCount = 1
        received.assertForOverFulfill = true
        renderer.rejectionHandler = { _, reason in
            XCTAssertEqual(reason, "F")
            received.fulfill()
        }

        renderer.simulateCommandFailureForTesting(
            reason: "F", asset: asset, commandID: firstFailedCommandID
        )
        renderer.consume(newFrame)
        let secondFailedCommandID = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "F", asset: asset, commandID: secondFailedCommandID
        )
        let drained = expectation(description: "same rejection main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [received, drained], timeout: 1)
        XCTAssertEqual(renderer.currentGPURejectionForTesting()?.commandID, secondFailedCommandID)
    }

    @MainActor
    func testQueuedRejectionIsSupersededByNewRejectionBeforeMainDelivery() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let frame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0.2, 0.4, 0.6) }
        renderer.activate(asset)
        renderer.consume(frame)
        let failedCommandID = renderer.makeCommandIDForTesting()
        let old = expectation(description: "superseded rejection")
        old.isInverted = true
        let current = expectation(description: "current rejection")
        renderer.rejectionHandler = { _, reason in
            if reason == "old queued rejection" {
                old.fulfill()
            } else if reason == "current rejection" {
                current.fulfill()
            }
        }

        renderer.simulateCommandFailureForTesting(
            reason: "old queued rejection", asset: asset, commandID: failedCommandID
        )
        renderer.rejectPreviewFrame(reason: "current rejection")
        let drained = expectation(description: "replacement rejection main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [old, current, drained], timeout: 0.2)
    }

    func testRejectionIsDeduplicatedAndHandlerCanReenterRenderer() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let frame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0.2, 0.4, 0.6) }
        renderer.activate(asset)
        renderer.consume(frame)
        let commandID = renderer.makeCommandIDForTesting()
        let received = expectation(description: "one deduplicated rejection")
        received.expectedFulfillmentCount = 1
        received.assertForOverFulfill = true
        renderer.rejectionHandler = { _, reason in
            XCTAssertEqual(reason, "injected command failure")
            renderer.update(uniforms: PreviewUniforms(
                exposureEV: 0.5, grainStrength: 0, halationStrength: 0,
                halationThreshold: 0, seed: 1, transferMode: 0, flags: 3,
                halationRadius: 0
            ))
            renderer.consume(frame)
            received.fulfill()
        }

        renderer.simulateCommandFailureForTesting(
            reason: "injected command failure", asset: asset, commandID: commandID
        )
        renderer.simulateCommandFailureForTesting(
            reason: "injected command failure", asset: asset, commandID: commandID
        )
        wait(for: [received], timeout: 1)
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
        XCTAssertTrue(renderer.hasLatestFrameForTesting())
        XCTAssertEqual(renderer.currentGPURejectionForTesting()?.reason, "injected command failure")
    }

    func testGPURejectionNeedsSuccessFromStrictlyNewerCommand() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        renderer.activate(asset)
        let failedCommandID = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "persistent GPU failure", asset: asset, commandID: failedCommandID
        )

        renderer.update(uniforms: makeUniforms())
        renderer.simulateValidFrameForTesting()
        renderer.simulateCommandSuccessForTesting(asset: asset, commandID: failedCommandID)
        XCTAssertEqual(renderer.currentGPURejectionForTesting()?.reason, "persistent GPU failure")

        let successfulCommandID = renderer.makeCommandIDForTesting()
        renderer.simulateCommandSuccessForTesting(asset: asset, commandID: successfulCommandID)
        XCTAssertNil(renderer.currentGPURejectionForTesting())
    }

    func testOlderCommandFailureCannotOverrideNewerSuccess() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let frame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0.2, 0.4, 0.6) }
        let unexpected = expectation(description: "older failure after newer success")
        unexpected.isInverted = true
        renderer.rejectionHandler = { _, _ in unexpected.fulfill() }
        renderer.activate(asset)
        renderer.consume(frame)
        let olderCommandID = renderer.makeCommandIDForTesting()
        let newerCommandID = renderer.makeCommandIDForTesting()

        renderer.simulateCommandSuccessForTesting(asset: asset, commandID: newerCommandID)
        renderer.simulateCommandFailureForTesting(
            reason: "older failure", asset: asset, commandID: olderCommandID
        )

        XCTAssertNil(renderer.currentGPURejectionForTesting())
        XCTAssertTrue(renderer.hasLatestFrameForTesting())
        wait(for: [unexpected], timeout: 0.2)
    }

    func testOldCommandRetainsFrameAndAssetAcrossActivationAndModelRelease() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        var oldAsset: PreviewAsset? = try makeIdentityAsset(device: device, size: 2)
        let newAsset = try makeAsset(device: device, size: 2, colors: cornerColors)
        var frame: PreviewFrame? = try makeFrame(width: 8, height: 8) { _, _ in
            SIMD3(1, 0, 0)
        }
        let event = try XCTUnwrap(device.makeSharedEvent())
        let blocker = try XCTUnwrap(renderer.commandQueueForTesting.makeCommandBuffer())
        blocker.encodeWaitForEvent(event, value: 1)
        blocker.commit()
        renderer.activate(oldAsset!)
        let oldCommand = try renderer.renderOffscreenForTesting(
            frame: frame!,
            asset: oldAsset!,
            uniforms: makeUniforms(),
            orientation: .landscapeRight,
            outputSize: CGSize(width: 1, height: 1)
        )
        XCTAssertNotEqual(oldCommand.commandBuffer.status, .completed)
        renderer.activate(newAsset)
        oldAsset = nil
        frame = nil
        renderer.flushTextureCacheForTesting()
        XCTAssertNotEqual(oldCommand.commandBuffer.status, .completed)

        event.signaledValue = 1
        let data = try waitAndRead(oldCommand)
        assertRGB(data, x: 0, y: 0, width: 1, expected: SIMD3(1, 0, 0), accuracy: 2)
        withExtendedLifetime(newAsset) {}
        withExtendedLifetime(blocker) {}
    }

    func testRenderingDisabledDropsFramesWithoutConsumingThem() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let frame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0.2, 0.4, 0.6) }
        renderer.activate(asset)
        renderer.consume(frame)
        XCTAssertTrue(renderer.hasLatestFrameForTesting())

        renderer.setRenderingEnabled(false)
        XCTAssertFalse(renderer.hasLatestFrameForTesting())
        let disabledGeneration = renderer.currentGenerationForTesting()
        renderer.consume(frame)
        XCTAssertFalse(renderer.hasLatestFrameForTesting())
        XCTAssertEqual(renderer.currentGenerationForTesting(), disabledGeneration)

        renderer.setRenderingEnabled(true)
        renderer.consume(frame)
        XCTAssertTrue(renderer.hasLatestFrameForTesting())
    }

    @MainActor
    func testGPURecoveryIsMainActorDeduplicatedAndStaleRecoveryIsCancelled() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let asset = try makeIdentityAsset(device: device, size: 2)
        let frame = try makeFrame(width: 8, height: 8) { _, _ in SIMD3(0.2, 0.4, 0.6) }
        renderer.activate(asset)
        renderer.consume(frame)
        var recoveryCount = 0
        let recovered = expectation(description: "one main-thread GPU success recovery")
        let unexpected = expectation(description: "stale or duplicate GPU success recovery")
        unexpected.isInverted = true
        renderer.validFrameHandler = { _ in
            XCTAssertTrue(Thread.isMainThread)
            recoveryCount += 1
            if recoveryCount == 1 {
                recovered.fulfill()
            } else {
                unexpected.fulfill()
            }
        }

        let firstFailure = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "first rejection", asset: asset, commandID: firstFailure
        )
        renderer.consume(frame)
        renderer.consume(frame)
        XCTAssertNotNil(renderer.currentGPURejectionForTesting())
        let firstSuccess = renderer.makeCommandIDForTesting()
        renderer.simulateCommandSuccessForTesting(asset: asset, commandID: firstSuccess)
        renderer.simulateCommandSuccessForTesting(asset: asset, commandID: firstSuccess)
        let drained = expectation(description: "first recovery main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [recovered, drained], timeout: 1)
        XCTAssertEqual(recoveryCount, 1)

        let secondFailure = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "second rejection", asset: asset, commandID: secondFailure
        )
        let secondSuccess = renderer.makeCommandIDForTesting()
        renderer.simulateCommandSuccessForTesting(asset: asset, commandID: secondSuccess)
        renderer.rejectPreviewFrame(reason: "newer rejection cancels recovery")
        let staleDrained = expectation(description: "stale recovery main queue drained")
        DispatchQueue.main.async { staleDrained.fulfill() }
        wait(for: [unexpected, staleDrained], timeout: 0.2)
        XCTAssertEqual(recoveryCount, 1)
    }

    @MainActor
    func testQualityUpdatesOnlyMetalDrawableScale() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let view = MetalCameraPreviewView(
            frame: CGRect(x: 0, y: 0, width: 200, height: 100),
            device: nil
        )
        view.contentScaleFactor = 2
        renderer.attach(to: view)

        let reducedQuality = PreviewQualityPolicy.resolve(
            thermalState: .critical,
            memoryWarning: false
        )
        renderer.update(quality: reducedQuality)
        let reduced = expectation(description: "reduced drawable applied")
        DispatchQueue.main.async { reduced.fulfill() }
        wait(for: [reduced], timeout: 1)
        XCTAssertEqual(view.drawableSize.width, 240)
        XCTAssertEqual(view.drawableSize.height, 120)

        let restoredQuality = PreviewQualityPolicy.resolve(
            thermalState: .nominal,
            memoryWarning: false
        )
        renderer.update(quality: restoredQuality)
        let restored = expectation(description: "full drawable restored")
        DispatchQueue.main.async { restored.fulfill() }
        wait(for: [restored], timeout: 1)
        XCTAssertEqual(view.drawableSize.width, 400)
        XCTAssertEqual(view.drawableSize.height, 200)
    }

    @MainActor
    func testMetalViewUsesDisplayP3AndOrientationAttachesToGenericUIView() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MetalPreviewRenderer(device: device)
        let view = MetalCameraPreviewView(frame: .zero, device: nil)
        renderer.attach(to: view)
        let genericView: UIView = view
        let orientationSource = CameraPreviewOrientationSource()
        orientationSource.attach(to: genericView)

        XCTAssertTrue(view.device === device)
        XCTAssertTrue(view.delegate === renderer)
        XCTAssertEqual(view.colorPixelFormat, .bgra8Unorm)
        let colorSpace = try XCTUnwrap(view.colorspace)
        let expectedColorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        XCTAssertTrue(CFEqual(colorSpace, expectedColorSpace))
        XCTAssertTrue(view.framebufferOnly)
        XCTAssertTrue(view.isPaused)
        XCTAssertTrue(view.enableSetNeedsDisplay)
        XCTAssertTrue(view.isOpaque)
    }

    @MainActor
    func testAssemblyUsesPersistedSelectionAndSharedRecipeStoreOnRendererFailure() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let suite = "FilmCameraTests.SelectedRecipe.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recipeStore = try RecipeStore(bundle: .main)
        let settings = SettingsStore(defaults: defaults, recipeStore: recipeStore)
        try settings.selectRecipe("original.tungsten_500t")

        let assembly = assembleCameraPreview(
            device: device,
            recipeStore: recipeStore,
            selectedRecipeID: settings.selectedRecipeID,
            rendererFactory: { _, _ in throw PreviewRendererError.missingLibrary }
        )

        XCTAssertEqual(assembly.model.requestedRecipeID, "original.tungsten_500t")
        XCTAssertEqual(assembly.model.recipeDisplayName, "灯光 500T")
        XCTAssertNil(assembly.renderer)
        XCTAssertTrue(assembly.model.showsNativePreview)
        XCTAssertFalse(assembly.model.metalRendererEnabled)
        XCTAssertEqual(
            assembly.model.status,
            .nativeFallback(reason: String(describing: PreviewRendererError.missingLibrary))
        )
        XCTAssertTrue(assembly.model.previewMessage.contains("原生取景"))
        XCTAssertTrue(assembly.model.previewMessage.contains(String(describing: PreviewRendererError.missingLibrary)))
    }

    private func makeUniforms() -> PreviewUniforms {
        PreviewUniforms(
            exposureEV: 0,
            grainStrength: 0,
            halationStrength: 0,
            halationThreshold: 0,
            seed: 1,
            transferMode: 0,
            flags: 0,
            halationRadius: 0
        )
    }

    private func makeEffectUniforms(seed: UInt32, flags: UInt32) -> PreviewUniforms {
        PreviewUniforms(
            exposureEV: 0,
            grainStrength: 0.20,
            halationStrength: 0.35,
            halationThreshold: 0.20,
            seed: seed,
            transferMode: 0,
            flags: flags,
            halationRadius: 1
        )
    }

    private func makeIdentityAsset(device: MTLDevice, size: Int) throws -> PreviewAsset {
        var colors: [SIMD3<Float>] = []
        colors.reserveCapacity(size * size * size)
        for blue in 0..<size {
            for green in 0..<size {
                for red in 0..<size {
                    colors.append(SIMD3(
                        Float(red) / Float(size - 1),
                        Float(green) / Float(size - 1),
                        Float(blue) / Float(size - 1)
                    ))
                }
            }
        }
        return try makeAsset(device: device, size: size, colors: colors)
    }

    private func makeCornerLUTValues() -> [Float] {
        var values: [Float] = []
        values.reserveCapacity(33 * 33 * 33 * 3)
        for blue in 0..<33 {
            for green in 0..<33 {
                for red in 0..<33 {
                    let color = cpuTrilinear(
                        colors: cornerColors,
                        coordinate: SIMD3(
                            Float(red) / 32,
                            Float(green) / 32,
                            Float(blue) / 32
                        )
                    )
                    values.append(contentsOf: [color.x, color.y, color.z])
                }
            }
        }
        return values
    }

    private func makeAsset(
        device: MTLDevice,
        size: Int,
        colors: [SIMD3<Float>],
        previewSeed: UInt32 = 1,
        grainStrength: Float = 0,
        halationStrength: Float = 0,
        halationThreshold: Float = 0,
        halationRadius: UInt32 = 0
    ) throws -> PreviewAsset {
        XCTAssertEqual(colors.count, size * size * size)
        let descriptor = MTLTextureDescriptor.texture3DDescriptor(
            pixelFormat: .rgba32Float,
            width: size,
            height: size,
            depth: size,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        var rgba: [Float] = []
        rgba.reserveCapacity(colors.count * 4)
        for color in colors {
            rgba.append(contentsOf: [color.x, color.y, color.z, 1])
        }
        rgba.withUnsafeBytes { bytes in
            texture.replaceRegion(
                MTLRegion(
                    origin: MTLOrigin(x: 0, y: 0, z: 0),
                    size: MTLSize(width: size, height: size, depth: size)
                ),
                mipmapLevel: 0,
                withBytes: bytes.baseAddress!,
                bytesPerRow: size * 4 * MemoryLayout<Float>.size,
                bytesPerImage: size * size * 4 * MemoryLayout<Float>.size
            )
        }
        return PreviewAsset(
            recipeID: "test.only",
            previewSeed: previewSeed,
            grainStrength: grainStrength,
            halationStrength: halationStrength,
            halationThreshold: halationThreshold,
            halationRadius: halationRadius,
            lutTexture: texture
        )
    }

    private func makeFrame(
        width: Int,
        height: Int,
        color: (Int, Int) -> SIMD3<Float>
    ) throws -> PreviewFrame {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw PreviewRendererTestError.pixelBuffer
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let chromaBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            throw PreviewRendererTestError.pixelPlane
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        for row in 0..<height {
            for column in 0..<width {
                let ycc = encodedYCbCr(color(column, row))
                yBase.assumingMemoryBound(to: UInt8.self)[row * yStride + column] = ycc.y
            }
        }
        let chromaWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        for row in 0..<chromaHeight {
            for column in 0..<chromaWidth {
                let ycc = encodedYCbCr(color(column * 2, row * 2))
                let address = chromaBase.assumingMemoryBound(to: UInt8.self)
                    .advanced(by: row * chromaStride + column * 2)
                address[0] = ycc.cb
                address[1] = ycc.cr
            }
        }
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_P3_D65,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB,
            .shouldPropagate
        )
        return PreviewFrame(
            pixelBuffer: pixelBuffer,
            format: try PreviewInputFormat.inspect(pixelBuffer)
        )
    }

    private func encodedYCbCr(_ rgb: SIMD3<Float>) -> (y: UInt8, cb: UInt8, cr: UInt8) {
        let rgb = simd_clamp(rgb, SIMD3(repeating: 0), SIMD3(repeating: 1))
        let y = 0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
        let cb = (rgb.z - y) / 1.8556
        let cr = (rgb.x - y) / 1.5748
        return (byte(y), byte(cb + 0.5), byte(cr + 0.5))
    }

    private func byte(_ value: Float) -> UInt8 {
        UInt8(min(max((value * 255).rounded(), 0), 255))
    }

    private func renderAndRead(
        renderer: MetalPreviewRenderer,
        frame: PreviewFrame,
        asset: PreviewAsset,
        uniforms: PreviewUniforms,
        orientation: AVCaptureVideoOrientation = .landscapeRight,
        outputSize: CGSize
    ) throws -> Data {
        let command = try renderer.renderOffscreenForTesting(
            frame: frame,
            asset: asset,
            uniforms: uniforms,
            orientation: orientation,
            outputSize: outputSize
        )
        return try waitAndRead(command)
    }

    private func waitAndRead(_ render: PreviewOffscreenRender) throws -> Data {
        render.commandBuffer.waitUntilCompleted()
        guard render.commandBuffer.status == .completed else {
            throw PreviewRendererTestError.gpu(
                render.commandBuffer.error?.localizedDescription ?? "unknown Metal error"
            )
        }
        var data = Data(count: render.bytesPerRow * render.height)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            render.texture.getBytes(
                bytes.baseAddress!,
                bytesPerRow: render.bytesPerRow,
                from: MTLRegionMake2D(0, 0, render.width, render.height),
                mipmapLevel: 0
            )
        }
        return data
    }

    private func assertRGB(
        _ data: Data,
        x: Int,
        y: Int,
        width: Int,
        expected: SIMD3<Float>,
        accuracy: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let index = (y * width + x) * 4
        let actual = [Int(data[index + 2]), Int(data[index + 1]), Int(data[index])]
        let expectedBytes = (expected * 255).rounded()
        for channel in 0..<3 {
            XCTAssertLessThanOrEqual(
                abs(actual[channel] - Int(expectedBytes[channel])),
                accuracy,
                "channel \(channel): actual \(actual), expected \(expectedBytes)",
                file: file,
                line: line
            )
        }
    }

    private func cpuTrilinear(
        colors: [SIMD3<Float>],
        coordinate: SIMD3<Float>
    ) -> SIMD3<Float> {
        func corner(_ red: Int, _ green: Int, _ blue: Int) -> SIMD3<Float> {
            colors[blue * 4 + green * 2 + red]
        }
        var result = SIMD3<Float>(repeating: 0)
        for blue in 0...1 {
            for green in 0...1 {
                for red in 0...1 {
                    let weight = (red == 0 ? 1 - coordinate.x : coordinate.x)
                        * (green == 0 ? 1 - coordinate.y : coordinate.y)
                        * (blue == 0 ? 1 - coordinate.z : coordinate.z)
                    result += corner(red, green, blue) * weight
                }
            }
        }
        return result
    }
}
