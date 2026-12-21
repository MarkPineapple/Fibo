#!/usr/bin/env python3
import json
import re
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
ROOT = HERE.parents[1]
RECIPE = HERE / "Resources/Recipes/original.daylight_250d.json"

# A test oracle, not a production fallback. The app must read these values from
# RECIPE; keeping the expected full wire here makes any source drift explicit.
EXPECTED_WIRE = {
    "product_defaults": True,
    "film_stock": "kodak_vision3_250d",
    "print_stock": "kodak_2383",
    "film_format_mm": 36.0,
    "input_color_space": "ProPhoto RGB",
    "input_cctf_decoding": False,
    "output_color_space": "ProPhoto RGB",
    "output_cctf_encoding": True,
    "auto_exposure": True,
    "auto_exposure_method": "balanced",
    "exposure_compensation_ev": 0.0,
    "grain_active": True,
    "grain_sublayers_active": True,
    "grain_amount": 1.0,
    "grain_seed": 1,
    "halation_active": True,
    "halation_amount": 1.0,
    "halation_scatter_amount": 1.0,
    "antihalation_removed": False,
    "glare_active": True,
    "glare_amount": 1.0,
    "print_exposure": 1.0,
    "filter_shift_scale": 40.0,
    "preflash_exposure": 0.0,
    "scan_film": False,
    "extended_dynamic_range": False,
}


