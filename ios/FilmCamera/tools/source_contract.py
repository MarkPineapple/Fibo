#!/usr/bin/env python3
import re
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
ROOT = HERE.parents[1]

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

    def test_wire_uses_real_fields(self):
        params = (ROOT / "engine/src/core/params.cpp").read_text(encoding="utf-8")
        known = set(re.findall(r'^\s*\{"([a-z0-9_]+)"', params, re.M))
        recipe = (HERE / "Sources/Recipe/Daylight250D.swift").read_text(encoding="utf-8")
        used = set(re.findall(r'"([a-z0-9_]+)"\s*:', recipe))
        self.assertTrue(used)
        self.assertEqual(set(), used - known - {"product_defaults"})
        for name in ["film_stock", "print_stock", "auto_exposure",
                     "auto_exposure_method", "exposure_compensation_ev",
                     "grain_active", "grain_sublayers_active", "halation_active",
                     "glare_active", "grain_seed", "input_cctf_decoding"]:
            self.assertIn(name, used)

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

if __name__ == "__main__":
    unittest.main()
