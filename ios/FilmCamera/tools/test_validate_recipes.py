#!/usr/bin/env python3
from __future__ import annotations

import copy
import hashlib
import io
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import numpy as np

import bake_preview_lut as bake
import recipe_materials as materials
import validate_recipes as validator

HERE = Path(__file__).resolve().parent
APP = HERE.parent
ROOT = APP.parents[1]
RECIPE_DIR = APP / "Resources/Recipes"
CATALOG = RECIPE_DIR / "catalog.json"
RECIPE_IDS = [
    "original.daylight_250d",
    "original.portrait_400",
    "original.tungsten_500t",
]
STOCKS = [
    "kodak_vision3_250d",
    "kodak_portra_400",
    "kodak_portra_endura",
    "kodak_vision3_500t",
    "kodak_2383",
]
PREVIEW_LENGTH = 431244
MINILAB_LENGTH = 3295528
MATERIAL_LOCK_SHA256 = "f8fe154ca43a34c8c388632bb0a02c1c89d08cb02e85b3b4c3bb964a958587f4"


def synthetic_preview_bytes(recipe_index: int) -> bytes:
    # Temporary non-identity test data only; never written to Resources/Preview.
    values = np.linspace(0.05, 0.95, 33 ** 3 * 3, dtype=np.float32)
    values = np.roll(values, recipe_index * 17).astype("<f4", copy=False)
    result = values.tobytes()
    assert len(result) == PREVIEW_LENGTH
    return result


def synthetic_rgba(frame: np.ndarray) -> np.ndarray:
    rgb = np.clip(np.rint(frame * 60000), 0, 65535).astype(np.uint16)
    alpha = np.full((*frame.shape[:2], 1), 65535, dtype=np.uint16)
    return np.concatenate((rgb, alpha), axis=-1)


class FakeSession:
    def __init__(self, engine, frame, delta, label):
        self.engine = engine
        self.frame = frame
        self.label = label
        self.reply = {"params": copy.deepcopy(delta)}
        if engine.bad_params == label:
            self.reply["params"]["output_color_space"] = "wrong-space"
        elif isinstance(engine.bad_params, tuple) and engine.bad_params[0] == label:
            self.reply["params"][engine.bad_params[1]] = "resolved-mismatch"

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False

    def render(self, tier):
        self.engine.tiers.append((self.label, tier))
        if self.engine.available_tier != tier:
            raise ValueError(
                f"engine provides only {self.engine.available_tier}; full render required")
        rgba = synthetic_rgba(self.frame)
        if self.engine.defect == (self.label, "alpha"):
            rgba[..., 3] = 65534
        elif self.engine.defect == (self.label, "shape"):
            rgba = rgba[..., :3]
        elif self.engine.defect == (self.label, "finite"):
            rgba = rgba.astype(np.float32)
            rgba[0, 0, 0] = np.nan
        return rgba, SimpleNamespace()


class FakeEngine:
    build_info = "synthetic-unit-test-double-not-a-shipping-benchmark"

    def __init__(self, *, available_tier="full", defect=None, bad_params=None):
        self.available_tier = available_tier
        self.defect = defect
        self.bad_params = bad_params
        self.opened = []
        self.tiers = []

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False

    def open(self, frame, delta):
        label = "atlas" if delta.get("lut_mode") is True else "product"
        self.opened.append((label, frame.copy(), copy.deepcopy(delta)))
        return FakeSession(self, frame, delta, label)


class RecipeValidationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.staging_temporary = tempfile.TemporaryDirectory()
        cls.resources = Path(cls.staging_temporary.name) / "EngineResources"
        materials.stage_resources(ROOT, "HEAD", cls.resources)

    @classmethod
    def tearDownClass(cls):
        cls.staging_temporary.cleanup()

    def make_preview(self, root: Path) -> Path:
        preview = root / "synthetic-preview-test-only"
        for index, recipe_id in enumerate(RECIPE_IDS):
            bake.write_assets(
                preview,
                RECIPE_DIR / f"{recipe_id}.json",
                synthetic_preview_bytes(index),
                "synthetic-preview-test-only",
            )
        return preview

    def test_catalog_rejects_duplicate_and_unknown_ids(self):
        original = json.loads(CATALOG.read_text(encoding="utf-8"))
        cases = {
            "duplicate": ["original.daylight_250d", *original["recipe_ids"]],
            "unknown": ["original.unknown", *original["recipe_ids"][1:]],
        }
        with tempfile.TemporaryDirectory() as temporary:
            recipes = Path(temporary) / "Recipes"
            shutil.copytree(RECIPE_DIR, recipes)
            for name, ids in cases.items():
                with self.subTest(name=name):
                    changed = dict(original, recipe_ids=ids)
                    path = recipes / "catalog.json"
                    path.write_bytes(materials.canonical_bytes(changed))
                    with self.assertRaisesRegex(ValueError, name):
                        validator.load_catalog_recipes(path)

    def test_catalog_rejects_unknown_default_and_noncanonical_recipe(self):
        original = json.loads(CATALOG.read_text(encoding="utf-8"))
        with tempfile.TemporaryDirectory() as temporary:
            recipes = Path(temporary) / "Recipes"
            shutil.copytree(RECIPE_DIR, recipes)
            path = recipes / "catalog.json"
            path.write_bytes(materials.canonical_bytes(
                dict(original, default_recipe_id="original.unknown")))
            with self.assertRaisesRegex(ValueError, "unknown"):
                validator.load_catalog_recipes(path)
            path.write_bytes(CATALOG.read_bytes())
            recipe_path = recipes / "original.daylight_250d.json"
            recipe_path.write_text(json.dumps(json.loads(
                recipe_path.read_text(encoding="utf-8")), indent=2) + "\n",
                encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "canonical"):
                validator.load_catalog_recipes(path)

    def test_recipe_rejects_every_non_finite_number_and_wire_key_drift(self):
        recipe = bake.load_recipe(RECIPE_DIR / "original.daylight_250d.json")
        for bad in (np.nan, np.inf, -np.inf):
            with self.subTest(non_finite=bad):
                changed = copy.deepcopy(recipe)
                changed["wire"]["exposure_compensation_ev"] = bad
                with self.assertRaisesRegex(ValueError, "finite"):
                    validator.validate_recipe(changed, recipe["id"])
        for name, mutate in {
            "missing": lambda wire: wire.pop("grain_seed"),
            "unknown": lambda wire: wire.update(unknown_parameter=1),
            "lut_mode": lambda wire: wire.update(lut_mode=True),
        }.items():
            with self.subTest(wire=name):
                changed = copy.deepcopy(recipe)
                mutate(changed["wire"])
                with self.assertRaisesRegex(ValueError, "wire"):
                    validator.validate_recipe(changed, recipe["id"])

    def test_recipe_exact_schema_preview_provenance_and_license(self):
        recipe = bake.load_recipe(RECIPE_DIR / "original.daylight_250d.json")
        cases = {
            "schema": lambda value: value.update(schema_version=1),
            "preview_keys": lambda value: value["preview"].update(unknown=1),
            "display_p3": lambda value: value["preview"].update(input_color_space="sRGB"),
            "lut_size": lambda value: value["preview"].update(lut_size=65),
            "seed": lambda value: value["preview"].update(seed=1),
            "license": lambda value: value.update(recipe_license="MIT"),
            "provenance": lambda value: value.update(profile_modification="cleaned"),
        }
        for name, mutate in cases.items():
            with self.subTest(case=name):
                changed = copy.deepcopy(recipe)
                mutate(changed)
                with self.assertRaises(ValueError):
                    validator.validate_recipe(changed, recipe["id"])

    def test_profile_shape_contract_supports_n_and_rejects_ragged_arrays(self):
        path = self.resources / "profiles/kodak_portra_400.json"
        profile = json.loads(path.read_text(encoding="utf-8"))
        data = profile["data"]
        mutations = {
            "wavelengths_81": lambda value: value["wavelengths"].pop(),
            "log_sensitivity_81x3": lambda value: value["log_sensitivity"][0].pop(),
            "channel_density_81x3": lambda value: value["channel_density"].pop(),
            "base_density_81": lambda value: value["base_density"].pop(),
            "midscale_81": lambda value: value["midscale_neutral_density"].pop(),
            "density_curves_nx3": lambda value: value["density_curves"][0].pop(),
            "density_layers_nx3x3": lambda value: value["density_curves_layers"][0][0].pop(),
            "n_mismatch": lambda value: value["log_exposure"].pop(),
        }
        for name, mutate in mutations.items():
            with self.subTest(shape=name):
                changed = copy.deepcopy(profile)
                mutate(changed["data"])
                with self.assertRaisesRegex(ValueError, "shape|81|N"):
                    validator.validate_profile_data(changed, "kodak_portra_400")

        small = copy.deepcopy(profile)
        small["data"]["log_exposure"] = data["log_exposure"][:2]
        small["data"]["density_curves"] = data["density_curves"][:2]
        small["data"]["density_curves_layers"] = data["density_curves_layers"][:2]
        validator.validate_profile_data(small, "kodak_portra_400")

    def test_profile_null_whitelist_is_exact_and_inf_is_rejected(self):
        portra = json.loads((self.resources / "profiles/kodak_portra_400.json").read_text(
            encoding="utf-8"))
        for field in ("channel_density", "base_density", "midscale_neutral_density"):
            with self.subTest(portra_allowed=field):
                changed = copy.deepcopy(portra)
                value = changed["data"][field]
                if field == "channel_density":
                    value[10][0] = None
                else:
                    value[10] = None
                validator.validate_profile_data(changed, "kodak_portra_400")
        for field in ("log_sensitivity", "density_curves", "density_curves_layers"):
            with self.subTest(portra_rejected=field):
                changed = copy.deepcopy(portra)
                if field == "log_sensitivity":
                    changed["data"][field][0][0] = None
                elif field == "density_curves":
                    changed["data"][field][0][0] = None
                else:
                    changed["data"][field][0][0][0] = None
                with self.assertRaisesRegex(ValueError, "null"):
                    validator.validate_profile_data(changed, "kodak_portra_400")

        endura = json.loads((self.resources / "profiles/kodak_portra_endura.json").read_text(
            encoding="utf-8"))
        endura["data"]["base_density"][0] = None
        with self.assertRaisesRegex(ValueError, "null"):
            validator.validate_profile_data(endura, "kodak_portra_endura")
        portra["data"]["log_sensitivity"][0][0] = np.inf
        with self.assertRaisesRegex(ValueError, "finite"):
            validator.validate_profile_data(portra, "kodak_portra_400")

    def test_vision3_and_2383_reject_additional_null_in_non_whitelisted_field(self):
        for stock in ("kodak_vision3_250d", "kodak_vision3_500t", "kodak_2383"):
            with self.subTest(stock=stock):
                self.assertNotIn("log_sensitivity", validator.PROFILE_NULL_WHITELIST[stock])
                profile = json.loads((self.resources / f"profiles/{stock}.json").read_text(
                    encoding="utf-8"))
                profile["data"]["log_sensitivity"][0][0] = None
                with self.assertRaisesRegex(ValueError, f"{stock}.*null"):
                    validator.validate_profile_data(profile, stock)

    def test_all_five_real_profiles_validate_without_changing_sha(self):
        for stock in STOCKS:
            with self.subTest(stock=stock):
                path = self.resources / f"profiles/{stock}.json"
                before = hashlib.sha256(path.read_bytes()).hexdigest()
                validator.validate_profile(path, stock)
                after = hashlib.sha256(path.read_bytes()).hexdigest()
                self.assertEqual(before, after)

    def copy_minilab_fixture(self, root: Path) -> Path:
        resources = root / "resources"
        for stock in ("kodak_portra_400", "kodak_portra_endura"):
            source = self.resources / f"profiles/{stock}.json"
            target = resources / f"profiles/{stock}.json"
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, target)
        shutil.copytree(self.resources / "minilab", resources / "minilab")
        return resources

    def test_portra_minilab_has_two_65_cubed_tables_with_fnv(self):
        index = validator.validate_minilab(self.resources)
        entries = index["pairs"]["kodak_portra_400|kodak_portra_endura"]
        self.assertEqual({"sRGB", "ProPhoto RGB"}, set(entries))
        for entry in entries.values():
            path = self.resources / "minilab" / entry["file"]
            self.assertEqual(MINILAB_LENGTH, path.stat().st_size)
            self.assertEqual(65, entry["side"])
            self.assertEqual(validator.fnv1a64(path.read_bytes()), entry["hash"])

    def test_minilab_rejects_bad_length_fnv_side_identity_and_non_finite_payload(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            resources = self.copy_minilab_fixture(root)
            index_path = resources / "minilab/index.json"
            original_index = index_path.read_bytes()
            table_path = resources / "minilab/kodak_portra_400__kodak_portra_endura.lut3d"
            original_table = table_path.read_bytes()

            table_path.write_bytes(original_table[:-1])
            with self.assertRaisesRegex(ValueError, "length"):
                validator.validate_minilab(resources)
            changed = bytearray(original_table)
            changed[-1] ^= 1
            table_path.write_bytes(changed)
            with self.assertRaisesRegex(ValueError, "FNV|hash"):
                validator.validate_minilab(resources)

            index = json.loads(original_index)
            entry = index["pairs"]["kodak_portra_400|kodak_portra_endura"]["sRGB"]
            entry["side"] = 33
            index_path.write_text(json.dumps(index), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "side"):
                validator.validate_minilab(resources)
            index = json.loads(original_index)
            entry = index["pairs"]["kodak_portra_400|kodak_portra_endura"]["sRGB"]
            entry["film_hash"] = "0" * 16
            table_path.write_bytes(original_table)
            index_path.write_text(json.dumps(index), encoding="utf-8")
            saved_entry = json.loads(index_path.read_text(encoding="utf-8"))[
                "pairs"]["kodak_portra_400|kodak_portra_endura"]["sRGB"]
            self.assertEqual(65, saved_entry["side"])
            self.assertEqual("0" * 16, saved_entry["film_hash"])
            with self.assertRaisesRegex(ValueError, "film_hash Profile identity mismatch"):
                validator.validate_minilab(resources)

            index = json.loads(original_index)
            entry = index["pairs"]["kodak_portra_400|kodak_portra_endura"]["sRGB"]
            changed = bytearray(original_table)
            changed[28:32] = np.float32(np.nan).tobytes()
            entry["hash"] = validator.fnv1a64(changed)
            table_path.write_bytes(changed)
            index_path.write_text(json.dumps(index), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "finite"):
                validator.validate_minilab(resources)

    def test_static_check_never_imports_engine(self):
        with tempfile.TemporaryDirectory() as temporary:
            preview = self.make_preview(Path(temporary))
            with mock.patch.dict(sys.modules, {"spk_ctypes": None}), \
                    mock.patch("sys.stdout", new_callable=io.StringIO):
                result = validator.main([
                    "check", "--catalog", str(CATALOG),
                    "--resources", str(self.resources), "--preview", str(preview),
                ])
            self.assertEqual(0, result)

    def test_empty_preview_fails_without_creating_or_loading_anything(self):
        with tempfile.TemporaryDirectory() as temporary:
            preview = Path(temporary) / "empty-preview"
            preview.mkdir()
            before = list(preview.iterdir())
            with mock.patch.dict(sys.modules, {"spk_ctypes": None}):
                with self.assertRaisesRegex(ValueError, "missing preview"):
                    validator.check(CATALOG, self.resources, preview)
            self.assertEqual(before, list(preview.iterdir()))

    def test_benchmark_recipe_uses_two_full_renders_fixed_seeds_and_writes_json(self):
        recipe = bake.load_recipe(RECIPE_DIR / "original.portrait_400.json")
        engine = FakeEngine()
        with tempfile.TemporaryDirectory() as temporary:
            report = validator.benchmark_recipe(
                engine, RECIPE_DIR / "original.portrait_400.json", Path(temporary))
            self.assertEqual(["atlas", "product"], [label for label, _, _ in engine.opened])
            self.assertEqual([("atlas", "full"), ("product", "full")], engine.tiers)
            atlas_delta = engine.opened[0][2]
            product_delta = engine.opened[1][2]
            self.assertEqual(bake.bake_delta(recipe), atlas_delta)
            expected_product = dict(recipe["wire"], grain_seed=recipe["preview"]["seed"])
            self.assertEqual(expected_product, product_delta)
            self.assertNotIn("lut_mode", product_delta)
            self.assertEqual(33, engine.opened[0][1].shape[0])
            self.assertEqual(engine.opened[0][1].shape, engine.opened[1][1].shape)
            destination = Path(temporary) / "report.json"
            self.assertTrue(destination.is_file())
            loaded = json.loads(destination.read_text(encoding="utf-8"))
            self.assertEqual(report, loaded)
            self.assertEqual(MATERIAL_LOCK_SHA256, loaded.get("material_lock_sha256"))
            self.assertEqual(recipe["preview"]["seed"], loaded["product_full"]["seed"])
            self.assertEqual(1, loaded["atlas"]["seed"])
            self.assertEqual("full", loaded["atlas"]["tier"])
            self.assertEqual("full", loaded["product_full"]["tier"])
            self.assertTrue(loaded["atlas"]["rgb_finite"])
            self.assertTrue(loaded["product_full"]["opaque"])

    def test_benchmark_rejects_live_only_non_opaque_non_finite_and_bad_rgba(self):
        cases = {
            "live_only": (FakeEngine(available_tier="live"), "full"),
            "atlas_alpha": (FakeEngine(defect=("atlas", "alpha")), "opaque"),
            "product_alpha": (FakeEngine(defect=("product", "alpha")), "opaque"),
            "atlas_finite": (FakeEngine(defect=("atlas", "finite")), "finite"),
            "product_finite": (FakeEngine(defect=("product", "finite")), "finite"),
            "rgba": (FakeEngine(defect=("product", "shape")), "RGBA|shape"),
        }
        for name, (engine, message) in cases.items():
            with self.subTest(case=name), tempfile.TemporaryDirectory() as temporary:
                with self.assertRaisesRegex(ValueError, message):
                    validator.benchmark_recipe(
                        engine, RECIPE_DIR / "original.daylight_250d.json", Path(temporary))
                self.assertFalse((Path(temporary) / "report.json").exists())
                self.assertNotIn(("atlas", "live"), engine.tiers)
                self.assertNotIn(("product", "live"), engine.tiers)

    def test_benchmark_rejects_each_unresolved_stock_colour_cctf_and_seed(self):
        parameters = (
            "film_stock", "print_stock", "input_color_space", "output_color_space",
            "input_cctf_decoding", "output_cctf_encoding", "grain_seed",
        )
        for parameter in parameters:
            with self.subTest(parameter=parameter), tempfile.TemporaryDirectory() as temporary:
                engine = FakeEngine(bad_params=("product", parameter))
                with self.assertRaisesRegex(
                        ValueError, f"resolved params mismatch for {parameter}"):
                    validator.benchmark_recipe(
                        engine, RECIPE_DIR / "original.daylight_250d.json", Path(temporary))

    def test_benchmark_rejects_material_lock_removed_or_tampered_after_static_check(self):
        for mutation in ("missing", "tampered"):
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                recipes = root / "Recipes"
                shutil.copytree(RECIPE_DIR, recipes)
                preview = self.make_preview(root)
                output = root / "benchmark-output"

                def engine_factory(**kwargs):
                    lock_path = recipes / "materials.lock.json"
                    if mutation == "missing":
                        lock_path.unlink()
                    else:
                        lock_path.write_bytes(b"{}\n")
                    return FakeEngine()

                fake_module = SimpleNamespace(Engine=engine_factory)
                stderr = io.StringIO()
                with mock.patch.dict(sys.modules, {"spk_ctypes": fake_module}), \
                        mock.patch("sys.stderr", new=stderr):
                    result = validator.main([
                        "benchmark", "--catalog", str(recipes / "catalog.json"),
                        "--resources", str(self.resources), "--preview", str(preview),
                        "--library", "synthetic.dylib", "--output", str(output),
                    ])
                self.assertEqual(1, result)
                self.assertIn("material", stderr.getvalue())
                self.assertEqual([], list(output.rglob("report.json")))

    def test_benchmark_command_loads_library_and_writes_three_reports(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            preview = self.make_preview(root)
            output = root / "benchmark-output"
            engines = []

            def engine_factory(**kwargs):
                self.assertEqual({"library": "synthetic.dylib", "resources": str(self.resources)}, kwargs)
                engine = FakeEngine()
                engines.append(engine)
                return engine

            fake_module = SimpleNamespace(Engine=engine_factory)
            with mock.patch.dict(sys.modules, {"spk_ctypes": fake_module}), \
                    mock.patch("sys.stdout", new_callable=io.StringIO):
                result = validator.main([
                    "benchmark", "--catalog", str(CATALOG),
                    "--resources", str(self.resources), "--preview", str(preview),
                    "--library", "synthetic.dylib", "--output", str(output),
                ])
            self.assertEqual(0, result)
            self.assertEqual(1, len(engines))
            for recipe_id in RECIPE_IDS:
                with self.subTest(recipe_id=recipe_id):
                    report = output / recipe_id / "report.json"
                    self.assertTrue(report.is_file(), report)
                    persisted = json.loads(report.read_text(encoding="utf-8"))
                    self.assertEqual(MATERIAL_LOCK_SHA256, persisted.get("material_lock_sha256"))
                    self.assertEqual("full", persisted["product_full"]["tier"])


if __name__ == "__main__":
    unittest.main()
