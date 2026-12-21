#!/usr/bin/env python3
from __future__ import annotations

import copy
import json
import tempfile
import unittest
from pathlib import Path

import recipe_catalog as recipes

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

ORIGINAL_WIRE = {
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
ORIGINAL_PREVIEW = {
    "grain_strength": 0.025,
    "halation_radius_px": 2,
    "halation_strength": 0.08,
    "halation_threshold": 0.72,
    "input_cctf_decoding": True,
    "input_color_space": "Display P3",
    "lut_size": 33,
    "output_cctf_encoding": True,
    "output_color_space": "Display P3",
    "seed": 250003,
}
EXPECTED_IDENTITIES = {
    "original.daylight_250d": (
        "日光 250D", 2, "kodak_vision3_250d", "kodak_2383", 250003),
    "original.portrait_400": (
        "人像 400", 1, "kodak_portra_400", "kodak_portra_endura", 400003),
    "original.tungsten_500t": (
        "灯光 500T", 1, "kodak_vision3_500t", "kodak_2383", 500003),
}
PROVENANCE = {
    "change_log": "CHANGELOG.md",
    "notice": "NOTICE.md",
    "profile_license": "CC BY-SA 4.0",
    "profile_modification": "none",
    "recipe_license": "CC BY-SA 4.0",
    "recipe_origin": "SpektraLab Phase 4 original LookRecipe",
}
TOP_LEVEL_KEYS = {
    "display_name", "id", "preview", "revision", "schema_version", "wire",
    *PROVENANCE,
}
STOCKS = {
    "kodak_vision3_250d",
    "kodak_portra_400",
    "kodak_portra_endura",
    "kodak_vision3_500t",
    "kodak_2383",
}


class RecipeCatalogTests(unittest.TestCase):
    def load_all(self) -> dict[str, dict]:
        return {
            recipe_id: recipes.load_recipe(RECIPE_DIR / f"{recipe_id}.json")
            for recipe_id in RECIPE_IDS
        }

    def test_catalog_is_the_exact_canonical_contract(self):
        expected = {
            "default_recipe_id": "original.daylight_250d",
            "recipe_ids": RECIPE_IDS,
            "schema_version": 1,
        }
        expected_raw = (
            b'{"default_recipe_id":"original.daylight_250d","recipe_ids":['
            b'"original.daylight_250d","original.portrait_400",'
            b'"original.tungsten_500t"],"schema_version":1}\n'
        )
        self.assertEqual(expected_raw, CATALOG.read_bytes())
        self.assertEqual(expected, recipes.load_catalog(CATALOG))

    def test_all_recipes_are_canonical_schema_v2_with_fixed_provenance(self):
        for recipe_id, recipe in self.load_all().items():
            with self.subTest(recipe_id=recipe_id):
                path = RECIPE_DIR / f"{recipe_id}.json"
                self.assertEqual(recipes.canonical_bytes(recipe), path.read_bytes())
                self.assertEqual(TOP_LEVEL_KEYS, set(recipe))
                self.assertEqual(2, recipe["schema_version"])
                self.assertEqual(recipe_id, recipe["id"])
                self.assertEqual(PROVENANCE, {
                    key: recipe[key] for key in PROVENANCE
                })

    def test_display_names_revisions_stock_pairs_and_seeds_are_fixed(self):
        for recipe_id, expected in EXPECTED_IDENTITIES.items():
            recipe = recipes.load_recipe(RECIPE_DIR / f"{recipe_id}.json")
            name, revision, film, paper, seed = expected
            with self.subTest(recipe_id=recipe_id):
                self.assertEqual(name, recipe["display_name"])
                self.assertEqual(revision, recipe["revision"])
                self.assertEqual(film, recipe["wire"]["film_stock"])
                self.assertEqual(paper, recipe["wire"]["print_stock"])
                self.assertEqual(seed, recipe["preview"]["seed"])

    def test_daylight_preserves_every_original_wire_and_preview_value(self):
        daylight = recipes.load_recipe(RECIPE_DIR / "original.daylight_250d.json")
        self.assertEqual(26, len(daylight["wire"]))
        self.assertEqual(10, len(daylight["preview"]))
        self.assertEqual(ORIGINAL_WIRE, daylight["wire"])
        self.assertEqual(ORIGINAL_PREVIEW, daylight["preview"])

    def test_new_recipes_change_only_the_declared_first_round_fields(self):
        loaded = self.load_all()
        daylight = loaded["original.daylight_250d"]
        for recipe_id in RECIPE_IDS[1:]:
            expected = copy.deepcopy(daylight)
            name, revision, film, paper, seed = EXPECTED_IDENTITIES[recipe_id]
            expected["id"] = recipe_id
            expected["display_name"] = name
            expected["revision"] = revision
            expected["wire"]["film_stock"] = film
            expected["wire"]["print_stock"] = paper
            expected["preview"]["seed"] = seed
            with self.subTest(recipe_id=recipe_id):
                self.assertEqual(expected, loaded[recipe_id])

    def test_loaders_reject_noncanonical_json(self):
        value = recipes.load_catalog(CATALOG)
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "pretty.json"
            path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
            for loader in (recipes.load_catalog, recipes.load_recipe):
                with self.subTest(loader=loader.__name__):
                    with self.assertRaisesRegex(ValueError, "canonical"):
                        loader(path)

    def test_notice_preserves_each_profile_attribution_and_citation(self):
        notice = (RECIPE_DIR / "NOTICE.md").read_text(encoding="utf-8")
        for stock in STOCKS:
            profile_path = ROOT / f"engine/resources/profiles/{stock}.json"
            profile = json.loads(profile_path.read_text(encoding="utf-8"))
            with self.subTest(stock=stock):
                self.assertIn(stock, notice)
                self.assertIn(profile["info"]["name"], notice)
                for key in ("copyright", "license", "citation"):
                    self.assertIn(profile["metadata"][key], notice)

    def test_changelog_marks_first_round_review_and_no_profile_modification(self):
        changelog = (RECIPE_DIR / "CHANGELOG.md").read_text(encoding="utf-8")
        self.assertIn("首轮配方／待真实样片目视评审", changelog)
        self.assertIn("Profile 修改：无", changelog)
        for recipe_id in RECIPE_IDS:
            self.assertIn(recipe_id, changelog)


if __name__ == "__main__":
    unittest.main()
