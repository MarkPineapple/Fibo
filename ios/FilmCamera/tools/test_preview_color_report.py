#!/usr/bin/env python3
from __future__ import annotations

import copy
import hashlib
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

# Sharma, Wu, Dalal (2005), Table I: all 34 supplementary CIEDE2000 pairs.
# https://hajim.rochester.edu/ece/sites/gsharma/papers/CIEDE2000CRNAFeb05.pdf
SHARMA_CIEDE2000_CASES = [
    ([50.0000, 2.6772, -79.7751], [50.0000, 0.0000, -82.7485], 2.0425),
    ([50.0000, 3.1571, -77.2803], [50.0000, 0.0000, -82.7485], 2.8615),
    ([50.0000, 2.8361, -74.0200], [50.0000, 0.0000, -82.7485], 3.4412),
    ([50.0000, -1.3802, -84.2814], [50.0000, 0.0000, -82.7485], 1.0000),
    ([50.0000, -1.1848, -84.8006], [50.0000, 0.0000, -82.7485], 1.0000),
    ([50.0000, -0.9009, -85.5211], [50.0000, 0.0000, -82.7485], 1.0000),
    ([50.0000, 0.0000, 0.0000], [50.0000, -1.0000, 2.0000], 2.3669),
    ([50.0000, -1.0000, 2.0000], [50.0000, 0.0000, 0.0000], 2.3669),
    ([50.0000, 2.4900, -0.0010], [50.0000, -2.4900, 0.0009], 7.1792),
    ([50.0000, 2.4900, -0.0010], [50.0000, -2.4900, 0.0010], 7.1792),
    ([50.0000, 2.4900, -0.0010], [50.0000, -2.4900, 0.0011], 7.2195),
    ([50.0000, 2.4900, -0.0010], [50.0000, -2.4900, 0.0012], 7.2195),
    ([50.0000, -0.0010, 2.4900], [50.0000, 0.0009, -2.4900], 4.8045),
    ([50.0000, -0.0010, 2.4900], [50.0000, 0.0010, -2.4900], 4.8045),
    ([50.0000, -0.0010, 2.4900], [50.0000, 0.0011, -2.4900], 4.7461),
    ([50.0000, 2.5000, 0.0000], [50.0000, 0.0000, -2.5000], 4.3065),
    ([50.0000, 2.5000, 0.0000], [73.0000, 25.0000, -18.0000], 27.1492),
    ([50.0000, 2.5000, 0.0000], [61.0000, -5.0000, 29.0000], 22.8977),
    ([50.0000, 2.5000, 0.0000], [56.0000, -27.0000, -3.0000], 31.9030),
    ([50.0000, 2.5000, 0.0000], [58.0000, 24.0000, 15.0000], 19.4535),
    ([50.0000, 2.5000, 0.0000], [50.0000, 3.1736, 0.5854], 1.0000),
    ([50.0000, 2.5000, 0.0000], [50.0000, 3.2972, 0.0000], 1.0000),
    ([50.0000, 2.5000, 0.0000], [50.0000, 1.8634, 0.5757], 1.0000),
    ([50.0000, 2.5000, 0.0000], [50.0000, 3.2592, 0.3350], 1.0000),
    ([60.2574, -34.0099, 36.2677], [60.4626, -34.1751, 39.4387], 1.2644),
    ([63.0109, -31.0961, -5.8663], [62.8187, -29.7946, -4.0864], 1.2630),
    ([61.2901, 3.7196, -5.3901], [61.4292, 2.2480, -4.9620], 1.8731),
    ([35.0831, -44.1164, 3.7933], [35.0232, -40.0716, 1.5901], 1.8645),
    ([22.7233, 20.0904, -46.6940], [23.0331, 14.9730, -42.5619], 2.0373),
    ([36.4612, 47.8580, 18.3852], [36.2715, 50.5065, 21.2231], 1.4146),
    ([90.8027, -2.0831, 1.4410], [91.1528, -1.6435, 0.0447], 1.4441),
    ([90.9257, -0.5406, -0.9208], [88.6381, -0.8985, -0.7239], 1.5381),
    ([6.7747, -0.2908, -2.4247], [5.8714, -0.0985, -2.2286], 0.6377),
    ([2.0776, 0.0795, -1.1350], [0.9033, -0.0636, -0.5514], 0.9082),
]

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
    def __init__(self, engine, frame, delta):
        self.engine = engine
        self.frame = frame
        self.reply = {"params": copy.deepcopy(delta)}
        if engine.bad_product_param is not None and delta.get("lut_mode") is not True:
            self.reply["params"][engine.bad_product_param] = "resolved-mismatch"

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False

    def render(self, tier):
        self.engine.tiers.append(tier)
        return synthetic_rgba(self.frame), SimpleNamespace()