class SourceContractTests(unittest.TestCase):
    def test_project_identity_permissions_and_engine_link(self):
        text = (HERE / "project.yml").read_text(encoding="utf-8")
        for token in [
            "name: FilmCamera", "org.spektralab.ios.FilmCamera",
            "iOS: \"17.0\"", "TARGETED_DEVICE_FAMILY: \"1\"",
            "INFOPLIST_KEY_CFBundleDisplayName: 胶片相机",
            "INFOPLIST_KEY_NSCameraUsageDescription:",
            "INFOPLIST_KEY_NSPhotoLibraryAddUsageDescription:",
            "libspektralab_engine.a", "EngineResources", "FilmCameraTests",
            "MTL_FAST_MATH: NO", "GENERATE_INFOPLIST_FILE: YES",
        ]:
            self.assertIn(token, text)
        self.assertNotRegex(text, r"(?m)^[ \t]*INFOPLIST_FILE:")
        self.assertEqual(2, text.count("- path: Resources\n"),
                         "app and test targets must both carry the canonical recipe")

    def test_canonical_recipe_is_the_serialized_source_bytes(self):
        self.assertTrue(RECIPE.is_file(), f"missing canonical recipe: {RECIPE}")
        raw = RECIPE.read_bytes()
        recipe = json.loads(raw.decode("utf-8"))
        canonical = (json.dumps(recipe, sort_keys=True, separators=(",", ":"),
                                ensure_ascii=False) + "\n").encode("utf-8")
        self.assertEqual(canonical, raw)
        self.assertEqual("original.daylight_250d", recipe["id"])
        self.assertEqual(2, recipe["schema_version"])
        self.assertEqual(2, recipe["revision"])
        self.assertEqual(33, recipe["preview"]["lut_size"])

    def test_wire_uses_real_fields_and_preserves_every_default(self):
        params = (ROOT / "engine/src/core/params.cpp").read_text(encoding="utf-8")
        known = set(re.findall(r'^\s*\{"([a-z0-9_]+)"', params, re.M))
        self.assertTrue(RECIPE.is_file(), f"missing canonical recipe: {RECIPE}")
        recipe = json.loads(RECIPE.read_text(encoding="utf-8"))
        wire = recipe["wire"]
        self.assertEqual(EXPECTED_WIRE, wire)
        used = set(wire)
        self.assertEqual({"product_defaults"}, used - known)
        self.assertNotIn("lut_mode", known)
        self.assertNotIn("lut_mode", wire)

    def test_swift_has_no_wire_fallback_or_lut_mode_injection(self):
        recipe = (HERE / "Sources/Recipe/RecipeStore.swift").read_text(encoding="utf-8")
        self.assertIn("RecipeError.invalidResource", recipe)
        self.assertIn("JSONDecoder", recipe)
        self.assertIn("RecipeDefinition.self", recipe)
        self.assertIn("func wire(recipeID: String", recipe)
        self.assertNotIn("[String: Any]", recipe)
        self.assertNotIn("JSONSerialization", recipe)
        wire = recipe[recipe.index("func wire(recipeID:"):]
        self.assertNotIn('"lut_mode"', wire)
        self.assertNotRegex(wire, r"(?m)^\s*(?:let|var) \w+: \[String: Any\] = \[")

    def test_full_wire_xctest_uses_typed_safe_comparisons(self):
        paths = [
            HERE / "Tests/RecipeAndSettingsTests.swift",
            ROOT / "docs/superpowers/plans/2026-11-24-ios-film-preview.md",
        ]
        for path in paths:
            text = path.read_text(encoding="utf-8")
            start = text.index("func testCanonicalRecipePreservesEveryFullWireField()")
            end = text.index('XCTAssertNil(actual["lut_mode"])', start)
            example = text[start:end]
            self.assertNotIn("String(describing:", example, path.as_posix())
            self.assertNotRegex(example, r"(?:actual|expected)\[[^\]\n]+\]!",
                                path.as_posix())
            self.assertIn("for (key, expectedValue) in expected", example)
            self.assertIn("try XCTUnwrap(actual[key], key)", example)
            for type_name in ("Bool", "Double", "Int", "String"):
                self.assertIn(f"actualValue as? {type_name}", example)

    def test_open_only_lut_mode_source_contract(self):
        engine = (ROOT / "engine/src/pipeline/engine.cpp").read_text(encoding="utf-8")
        self.assertIn('constexpr const char* kLutModeKey = "lut_mode";', engine)
        open_start = engine.index("spk_session* open_frame")
        open_end = engine.index("spk_session* spk_open(", open_start)
        opened = engine[open_start:open_end]
        self.assertIn("bool lut_mode = false;", opened)
        self.assertIn("take_open_bool(delta, kLutModeKey, lut_mode)", opened)
        self.assertLess(opened.index("take_open_bool(delta, kLutModeKey, lut_mode)"),
                        opened.index("validate_delta(delta"))
        self.assertIn("session->lut_mode = lut_mode;", opened)
        enable = "session->params.debug.lut_mode = session->lut_mode;"
        self.assertIn(enable, opened)
        self.assertLess(opened.index(enable), opened.index("digest(session->params"))

        set_start = engine.index("spk_status spk_set_params")
        set_end = engine.index("spk_status spk_get_params", set_start)
        set_params = engine[set_start:set_end]
        rebuild = "fresh.debug.lut_mode = session->lut_mode;"
        self.assertIn(rebuild, set_params)
        self.assertLess(set_params.index(rebuild), set_params.index("digest(fresh"))
        self.assertNotIn("kLutModeKey", set_params)

        spec = (ROOT / "API-SPEC-callable-render-service.md").read_text(encoding="utf-8")
        self.assertRegex(spec, r"(?m)^## 26\. .*lut_mode")
        self.assertIn("open-only", spec)
        self.assertIn("stock rebuild", spec)

    def test_settings_normalize_non_finite_exposure_before_persistence(self):
        text = (HERE / "Sources/Model/CaptureSettings.swift").read_text(encoding="utf-8")
        self.assertRegex(
            text,
            r"exposureCompensationEV\.isFinite\s*\?\s*exposureCompensationEV\s*:\s*0")
        self.assertIn("min(max(finiteExposureCompensationEV, -2), 2)", text)
        self.assertRegex(
            text,
            re.compile(r"init\(from decoder: Decoder\) throws.*?self\.init\(exposureCompensationEV:", re.S))
        self.assertNotIn("try! JSONEncoder().encode(settings)", text)
        self.assertIn("try? JSONEncoder().encode(settings)", text)

    def test_no_preview_or_raw_shortcuts(self):
        sources = "\n".join(p.read_text(encoding="utf-8") for p in (HERE / "Sources").rglob("*.swift"))
        for forbidden in ["CIRAWFilter", "isProRAWEnabled", "captureVideo"]:
            self.assertNotIn(forbidden, sources)
        self.assertNotIn("SpektraLab", (HERE / "Sources/App/FilmCameraApp.swift").read_text(encoding="utf-8"))

    def test_preview_callback_queue_uses_real_avfoundation_api(self):
        tests = (HERE / "Tests/CameraPreviewCaptureTests.swift").read_text(encoding="utf-8")
        self.assertIn("videoOutput.sampleBufferCallbackQueue?.label", tests)
        self.assertNotIn("sampleBufferDelegateQueue", tests)

    def test_preview_negotiation_fallbacks_preserve_real_photo_capture(self):
        camera = (HERE / "Sources/Camera/CameraController.swift").read_text(encoding="utf-8")
        for token in [
            "struct PreviewCapabilityNegotiation", "static let live",
            "init(previewNegotiation: PreviewCapabilityNegotiation = .live)",
            "previewNegotiation.supportsP3(device)",
            "previewNegotiation.canAddOutput(session, videoOutput)",
            "previewNegotiation.supportsFullRange420(videoOutput)",
            "previewNegotiation.lockDevice(device)",
        ]:
            self.assertIn(token, camera)
        configure = camera[camera.index("private func configurePreview"):]
        configure = configure[:configure.index("func capture(settings:")]
        ordered = [
            "session.automaticallyConfiguresCaptureDeviceForWideColor = false",
            "previewNegotiation.supportsP3(device)",
            "previewNegotiation.canAddOutput(session, videoOutput)",
            "session.addOutput(videoOutput)",
            "previewNegotiation.supportsFullRange420(videoOutput)",
            "previewNegotiation.lockDevice(device)",
            "device.activeColorSpace = .P3_D65",
            "videoOutput.videoSettings =",
            "videoOutput.alwaysDiscardsLateVideoFrames = true",
            "videoOutput.setSampleBufferDelegate(self, queue: previewQueue)",
        ]
        positions = [configure.index(token) for token in ordered]
        self.assertEqual(sorted(positions), positions)

        tests = (HERE / "Tests/CameraPreviewCaptureTests.swift").read_text(encoding="utf-8")
        for token in [
            "testUnsupportedP3FallsBackToReal12MPCapture",
            "testUnavailableFullRangeFallsBackToReal12MPCapture",
            "testCannotAddPreviewOutputFallsBackToReal12MPCapture",
            "testPreviewLockFailureFallsBackToReal12MPCapture",
            "try await controller.capture(", "source.width, 4032", "source.height, 3024",
            "photoOutput.maxPhotoDimensions.width, 4032",
            "photoOutput.maxPhotoDimensions.height, 3024",
        ]:
            self.assertIn(token, tests)
        self.assertNotIn("CapturedSource(", tests)

    def test_preview_restart_test_uses_frame_generations_without_sleep(self):
        tests = (HERE / "Tests/CameraPreviewCaptureTests.swift").read_text(encoding="utf-8")
        for token in [
            "testStopStartDeliversNewFirstFrameAndStopsAgain",
            "expectFirstFrameInNextGeneration", "firstFrameGenerations, [1, 2]",
            "XCTAssertTrue(controller.session.isRunning)",
            "XCTAssertFalse(controller.session.isRunning)",
            "drainPreviewCallbacks", "sampleBufferCallbackQueue",
        ]:
            self.assertIn(token, tests)
        self.assertNotRegex(tests, r"(?i)(?:Thread|Task)\.sleep|sleep\(")

    def test_preview_baker_uses_shipping_full_render_and_verifies_before_write(self):
        path = HERE / "tools/bake_preview_lut.py"
        self.assertTrue(path.is_file(), f"missing preview baker: {path}")
        text = path.read_text(encoding="utf-8")
        self.assertIn("from spk_ctypes import Engine", text)
        self.assertRegex(text, r"engine\.open\(atlas,\s*bake_delta\(recipe\)\)")
        self.assertIn('session.render("full")', text)
        self.assertIn("def verify_pointwise(", text)
        self.assertIn("np.testing.assert_array_equal", text)
        self.assertIn("os.replace", text)
        bake_start = text.index("def bake_and_write(")
        bake_body = text[bake_start:]
        self.assertLess(bake_body.index("verify_pointwise("),
                        bake_body.index("write_assets("))
        for forbidden in [
            "spk_preview_stock_lut", "spk_print_table", "spk_print_lut_table",
            'session.render("live")', 'session.render("preview")',
        ]:
            self.assertNotIn(forbidden, text)

    def test_offline_preview_metallib_build_and_bundle_contract(self):
        script_path = HERE / "tools/build_preview_metallib.sh"
        test_path = HERE / "Tests/PreviewShaderTests.swift"
        self.assertTrue(script_path.is_file(), f"missing build script: {script_path}")
        self.assertTrue(test_path.is_file(), f"missing shader tests: {test_path}")
        script = script_path.read_text(encoding="utf-8")
        for token in [
            "set -euo pipefail", "mkdir -p ios/build/preview-iphoneos",
            "xcrun -sdk iphoneos metal", "-fmetal-math-mode=safe",
            "-fmetal-math-fp32-functions=precise", "-mios-version-min=17.0",
            "-Werror", "xcrun -sdk iphoneos metallib", "metal-readobj",
            '--file-headers ios/build/preview-iphoneos/preview.metallib',
            '[[ "$major" == "17" ]]',
        ]:
            self.assertIn(token, script)

        project = (HERE / "project.yml").read_text(encoding="utf-8")
        self.assertNotIn("PreviewShaders", project)
        resource = "- path: ../build/preview-iphoneos/preview.metallib"
        self.assertEqual(2, project.count(resource),
                         "app and test must both bundle the offline metallib")

        swift = test_path.read_text(encoding="utf-8")
        for token in [
            'Bundle.main.url(forResource: "preview", withExtension: "metallib")',
            "device.makeLibrary(URL: url)",
            'library.makeFunction(name: "previewVertex")',
            'library.makeFunction(name: "previewFragment")',
            "MemoryLayout<PreviewUniforms>.size, 32",
            "MemoryLayout<PreviewUniforms>.stride, 32",
        ]:
            self.assertIn(token, swift)

    def test_preview_shader_reuses_verbatim_cctf_and_orders_color_pipeline(self):
        shader_path = HERE / "PreviewShaders/preview.metal"
        self.assertTrue(shader_path.is_file(), f"missing preview shader: {shader_path}")
        preview = shader_path.read_text(encoding="utf-8")
        engine = (ROOT / "engine/src/shaders/nodes.metal").read_text(encoding="utf-8")

        def metal_function(text, name):
            start = text.index(f"inline float {name}(")
            opening = text.index("{", start)
            depth = 0
            for index in range(opening, len(text)):
                if text[index] == "{":
                    depth += 1
                elif text[index] == "}":
                    depth -= 1
                    if depth == 0:
                        return text[start:index + 1]
            raise AssertionError(f"unterminated Metal function: {name}")

        for name in ("spow", "cctf_decode_mode", "cctf_encode_mode"):
            self.assertEqual(metal_function(engine, name), metal_function(preview, name),
                             f"{name} must be copied verbatim from the engine")

        colour = (ROOT / "engine/src/core/colour.cpp").read_text(encoding="utf-8")
        self.assertIn("enum class Cctf { Srgb, ProPhoto, Adobe, Bt, Identity };", colour)
        self.assertIn('{"Display P3", Cctf::Srgb}', colour)
        self.assertIn('{"ITU-R BT.709", Cctf::Bt}', colour)

        look_at = preview[preview.index("inline float3 lookAt("):]
        look_at = look_at[:look_at.index("fragment float4 previewFragment")]
        ordered = [
            "float3 ycc =", "rgb.r = ycc.x + kFullRange709[2]",
            "float3 linear = float3(", "exp2(uniforms.exposureEV)",
            "float3 encoded = clamp(float3(", "cctf_encode_mode(linear.r, 0u)",
            "float3 coordinate =", "lut.sample(lutSampler, coordinate)",
            "return graded;",
        ]
        positions = [look_at.index(token) for token in ordered]
        self.assertEqual(sorted(positions), positions)
        self.assertEqual(3, look_at.count("cctf_decode_mode(rgb."))
        self.assertEqual(3, look_at.count("cctf_encode_mode(linear."))
        for token in ("1.5748f", "-0.187324f", "-0.468124f", "1.8556f"):
            self.assertIn(token, preview)
        for token in [
            "chroma.x - 0.5f", "chroma.y - 0.5f", "lut.get_width()",
        ]:
            self.assertIn(token, look_at)
        for token in ["filter::linear", "address::clamp_to_edge"]:
            self.assertIn(token, preview)

        production = "\n".join(
            [preview] + [path.read_text(encoding="utf-8")
                         for path in (HERE / "Sources/Preview").rglob("*.swift")])
        for forbidden in ("waitUntilCompleted", "getBytes", "spk_render", "spk_open"):
            self.assertNotIn(forbidden, production)

    def test_preview_uniform_layout_matches_swift_and_effects_start_disabled(self):
        shader_path = HERE / "PreviewShaders/preview.metal"
        types_path = HERE / "Sources/Preview/PreviewTypes.swift"
        test_path = HERE / "Tests/PreviewShaderTests.swift"
        self.assertTrue(shader_path.is_file(), f"missing preview shader: {shader_path}")
        self.assertTrue(types_path.is_file(), f"missing preview types: {types_path}")
        self.assertTrue(test_path.is_file(), f"missing shader tests: {test_path}")
        preview = shader_path.read_text(encoding="utf-8")
        swift = types_path.read_text(encoding="utf-8")
        tests = test_path.read_text(encoding="utf-8")
        metal_match = re.search(r"struct PreviewUniforms\s*\{(.*?)\};", preview, re.S)
        swift_match = re.search(
            r"struct PreviewUniforms[^{]*\{(.*?)\n    static func make\(", swift, re.S)
        self.assertIsNotNone(metal_match)
        self.assertIsNotNone(swift_match)
        metal_fields = re.findall(r"^\s*(float|uint)\s+(\w+);", metal_match.group(1), re.M)
        swift_fields = re.findall(r"^\s*var\s+(\w+):\s+(Float|UInt32)", swift_match.group(1), re.M)
        names = [
            "exposureEV", "grainStrength", "halationStrength", "halationThreshold",
            "seed", "transferMode", "flags", "halationRadius",
        ]
        self.assertEqual([("float", name) for name in names[:4]] +
                         [("uint", name) for name in names[4:]], metal_fields)
        self.assertEqual([(name, "Float") for name in names[:4]] +
                         [(name, "UInt32") for name in names[4:]], swift_fields)
        self.assertIn("struct PreviewUniforms: Equatable", swift)
        self.assertNotIn("struct PreviewUniforms", tests)
        self.assertIn("flags: 0", tests)
        self.assertIn("XCTAssertEqual(uniforms.flags, 0)", tests)
        for index, name in enumerate(names):
            self.assertIn(
                f"MemoryLayout<PreviewUniforms>.offset(of: \\.{name}), {index * 4}",
                tests,
            )

    def test_preview_asset_renderer_view_and_integration_contract(self):
        paths = {
            name: HERE / name for name in [
                "Sources/Preview/PreviewTypes.swift",
                "Sources/Preview/PreviewAsset.swift",
                "Sources/Preview/MetalPreviewRenderer.swift",
                "Sources/Preview/MetalCameraPreview.swift",
                "Tests/PreviewAssetTests.swift",
                "Tests/MetalPreviewRendererTests.swift",
            ]
        }
        for path in paths.values():
            self.assertTrue(path.is_file(), f"missing Task 5 file: {path}")
        types = paths["Sources/Preview/PreviewTypes.swift"].read_text(encoding="utf-8")
        asset = paths["Sources/Preview/PreviewAsset.swift"].read_text(encoding="utf-8")
        store = (HERE / "Sources/Recipe/RecipeStore.swift").read_text(encoding="utf-8")
        renderer = paths["Sources/Preview/MetalPreviewRenderer.swift"].read_text(encoding="utf-8")
        view = paths["Sources/Preview/MetalCameraPreview.swift"].read_text(encoding="utf-8")
        asset_tests = paths["Tests/PreviewAssetTests.swift"].read_text(encoding="utf-8")
        renderer_tests = paths["Tests/MetalPreviewRendererTests.swift"].read_text(encoding="utf-8")

        for token in [
            "final class PreviewAsset: @unchecked Sendable", "expectedLength",
            "texture3DDescriptor", ".rgba32Float", "blit.copy(",
            "sourceBytesPerRow", "sourceBytesPerImage", "withExtendedLifetime",
        ]:
            self.assertIn(token, asset)
        for token in [
            "SHA256.hash(data:", "recipe_sha256", "lut_sha256", "axis_order", "bake_overrides",
        ]:
            self.assertIn(token, store)
        self.assertNotIn("identity", asset.lower())
        for token in [
            "CVMetalTextureCacheCreate", "CVMetalTextureCacheCreateTextureFromImage",
            ".r8Unorm", ".rg8Unorm", "final class LatestFrame", "CVMetalTexture",
            "let pixelBuffer: CVPixelBuffer", "NSLock", "currentDrawable",
            "addCompletedHandler", "withExtendedLifetime(retainedFrame)",
            "withExtendedLifetime(retainedAsset)", "commands.present(drawable)",
            "commands.commit()", "#if DEBUG", "renderOffscreenForTesting",
        ]:
            self.assertIn(token, renderer)
        self.assertNotIn("waitUntilCompleted", renderer)
        self.assertNotIn("getBytes", renderer)
        draw_start = renderer.index("func draw(in view: MTKView)")
        draw_end = renderer.index("\n    }", draw_start)
        self.assertNotIn("renderOffscreenForTesting", renderer[draw_start:draw_end])
        for token in [
            "struct PreviewUniforms: Equatable", "enum PreviewGeometry",
            "sourceSize: CGSize", "outputSize: CGSize", ".portraitUpsideDown",
            ".landscapeLeft", ".landscapeRight",
        ]:
            self.assertIn(token, types)
        for token in [
            "view.colorPixelFormat = .bgra8Unorm", "CGColorSpace.displayP3",
            "view.framebufferOnly = true", "view.isPaused = true",
            "view.enableSetNeedsDisplay = true", "view.isOpaque = true",
            "orientationSource.attach(to: view)",
        ]:
            self.assertIn(token, view)

        for folder in ["Sources/Engine", "Sources/Output"]:
            text = "\n".join(path.read_text(encoding="utf-8")
                             for path in (HERE / folder).rglob("*.swift"))
            self.assertNotIn("CVMetalTextureCache", text)
        production = "\n".join(path.read_text(encoding="utf-8")
                               for path in (HERE / "Sources").rglob("*.swift"))
        self.assertNotIn("makeIdentityAsset", production)
        self.assertNotIn("cornerColors", production)

        native = (HERE / "Sources/Camera/NativeCameraPreview.swift").read_text(encoding="utf-8")
        self.assertIn("private weak var previewView: UIView?", native)
        self.assertIn("func attach(to previewView: UIView)", native)
        engine = (HERE / "Sources/Engine/EngineClient.swift").read_text(encoding="utf-8")
        self.assertIn("var metalDevice: MTLDevice { device }", engine)
        self.assertIn("try self.renderOnQueue(source, operation: operation)", engine)

        for token in [
            "testEveryManifestFieldAxisColorSpaceAndBakeOverrideIsStrict",
            "testMissingFormalResourcesThrowInsteadOfIdentityFallback",
            "testRecipeRawBytesAndManifestRecipeSHAAreBothRejectedWhenChanged",
        ]:
            self.assertIn(token, asset_tests)
        for token in [
            "testEightLUTCornersPreserveRAxisFastestLayout",
            "testIntermediateLUTPointMatchesCPUTrilinearWithinTwoBytes",
            "testReal33CubeRGBA32FloatUsesLinearSampling",
            "testSameFrameAndUniformsRenderIdenticallyTwice",
            "testFourColourSourceOrientationsHaveNoFlipOrDoubleRotation",
            "testOldCommandRetainsFrameAndAssetAcrossActivationAndModelRelease",
            "waitUntilCompleted", "getBytes", "orientationSource.attach(to: genericView)",
        ]:
            self.assertIn(token, renderer_tests)

    def test_task5_review_flush_activation_rejection_and_gpu_gate(self):
        renderer_path = HERE / "Sources/Preview/MetalPreviewRenderer.swift"
        tests_path = HERE / "Tests/MetalPreviewRendererTests.swift"
        asset_tests_path = HERE / "Tests/PreviewAssetTests.swift"
        renderer = renderer_path.read_text(encoding="utf-8")
        tests = tests_path.read_text(encoding="utf-8")
        asset_tests = asset_tests_path.read_text(encoding="utf-8")
        for token in [
            "private let previewQueue", "previewQueue.sync", "previewQueue.async",
            "CVMetalTextureCacheFlush(textureCache, 0)", "func flushTextureCache()",
            "private var rejectionStorage", "var rejectionHandler:",
            "private var generation: UInt64", "private struct GPURejection",
            "private var inputRejection: InputRejection?", "private var gpuRejection: GPURejection?",
            "private var nextCommandID: UInt64", "private var lastSuccessfulCommandID: UInt64",
            "commands.status == .error", "commands.error != nil", "commands.status == .completed",
            "handleCommandFailure", "handleCommandSuccess", "self.asset === asset",
            "commandID > lastSuccessfulCommandID", "commandID > rejection.commandID",
            "lastRejection == reason", "private struct RejectionDelivery",
            "private var rejectionToken: UInt64", "rejectionToken == delivery.token",
        ]:
            self.assertIn(token, renderer)
        self.assertNotIn("commandGeneration == generation", renderer)
        consume = renderer[renderer.index("func consume(_ frame:"):]
        consume = consume[:consume.index("private func acceptValidFrame")]
        self.assertIn("acceptValidFrame", consume)
        accept_valid = renderer[renderer.index("private func acceptValidFrame"):]
        accept_valid = accept_valid[:accept_valid.index("func rejectPreviewFrame")]
        self.assertIn("inputRejection = nil", accept_valid)
        self.assertNotIn("gpuRejection = nil", accept_valid)
        self.assertNotIn("lastRejection = nil", accept_valid)
        activate_for_delivery = renderer[renderer.index("func activate(_ asset:"):]
        activate_for_delivery = activate_for_delivery[:activate_for_delivery.index("func update(uniforms:")]
        self.assertIn("rejectionToken += 1", activate_for_delivery)
        self.assertIn("gpuRejection = nil", activate_for_delivery)
        self.assertNotIn("inputRejection = nil", activate_for_delivery)
        notify = renderer[renderer.index("private func notifyRejection"):]
        notify = notify[:notify.index("func mtkView")]
        self.assertLess(notify.index("rejectionToken == delivery.token"), notify.index("lock.unlock()"))
        self.assertLess(notify.index("lock.unlock()"), notify.index("delivery.handler("))
        activate = renderer[renderer.index("func activate(_ asset:"):]
        activate = activate[:activate.index("func update(uniforms:")]
        self.assertNotIn("defaultUniforms", activate)
        snapshot = renderer[renderer.index("private func snapshot()"):]
        snapshot = snapshot[:snapshot.index("private static func defaultUniforms")]
        self.assertIn("gpuRejection == nil", snapshot)
        self.assertIn("commandID: nextCommandID", snapshot)
        for field in [
            "grainStrength", "halationStrength", "halationThreshold", "seed", "halationRadius",
        ]:
            self.assertIn(f"uniforms.{field} = asset.", snapshot)
        self.assertIn("final class PreviewAssetFixture", asset_tests)
        self.assertNotIn("private final class PreviewAssetFixture", asset_tests)
        self.assertNotIn("private class PreviewAssetFixture", asset_tests)
        self.assertIn("init(lutValues: [Float]? = nil)", asset_tests)
        for token in [
            "testActivatingNewAssetReplacesAllAssetUniformsAndPreservesUserControls",
            "testStaleCommandFailureCannotClearNewFrameOrAsset",
            "testRejectionIsDeduplicatedAndHandlerCanReenterRenderer",
            "testQueuedRejectionIsInvalidatedByActivationBeforeMainDelivery",
            "testQueuedGPURejectionSurvivesNewFrameBeforeMainDelivery",
            "testSameGPURejectionAcrossNewFramesIsDeliveredExactlyOnce",
            "testQueuedRejectionIsSupersededByNewRejectionBeforeMainDelivery",
            "testGPURejectionNeedsSuccessFromStrictlyNewerCommand",
            "testOlderCommandFailureCannotOverrideNewerSuccess",
            "testGPURecoveryIsMainActorDeduplicatedAndStaleRecoveryIsCancelled",
            "simulateCommandSuccessForTesting", "currentGPURejectionForTesting",
            "makeCornerLUTValues", "makeSharedEvent", "encodeWaitForEvent",
            "XCTAssertNotEqual(oldCommand.commandBuffer.status, .completed)",
            "flushTextureCacheForTesting", "event.signaledValue = 1",
        ]:
            self.assertIn(token, tests)
        for name in [
            "testEightLUTCornersPreserveRAxisFastestLayout",
            "testIntermediateLUTPointMatchesCPUTrilinearWithinTwoBytes",
        ]:
            start = tests.index(f"func {name}()")
            body = tests[start:tests.index("\n    func ", start + 1)]
            self.assertIn("PreviewAssetFixture(lutValues: makeCornerLUTValues())", body)
            self.assertIn("fixture.load(device: device)", body)
            self.assertNotIn("makeAsset(", body)

    def test_task6_deterministic_effects_preview_quality_and_full_isolation(self):
        quality_path = HERE / "Sources/Preview/PreviewQualityPolicy.swift"
        quality_tests_path = HERE / "Tests/PreviewQualityPolicyTests.swift"
        for path in [quality_path, quality_tests_path]:
            self.assertTrue(path.is_file(), f"missing Task 6 file: {path}")
        quality = quality_path.read_text(encoding="utf-8")
        quality_tests = quality_tests_path.read_text(encoding="utf-8")
        for token in [
            "struct PreviewQuality: Equatable, Sendable", "let effectsAllowed: Bool",
            "let drawableScale: Double", "thermalState == .critical || memoryWarning",
            "effectsAllowed: false, drawableScale: 0.60", "thermalState == .serious",
            "effectsAllowed: false, drawableScale: 1.0", "effectsAllowed: true, drawableScale: 1.0",
        ]:
            self.assertIn(token, quality)
        for token in [
            "testNominalAndFairAllowEffectsAtFullDrawableScale",
            "testSeriousDisablesEffectsWithoutReducingDrawableScale",
            "testCriticalAndMemoryWarningReducePreviewAndRecoveryRestoresCurrentThermalScale",
            "testUniformFlagsFollowUserSwitchesAndQualityCanOnlyClearThem",
        ]:
            self.assertIn(token, quality_tests)

        types = (HERE / "Sources/Preview/PreviewTypes.swift").read_text(encoding="utf-8")
        make = types[types.index("static func make("):]
        make = make[:make.index("struct PreviewVertex")]
        for token in [
            "settings: CaptureSettings", "quality: PreviewQuality", "seed: UInt32",
            "if settings.grainEnabled", "flags |= 1", "if settings.halationEnabled",
            "flags |= 2", "if !quality.effectsAllowed", "flags &= ~UInt32(0b11)",
        ]:
            self.assertIn(token, make)

        shader = (HERE / "PreviewShaders/preview.metal").read_text(encoding="utf-8")
        fragment = shader[shader.index("fragment float4 previewFragment"):]
        for token in [
            "value ^= uniforms.seed", "0x9e3779b9u", "0x85ebca6bu",
            "0x7feb352du", "0x846ca68bu", "graded += noise * uniforms.grainStrength",
            "float radius = float(uniforms.halationRadius)", "lookAt(sourceUV + dx,",
            "lookAt(sourceUV - dx,", "lookAt(sourceUV + dy,", "lookAt(sourceUV - dy,",
            "neighbours - uniforms.halationThreshold", "bright * uniforms.halationStrength",
            "return float4(clamp(graded, 0.0f, 1.0f), 1.0f)",
        ]:
            self.assertIn(token, fragment)
        self.assertEqual(fragment.count("lookAt(sourceUV,"), 1)
        for forbidden in ["frameCounter", "frame_counter", "timestamp", "currentTime"]:
            self.assertNotIn(forbidden, shader)

        renderer = (HERE / "Sources/Preview/MetalPreviewRenderer.swift").read_text(encoding="utf-8")
        for token in [
            "func update(quality: PreviewQuality)", "private var drawableScale: Double",
            "view.bounds", "view.contentScaleFactor", "withExtendedLifetime(retainedFrame)",
            "withExtendedLifetime(retainedAsset)",
        ]:
            self.assertIn(token, renderer)
        flush = renderer[renderer.index("func flushTextureCache()"):]
        flush = flush[:flush.index("init(device:")]
        self.assertIn("previewQueue.async", flush)
        self.assertNotIn("latest = nil", flush)

        renderer_tests = (HERE / "Tests/MetalPreviewRendererTests.swift").read_text(encoding="utf-8")
        for token in [
            "testFixedSeedEffectsRenderIdenticallyTwice", "testSeedChangesGrainButNotBaseLUTOrHalation",
            "testQualityUpdatesOnlyMetalDrawableScale", "flushTextureCacheForTesting",
            "encodeWaitForEvent",
        ]:
            self.assertIn(token, renderer_tests)
        recipe_tests = (HERE / "Tests/RecipeAndSettingsTests.swift").read_text(encoding="utf-8")
        self.assertIn("testQualityChangesOnlyPreviewUniformsAndFullWireIsUnaffected", recipe_tests)
        self.assertIn("XCTAssertEqual(before, after)", recipe_tests)

        recipe = (HERE / "Sources/Recipe/RecipeStore.swift").read_text(encoding="utf-8")
        engine = (HERE / "Sources/Engine/EngineClient.swift").read_text(encoding="utf-8")
        camera = (HERE / "Sources/UI/CameraViewModel.swift").read_text(encoding="utf-8")
        self.assertIn("wire.grainSeed = grainSeed", recipe)
        self.assertIn('spk_render(session, "full"', engine)
        wire_body = recipe[recipe.index("func wire(recipeID:"):]
        self.assertNotIn("previewSeed", wire_body + engine + camera)
        self.assertNotIn("drawableScale", recipe + engine + camera)

    def test_task6_review_quality_change_keeps_shutter_capture_seed_contract(self):
        tests = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        name = "testPreviewQualityChangeKeepsShutterSeedsRandomPositiveAndCaptureIsolated"
        self.assertIn(f"func {name}()", tests)
        start = tests.index(f"func {name}()")
        body = tests[start:tests.index("\n    func ", start + 1)]
        for token in [
            "CameraDrivingSpy()", "PreviewQualityPolicy.resolve(", "PreviewUniforms.make(",
            "let recipeStore = try RecipeStore(bundle: .main)",
            'recipeID: "original.daylight_250d", settings: settingsBefore, grainSeed: firstSeed',
            "XCTAssertEqual(wireBeforeQuality, wireAfterQuality)",
            "XCTAssertEqual(camera.capturedSettings, [settingsBefore, settingsBefore])",
            "XCTAssertEqual(settings.settings, settingsBefore)",
            "XCTAssertGreaterThan(seed, 0)", "XCTAssertLessThanOrEqual(seed, Int(Int32.max))",
            "XCTAssertEqual(Set(ids).count, 2)", "XCTAssertEqual(processor.preparedIDs, ids)",
            "XCTAssertEqual(processor.seeds, seeds)",
        ]:
            self.assertIn(token, body)
        self.assertEqual(body.count("try await model.shutter(orientation: .portrait)"), 2)
        self.assertEqual(body.count("await coordinator.drainForTesting()"), 2)
        self.assertNotIn("XCTAssertNotEqual(seeds[0]", body)

    def test_task7_race_safe_preview_lifecycle_and_screen_integration(self):
        model_path = HERE / "Sources/Preview/CameraPreviewModel.swift"
        tests_path = HERE / "Tests/CameraPreviewModelTests.swift"
        for path in [model_path, tests_path]:
            self.assertTrue(path.is_file(), f"missing Task 7 file: {path}")
        if not model_path.is_file() or not tests_path.is_file():
            return
        model = model_path.read_text(encoding="utf-8")
        for token in [
            "protocol PreviewAssetPreparing", "@MainActor", "@Observable",
            "private(set) var activeAsset: PreviewAsset?", "private(set) var requestedRecipeID",
            "private(set) var quality: PreviewQuality", "generation &+= 1",
            "self.generation == expected", "self.requestedRecipeID == recipeID",
            "case prepareFailed(recipeID: String, showingRecipeID: String, reason: String)",
            "rendererUnavailableReason != nil || activeAsset == nil || inputRejection != nil",
            "isForeground && !showsNativePreview", "func rejectInput(reason: String)",
            "func recoverInput()", "reloadHandler: (@Sendable () -> Void)?",
            "func reloadPreview()", "reloadHandler?()", "var canReloadPreview: Bool",
            "rendererUnavailableReason: String?", "func background()", "func foreground()",
            "deinit", "notificationCenter.removeObserver",
            "ProcessInfo.processInfo.thermalStateDidChangeNotification",
            "UIApplication.didReceiveMemoryWarningNotification",
        ]:
            self.assertIn(token, model)
        tests = tests_path.read_text(encoding="utf-8")
        for token in [
            "testNewestRecipeWinsWhenOlderLoadFinishesLast",
            "testPreparingAndFailureKeepActiveAssetWithoutNativeFallback",
            "testFirstLoadFailureUsesNativeFallbackWithActualReason",
            "testInvalidInputUsesNativeUntilValidFrameArrives",
            "testBackgroundForegroundReloadRejectsStaleGeneration",
            "testSettingsAndQualityNotificationsDoNotReloadOrChangeCaptureWire",
            "testModelDeinitStopsNotificationCallbacks",
            "testRendererInitializationFailureUsesActualReasonAndNativePreview",
            "testPendingGPURejectionSurvivesInactiveActiveAndReloadRequiresNewerRealGPUCommand",
            "renderer?.prepareForReload()", "late old-asset failure", ".synchronize(view)",
        ]:
            self.assertIn(token, tests)
        self.assertNotIn("Task.sleep", tests)
        lifecycle = tests.index(
            "func testPendingGPURejectionSurvivesInactiveActiveAndReloadRequiresNewerRealGPUCommand()")
        lifecycle_body = tests[lifecycle:tests.index("\n    private func synchronizePreview", lifecycle)]
        for token in [
            "model.inactive()", "renderer.setRenderingEnabled(false)",
            "XCTAssertNil(model.foreground())", "renderer.setRenderingEnabled(true)",
            "XCTAssertTrue(model.showsNativePreview)", "XCTAssertTrue(model.canReloadPreview)",
            "XCTAssertEqual(renderer.currentGPURejectionForTesting()?.commandID, failedCommandID)",
            "let success = try renderer.renderOffscreenForTesting(",
            "XCTAssertGreaterThan(success.commandID, failedCommandID)",
            "success.commandBuffer.waitUntilCompleted()",
            "XCTAssertEqual(success.commandBuffer.status, .completed)",
            "failure after real recovery",
        ]:
            self.assertIn(token, lifecycle_body)
        self.assertGreaterEqual(lifecycle_body.count("synchronizePreview(renderer:"), 2)
        self.assertNotIn("renderer.rejectionHandler?(", lifecycle_body)
        self.assertNotIn("simulateCommandSuccessForTesting", lifecycle_body)
        completed = lifecycle_body.index("success.commandBuffer.waitUntilCompleted()")
        self.assertLess(completed, lifecycle_body.index(
            'XCTAssertEqual(model.status, .ready(recipeID: "test.A"))', completed))

        app = (HERE / "Sources/App/FilmCameraApp.swift").read_text(encoding="utf-8")
        for token in [
            "struct CameraPreviewAssembly", "func assembleCameraPreview(",
            "rendererFactory:", "rendererUnavailableReason: unavailableReason",
            "camera.previewSink = renderer", "renderer.rejectionHandler", "renderer.validFrameHandler",
            "MainActor.assumeIsolated", "previewModel.select(settings.selectedRecipeID)",
            "previewModel.background()", "previewModel.foreground()",
            "renderer?.setRenderingEnabled(false)", "renderer?.flushTextureCache()",
            "renderer?.prepareForReload()",
            "if let model, let camera, let previewModel {", "self.renderer = preview.renderer",
        ]:
            self.assertIn(token, app)
        assembly = app[app.index("private func assembleCamera()"):]
        self.assertIn("let engine: EngineClient", assembly)
        for token in [
            "let preview = assembleCameraPreview(",
            "device: engine.metalDevice",
            "recipeStore: recipeStore",
            "selectedRecipeID: settings.selectedRecipeID",
        ]:
            self.assertIn(token, assembly)
        self.assertNotIn("try MetalPreviewRenderer", assembly)
        screen = (HERE / "Sources/UI/CameraScreen.swift").read_text(encoding="utf-8")
        for token in [
            "let renderer: MetalPreviewRenderer?",
            "if let renderer, let asset = previewModel.activeAsset, !previewModel.showsNativePreview",
            "MetalCameraPreview(", "NativeCameraPreview(session: session, orientationSource: previewOrientation)",
            "PreviewUniforms.make(", "seed: asset.previewSeed", "Text(previewModel.previewMessage)",
            "if previewModel.canReloadPreview", "previewModel.reloadPreview()",
            "model.shutter(orientation: currentOrientation())",
        ]:
            self.assertIn(token, screen)
        self.assertNotIn("原生取景，不代表胶片成片", screen)
        self.assertNotIn("Picker(", screen)

        renderer = (HERE / "Sources/Preview/MetalPreviewRenderer.swift").read_text(encoding="utf-8")
        for token in [
            "func setRenderingEnabled(_ enabled: Bool)", "var validFrameHandler:",
            "private func notifyValidFrame()", "DispatchQueue.main.async", "guard renderingEnabled",
        ]:
            self.assertIn(token, renderer)
        offscreen = renderer[renderer.index("final class PreviewOffscreenRender"):]
        offscreen = offscreen[:offscreen.index("extension MetalPreviewRenderer")]
        self.assertIn("let commandID: UInt64", offscreen)
        self.assertIn("commandID: state.commandID", renderer)
        camera = (HERE / "Sources/UI/CameraViewModel.swift").read_text(encoding="utf-8")
        recipe = (HERE / "Sources/Recipe/RecipeStore.swift").read_text(encoding="utf-8")
        engine = (HERE / "Sources/Engine/EngineClient.swift").read_text(encoding="utf-8")
        self.assertIn("Int.random(in: 1...Int(Int32.max))", camera)
        wire_body = recipe[recipe.index("func wire(recipeID:"):]
        self.assertNotIn("previewSeed", camera + wire_body + engine)
        self.assertIn('spk_render(session, "full"', engine)
        camera_tests = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        capture_test = camera_tests[camera_tests.index(
            "func testPreviewRendererInitializationFailureKeepsCaptureAssemblyAndProcessingAvailable()"):]
        for token in [
            "assembleCameraPreview(", "throw PreviewRendererError.missingLibrary",
            "XCTAssertNil(preview.renderer)", "XCTAssertTrue(model.ready)",
            "try await model.shutter(orientation: .portrait)",
            "XCTAssertEqual(dimensions.width, 4032)", "XCTAssertEqual(dimensions.height, 3024)",
            "XCTAssertEqual(processor.savedAssetIDs.count, 1)", "not a hardware capability check",
            "Real 12 MP device capture remains a separate acceptance test",
        ]:
            self.assertIn(token, capture_test)

    def test_task7_review2_final_delivery_validation_and_inactive_gate(self):
        model = (HERE / "Sources/Preview/CameraPreviewModel.swift").read_text(encoding="utf-8")
        for token in [
            "private var sceneDrawingAllowed = true", "sceneDrawingAllowed && isForeground && !showsNativePreview",
            "func inactive()", "sceneDrawingAllowed = false", "sceneDrawingAllowed = true",
        ]:
            self.assertIn(token, model)
        renderer = (HERE / "Sources/Preview/MetalPreviewRenderer.swift").read_text(encoding="utf-8")
        for token in [
            "var rejectionHandler: (@Sendable (UInt64, String) -> Void)?",
            "var validFrameHandler: (@Sendable (UInt64) -> Void)?",
            "func commitRejectionDelivery(", "func commitValidFrameDelivery(",
            "model.rejectInput(reason: reason)", "model.recoverInput()",
            "delivery.handler(delivery.token, delivery.reason)", "handler(token)",
        ]:
            self.assertIn(token, renderer)
        app = (HERE / "Sources/App/FilmCameraApp.swift").read_text(encoding="utf-8")
        for token in [
            "func connectPreviewInputCallbacks", "MainActor.assumeIsolated",
            "renderer.commitRejectionDelivery(token: token, reason: reason, model: previewModel)",
            "renderer.commitValidFrameDelivery(token: token, model: previewModel)",
            "previewModel.inactive()", "func synchronizeRendering()", "guard latestPhase == .active",
        ]:
            self.assertIn(token, app)
        callback = app[app.index("func connectPreviewInputCallbacks"):]
        callback = callback[:callback.index("struct CameraPreviewAssembly")]
        for forbidden in [
            "Task { @MainActor in", "isRejectionDeliveryCurrent", "isValidFrameDeliveryCurrent",
            "previewModel.rejectInput", "previewModel.recoverInput", "renderer.setRenderingEnabled",
        ]:
            self.assertNotIn(forbidden, callback)
        model_tests = (HERE / "Tests/CameraPreviewModelTests.swift").read_text(encoding="utf-8")
        for token in [
            "testStaleRejectionDeliveryAfterActivateDoesNotChangeModel",
            "testStaleRejectionDeliveryAfterRecoveryDoesNotChangeModel",
            "testStaleRecoveryDeliveryAfterNewRejectionDoesNotRecoverModel",
            "testInactiveSwiftUIUpdateCannotEnableRenderer",
            "testInactiveValidRecoveryCannotEnableRenderer",
        ]:
            self.assertIn(token, model_tests)
        camera_tests = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        self.assertIn("testDelayedStartFinishingInInactiveCannotEnablePreview", camera_tests)

    def test_task7_review3_atomic_delivery_commit_and_controlled_interleavings(self):
        renderer = (HERE / "Sources/Preview/MetalPreviewRenderer.swift").read_text(encoding="utf-8")
        self.assertNotIn("func isRejectionDeliveryCurrent", renderer)
        self.assertNotIn("func isValidFrameDeliveryCurrent", renderer)
        self.assertIn("private struct RenderingUpdate", renderer)
        signature = "private func applyRenderingEnabledLocked(_ enabled: Bool) -> RenderingUpdate"
        self.assertIn(signature, renderer)
        apply = renderer[renderer.index(signature):]
        apply = apply[:apply.index("// Explicit housekeeping only")]
        for token in [
            "guard renderingEnabled != enabled else", "renderingEnabled = enabled",
            "latest = nil", "rejectionToken += 1", "if let currentRejection = lastRejection",
            "makeRejectionDeliveryLocked(reason: currentRejection)", "shouldNotifyRecovery: true",
        ]:
            self.assertIn(token, apply)
        self.assertLess(apply.index("rejectionToken += 1"), apply.index("if let currentRejection = lastRejection"))
        for name, validation, mutation in [
            ("commitRejectionDelivery", "lastRejection == reason", "model.rejectInput(reason: reason)"),
            ("commitValidFrameDelivery", "lastRejection == nil", "model.recoverInput()"),
        ]:
            start = renderer.index(f"func {name}(")
            end = renderer.index("\n    func ", start + 1)
            body = renderer[start:end]
            final_unlock = body.rindex("lock.unlock()")
            self.assertLess(body.index("rejectionToken == token"), body.index(validation))
            self.assertLess(body.index(validation), body.index("pauseDeliveryCommitForTesting()"))
            self.assertLess(body.index("pauseDeliveryCommitForTesting()"), body.index(mutation))
            self.assertLess(body.index(mutation), body.index("applyRenderingEnabledLocked(model.metalRendererEnabled)"))
            self.assertLess(body.index("applyRenderingEnabledLocked(model.metalRendererEnabled)"), final_unlock)
            self.assertLess(final_unlock, body.index("notifyRenderingUpdate(update)"))
            self.assertNotIn("setRenderingEnabled(", body)
            self.assertNotIn("notifyRejection(", body)
            self.assertNotIn("notifyValidFrame(", body)
        set_enabled = renderer[renderer.index("func setRenderingEnabled(_ enabled: Bool)"):]
        set_enabled = set_enabled[:set_enabled.index(signature)]
        self.assertLess(set_enabled.index("applyRenderingEnabledLocked(enabled)"), set_enabled.index("lock.unlock()"))
        self.assertLess(set_enabled.index("lock.unlock()"), set_enabled.index("notifyRenderingUpdate(update)"))
        notify = renderer[renderer.index("private func notifyRenderingUpdate"):]
        notify = notify[:notify.index("// Explicit housekeeping only")]
        for token in [
            "if let rejection = update.rejection", "notifyRejection(rejection)",
            "else if update.shouldNotifyRecovery", "notifyValidFrame()",
            "if update.shouldDraw", "requestDraw()",
        ]:
            self.assertIn(token, notify)
        tests = (HERE / "Tests/CameraPreviewModelTests.swift").read_text(encoding="utf-8")
        for token in [
            "installDeliveryCommitGateForTesting", "installCameraEventSignalForTesting",
            "testValidFrameDuringRejectionCommitRecoversAndReenablesRenderer",
            "testRejectionDuringRecoveryCommitEndsRejectedAndDisabled",
        ]:
            self.assertIn(token, tests)
        self.assertNotIn("Task.sleep", tests)


    def test_task2_strict_recipe_validation_and_real_benchmark_contract(self):
        path = HERE / "tools/validate_recipes.py"
        self.assertTrue(path.is_file(), f"missing strict recipe validator: {path}")
        text = path.read_text(encoding="utf-8")
        for token in [
            "def check(", "def benchmark(", "def validate_profile(",
            "def validate_minilab(", "PROFILE_NULL_WHITELIST", "fnv1a64",
            "materials.check_lock", "bake.check_assets", "bake.render_full",
            "from spk_ctypes import Engine", 'report.json', "allow_nan=False",
            "431244", "3295528",
        ]:
            self.assertIn(token, text)
        check_body = text[text.index("def check("):text.index("def benchmark_recipe(")]
        self.assertNotIn("spk_ctypes", check_body)
        for forbidden in ['session.render("live")', 'session.render("preview")',
                          "makeIdentity", "identity_lut"]:
            self.assertNotIn(forbidden, text)
        baker = (HERE / "tools/bake_preview_lut.py").read_text(encoding="utf-8")
        self.assertIn("def render_full(", baker)
        self.assertIn('session.render("full")', baker)
        self.assertIn('session.reply["params"]', baker)

    def test_preview_asset_revision_corruption_differs_from_current_recipe(self):
        recipe = json.loads(RECIPE.read_text(encoding="utf-8"))
        tests = (HERE / "Tests/PreviewAssetTests.swift").read_text(encoding="utf-8")
        corruption = re.search(r'\("recipe_revision",\s*(\d+)\)', tests)
        self.assertIsNotNone(corruption)
        self.assertNotEqual(recipe["revision"], int(corruption.group(1)))


    def test_task3_typed_recipe_store_dispatches_source_recipe_full_render(self):
        store_path = HERE / "Sources/Recipe/RecipeStore.swift"
        self.assertTrue(store_path.is_file(), f"missing typed recipe store: {store_path}")
        store = store_path.read_text(encoding="utf-8")
        for token in [
            "struct RecipeDefinition", "struct RecipeWire", "struct RecipeStore: Sendable",
            "let defaultRecipeID: String", "let orderedRecipes: [RecipeDefinition]",
            "init(bundle: Bundle = .main) throws", "func recipe(id: String) throws -> RecipeDefinition",
            "func validatedPreview(recipeID: String) throws -> ValidatedPreviewAsset",
            "func wire(recipeID: String, settings: CaptureSettings, grainSeed: Int) throws -> String",
            "struct ValidatedPreviewAsset: Sendable, Equatable", "Resources/Recipes",
            "catalog", "materials.lock", "EngineResources", "SHA256.hash(data:", "431244",
            "original.daylight_250d", "original.portrait_400", "original.tungsten_500t",
            "日光 250D", "人像 400", "灯光 500T", "JSONDecoder", "JSONEncoder",
        ]:
            self.assertIn(token, store)
        self.assertNotIn("[String: Any]", store)
        self.assertNotIn("JSONSerialization", store)
        wire_model = store[store.index("struct RecipeWire"):store.index("struct RecipeDefinition")]
        wire_keys = set(re.findall(r'case \w+ = "([a-z0-9_]+)"', wire_model))
        self.assertEqual(set(EXPECTED_WIRE), wire_keys)
        self.assertEqual(26, len(wire_keys))
        wire_body = store[store.index("func wire("):store.index("private static func read(")]
        self.assertNotIn('"lut_mode"', wire_body)
        self.assertEqual({
            "exposureCompensationEV", "grainActive", "grainSublayersActive",
            "grainSeed", "halationActive", "glareActive",
        }, set(re.findall(r"wire\.(\w+) =", wire_body)))
        material_block = store[
            store.index("private static let expectedMaterialPaths"):
            store.index("let defaultRecipeID: String", store.index("private static let expectedMaterialPaths"))
        ]
        material_paths = set(re.findall(r'^[ \t]*"([a-z0-9_./]+)",?$', material_block, re.M))
        lock = json.loads((HERE / "Resources/Recipes/materials.lock.json").read_text(encoding="utf-8"))
        self.assertEqual(set(lock["files"]), material_paths)
        self.assertEqual(12, len(material_paths))
        self.assertFalse((HERE / "Sources/Recipe/Daylight250D.swift").exists())

        asset = (HERE / "Sources/Preview/PreviewAsset.swift").read_text(encoding="utf-8")
        for token in [
            "static func load(", "validated: ValidatedPreviewAsset", "device: MTLDevice",
            "texture3DDescriptor", ".rgba32Float", "storageModeShared", "blit.copy(",
            "addCompletedHandler", "commands.status == .completed",
        ]:
            self.assertIn(token, asset)
        self.assertNotIn("JSONSerialization", asset)

        preview = (HERE / "Sources/Preview/CameraPreviewModel.swift").read_text(encoding="utf-8")
        for token in [
            "struct BundlePreviewAssetPreparer", "let store: RecipeStore",
            "store.validatedPreview(recipeID: recipeID)",
            "PreviewAsset.load(validated: validated, device: device)",
            "generation &+= 1", "self.generation == expected", "activeAsset?.recipeID",
        ]:
            self.assertIn(token, preview)

        engine = (HERE / "Sources/Engine/EngineClient.swift").read_text(encoding="utf-8")
        self.assertIn("private let recipeStore: RecipeStore", engine)
        self.assertIn(
            "recipeStore.wire(recipeID: source.recipeID, settings: source.settings, grainSeed: source.grainSeed)",
            engine,
        )
        self.assertIn("spk_open_device(engine, &image, wire, &openReply)", engine)
        self.assertIn('spk_render(session, "full", &result)', engine)
        engine_tests = (HERE / "Tests/EngineClientTests.swift").read_text(encoding="utf-8")
        for token in [
            'FixtureSources.make(url: fixture, recipeID: "original.portrait_400")',
            'wire["film_stock"] as? String, "kodak_portra_400"',
            'wire["print_stock"] as? String, "kodak_portra_endura"',
            'XCTAssertEqual(wire.count, 26)', 'XCTAssertNil(wire["lut_mode"])',
        ]:
            self.assertIn(token, engine_tests)

        app = (HERE / "Sources/App/FilmCameraApp.swift").read_text(encoding="utf-8")
        self.assertIn("try RecipeStore(bundle: .main)", app)
        self.assertIn("EngineClient(bundle: .main, recipeStore: recipeStore)", app)
        self.assertIn("recipeStore: recipeStore", app)
        self.assertIn("previewModel.select(settings.selectedRecipeID)", app)

        source = (HERE / "Sources/Camera/CapturedSource.swift").read_text(encoding="utf-8")
        for token in [
            "let recipeID: String", "original.daylight_250d",
        ]:
            self.assertIn(token, source)

        tests = (HERE / "Tests/RecipeStoreTests.swift").read_text(encoding="utf-8")
        for token in [
            "testFixedCatalogOrderAndDisplayNamesWithSpaces", "testUnknownRecipeIDFailsWithoutExternalLookup",
            "testEveryRecipeWireKeeps26FieldsAndOnlyDynamicOverrides",
            "testMaterialSHATamperingFailsStoreInitialization",
            "testRecipeAndLUTSHATamperingFailValidatedPreview", "431244",
            "日光 250D", "人像 400", "灯光 500T",
        ]:
            self.assertIn(token, tests)
        captured_tests = (HERE / "Tests/CapturedSourceTests.swift").read_text(encoding="utf-8")
        self.assertIn("testLegacySourceWithoutRecipeIDDecodesAsHistoricalDaylight", captured_tests)


    def test_task4_captured_source_v2_decode_encode_and_xctest_contract(self):
        source = (HERE / "Sources/Camera/CapturedSource.swift").read_text(encoding="utf-8")
        for token in [
            "static let currentSchemaVersion = 2", "let schemaVersion: Int",
            "case id, url, settings, recipeID, grainSeed, codec, width, height, createdAt, schemaVersion",
            "if container.contains(.schemaVersion)",
            "decodedSchemaVersion = try container.decode(Int.self, forKey: .schemaVersion)",
            "decodedSchemaVersion = 1", "if container.contains(.recipeID)",
            "decodedRecipeID = try container.decode(String.self, forKey: .recipeID)",
            "decodedRecipeID = Self.historicalDaylightRecipeID",
            "decode(String.self, forKey: .recipeID)", "Self.historicalDaylightRecipeID",
            "func encode(to encoder: Encoder) throws",
            "encode(Self.currentSchemaVersion, forKey: .schemaVersion)",
            "store(data: Data, settings: CaptureSettings, recipeID: String, grainSeed: Int",
        ]:
            self.assertIn(token, source)
        production_init = source[source.index("init(\n        id: UUID"):source.index("init(from decoder:")]
        self.assertNotIn("recipeID: String =", production_init)
        self.assertIn("self.schemaVersion = Self.currentSchemaVersion", production_init)
        decoder = source[source.index("init(from decoder:"):source.index("static func is12MP")]
        for token in ["decodedSchemaVersion == 1", "!decodedRecipeID.isEmpty", "1...Self.currentSchemaVersion"]:
            self.assertIn(token, decoder)
        self.assertNotIn("decodeIfPresent", decoder)
        self.assertNotIn("RecipeStore", source)

        tests = (HERE / "Tests/CapturedSourceTests.swift").read_text(encoding="utf-8")
        for token in [
            "testInboxPersistsImmutableCaptureSnapshot",
            "testLegacySourceWithoutRecipeIDDecodesAsHistoricalDaylight",
            "testVersion1WithExplicitRecipePreservesItAndMigratesToVersion2",
            "testVersion2RequiresRecipeID", "testExplicitNullSchemaVersionIsRejected",
            "testVersion1ExplicitNullRecipeIDIsRejected", "testEmptyRecipeIDAndFutureSchemaAreRejected",
            "testUnknownNonemptyRecipeIDSurvivesCodableRoundTrip",
            'object["schemaVersion"] as? Int, 2',
            'migrated["recipeID"] as? String, "original.daylight_250d"',
        ]:
            self.assertIn(token, tests)

    def test_task4_shutter_snapshots_all_capture_inputs_before_first_await(self):
        camera = (HERE / "Sources/Camera/CameraController.swift").read_text(encoding="utf-8")
        for token in [
            "func capture(settings: CaptureSettings, recipeID: String, grainSeed: Int,",
            "private struct PendingCapture", "let recipeID: String",
            "settings: settings, recipeID: recipeID, grainSeed: grainSeed",
            "data: data, settings: request.settings, recipeID: request.recipeID",
        ]:
            self.assertIn(token, camera)
        model = (HERE / "Sources/UI/CameraViewModel.swift").read_text(encoding="utf-8")
        for token in [
            "private let previewModel: CameraPreviewModel?",
            "previewModel: CameraPreviewModel? = nil", "func selectRecipe(_ recipeID: String)",
            "previewModel?.select(recipeID)", "let settingsSnapshot = settings.settings",
            "let recipeSnapshot = settings.selectedRecipeID",
            "let seed = Int.random(in: 1...Int(Int32.max))",
            "camera.capture(settings: settingsSnapshot, recipeID: recipeSnapshot, grainSeed: seed",
        ]:
            self.assertIn(token, model)
        shutter = model[model.index("func shutter(orientation:"):model.index("func background() async")]
        ordered = [
            "let settingsSnapshot = settings.settings",
            "let recipeSnapshot = settings.selectedRecipeID",
            "let seed = Int.random(in: 1...Int(Int32.max))",
            "let source = try await camera.capture(",
        ]
        positions = [shutter.index(token) for token in ordered]
        self.assertEqual(sorted(positions), positions)
        self.assertNotIn("await", shutter[:positions[-1]])
        app = (HERE / "Sources/App/FilmCameraApp.swift").read_text(encoding="utf-8")
        self.assertIn("coordinator: coordinator, previewModel: previewModel", app)

        tests = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        name = "testSlowShutterKeepsDaylightSnapshotWhenSelectionChangesToPortrait"
        self.assertIn(f"func {name}()", tests)
        body = tests[tests.index(f"func {name}()"):tests.index("\n    func ", tests.index(f"func {name}()") + 1)]
        for token in [
            "CameraDrivingSpy(holdCapture: true)", "await camera.waitUntilCaptureCalled()",
            'model.selectRecipe("original.portrait_400")', "camera.releaseCapture()",
            "await processor.waitUntilFirstHold()", "processor.releaseFirst()",
            'camera.capturedRecipeIDs, ["original.daylight_250d"]',
            'job.source.recipeID, "original.daylight_250d"',
            'previewModel.requestedRecipeID, "original.portrait_400"',
            "job.source.settings, settingsSnapshot", "job.source.grainSeed, seedSnapshot",
        ]:
            self.assertIn(token, body)
        self.assertNotRegex(body, r"(?i)(?:Thread|Task)\.sleep|sleep\(")
        self.assertIn("func testRetryPreservesAllThreeRecipesSettingsAndSeeds()", tests)

        capture_tests = (HERE / "Tests/CameraPreviewCaptureTests.swift").read_text(encoding="utf-8")
        self.assertIn('recipeID: "original.tungsten_500t"', capture_tests)
        self.assertIn("source.schemaVersion, 2", capture_tests)
    def test_task4_recovery_unknown_wire_and_unreadable_xctest_contract(self):
        tests = (HERE / "Tests/JobStoreTests.swift").read_text(encoding="utf-8")
        for token in [
            "testLegacyV1JobMigratesToDaylightSchemaV2AndPersistsMigration",
            "testColdRecoveryPreservesThreeRecipesSettingsSeedsAndInterruptedStates",
            "testColdRecoveryPreservesUnknownNonemptyRecipeID",
            "testEmptyRecipeIDAndFutureSchemaBecomeUnreadableWithoutDeletingSources",
            "testExplicitNullSchemaAndLegacyRecipeBecomeUnreadableWithoutRewritingOriginals",
            "originalJobJSON", "NSNull()",
            "testAdoptRebuildsSourceURLAndSavedRecoveryCleansFolder",
            'persisted["schemaVersion"] as? Int, 2',
            'persisted["recipeID"] as? String, "original.daylight_250d"',
            ".running, .saving, .needsRetry", "精算被中断，原始照片已保留",
            "相册保存未确认，请先检查相册；重试可能产生重复",
            'recipeID: "original.daylight_250d"', 'recipeID: "original.portrait_400"',
            '"original.tungsten_500t",',
        ]:
            self.assertIn(token, tests)
        engine_tests = (HERE / "Tests/EngineClientTests.swift").read_text(encoding="utf-8")
        for token in [
            "testUnknownSourceRecipeFailsAtWireWithoutFallback",
            'let unknown = "original.retired_but_preserved"',
            "catch RecipeError.unknownRecipe(let id)", "XCTAssertNil(wireProbe.last)",
        ]:
            self.assertIn(token, engine_tests)
        store = (HERE / "Sources/Jobs/JobStore.swift").read_text(encoding="utf-8")
        self.assertNotIn("RecipeStore", store)
        self.assertNotIn("requestedRecipeID", store)


    def test_phase4_task5_selection_persistence_single_action_and_snapshot_contract(self):
        settings_path = HERE / "Sources/Model/CaptureSettings.swift"
        settings = settings_path.read_text(encoding="utf-8")
        for token in [
            "private(set) var selectedRecipeID: String",
            "let recipeStore: RecipeStore",
            'private let selectionKey = "FilmCamera.selectedRecipe.v1"',
            'private let key = "FilmCamera.captureSettings.v1"',
            "init(defaults: UserDefaults, recipeStore: RecipeStore)",
            "func selectRecipe(_ recipeID: String) throws",
            "defaults.set(recipeStore.defaultRecipeID, forKey: selectionKey)",
            "_ = try recipeStore.recipe(id: recipeID)",
            "selectedRecipeID = recipeID",
            "defaults.set(recipeID, forKey: selectionKey)",
        ]:
            self.assertIn(token, settings)
        self.assertNotRegex(settings, r"init\(defaults: UserDefaults\)")

        selection = settings[settings.index("func selectRecipe(_ recipeID: String) throws"):]
        ordered = [
            "_ = try recipeStore.recipe(id: recipeID)",
            "selectedRecipeID = recipeID",
            "defaults.set(recipeID, forKey: selectionKey)",
        ]
        positions = [selection.index(token) for token in ordered]
        self.assertEqual(sorted(positions), positions)
        self.assertNotIn("defaultRecipeID", selection)

        model = (HERE / "Sources/UI/CameraViewModel.swift").read_text(encoding="utf-8")
        self.assertIn("var recipeStore: RecipeStore { settings.recipeStore }", model)
        select = model[model.index("func selectRecipe(_ recipeID: String)"):model.index("func start() async")]
        self.assertEqual(select.count("try settings.selectRecipe(recipeID)"), 1)
        self.assertEqual(select.count("previewModel?.select(recipeID)"), 1)
        self.assertLess(select.index("try settings.selectRecipe(recipeID)"),
                        select.index("previewModel?.select(recipeID)"))
        self.assertIn("catch", select)
        self.assertIn("banner = String(describing: error)", select)
        self.assertNotIn("defaultRecipeID", select)
        shutter = model[model.index("func shutter(orientation:"):model.index("func background() async")]
        snapshot_order = [
            "let settingsSnapshot = settings.settings",
            "let recipeSnapshot = settings.selectedRecipeID",
            "let seed = Int.random(in: 1...Int(Int32.max))",
            "let source = try await camera.capture(",
        ]
        snapshot_positions = [shutter.index(token) for token in snapshot_order]
        self.assertEqual(sorted(snapshot_positions), snapshot_positions)
        self.assertNotIn("await", shutter[:snapshot_positions[-1]])
        self.assertNotIn("previewModel?.requestedRecipeID", shutter)

        recipe_tests = (HERE / "Tests/RecipeAndSettingsTests.swift").read_text(encoding="utf-8")
        for token in [
            "testSelectedRecipeDefaultsPersistsAcrossRebuildAndRepairsInvalidSavedID",
            "testUnknownSelectionThrowsWithoutChangingRecipeOrCaptureSettings",
            'defaults.set("original.invalid_saved_recipe", forKey: key)',
            'XCTAssertEqual(repaired.settings, settingsSnapshot)',
            'XCTAssertThrowsError(try settings.selectRecipe(unknown))',
        ]:
            self.assertIn(token, recipe_tests)
        model_tests = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        for token in [
            "testInvalidSelectionKeepsPreviewShutterAndCaptureSettings",
            "testEveryValidSelectionPersistsBeforeOnePreviewLoadWithoutRewritingQueuedJob",
            "SelectionPreviewAssetPreparer", "waitForLoadCount(3)",
            "XCTAssertEqual(coordinator.jobs.first?.source, queuedSource)",
            'camera.capturedRecipeIDs, ["original.daylight_250d"]',
        ]:
            self.assertIn(token, model_tests)

    def test_phase4_task5_three_native_buttons_accessibility_and_dynamic_type_contract(self):
        screen = (HERE / "Sources/UI/CameraScreen.swift").read_text(encoding="utf-8")
        for token in [
            "ForEach(model.recipeStore.orderedRecipes, id: \\.id)",
            "Button { model.selectRecipe(recipe.id) }",
            "Text(recipe.displayName).frame(maxWidth: .infinity, minHeight: 44)",
            ".accessibilityLabel(recipe.displayName)",
            '.accessibilityHint("选择后，新拍摄使用\\(recipe.displayName)")',
            ".accessibilityAddTraits(selected ? .isSelected : [])",
            "model.settings.selectedRecipeID == recipe.id",
            "dynamicTypeSize.isAccessibilitySize",
            ".buttonStyle(.bordered)",
        ]:
            self.assertIn(token, screen)
        self.assertNotIn("Picker(", screen)
        self.assertIn("recipeButtons", screen)
        self.assertIn("VStack", screen)
        self.assertIn("HStack", screen)
        tests = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        self.assertIn('["日光 250D", "人像 400", "灯光 500T"]', tests)

    def test_phase4_task5_named_preview_states_and_shared_assembly_contract(self):
        preview = (HERE / "Sources/Preview/CameraPreviewModel.swift").read_text(encoding="utf-8")
        for token in [
            "recipeStore: RecipeStore? = nil",
            "var recipeDisplayName: String { displayName(for: requestedRecipeID) }",
            "正在准备\\(newName)",
            "当前仍显示\\(oldName)",
            "新拍摄使用\\(newName)",
            "\\(newName)预览准备失败",
            "return \"原生取景：\\(reason)\"",
            "activeAsset?.recipeID",
            "self.generation == expected",
        ]:
            self.assertIn(token, preview)
        self.assertGreaterEqual(preview.count("当前仍显示\\(oldName)"), 2)
        self.assertGreaterEqual(preview.count("新拍摄使用\\(newName)"), 2)
        preview_tests = (HERE / "Tests/CameraPreviewModelTests.swift").read_text(encoding="utf-8")
        for token in [
            'XCTAssertTrue(model.previewMessage.contains("正在准备人像 400"))',
            'XCTAssertTrue(model.previewMessage.contains("当前仍显示日光 250D"))',
            'XCTAssertTrue(model.previewMessage.contains("新拍摄使用人像 400"))',
            'XCTAssertTrue(model.previewMessage.contains("人像 400预览准备失败"))',
            'XCTAssertTrue(model.previewMessage.contains("injected B failure"))',
            'XCTAssertFalse(model.previewMessage.contains("当前仍显示"))',
            "testNewestRecipeWinsWhenOlderLoadFinishesLast",
            "testBackgroundForegroundReloadRejectsStaleGeneration",
            "testPendingGPURejectionSurvivesInactiveActiveAndReloadRequiresNewerRealGPUCommand",
        ]:
            self.assertIn(token, preview_tests)

        app = (HERE / "Sources/App/FilmCameraApp.swift").read_text(encoding="utf-8")
        for token in [
            "selectedRecipeID: String? = nil",
            "requestedRecipeID: initialRecipeID",
            "recipeStore: resolvedStore",
            "SettingsStore(defaults: .standard, recipeStore: recipeStore)",
            "selectedRecipeID: settings.selectedRecipeID",
            "previewModel.select(settings.selectedRecipeID)",
        ]:
            self.assertIn(token, app)
        assembly = app[app.index("private func assembleCamera()"):]
        startup_order = [
            "recipeStore = try await Task.detached",
            "settings = SettingsStore(defaults: .standard, recipeStore: recipeStore)",
            "engine = try await Task.detached",
            "assembleCameraPreview(",
            "settings: settings",
        ]
        startup_positions = [assembly.index(token) for token in startup_order]
        self.assertEqual(sorted(startup_positions), startup_positions)
        self.assertNotIn("(EngineClient, RecipeStore)", assembly)
        renderer_tests = (HERE / "Tests/MetalPreviewRendererTests.swift").read_text(encoding="utf-8")
        self.assertIn(
            "testAssemblyUsesPersistedSelectionAndSharedRecipeStoreOnRendererFailure",
            renderer_tests,
        )


    def test_final_review_pre_cancelled_registration_checks_and_deterministic_tests(self):
        support = (HERE / "Tests/TestJobSupport.swift").read_text(encoding="utf-8")
        camera = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")

        def position(text, token, start=0, label=""):
            self.assertIn(token, text[start:], label or f"missing source token: {token}")
            return text.index(token, start)

        def method(text, name):
            start = position(text, f"func {name}(")
            return text[start:position(text, "\n    }", start)]

        support_storage = {
            "wait": "self.continuation = continuation",
            "awaitStart": "startObserver = continuation",
            "awaitHoldObserver": "holdObserver = continuation",
            "awaitPhotosSave": "photosObserver = continuation",
            "awaitCancellation": "cancelObserver = continuation",
            "awaitHold": "waiting = continuation",
        }
        camera_storage = {
            "awaitRelease": "waiting = continuation",
            "awaitStartCall": "startObserver = continuation",
            "awaitCaptureCall": "captureObserver = continuation",
            "awaitStartRelease": "startWaiting = continuation",
            "awaitCaptureRelease": "captureWaiting = continuation",
        }
        for text, registrations in [(support, support_storage), (camera, camera_storage)]:
            for name, storage in registrations.items():
                with self.subTest(registration=name):
                    body = method(text, name)
                    registration = body[position(body, "withCheckedThrowingContinuation"):]
                    locked = position(registration, "lock.lock()")
                    cancelled = position(registration, "if Task.isCancelled", locked,
                                         f"{name} must check cancellation inside its lock")
                    resumed = position(
                        registration, "continuation.resume(throwing: CancellationError())", cancelled)
                    stored = position(registration, storage, resumed)
                    unlocked = position(registration, "lock.unlock()", cancelled)
                    self.assertLess(locked, cancelled)
                    self.assertLess(cancelled, unlocked)
                    self.assertLess(unlocked, resumed)
                    self.assertLess(resumed, stored)
                    if name == "wait":
                        self.assertLess(registration.index("if let result"), cancelled,
                                        "an already completed timeout result must keep priority")
                    else:
                        self.assertRegex(registration,
                                         r"lock\.lock\(\)\s+if Task\.isCancelled\s*\{")
        hold = method(support, "awaitHold")
        hold_cancel = position(hold, "if Task.isCancelled")
        hold_ready = position(hold, "} else {", hold_cancel)
        hold_branch = hold[hold_cancel:hold_ready]
        self.assertIn("startObserver?.resume()", hold_branch)
        self.assertLess(position(hold_branch, "lock.unlock()"),
                        position(hold_branch, "startObserver?.resume()"))
        self.assertLess(hold_cancel, position(hold, "holdCount += 1"))

        actor = method(camera, "awaitLoadCount")
        registration = actor[position(actor, "withCheckedThrowingContinuation"):]
        cancelled = position(registration, "if Task.isCancelled")
        resumed = position(registration, "continuation.resume(throwing: CancellationError())", cancelled)
        ready = position(registration, "else if loads.count >= target", resumed)
        appended = position(registration, "waiters.append", ready)
        self.assertLess(cancelled, resumed)
        self.assertLess(resumed, ready)
        self.assertLess(ready, appended)

        self.assertIn("private final class PreCancellationGate", camera)
        helper = method(camera, "assertPreCancelledWait")
        ordered = [
            "await fulfillment(of: [gate.entered], timeout: 1)",
            "task.cancel()",
            "gate.release()",
            "await fulfillment(of: [finished], timeout: 1)",
            "let pendingBeforeCleanup = await pending()",
            "XCTAssertFalse(pendingBeforeCleanup",
            "await cleanup()",
            "try await task.value",
            "XCTAssertTrue(error is CancellationError",
            "let pendingAfterCleanup = await pending()",
            "XCTAssertFalse(pendingAfterCleanup",
        ]
        positions = [position(helper, token) for token in ordered]
        self.assertEqual(sorted(positions), positions)
        self.assertNotRegex(helper, r"(?i)(?:Thread|Task)\.sleep|sleep\(")
        groups = {
            "testPreCancelledSupportRegistrationsResumeAndClearStorage": [
                "state.wait()", "awaitStart()", "awaitHoldObserver()",
                "awaitPhotosSave()", "awaitCancellation()",
                "awaitHold(startObserver: nil)",
            ],
            "testPreCancelledCameraRegistrationsResumeAndClearStorage": [
                "assemblyGate.awaitRelease()", "awaitStartCall()",
                "awaitCaptureCall()", "awaitStartRelease()",
                "awaitCaptureRelease()",
            ],
            "testPreCancelledActorRegistrationResumesAndClearsStorage": [
                "preparer.awaitLoadCount(1)",
            ],
        }
        for name, operations in groups.items():
            body = method(camera, name)
            for operation in operations:
                self.assertIn(operation, body, f"{name} must directly exercise {operation}")

    def test_final_review_controlled_continuation_waits_time_out_and_clean_up(self):
        support = (HERE / "Tests/TestJobSupport.swift").read_text(encoding="utf-8")
        camera = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        for token in [
            "enum TestWaitError", "case timeout(String)", "ContinuousClock",
            "func withTestTimeout", "withTaskCancellationHandler", "tasks.forEach { $0.cancel() }",
        ]:
            self.assertIn(token, support)
        for text in [support, camera]:
            self.assertNotIn("withCheckedContinuation {", text)
            self.assertNotRegex(text, r"(?i)Task\.sleep|Thread\.sleep")

        def method(text, name):
            start = text.index(f"func {name}(")
            return text[start:text.index("\n    }", start)]

        for name in [
            "wait", "waitUntilStartCalled", "waitUntilCaptureCalled",
            "waitForStartRelease", "waitForCaptureRelease", "waitForLoadCount",
        ]:
            self.assertIn("withTestTimeout(", method(camera, name), name)
        for name in [
            "waitUntilStarted", "waitUntilFirstHold", "waitUntilFirstPhotosSave",
            "waitUntilCancelled", "hold",
        ]:
            self.assertIn("withTestTimeout(", method(support, name), name)
        self.assertEqual(7, camera.count("withCheckedThrowingContinuation"))
        self.assertEqual(6, camera.count("withTaskCancellationHandler"))
        self.assertEqual(6, support.count("withCheckedThrowingContinuation"))
        self.assertGreaterEqual(support.count("withTaskCancellationHandler"), 6)
        for text in [support, camera]:
            self.assertIn("resume(throwing: CancellationError())", text)

    def test_final_review_invalid_selection_starts_from_persisted_portrait(self):
        recipe = (HERE / "Tests/RecipeAndSettingsTests.swift").read_text(encoding="utf-8")
        name = "testUnknownSelectionThrowsWithoutChangingRecipeOrCaptureSettings"
        start = recipe.index(f"func {name}()")
        body = recipe[start:recipe.index("\n    }", start)]
        legal = 'try settings.selectRecipe("original.portrait_400")'
        self.assertIn(legal, body)
        self.assertLess(body.index(legal), body.index("XCTAssertThrowsError"))
        for token in [
            'XCTAssertEqual(settings.selectedRecipeID, "original.portrait_400")',
            'XCTAssertEqual(defaults.string(forKey: "FilmCamera.selectedRecipe.v1"), "original.portrait_400")',
            "XCTAssertEqual(settings.settings, settingsSnapshot)",
            'XCTAssertEqual(defaults.data(forKey: "FilmCamera.captureSettings.v1"), captureData)',
        ]:
            self.assertIn(token, body)

        camera = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        name = "testInvalidSelectionKeepsPreviewShutterAndCaptureSettings"
        start = camera.index(f"func {name}()")
        body = camera[start:camera.index("\n    func ", start + 1)]
        legal = 'model.selectRecipe("original.portrait_400")'
        invalid = 'model.selectRecipe("original.not_in_catalog")'
        self.assertLess(body.index(legal), body.index(invalid))
        self.assertLess(body.index(legal), body.index("let loadCountBeforeInvalidSelection"))
        for token in [
            "try await preparer.waitForLoadCount(1)",
            "let loadCountBeforeInvalidSelection = await preparer.loadCount()",
            'XCTAssertEqual(defaults.string(forKey: "FilmCamera.selectedRecipe.v1"), "original.portrait_400")',
            'XCTAssertEqual(settings.selectedRecipeID, "original.portrait_400")',
            'XCTAssertEqual(previewModel.requestedRecipeID, "original.portrait_400")',
            "XCTAssertEqual(invalidLoadCount, loadCountBeforeInvalidSelection)",
            "XCTAssertEqual(finalLoadCount, loadCountBeforeInvalidSelection)",
            'XCTAssertEqual(camera.capturedRecipeIDs, ["original.portrait_400"])',
            'XCTAssertEqual(job.source.recipeID, "original.portrait_400")',
            "XCTAssertEqual(camera.capturedSettings, [settingsSnapshot])",
            "XCTAssertEqual(job.source.settings, settingsSnapshot)",
            'XCTAssertEqual(defaults.data(forKey: "FilmCamera.captureSettings.v1"), captureData)',
        ]:
            self.assertIn(token, body)

    def test_final_review_preview_spy_observes_persistence_at_every_load_entry(self):
        tests = (HERE / "Tests/CameraViewModelTests.swift").read_text(encoding="utf-8")
        start = tests.index("private actor SelectionPreviewAssetPreparer")
        spy = tests[start:tests.index("\n}\n\n@MainActor", start)]
        for token in [
            "SelectionPreviewLoad", "private let defaults: UserDefaults",
            "private let selectionKey: String", "init(defaults: UserDefaults, selectionKey: String)",
            "let persistedID = defaults.string(forKey: selectionKey)",
            "loads.append", "func recordedLoads() -> [SelectionPreviewLoad]",
        ]:
            self.assertIn(token, spy)
        load = spy[spy.index("func load(recipeID:"):spy.index("func waitForLoadCount")]
        self.assertLess(load.index("defaults.string(forKey: selectionKey)"), load.index("loads.append"))
        self.assertLess(load.index("loads.append"), load.index("throw RecipeError.invalidResource"))

        name = "testEveryValidSelectionPersistsBeforeOnePreviewLoadWithoutRewritingQueuedJob"
        start = tests.index(f"func {name}()")
        body = tests[start:tests.index("\n    }", start)]
        for token in [
            'let selectionKey = "FilmCamera.selectedRecipe.v1"',
            "SelectionPreviewAssetPreparer(defaults: defaults, selectionKey: selectionKey)",
            "try await preparer.waitForLoadCount(1)", "try await preparer.waitForLoadCount(2)",
            "try await preparer.waitForLoadCount(3)", "let recordedLoads = await preparer.recordedLoads()",
            "XCTAssertEqual(recordedLoads, expectedLoads)", "XCTAssertEqual(finalLoadCount, 3)",
        ]:
            self.assertIn(token, body)
        self.assertEqual(3, body.count("SelectionPreviewLoad(requestedID:"))

    def test_phase4_task7_manual_macos_ci_contract(self):
        test_path = HERE / "tools/test_ios_recipe_workflow.py"
        self.assertTrue(test_path.is_file(), f"missing workflow contract: {test_path}")
        result = subprocess.run(
            [sys.executable, str(test_path)],
            cwd=HERE,
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
