#!/usr/bin/env python3
from __future__ import annotations

import copy
import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import numpy as np

HERE = Path(__file__).resolve().parent
RECIPE = HERE.parent / "Resources/Recipes/original.daylight_250d.json"
TOOL = HERE / "bake_preview_lut.py"

try:
    import bake_preview_lut as bake
except ModuleNotFoundError as exc:
    if exc.name != "bake_preview_lut":
        raise
    bake = None


def synthetic_lut_bytes() -> bytes:
    # Deterministic, deliberately non-identity data for temporary test assets.
    table = np.linspace(0.05, 0.95, 33 ** 3 * 3, dtype=np.float32)
    return table.reshape(33, 33, 33, 3).astype("<f4", copy=False).tobytes()


def synthetic_render(frame: np.ndarray) -> np.ndarray:
    rgb = np.clip(np.rint(frame * 60000), 0, 65535).astype(np.uint16)
    alpha = np.full((*frame.shape[:2], 1), 65535, dtype=np.uint16)
    return np.concatenate((rgb, alpha), axis=-1)


class FakeSession:
    def __init__(self, engine, frame, delta):
        self.engine = engine
        self.frame = frame
        self.reply = {"params": copy.deepcopy(delta)}
        if engine.bad_params:
            self.reply["params"]["output_color_space"] = "wrong-space"

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False

    def render(self, tier):
        self.engine.tiers.append(tier)
        result = synthetic_render(self.frame)
        if self.engine.bad_direct and self.frame.shape == (8, 8, 3):
            result = result.copy()
            result[4, 4, 0] ^= 1
        return result, SimpleNamespace()


class FakeEngine:
    build_info = "fake-shipping-build"

    def __init__(self, bad_direct=False, bad_params=False):
        self.bad_direct = bad_direct
        self.bad_params = bad_params
        self.opened = []
        self.tiers = []

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False

    def open(self, frame, delta):
        self.opened.append((frame.copy(), copy.deepcopy(delta)))
        return FakeSession(self, frame, delta)


class PreviewBakeTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(bake, "bake_preview_lut module is missing")

    def test_atlas_maps_rgb_to_expected_cells(self):
        atlas = bake.make_atlas(33)
        self.assertEqual(atlas.shape, (33, 1089, 3))
        self.assertEqual(atlas.dtype, np.float32)
        self.assertTrue(atlas.flags.c_contiguous)
        np.testing.assert_array_equal(atlas[0, 0], [0, 0, 0])
        np.testing.assert_array_equal(atlas[0, 32], [1, 0, 0])
        np.testing.assert_array_equal(atlas[0, 33], [0, 0, 1 / 32])
        np.testing.assert_array_equal(atlas[32, 1088], [1, 1, 1])

    def test_rgba16_atlas_becomes_b_g_r_fastest_table(self):
        rgba = np.zeros((33, 1089, 4), dtype=np.uint16)
        rgba[7, 2 * 33 + 5, :3] = [50000, 30000, 10000]
        rgba[..., 3] = 65535
        table = bake.atlas_to_lut(rgba, 33)
        self.assertEqual(table.shape, (33, 33, 33, 3))
        self.assertEqual(table.dtype, np.dtype("<f4"))
        self.assertTrue(table.flags.c_contiguous)
        np.testing.assert_allclose(
            table[2, 7, 5],
            np.array([50000, 30000, 10000], dtype=np.float32) / 65535,
        )
        rgba[1, 2 * 33 + 3, :3] = [100, 200, 300]
        table = bake.atlas_to_lut(rgba, 33)
        np.testing.assert_allclose(
            table[2, 1, 3],
            np.array([100, 200, 300], dtype=np.float32) / 65535,
        )
        self.assertEqual(float(table[2, 1, 4, 0]), 0.0)

    def test_atlas_to_lut_rejects_wrong_shape_and_transparency(self):
        with self.assertRaisesRegex(ValueError, "atlas"):
            bake.atlas_to_lut(np.zeros((1, 4, 4), dtype=np.uint16), 33)
        rgba = np.zeros((33, 1089, 4), dtype=np.uint16)
        rgba[..., 3] = 65535
        rgba[7, 71, 3] = 65534
        with self.assertRaisesRegex(ValueError, "opaque"):
            bake.atlas_to_lut(rgba, 33)

    def test_bake_delta_preserves_wire_and_only_adds_preview_overrides(self):
        recipe = bake.load_recipe(RECIPE)
        original = copy.deepcopy(recipe)
        expected = dict(recipe["wire"])
        expected.update({
            "input_color_space": "Display P3",
            "input_cctf_decoding": True,
            "output_color_space": "Display P3",
            "output_cctf_encoding": True,
            "lut_mode": True,
        })
        self.assertEqual(expected, bake.bake_delta(recipe))
        self.assertEqual(original, recipe)

    def test_render_full_requires_full_rgba_and_resolved_params(self):
        recipe = bake.load_recipe(RECIPE)
        atlas = bake.make_atlas(33)
        engine = FakeEngine()
        rgba, resolved = bake.render_full(engine, atlas, bake.bake_delta(recipe))
        self.assertEqual((33, 1089, 4), rgba.shape)
        self.assertEqual(["full"], engine.tiers)
        self.assertEqual("kodak_vision3_250d", resolved["film_stock"])
        self.assertEqual("Display P3", resolved["input_color_space"])
        self.assertIs(True, resolved["input_cctf_decoding"])
        with self.assertRaisesRegex(ValueError, "output_color_space"):
            bake.render_full(FakeEngine(bad_params=True), atlas, bake.bake_delta(recipe))

    def test_recipe_hash_uses_canonical_raw_bytes(self):
        recipe = bake.load_recipe(RECIPE)
        raw = bake.canonical_recipe_bytes(recipe)
        self.assertEqual(raw, RECIPE.read_bytes())
        self.assertEqual(hashlib.sha256(raw).hexdigest(), bake.recipe_sha256(raw))

    def test_noncanonical_recipe_is_rejected(self):
        raw = json.dumps(json.loads(RECIPE.read_text(encoding="utf-8")), indent=2).encode()
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "recipe.json"
            path.write_bytes(raw)
            with self.assertRaisesRegex(ValueError, "canonical"):
                bake.load_recipe(path)
        with self.assertRaisesRegex(ValueError, "canonical"):
            bake.recipe_sha256(raw)

    def test_manifest_is_exact_and_binds_recipe_lut_and_build(self):
        recipe = bake.load_recipe(RECIPE)
        raw = RECIPE.read_bytes()
        data = synthetic_lut_bytes()
        actual = bake.make_manifest(recipe, raw, data, "shipping-test-build")
        expected = {
            "format": "spektralab.preview.rgb3d.v1",
            "recipe_id": "original.daylight_250d",
            "recipe_revision": 2,
            "recipe_sha256": hashlib.sha256(raw).hexdigest(),
            "lut_file": "original.daylight_250d.rgba32f",
            "lut_sha256": hashlib.sha256(data).hexdigest(),
            "lut_size": 33,
            "data_type": "float32",
            "endianness": "little",
            "channel_order": "RGB",
            "axis_order": "z=B,y=G,x=R; R fastest",
            "atlas_layout": "x=B*33+R,y=G",
            "bake_tier": "full",
            "bake_overrides": {
                "lut_mode": True,
                "input_color_space": "Display P3",
                "input_cctf_decoding": True,
                "output_color_space": "Display P3",
                "output_cctf_encoding": True,
            },
            "preview_seed": 250003,
            "grain_strength": 0.025,
            "halation_threshold": 0.72,
            "halation_strength": 0.08,
            "halation_radius_px": 2,
            "engine_build_info": "shipping-test-build",
            "asset_license": "CC BY-SA 4.0",
        }
        self.assertEqual(expected, actual)

    def test_wrong_length_non_finite_and_hash_are_rejected(self):
        recipe = bake.load_recipe(RECIPE)
        data = synthetic_lut_bytes()
        manifest = bake.make_manifest(recipe, RECIPE.read_bytes(), data, "test")
        with self.assertRaisesRegex(ValueError, "length"):
            bake.validate_lut_bytes(b"short", manifest)

        bad = np.full(33 ** 3 * 3, np.nan, dtype="<f4").tobytes()
        nan_manifest = bake.make_manifest(recipe, RECIPE.read_bytes(), bad, "test")
        with self.assertRaisesRegex(ValueError, "finite"):
            bake.validate_lut_bytes(bad, nan_manifest)

        wrong_hash = dict(manifest, lut_sha256="0" * 64)
        with self.assertRaisesRegex(ValueError, "sha256"):
            bake.validate_lut_bytes(data, wrong_hash)

    def test_write_then_check_accepts_complete_temporary_assets(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "assets"
            data = synthetic_lut_bytes()
            bake.write_assets(output, RECIPE, data, "test-build")
            manifest = bake.check_assets(RECIPE, output)
            self.assertEqual(hashlib.sha256(data).hexdigest(), manifest["lut_sha256"])
            self.assertEqual(data, (output / manifest["lut_file"]).read_bytes())
            self.assertEqual(2, len(list(output.iterdir())))

    def test_check_rejects_missing_and_corrupt_assets(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "assets"
            with self.assertRaisesRegex(ValueError, "missing preview manifest"):
                bake.check_assets(RECIPE, output)
            data = synthetic_lut_bytes()
            bake.write_assets(output, RECIPE, data, "test-build")
            manifest_path = output / "original.daylight_250d.json"
            lut_path = output / "original.daylight_250d.rgba32f"
            valid_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

            corruptions = {
                "recipe_sha256": lambda m: m.update(recipe_sha256="0" * 64),
                "axis_order": lambda m: m.update(axis_order="wrong"),
                "bake_override": lambda m: m["bake_overrides"].update(lut_mode=False),
                "preview_parameter": lambda m: m.update(preview_seed=1),
                "extra_field": lambda m: m.update(unexpected=True),
                "missing_field": lambda m: m.pop("grain_strength"),
            }
            for name, corrupt in corruptions.items():
                with self.subTest(name=name):
                    changed = copy.deepcopy(valid_manifest)
                    corrupt(changed)
                    manifest_path.write_text(json.dumps(changed), encoding="utf-8")
                    with self.assertRaises(ValueError):
                        bake.check_assets(RECIPE, output)
            manifest_path.write_bytes(json.dumps(valid_manifest).encode())

            changed_data = bytearray(data)
            changed_data[100] ^= 1
            lut_path.write_bytes(changed_data)
            with self.assertRaisesRegex(ValueError, "sha256"):
                bake.check_assets(RECIPE, output)
            lut_path.write_bytes(data)
            lut_path.unlink()
            with self.assertRaisesRegex(ValueError, "missing preview LUT"):
                bake.check_assets(RECIPE, output)

    def test_invalid_write_preserves_existing_assets_and_leaves_no_temporary_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            bake.write_assets(output, RECIPE, synthetic_lut_bytes(), "test-build")
            before = {path.name: path.read_bytes() for path in output.iterdir()}
            with self.assertRaisesRegex(ValueError, "length"):
                bake.write_assets(output, RECIPE, b"invalid", "test-build")
            after = {path.name: path.read_bytes() for path in output.iterdir()}
            self.assertEqual(before, after)

    def test_check_cli_empty_output_fails_without_engine_arguments(self):
        with tempfile.TemporaryDirectory() as temporary:
            completed = subprocess.run(
                [sys.executable, str(TOOL), "--recipe", str(RECIPE),
                 "--output", temporary, "--check"],
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertNotEqual(0, completed.returncode)
            self.assertIn("missing preview manifest", completed.stderr)
            self.assertEqual([], list(Path(temporary).iterdir()))

    def test_verify_pointwise_checks_eight_full_tier_uniform_renders(self):
        engine = FakeEngine()
        atlas = bake.make_atlas(33)
        baked = synthetic_render(atlas)
        bake.verify_pointwise(engine, atlas, baked, bake.bake_delta(bake.load_recipe(RECIPE)))
        self.assertEqual(8, len(engine.opened))
        self.assertEqual(["full"] * 8, engine.tiers)
        self.assertTrue(all(frame.shape == (8, 8, 3) for frame, _ in engine.opened))

        baked = baked.copy()
        baked[7, 11 * 33 + 5, 0] ^= 1
        with self.assertRaisesRegex(AssertionError, "mixed_1"):
            bake.verify_pointwise(engine, atlas, baked, bake.bake_delta(bake.load_recipe(RECIPE)))

    def test_bake_and_write_uses_engine_and_does_not_install_failed_pointwise(self):
        for bad_direct in (False, True):
            with self.subTest(bad_direct=bad_direct), tempfile.TemporaryDirectory() as temporary:
                output = Path(temporary) / "assets"
                engine = FakeEngine(bad_direct=bad_direct)
                arguments = {}

                def engine_factory(**kwargs):
                    arguments.update(kwargs)
                    return engine

                fake_module = SimpleNamespace(Engine=engine_factory)
                with mock.patch.dict(sys.modules, {"spk_ctypes": fake_module}):
                    if bad_direct:
                        with self.assertRaisesRegex(AssertionError, "black"):
                            bake.bake_and_write("fake.dylib", "fake-resources", RECIPE, output)
                        self.assertFalse(output.exists())
                    else:
                        bake.bake_and_write("fake.dylib", "fake-resources", RECIPE, output)
                        bake.check_assets(RECIPE, output)
                self.assertEqual({"library": "fake.dylib", "resources": "fake-resources"}, arguments)
                expected_renders = 2 if bad_direct else 9
                self.assertEqual(["full"] * expected_renders, engine.tiers)
                self.assertTrue(all(delta["lut_mode"] is True for _, delta in engine.opened))


    def test_second_replace_failure_restores_old_pair_and_preserves_other_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            old_data = synthetic_lut_bytes()
            bake.write_assets(output, RECIPE, old_data, "old-build")
            lut_path = output / "original.daylight_250d.rgba32f"
            manifest_path = output / "original.daylight_250d.json"
            old_manifest = manifest_path.read_bytes()
            other = output / "another-recipe.json"
            other.write_bytes(b"do not touch")
            new_data = np.full(33 ** 3 * 3, 0.125, dtype="<f4").tobytes()
            real_replace = bake.os.replace
            calls = 0

            def fail_second_replace(source, destination):
                nonlocal calls
                calls += 1
                if calls == 2:
                    raise OSError("injected second replace failure")
                return real_replace(source, destination)

            with mock.patch.object(bake.os, "replace", new=fail_second_replace):
                with self.assertRaisesRegex(OSError, "injected second replace"):
                    bake.write_assets(output, RECIPE, new_data, "new-build")

            self.assertEqual(old_data, lut_path.read_bytes())
            self.assertEqual(old_manifest, manifest_path.read_bytes())
            self.assertEqual(b"do not touch", other.read_bytes())
            self.assertEqual("old-build", bake.check_assets(RECIPE, output)["engine_build_info"])
            self.assertEqual(3, calls, "the third replace should restore the old LUT")
            self.assertEqual([], [path for path in output.iterdir() if path.suffix == ".tmp"])

    def test_failed_first_write_leaves_no_partial_assets(self):
        for fail_at in (1, 2):
            with self.subTest(fail_at=fail_at), tempfile.TemporaryDirectory() as temporary:
                output = Path(temporary) / "assets"
                real_replace = bake.os.replace
                calls = 0

                def fail_selected_replace(source, destination):
                    nonlocal calls
                    calls += 1
                    if calls == fail_at:
                        raise OSError(f"injected replace {fail_at} failure")
                    return real_replace(source, destination)

                with mock.patch.object(bake.os, "replace", new=fail_selected_replace):
                    with self.assertRaisesRegex(OSError, f"injected replace {fail_at}"):
                        bake.write_assets(output, RECIPE, synthetic_lut_bytes(), "new-build")
                self.assertEqual([], list(output.iterdir()))

    def test_rollback_failure_reports_both_manual_recovery_paths(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            bake.write_assets(output, RECIPE, synthetic_lut_bytes(), "old-build")
            lut_path = output / "original.daylight_250d.rgba32f"
            manifest_path = output / "original.daylight_250d.json"
            real_replace = bake.os.replace
            calls = 0

            def fail_replace_and_rollback(source, destination):
                nonlocal calls
                calls += 1
                if calls == 2:
                    raise OSError("injected second replace failure")
                if calls == 3:
                    raise OSError("injected rollback failure")
                return real_replace(source, destination)

            with mock.patch.object(bake.os, "replace", new=fail_replace_and_rollback):
                with self.assertRaises(RuntimeError) as caught:
                    bake.write_assets(
                        output, RECIPE,
                        np.full(33 ** 3 * 3, 0.125, dtype="<f4").tobytes(),
                        "new-build",
                    )
            message = str(caught.exception)
            self.assertIn("manual recovery", message)
            self.assertIn("injected second replace failure", message)
            self.assertIn("injected rollback failure", message)
            self.assertIn(str(lut_path), message)
            self.assertIn(str(manifest_path), message)

    def test_cleanup_failure_does_not_mask_replace_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            real_unlink = Path.unlink

            def fail_temporary_cleanup(path, *args, **kwargs):
                if path.suffix == ".tmp":
                    raise OSError("injected cleanup failure")
                return real_unlink(path, *args, **kwargs)

            with mock.patch.object(bake.os, "replace",
                                   side_effect=OSError("original replace failure")), \
                    mock.patch.object(Path, "unlink", new=fail_temporary_cleanup):
                with self.assertRaisesRegex(OSError, "original replace failure"):
                    bake.write_assets(output, RECIPE, synthetic_lut_bytes(), "new-build")
            self.assertFalse((output / "original.daylight_250d.rgba32f").exists())
            self.assertFalse((output / "original.daylight_250d.json").exists())


if __name__ == "__main__":
    unittest.main()