class FakeEngine:
    build_info = "unit-test-only-not-a-report"

    def __init__(self, *, bad_product_param=None):
        self.bad_product_param = bad_product_param
        self.opened = []
        self.tiers = []

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False

    def open(self, frame, delta):
        self.opened.append((frame.copy(), copy.deepcopy(delta)))
        return FakeSession(self, frame, delta)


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

    def test_ciede2000_identical_small_difference_and_all_34_sharma_pairs(self):
        lab = np.array([50.0, 2.6772, -79.7751])
        self.assertEqual(0.0, colour.delta_e_2000(lab, lab))
        changed = lab + np.array([0.01, 0.0, 0.0])
        self.assertGreater(colour.delta_e_2000(lab, changed), 0.0)
        self.assertEqual(34, len(SHARMA_CIEDE2000_CASES))
        for index, (first, second, expected) in enumerate(SHARMA_CIEDE2000_CASES, 1):
            with self.subTest(sharma_pair=index):
                self.assertAlmostEqual(
                    expected, colour.delta_e_2000(np.array(first), np.array(second)), places=4,
                )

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
        def summary(median, p95):
            groups = {
                name: {"median": median, "p95": p95}
                for name in ("colorchecker", "neutral_gray")
            }
            groups["dense_grid"] = {"median": 0.0, "p95": 0.0}
            return {"median": median, "p95": p95, "by_category": groups}

        self.assertTrue(colour.evaluate_lut_budget(summary(2.0, 5.0))["passed"])
        self.assertFalse(colour.evaluate_lut_budget(summary(2.00001, 5.0))["passed"])
        self.assertFalse(colour.evaluate_lut_budget(summary(2.0, 5.00001))["passed"])
        self.assertEqual(2.0, colour.MEDIAN_BUDGET)
        self.assertEqual(5.0, colour.P95_BUDGET)

    def test_41_bad_critical_samples_cannot_be_diluted_by_dense_grid(self):
        samples = [
            {"name": f"colorchecker/{index}", "category": "colorchecker", "delta_e00": 100.0}
            for index in range(24)
        ]
        samples.extend(
            {"name": f"neutral/{index}", "category": "neutral_gray", "delta_e00": 100.0}
            for index in range(17)
        )
        samples.extend(
            {"name": f"grid/{index}", "category": "dense_grid", "delta_e00": 0.0}
            for index in range(17 ** 3 - 17)
        )
        aggregate = colour.summarize_samples(samples)
        self.assertEqual(4937, aggregate["sample_count"])
        self.assertEqual(0.0, aggregate["median"])
        self.assertEqual(0.0, aggregate["p95"])
        budget = colour.evaluate_lut_budget(aggregate)
        self.assertFalse(budget["passed"], "41 critical failures were diluted by 4896 zero grid samples")
        for name, count in (("colorchecker", 24), ("neutral_gray", 17)):
            group = budget["groups"][name]
            self.assertEqual(count, group["sample_count"])
            self.assertEqual(100.0, group["median"])
            self.assertEqual(100.0, group["p95"])
            self.assertFalse(group["passed"])
        dense = aggregate["by_category"]["dense_grid"]
        self.assertEqual(17 ** 3 - 17, dense["sample_count"])
        self.assertEqual(0.0, dense["median"])
        self.assertEqual(0.0, dense["p95"])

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
        self.assertIn("category_summaries", result)
        groups = result["category_summaries"]
        self.assertEqual({"colorchecker", "neutral_gray", "dense_grid"}, set(groups))
        self.assertEqual(24, groups["colorchecker"]["sample_count"])
        self.assertEqual(17, groups["neutral_gray"]["sample_count"])
        self.assertEqual(17 ** 3 - 17, groups["dense_grid"]["sample_count"])
        self.assertIn("worst_sample", groups["colorchecker"])
        self.assertNotIn("median_limit", groups["dense_grid"])

    def test_fixture_has_all_ten_numeric_diagnostic_bands(self):
        expected = [
            "neutral_grayscale", "colorchecker", "skin", "sky", "foliage",
            "highlight_edge", "red_clothing", "mixed_illuminants",
            "point_lights_night", "grain_halation_100pct",
        ]
        self.assertEqual(expected, colour.FIXTURE_BANDS)
        fixture = colour.make_end_to_end_fixture()
        self.assertEqual((colour.FIXTURE_BAND_HEIGHT * 10, colour.FIXTURE_WIDTH, 3), fixture.shape)
        self.assertTrue(np.isfinite(fixture).all())
        self.assertTrue(np.all((fixture >= 0.0) & (fixture <= 1.0)))
        categories = colour._fixture_categories()
        for band, name in enumerate(expected):
            rows = categories[
                band * colour.FIXTURE_BAND_HEIGHT:(band + 1) * colour.FIXTURE_BAND_HEIGHT
            ]
            self.assertTrue(np.all(rows == name), name)

    def test_product_fixture_is_linear_prophoto_not_encoded_p3(self):
        fixture = colour.make_end_to_end_fixture()
        converted = colour.p3_encoded_to_prophoto_linear(fixture)
        np.testing.assert_allclose(converted[0, 0], [0, 0, 0], atol=1e-12)
        np.testing.assert_allclose(converted[0, -1], [1, 1, 1], atol=2e-6)
        self.assertFalse(np.allclose(converted, fixture))

    def test_end_to_end_direct_and_product_full_are_separate_groups(self):
        engine = FakeEngine()
        recipe = bake.load_recipe(RECIPE)
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        output = Path(temporary.name)
        result = colour.run_end_to_end(engine, recipe, identity_lut(33), output_dir=output)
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
        self.assertEqual("partial", result.get("status"))
        product = result["product_full"]
        self.assertEqual("partial", product.get("status"))
        self.assertEqual("kodak_vision3_250d", product.get("film_stock"))
        self.assertEqual("kodak_2383", product.get("print_stock"))
        self.assertEqual(recipe["wire"]["grain_seed"], product.get("grain_seed"))
        self.assertEqual("balanced", product.get("auto_exposure_method"))
        self.assertIs(False, product.get("input_cctf_decoding"))
        self.assertIs(True, product.get("output_cctf_encoding"))
        self.assertEqual("pre-output-transform", product.get("stage"))
        self.assertFalse(product["output_transform"]["applied"])
        self.assertIsNone(product["output_transform"]["delta_e00"])
        reasons = " ".join(result.get("incomplete_reasons", []))
        self.assertIn("OutputTransformer", reasons)
        self.assertIn("Display P3", reasons)
        self.assertEqual(10, len(result["crop_files"]))
        self.assertEqual(
            [f"{name}_direct_lut_and_raw_product.npz" for name in colour.FIXTURE_BANDS],
            [Path(path).name for path in result["crop_files"]],
        )
        crop_path = Path(result["crop_files"][0])
        self.assertEqual("neutral_grayscale_direct_lut_and_raw_product.npz", crop_path.name)
        with np.load(output / crop_path) as crop:
            self.assertEqual({
                "input_display_p3_encoded", "direct_display_p3_encoded",
                "lut_display_p3_encoded", "product_prophoto_encoded_pre_output_transform",
            }, set(crop.files))

    def test_cli_product_full_resolved_mismatch_is_error_not_partial(self):
        parameters = (
            "film_stock", "print_stock", "input_color_space", "output_color_space",
            "input_cctf_decoding", "output_cctf_encoding", "grain_seed",
        )
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            preview = root / "synthetic-preview-test-only"
            bake.write_assets(
                preview, RECIPE, identity_lut(33).tobytes(), "unit-test-only-not-a-report",
            )
            recipe = bake.load_recipe(RECIPE)
            for parameter in parameters:
                with self.subTest(parameter=parameter):
                    output = root / f"output-{parameter}"
                    stderr = io.StringIO()
                    fake_module = SimpleNamespace(
                        Engine=lambda **kwargs: FakeEngine(bad_product_param=parameter),
                    )
                    with mock.patch.dict(sys.modules, {"spk_ctypes": fake_module}), \
                            mock.patch("sys.stderr", new=stderr):
                        status = colour.main([
                            "--library", "unit-test", "--resources", "unit-test",
                            "--recipe", str(RECIPE), "--preview", str(preview),
                            "--output", str(output), "--end-to-end",
                        ])
                    self.assertEqual(1, status)
                    self.assertIn(parameter, stderr.getvalue())
                    self.assertFalse((output / "report.json").exists())
            self.assertEqual("partial", colour.run_end_to_end(
                FakeEngine(), recipe, identity_lut(33),
            )["status"])

    def test_generate_report_binds_each_recipe_revision_and_material_lock(self):
        recipe_ids = [
            "original.daylight_250d", "original.portrait_400", "original.tungsten_500t",
        ]
        lock_path = RECIPE.parent / "materials.lock.json"
        expected_lock_sha = hashlib.sha256(lock_path.read_bytes()).hexdigest()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            preview = root / "synthetic-preview-test-only"
            for recipe_id in recipe_ids:
                recipe_path = RECIPE.parent / f"{recipe_id}.json"
                recipe = bake.load_recipe(recipe_path)
                bake.write_assets(
                    preview, recipe_path, identity_lut(33).tobytes(), "unit-test-only-not-a-report",
                )
                fake_module = SimpleNamespace(Engine=lambda **kwargs: FakeEngine())
                with mock.patch.dict(sys.modules, {"spk_ctypes": fake_module}), \
                        mock.patch.object(colour, "run_lut_only", return_value={"status": "complete"}):
                    report = colour.generate_report(
                        "unit-test", "unit-test", recipe_path, preview, root / "output", "lut-only",
                    )
                with self.subTest(recipe_id=recipe_id):
                    self.assertEqual(recipe_id, report.get("recipe_id"))
                    self.assertEqual(recipe["revision"], report.get("recipe_revision"))
                    self.assertEqual(expected_lock_sha, report.get("material_lock_sha256"))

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

    def test_cli_raw_product_partial_is_structured_and_nonzero(self):
        partial = {
            "status": "partial",
            "incomplete_reasons": [
                "real OutputTransformer and final Display P3 comparison are not implemented",
            ],
            "groups": {"end_to_end": {"status": "partial"}},
        }
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "report"
            stdout = io.StringIO()
            stderr = io.StringIO()
            with mock.patch.object(colour, "generate_report", return_value=partial), \
                    mock.patch("sys.stdout", new=stdout), mock.patch("sys.stderr", new=stderr):
                status = colour.main([
                    "--library", "unit-test", "--resources", "unit-test",
                    "--recipe", "unit-test", "--preview", "unit-test",
                    "--output", str(output), "--end-to-end",
                ])
            self.assertEqual(3, status)
            saved = json.loads((output / "report.json").read_text(encoding="utf-8"))
            self.assertEqual("partial", saved["status"])
            self.assertIn("partial:", stderr.getvalue())
            self.assertIn("OutputTransformer", stderr.getvalue())
            self.assertNotIn("ok:", stdout.getvalue())

    def test_cli_complete_lut_only_can_still_succeed(self):
        complete = {
            "status": "complete",
            "groups": {"lut_only": {"budget": {"passed": True}}},
        }
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "report"
            stdout = io.StringIO()
            with mock.patch.object(colour, "generate_report", return_value=complete), \
                    mock.patch("sys.stdout", new=stdout):
                status = colour.main([
                    "--library", "unit-test", "--resources", "unit-test",
                    "--recipe", "unit-test", "--preview", "unit-test",
                    "--output", str(output), "--lut-only",
                ])
            self.assertEqual(0, status)
            self.assertIn("ok:", stdout.getvalue())


if __name__ == "__main__":
    unittest.main()
