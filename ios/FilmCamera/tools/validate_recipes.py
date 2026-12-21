#!/usr/bin/env python3
"""Strictly validate film recipes and benchmark their real full-render paths.

The check command is data-only and never imports the engine. The benchmark
command loads the shipping ctypes Engine only after every static asset passes.
No command creates, repairs, or substitutes preview LUT assets.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import sys
import time
from pathlib import Path

import numpy as np

import bake_preview_lut as bake
import recipe_materials as materials
from recipe_catalog import load_catalog, load_recipe

PREVIEW_LUT_BYTES = 431244  # 33^3 * RGB * little-endian float32
MINILAB_TABLE_BYTES = 3295528  # 28-byte header + 65^3 * RGB * float32
MINILAB_SIDE = 65
MINILAB_PAIR = "kodak_portra_400|kodak_portra_endura"
MINILAB_FILES = {
    "sRGB": "kodak_portra_400__kodak_portra_endura.lut3d",
    "ProPhoto RGB": "kodak_portra_400__kodak_portra_endura_pp.lut3d",
}

EXPECTED_RECIPE_ORDER = [
    "original.daylight_250d",
    "original.portrait_400",
    "original.tungsten_500t",
]
EXPECTED_RECIPE_SPECS = {
    "original.daylight_250d": {
        "display_name": "日光 250D", "revision": 2,
        "film_stock": "kodak_vision3_250d", "print_stock": "kodak_2383",
        "seed": 250003,
    },
    "original.portrait_400": {
        "display_name": "人像 400", "revision": 1,
        "film_stock": "kodak_portra_400", "print_stock": "kodak_portra_endura",
        "seed": 400003,
    },
    "original.tungsten_500t": {
        "display_name": "灯光 500T", "revision": 1,
        "film_stock": "kodak_vision3_500t", "print_stock": "kodak_2383",
        "seed": 500003,
    },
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
COMMON_WIRE = {
    "product_defaults": True,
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
COMMON_PREVIEW = {
    "grain_strength": 0.025,
    "halation_radius_px": 2,
    "halation_strength": 0.08,
    "halation_threshold": 0.72,
    "input_cctf_decoding": True,
    "input_color_space": "Display P3",
    "lut_size": 33,
    "output_cctf_encoding": True,
    "output_color_space": "Display P3",
}

# Null is the JSON spelling of measured missing data, which the engine maps to
# NaN. These per-stock data fields are the complete whitelist for the five
# locked profiles. In particular, Portra Endura base_density is not nullable.
# The two Vision3 stocks and 2383 also carry existing measured nulls; locking
# those exact bytes does not authorize nulls in any other field.
PROFILE_NULL_WHITELIST = {
    "kodak_portra_400": frozenset({
        "channel_density", "base_density", "midscale_neutral_density",
    }),
    "kodak_portra_endura": frozenset({
        "channel_density", "midscale_neutral_density",
    }),
    "kodak_vision3_250d": frozenset({
        "channel_density", "base_density", "midscale_neutral_density",
    }),
    "kodak_vision3_500t": frozenset({
        "channel_density", "base_density", "midscale_neutral_density",
    }),
    "kodak_2383": frozenset({
        "channel_density", "midscale_neutral_density",
    }),
}


def _reject_null_or_nonfinite(value, path="recipe") -> None:
    if value is None:
        raise ValueError(f"{path} contains an unexpected null")
    if isinstance(value, (float, np.floating)) and not math.isfinite(value):
        raise ValueError(f"{path} contains NaN or Inf; all floats must be finite")
    if isinstance(value, dict):
        for key, child in value.items():
            _reject_null_or_nonfinite(child, f"{path}.{key}")
    elif isinstance(value, list):
        for index, child in enumerate(value):
            _reject_null_or_nonfinite(child, f"{path}[{index}]")


def validate_recipe(recipe: dict, expected_id: str) -> None:
    """Validate the fixed schema-v2 recipe without modifying any values."""
    _reject_null_or_nonfinite(recipe)
    spec = EXPECTED_RECIPE_SPECS.get(expected_id)
    if spec is None:
        raise ValueError(f"unknown recipe id: {expected_id}")
    if not isinstance(recipe, dict) or set(recipe) != TOP_LEVEL_KEYS:
        raise ValueError(f"recipe {expected_id} has an incorrect top-level key set")
    if recipe["id"] != expected_id or recipe["schema_version"] != 2:
        raise ValueError(f"recipe {expected_id} has an id or schema mismatch")
    for key in ("display_name", "revision"):
        if recipe[key] != spec[key]:
            raise ValueError(f"recipe {expected_id} has incorrect {key}")
    for key, expected in PROVENANCE.items():
        if recipe[key] != expected:
            raise ValueError(f"recipe {expected_id} has incorrect provenance: {key}")

    wire = recipe["wire"]
    expected_wire = dict(COMMON_WIRE)
    expected_wire.update({
        "film_stock": spec["film_stock"], "print_stock": spec["print_stock"],
    })
    if not isinstance(wire, dict) or set(wire) != set(expected_wire):
        raise ValueError(f"recipe {expected_id} has an incorrect wire key set")
    if wire != expected_wire:
        raise ValueError(f"recipe {expected_id} has incorrect wire values")
    if "lut_mode" in wire:
        raise ValueError(f"recipe {expected_id} full wire must not contain lut_mode")

    preview = recipe["preview"]
    expected_preview = dict(COMMON_PREVIEW, seed=spec["seed"])
    if not isinstance(preview, dict) or set(preview) != set(expected_preview):
        raise ValueError(f"recipe {expected_id} has an incorrect preview key set")
    if preview != expected_preview:
        raise ValueError(f"recipe {expected_id} has incorrect preview values")


def load_catalog_recipes(catalog_path: str | Path) -> list[tuple[Path, dict]]:
    catalog_path = Path(catalog_path)
    catalog = load_catalog(catalog_path)
    if set(catalog) != {"default_recipe_id", "recipe_ids", "schema_version"}:
        raise ValueError("catalog has an incorrect key set")
    if catalog["schema_version"] != 1:
        raise ValueError("catalog schema must be version 1")
    ids = catalog["recipe_ids"]
    if not isinstance(ids, list):
        raise ValueError("catalog recipe_ids must be an array")
    seen = set()
    for recipe_id in ids:
        if recipe_id in seen:
            raise ValueError(f"duplicate recipe id: {recipe_id}")
        seen.add(recipe_id)
        if recipe_id not in EXPECTED_RECIPE_SPECS:
            raise ValueError(f"unknown recipe id: {recipe_id!r}")
    if ids != EXPECTED_RECIPE_ORDER:
        raise ValueError("catalog recipe order does not match the fixed catalog")
    default = catalog["default_recipe_id"]
    if default not in EXPECTED_RECIPE_SPECS or default not in ids:
        raise ValueError(f"unknown default recipe id: {default!r}")
    if default != "original.daylight_250d":
        raise ValueError("catalog default must be original.daylight_250d")

    loaded = []
    for recipe_id in ids:
        path = catalog_path.parent / f"{recipe_id}.json"
        recipe = load_recipe(path)
        validate_recipe(recipe, recipe_id)
        loaded.append((path, recipe))
    return loaded


def _load_json(path: Path, label: str) -> dict:
    raw = path.read_bytes()
    def reject_constant(token):
        raise ValueError(f"{label} contains non-finite JSON number: {token}")
    try:
        value = json.loads(raw.decode("utf-8"), parse_constant=reject_constant)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"invalid {label} JSON: {exc}") from exc
    if not isinstance(value, dict):
        raise ValueError(f"{label} root must be an object")
    return value


def _shape(value, path: str) -> tuple[int, ...]:
    if not isinstance(value, list):
        if value is None or (isinstance(value, (int, float, np.integer, np.floating))
                             and not isinstance(value, (bool, np.bool_))):
            return ()
        raise ValueError(f"{path} must contain only numbers or whitelisted nulls")
    if not value:
        return (0,)
    child_shapes = [_shape(child, f"{path}[{index}]")
                    for index, child in enumerate(value)]
    first = child_shapes[0]
    if any(child != first for child in child_shapes[1:]):
        raise ValueError(f"{path} has a ragged shape")
    return (len(value), *first)


def _expect_shape(data: dict, key: str, expected: tuple[int, ...]) -> None:
    if key not in data:
        raise ValueError(f"Profile data lacks {key}")
    actual = _shape(data[key], f"Profile data.{key}")
    if actual != expected:
        raise ValueError(f"Profile data.{key} shape must be {expected}, got {actual}")


def _scan_profile_values(value, stock: str, path: tuple = ()) -> None:
    if value is None:
        nullable_data = (
            len(path) >= 3 and path[0] == "data" and
            path[1] in PROFILE_NULL_WHITELIST.get(stock, frozenset())
        )
        nullable_metadata = path == ("info", "target_print")
        if not nullable_data and not nullable_metadata:
            raise ValueError(f"Profile {stock} has a non-whitelisted null at {path}")
        return
    if isinstance(value, (float, np.floating)) and not math.isfinite(value):
        raise ValueError(f"Profile {stock} has NaN or Inf at {path}; floats must be finite")
    if isinstance(value, dict):
        for key, child in value.items():
            _scan_profile_values(child, stock, (*path, key))
    elif isinstance(value, list):
        for index, child in enumerate(value):
            _scan_profile_values(child, stock, (*path, index))


def validate_profile_data(profile: dict, stock: str) -> None:
    if stock not in PROFILE_NULL_WHITELIST:
        raise ValueError(f"unknown Profile stock: {stock}")
    if not isinstance(profile, dict) or not isinstance(profile.get("data"), dict):
        raise ValueError(f"Profile {stock} must contain a data object")
    info = profile.get("info")
    if not isinstance(info, dict) or info.get("stock") != stock:
        raise ValueError(f"Profile {stock} has an incorrect info.stock")
    _scan_profile_values(profile, stock)
    data = profile["data"]
    _expect_shape(data, "wavelengths", (81,))
    expected_wavelengths = [380.0 + 5.0 * index for index in range(81)]
    if data["wavelengths"] != expected_wavelengths:
        raise ValueError("Profile wavelengths must be exactly 81 values from 380 to 780 at 5 nm")
    for key in ("log_sensitivity", "channel_density"):
        _expect_shape(data, key, (81, 3))
    for key in ("base_density", "midscale_neutral_density"):
        _expect_shape(data, key, (81,))
    if "log_exposure" not in data:
        raise ValueError("Profile data lacks log_exposure")
    exposure_shape = _shape(data["log_exposure"], "Profile data.log_exposure")
    if len(exposure_shape) != 1 or exposure_shape[0] < 2:
        raise ValueError(f"Profile log_exposure shape must be (N>=2,), got {exposure_shape}")
    count = exposure_shape[0]
    _expect_shape(data, "density_curves", (count, 3))
    _expect_shape(data, "density_curves_layers", (count, 3, 3))


def validate_profile(path: str | Path, stock: str) -> dict:
    """Read and validate a Profile; never rewrite or normalize its bytes."""
    profile = _load_json(Path(path), f"Profile {stock}")
    validate_profile_data(profile, stock)
    return profile


def fnv1a64(data) -> str:
    value = 14695981039346656037
    for byte in bytes(data):
        value = ((value ^ byte) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return f"{value:016x}"


def validate_minilab(resources: str | Path) -> dict:
    resources = Path(resources)
    index = _load_json(resources / "minilab/index.json", "minilab index")
    _reject_null_or_nonfinite(index, "minilab")
    if set(index) != {"version", "pairs"} or index["version"] != 1:
        raise ValueError("minilab index must be an exact version-1 catalog")
    pairs = index["pairs"]
    if not isinstance(pairs, dict) or set(pairs) != {MINILAB_PAIR}:
        raise ValueError(f"minilab pairs must contain only {MINILAB_PAIR}")
    entries = pairs[MINILAB_PAIR]
    if not isinstance(entries, dict) or set(entries) != set(MINILAB_FILES):
        raise ValueError("minilab Portra pair must contain exact sRGB and ProPhoto RGB entries")
    expected_keys = {
        "file", "side", "hash", "film_hash", "paper_hash",
        "look_retention", "calibration_space",
    }
    film, paper = MINILAB_PAIR.split("|", 1)
    profile_hashes = {}
    for role, stock in (("film", film), ("paper", paper)):
        path = resources / f"profiles/{stock}.json"
        profile_hashes[f"{role}_hash"] = fnv1a64(path.read_bytes())

    for color_space, expected_file in MINILAB_FILES.items():
        entry = entries[color_space]
        if not isinstance(entry, dict) or set(entry) != expected_keys:
            raise ValueError(f"minilab {color_space} entry has an incorrect metadata key set")
        if entry["file"] != expected_file:
            raise ValueError(f"minilab {color_space} has an incorrect LUT filename")
        if type(entry["side"]) is not int or entry["side"] != MINILAB_SIDE:
            raise ValueError(f"minilab {color_space} side must be 65")
        if entry["calibration_space"] != color_space or entry["look_retention"] != 1:
            raise ValueError(f"minilab {color_space} calibration metadata mismatch")
        for key, actual in profile_hashes.items():
            if entry[key] != actual:
                raise ValueError(f"minilab {color_space} {key} Profile identity mismatch")
        raw = (resources / "minilab" / expected_file).read_bytes()
        if len(raw) != MINILAB_TABLE_BYTES:
            raise ValueError(
                f"minilab {expected_file} length must be {MINILAB_TABLE_BYTES}, got {len(raw)}")
        actual_hash = fnv1a64(raw)
        if entry["hash"] != actual_hash:
            raise ValueError(f"minilab {expected_file} FNV-1a 64 hash mismatch")
        payload = np.frombuffer(raw, dtype="<f4", offset=28)
        if payload.size != MINILAB_SIDE ** 3 * 3 or not np.isfinite(payload).all():
            raise ValueError(f"minilab {expected_file} RGB payload must be finite 65-cubed float32")
    return index


def check(catalog_path: str | Path, resources: str | Path,
          preview: str | Path) -> list[dict]:
    """Validate all static inputs and existing preview bytes, without the engine."""
    catalog_path = Path(catalog_path)
    resources = Path(resources)
    loaded = load_catalog_recipes(catalog_path)
    material_lock_path = catalog_path.parent / "materials.lock.json"
    materials.check_lock(catalog_path, material_lock_path, [resources])
    material_lock_sha256 = hashlib.sha256(material_lock_path.read_bytes()).hexdigest()
    stocks = sorted({
        stock
        for _, recipe in loaded
        for stock in (recipe["wire"]["film_stock"], recipe["wire"]["print_stock"])
    })
    for stock in stocks:
        validate_profile(resources / f"profiles/{stock}.json", stock)
    validate_minilab(resources)

    checked = []
    for recipe_path, recipe in loaded:
        manifest = bake.check_assets(recipe_path, preview)
        lut_path = Path(preview) / manifest["lut_file"]
        if manifest["lut_size"] != 33 or lut_path.stat().st_size != PREVIEW_LUT_BYTES:
            raise ValueError(f"preview {recipe['id']} must be a 33-cubed, 431244-byte LUT")
        checked.append({
            "recipe_path": recipe_path, "recipe": recipe, "manifest": manifest,
            "material_lock_sha256": material_lock_sha256,
        })
    return checked


def _render_summary(rgba: np.ndarray, delta: dict, params: dict,
                    elapsed_seconds: float) -> dict:
    if not math.isfinite(elapsed_seconds) or elapsed_seconds < 0:
        raise ValueError("benchmark elapsed time must be finite and nonnegative")
    return {
        "tier": "full",
        "shape": list(rgba.shape),
        "pixel_format": "RGBA; alpha must equal 65535",
        "opaque": True,
        "rgb_finite": True,
        "elapsed_seconds": elapsed_seconds,
        "seed": delta["grain_seed"],
        "film_stock": params["film_stock"],
        "print_stock": params["print_stock"],
        "input_color_space": params["input_color_space"],
        "input_cctf_decoding": params["input_cctf_decoding"],
        "output_color_space": params["output_color_space"],
        "output_cctf_encoding": params["output_cctf_encoding"],
    }


def benchmark_recipe(engine, recipe_path: str | Path, output_dir: str | Path,
                     preview_manifest: dict | None = None,
                     expected_material_lock_sha256: str | None = None) -> dict:
    """Run full atlas and product renders through one real engine instance."""
    recipe_path = Path(recipe_path)
    material_lock_path = recipe_path.parent / "materials.lock.json"
    material_lock_sha256 = hashlib.sha256(material_lock_path.read_bytes()).hexdigest()
    if (expected_material_lock_sha256 is not None
            and material_lock_sha256 != expected_material_lock_sha256):
        raise ValueError("material lock SHA-256 mismatch after static validation")
    recipe = load_recipe(recipe_path)
    validate_recipe(recipe, recipe["id"])
    atlas = bake.make_atlas(recipe["preview"]["lut_size"])
    atlas_delta = bake.bake_delta(recipe)
    started = time.perf_counter()
    atlas_rgba, atlas_params = bake.render_full(engine, atlas, atlas_delta)
    atlas_seconds = time.perf_counter() - started

    # The product path retains the complete wire and spatial/random model. A
    # fixed per-recipe seed makes runs reproducible; the P3 bake delta keeps its
    # own canonical wire seed and is reported independently.
    product_delta = dict(recipe["wire"])
    product_delta["grain_seed"] = recipe["preview"]["seed"]
    started = time.perf_counter()
    product_rgba, product_params = bake.render_full(engine, atlas, product_delta)
    product_seconds = time.perf_counter() - started

    report = {
        "schema_version": 1,
        "recipe_id": recipe["id"],
        "recipe_revision": recipe["revision"],
        "recipe_sha256": hashlib.sha256(recipe_path.read_bytes()).hexdigest(),
        "material_lock_sha256": material_lock_sha256,
        "engine_build_info": engine.build_info,
        "atlas": _render_summary(
            atlas_rgba, atlas_delta, atlas_params, atlas_seconds),
        "product_full": _render_summary(
            product_rgba, product_delta, product_params, product_seconds),
        "product_full_stage": "raw product-full output; no Display P3 delta-E claim",
    }
    if preview_manifest is not None:
        report["lut_sha256"] = preview_manifest["lut_sha256"]
        report["asset_engine_build_info"] = preview_manifest["engine_build_info"]
    output_dir = Path(output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)
    destination = output_dir / "report.json"
    destination.write_text(
        json.dumps(report, ensure_ascii=False, sort_keys=True, indent=2,
                   allow_nan=False) + "\n",
        encoding="utf-8",
    )
    return report


def benchmark(catalog_path: str | Path, resources: str | Path,
              preview: str | Path, library: str | Path,
              output: str | Path) -> list[dict]:
    checked = check(catalog_path, resources, preview)
    # No engine substitute: formal benchmark reports require the shipping ABI.
    from spk_ctypes import Engine

    reports = []
    with Engine(library=str(library), resources=str(resources)) as engine:
        for item in checked:
            recipe = item["recipe"]
            reports.append(benchmark_recipe(
                engine, item["recipe_path"],
                Path(output) / recipe["id"],
                preview_manifest=item["manifest"],
                expected_material_lock_sha256=item["material_lock_sha256"],
            ))
    return reports


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    check_parser = commands.add_parser("check", help="validate static inputs without the engine")
    check_parser.add_argument("--catalog", required=True, type=Path)
    check_parser.add_argument("--resources", required=True, type=Path)
    check_parser.add_argument("--preview", required=True, type=Path)
    benchmark_parser = commands.add_parser("benchmark", help="run real full-render benchmarks")
    benchmark_parser.add_argument("--catalog", required=True, type=Path)
    benchmark_parser.add_argument("--resources", required=True, type=Path)
    benchmark_parser.add_argument("--preview", required=True, type=Path)
    benchmark_parser.add_argument("--library", required=True, type=Path)
    benchmark_parser.add_argument("--output", required=True, type=Path)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        if args.command == "check":
            checked = check(args.catalog, args.resources, args.preview)
            print(f"ok: validated {len(checked)} recipes and their existing preview assets")
        else:
            reports = benchmark(
                args.catalog, args.resources, args.preview, args.library, args.output)
            print(f"ok: wrote {len(reports)} full-render reports -> {args.output}")
    except (ImportError, OSError, ValueError, RuntimeError) as exc:
        print(f"validate_recipes.py: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
