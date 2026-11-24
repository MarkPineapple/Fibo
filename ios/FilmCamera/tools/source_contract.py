#!/usr/bin/env python3
import json
import re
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
        self.assertEqual(1, recipe["schema_version"])
        self.assertEqual(1, recipe["revision"])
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
        recipe = (HERE / "Sources/Recipe/Daylight250D.swift").read_text(encoding="utf-8")
        self.assertIn("RecipeError.invalidResource", recipe)
        self.assertIn('root["id"] as? String == id', recipe)
        self.assertIn('root["wire"] as? [String: Any]', recipe)
        self.assertNotRegex(recipe, r"let wire: \[String: Any\] = \[")
        self.assertNotIn('"lut_mode"', recipe)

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
        for forbidden in ["CVMetalTextureCache", "CIRAWFilter", "isProRAWEnabled", "captureVideo"]:
            self.assertNotIn(forbidden, sources)
        self.assertNotIn("SpektraLab", (HERE / "Sources/App/FilmCameraApp.swift").read_text(encoding="utf-8"))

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


if __name__ == "__main__":
    unittest.main()
