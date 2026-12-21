#!/usr/bin/env python3
from __future__ import annotations

import copy
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import numpy as np

import bake_preview_lut as bake

HERE = Path(__file__).resolve().parent
RECIPE = HERE.parent / "Resources/Recipes/original.daylight_250d.json"

try:
    import preview_color_report as colour
except ModuleNotFoundError as exc:
    if exc.name != "preview_color_report":
        raise
    colour = None


def identity_lut(size: int) -> np.ndarray:
    blue, green, red = np.indices((size, size, size), dtype=np.float32)
    return np.stack(
        (red / (size - 1), green / (size - 1), blue / (size - 1)), axis=-1
    ).astype("<f4")


def synthetic_rgba(frame: np.ndarray) -> np.ndarray:
    rgb = np.clip(np.rint(frame * 65535), 0, 65535).astype(np.uint16)
    alpha = np.full((*frame.shape[:2], 1), 65535, dtype=np.uint16)
    return np.concatenate((rgb, alpha), axis=-1)


class FakeSession:
    def __init__(self, engine, frame):
        self.engine = engine
        self.frame = frame

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False

    def render(self, tier):
        self.engine.tiers.append(tier)
        return synthetic_rgba(self.frame), SimpleNamespace()


class FakeEngine:
    build_info = "unit-test-only-not-a-report"

    def __init__(self):
        self.opened = []
        self.tiers = []

    def open(self, frame, delta):
        self.opened.append((frame.copy(), copy.deepcopy(delta)))
        return FakeSession(self, frame)


class PreviewColourTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(colour, "preview_color_report module is missing")

    def test_black_white_and_neutral_gray_lab(self):
        labs = colour.p3_encoded_to_lab(np.array([
            [0.0, 0.0, 0.0],
            [1.0, 1.0, 1.0],
            [0.5, 0.5, 0.5],
        ]))
        np.testing.assert_allclose(labs[0], [0, 0, 0], atol=1e-12)
        np.testing.assert_allclose(labs[1], [100, 0, 0], atol=1e-10)
        self.assertAlmostEqual(53.3889647411, labs[2, 0], places=9)
        np.testing.assert_allclose(labs[2, 1:], [0, 0], atol=1e-10)

    def test_srgb_cctf_uses_piecewise_decode_not_gamma_22(self):
        encoded = np.array([0.0, 0.040449936, 0.040449937, 0.5, 1.0])
        linear = colour.decode_srgb_cctf(encoded)
        self.assertAlmostEqual(0.040449936 / 12.92, linear[1], places=15)
        self.assertAlmostEqual(((0.040449937 + 0.055) / 1.055) ** 2.4, linear[2], places=15)
        self.assertAlmostEqual(0.21404114048223255, linear[3], places=15)
        self.assertNotAlmostEqual(0.5 ** 2.2, linear[3], places=6)

    def test_ciede2000_identical_small_difference_and_sharma_reference(self):
        lab = np.array([50.0, 2.6772, -79.7751])
        self.assertEqual(0.0, colour.delta_e_2000(lab, lab))
        changed = lab + np.array([0.01, 0.0, 0.0])
        self.assertGreater(colour.delta_e_2000(lab, changed), 0.0)
        reference = np.array([50.0, 0.0, -82.7485])
        self.assertAlmostEqual(2.0425, colour.delta_e_2000(lab, reference), places=4)
        second = np.array([50.0, 3.1571, -77.2803])
        self.assertAlmostEqual(2.8615, colour.delta_e_2000(second, reference), places=4)

    def test_p95_is_documented_zero_based_linear_interpolation(self):
        values = np.arange(20, 0, -1, dtype=np.float64)
        self.assertEqual(10.5, colour.percentile_linear(values, 0.5))
        self.assertEqual(19.05, colour.percentile_linear(values, 0.95))
        self.assertEqual(7.0, colour.percentile_linear([7.0], 0.95))
        self.assertIn("(n - 1) * 0.95", colour.P95_DEFINITION)
        self.assertIn("ascending", colour.P95_DEFINITION)

    def test_summary_has_count_median_p95_max_and_worst_sample(self):
        samples = [
            {"name": name, "delta_e00": value}
            for name, value in zip(("a", "b", "c", "d"), (1.0, 4.0, 2.0, 3.0))
        ]
        summary = colour.summarize_samples(samples)
        self.assertEqual(4, summary["sample_count"])
        self.assertEqual(2.5, summary["median"])
        self.assertAlmostEqual(3.85, summary["p95"], places=15)
        self.assertEqual(4.0, summary["max"])
        self.assertEqual("b", summary["worst_sample"]["name"])
        self.assertEqual(4.0, summary["worst_sample"]["delta_e00"])

    def test_empty_nan_and_inf_fail_instead_of_being_filtered(self):
        with self.assertRaisesRegex(ValueError, "empty"):
            colour.summarize_samples([])
        with self.assertRaisesRegex(ValueError, "empty"):
            colour.percentile_linear([], 0.95)
        for bad in (np.nan, np.inf, -np.inf):
            with self.subTest(bad=bad):
                with self.assertRaisesRegex(ValueError, "finite"):
                    colour.p3_encoded_to_lab(np.array([[0.0, bad, 1.0]]))
                with self.assertRaisesRegex(ValueError, "finite"):
                    colour.delta_e_2000(np.array([0.0, bad, 1.0]), np.zeros(3))
                with self.assertRaisesRegex(ValueError, "finite"):
                    colour.build_delta_report(
                        np.array([[0.0, bad, 1.0]]), np.zeros((1, 3))
                    )

    def test_trilinear_lut_corners_and_b_g_r_axis_order(self):
        table = identity_lut(2)
        corners = np.array([
            [r, g, b]
            for b in (0.0, 1.0)
            for g in (0.0, 1.0)
            for r in (0.0, 1.0)
        ])
        np.testing.assert_allclose(colour.trilinear_lut(table, corners), corners, atol=1e-7)
        blue_entry = np.array([1.0, 0.25, 0.5], dtype=np.float32)
        table[1, 0, 0] = blue_entry
        np.testing.assert_allclose(
            colour.trilinear_lut(table, np.array([[0.0, 0.0, 1.0]])),
            blue_entry[None, :],
            atol=1e-7,
        )
        midpoint = colour.trilinear_lut(identity_lut(2), np.array([[0.25, 0.5, 0.75]]))
        np.testing.assert_allclose(midpoint, [[0.25, 0.5, 0.75]], atol=1e-7)

    def test_trilinear_rejects_bad_shape_nonfinite_and_out_of_domain(self):
        table = identity_lut(2)
        with self.assertRaisesRegex(ValueError, "shape"):
            colour.trilinear_lut(np.zeros((2, 2, 3)), np.zeros((1, 3)))
        with self.assertRaisesRegex(ValueError, "finite"):
            colour.trilinear_lut(table, np.array([[np.nan, 0.0, 0.0]]))
        with self.assertRaisesRegex(ValueError, "domain"):
            colour.trilinear_lut(table, np.array([[1.01, 0.0, 0.0]]))
        bad_table = table.copy()
        bad_table[0, 0, 0, 0] = np.inf
        with self.assertRaisesRegex(ValueError, "finite"):
            colour.trilinear_lut(bad_table, np.zeros((1, 3)))

    def test_probe_set_has_17_neutrals_24_chart_colors_and_saturation_probes(self):
        atlas = colour.make_lut_probe_atlas()
        chart = colour.colorchecker_display_p3()
        self.assertEqual((17, 17 * 17, 3), atlas.shape)
        self.assertEqual((24, 3), chart.shape)
        neutral = np.array([atlas[i, i * 17 + i] for i in range(17)])
        np.testing.assert_allclose(neutral, np.repeat(np.linspace(0, 1, 17)[:, None], 3, axis=1), atol=1e-7)
        for rgb in ([1, 0, 0], [0, 1, 0], [0, 0, 1], [0, 1, 1], [1, 0, 1], [1, 1, 0]):
            self.assertIn(rgb, atlas.reshape(-1, 3).tolist())
        self.assertTrue(np.all((chart >= 0) & (chart <= 1)))

    def test_lut_only_budget_is_fixed_and_failure_is_not_relaxed(self):
        passing = {"median": 2.0, "p95": 5.0}
        failing_median = {"median": 2.00001, "p95": 5.0}
        failing_p95 = {"median": 2.0, "p95": 5.00001}
        self.assertTrue(colour.evaluate_lut_budget(passing)["passed"])
        self.assertFalse(colour.evaluate_lut_budget(failing_median)["passed"])
        self.assertFalse(colour.evaluate_lut_budget(failing_p95)["passed"])
        self.assertEqual(2.0, colour.MEDIAN_BUDGET)
        self.assertEqual(5.0, colour.P95_BUDGET)

    def test_lut_only_uses_real_engine_contract_full_tier_and_formal_axis(self):
        engine = FakeEngine()
        recipe = bake.load_recipe(RECIPE)
        result = colour.run_lut_only(engine, recipe, identity_lut(33))
        self.assertEqual(17 ** 3 + 24, result["sample_count"])
        self.assertEqual(25, len(engine.opened))
        self.assertEqual(["full"] * 25, engine.tiers)
        self.assertTrue(all(delta["lut_mode"] is True for _, delta in engine.opened))
        self.assertTrue(all(delta["input_color_space"] == "Display P3" for _, delta in engine.opened))
        self.assertTrue(all(delta["output_color_space"] == "Display P3" for _, delta in engine.opened))
        self.assertTrue(result["budget"]["passed"])
        self.assertIn("worst_sample", result)

    def test_product_fixture_is_linear_prophoto_not_encoded_p3(self):
        fixture = colour.make_end_to_end_fixture()
        converted = colour.p3_encoded_to_prophoto_linear(fixture)
        np.testing.assert_allclose(converted[0, 0], [0, 0, 0], atol=1e-12)
        np.testing.assert_allclose(converted[0, -1], [1, 1, 1], atol=2e-6)
        self.assertFalse(np.allclose(converted, fixture))

    def test_end_to_end_direct_and_product_full_are_separate_groups(self):
        engine = FakeEngine()
        recipe = bake.load_recipe(RECIPE)
        result = colour.run_end_to_end(engine, recipe, identity_lut(33))
        fixture = colour.make_end_to_end_fixture()
        count = fixture.shape[0] * fixture.shape[1]
        self.assertEqual(2, len(engine.opened))
        self.assertEqual(["full", "full"], engine.tiers)
        direct_delta, product_delta = [delta for _, delta in engine.opened]
        self.assertEqual(bake.bake_delta(recipe), direct_delta)
        self.assertEqual(recipe["wire"], product_delta)
        self.assertNotIn("lut_mode", product_delta)
        self.assertEqual("ProPhoto RGB", product_delta["output_color_space"])
        self.assertEqual("balanced", product_delta["auto_exposure_method"])
        np.testing.assert_allclose(engine.opened[0][0], fixture, atol=1e-7)
        np.testing.assert_allclose(
            engine.opened[1][0], colour.p3_encoded_to_prophoto_linear(fixture), atol=2e-6,
        )
        self.assertEqual(count, result["direct_lut_comparison"]["sample_count"])
        self.assertEqual(count, result["product_full"]["sample_count"])
        self.assertNotIn("budget", result["direct_lut_comparison"])
        self.assertNotIn("parity", result)
        self.assertFalse(result["product_full"]["output_transform"]["applied"])

    def test_loader_reuses_baker_asset_validation(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            data = identity_lut(33).tobytes()
            bake.write_assets(root, RECIPE, data, "unit-test-build")
            manifest, table = colour.load_validated_lut(RECIPE, root)
            self.assertEqual((33, 33, 33, 3), table.shape)
            self.assertEqual("z=B,y=G,x=R; R fastest", manifest["axis_order"])
            changed = bytearray((root / manifest["lut_file"]).read_bytes())
            changed[100] ^= 1
            (root / manifest["lut_file"]).write_bytes(changed)
            with self.assertRaisesRegex(ValueError, "sha256"):
                colour.load_validated_lut(RECIPE, root)

    def test_cli_modes_and_missing_assets_fail_before_engine_import(self):
        parser = colour.build_parser()
        base = ["--library", "x", "--resources", "y", "--recipe", "z",
                "--preview", "p", "--output", "o"]
        self.assertEqual("both", parser.parse_args(base).mode)
        self.assertEqual("lut-only", parser.parse_args(base + ["--lut-only"]).mode)
        self.assertEqual("end-to-end", parser.parse_args(base + ["--end-to-end"]).mode)
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "report"
            stderr = io.StringIO()
            with mock.patch("sys.stderr", new=stderr):
                status = colour.main([
                    "--library", "not-used", "--resources", "not-used",
                    "--recipe", str(RECIPE), "--preview", temporary,
                    "--output", str(output), "--lut-only",
                ])
            self.assertEqual(1, status)
            self.assertIn("missing preview manifest", stderr.getvalue())
            self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
