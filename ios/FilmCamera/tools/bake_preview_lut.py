#!/usr/bin/env python3
"""Bake and verify the canonical Daylight 250D pointwise preview LUT.

The write path requires the real shipping engine. The check path only validates
existing bytes and metadata; it never imports or loads the engine.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import tempfile
from pathlib import Path

import numpy as np


def canonical_recipe_bytes(recipe: dict) -> bytes:
    return (json.dumps(recipe, sort_keys=True, separators=(",", ":"),
                       ensure_ascii=False) + "\n").encode("utf-8")


def _decode_canonical_recipe(raw: bytes) -> dict:
    try:
        recipe = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"invalid recipe JSON: {exc}") from exc
    if not isinstance(recipe, dict):
        raise ValueError("recipe root must be an object")
    if canonical_recipe_bytes(recipe) != raw:
        raise ValueError("recipe is not in canonical serialized form")
    return recipe


def load_recipe(path: str | os.PathLike[str]) -> dict:
    return _decode_canonical_recipe(Path(path).read_bytes())


def recipe_sha256(raw: bytes) -> str:
    _decode_canonical_recipe(raw)
    return hashlib.sha256(raw).hexdigest()


def make_atlas(size: int) -> np.ndarray:
    y, x = np.indices((size, size * size), dtype=np.float32)
    red = np.mod(x, size) / (size - 1)
    green = y / (size - 1)
    blue = np.floor(x / size) / (size - 1)
    return np.ascontiguousarray(
        np.stack((red, green, blue), axis=-1),
        dtype=np.float32,
    )


def bake_delta(recipe: dict) -> dict:
    delta = dict(recipe["wire"])
    preview = recipe["preview"]
    delta.update({
        "input_color_space": preview["input_color_space"],
        "input_cctf_decoding": preview["input_cctf_decoding"],
        "output_color_space": preview["output_color_space"],
        "output_cctf_encoding": preview["output_cctf_encoding"],
        "lut_mode": True,
    })
    return delta


def render_full(engine, frame: np.ndarray, delta: dict) -> tuple[np.ndarray, dict]:
    """Render one frame at full tier and verify the resolved session contract."""
    frame = np.ascontiguousarray(frame, dtype=np.float32)
    with engine.open(frame, delta) as session:
        try:
            params = session.reply["params"]
        except (KeyError, TypeError) as exc:
            raise ValueError("full render session reply lacks params") from exc
        if not isinstance(params, dict):
            raise ValueError("full render session params must be an object")
        for key in (
            "film_stock", "print_stock", "input_color_space",
            "input_cctf_decoding", "output_color_space",
            "output_cctf_encoding", "grain_seed",
        ):
            if key not in delta:
                raise ValueError(f"full render delta lacks resolved parameter: {key}")
            if params.get(key) != delta[key]:
                raise ValueError(
                    f"resolved params mismatch for {key}: {params.get(key)!r} != {delta[key]!r}")
        rgba, _ = session.render("full")

    rgba = np.asarray(rgba)
    expected_shape = (*frame.shape[:2], 4)
    if rgba.shape != expected_shape:
        raise ValueError(
            f"full render must be RGBA with shape {expected_shape}, got {rgba.shape}")
    if not np.all(rgba[..., 3] == 65535):
        raise ValueError("full render contains a non-opaque pixel")
    if not np.isfinite(rgba[..., :3]).all():
        raise ValueError("full render RGB contains NaN or Inf; values must be finite")
    return rgba, dict(params)


def atlas_to_lut(rgba: np.ndarray, size: int) -> np.ndarray:
    if rgba.shape != (size, size * size, 4):
        raise ValueError(f"unexpected atlas result: {rgba.shape}")
    if not np.all(rgba[..., 3] == 65535):
        raise ValueError("atlas contains a non-opaque pixel")
    table = np.empty((size, size, size, 3), dtype="<f4")
    for blue in range(size):
        for green in range(size):
            for red in range(size):
                table[blue, green, red] = (
                    rgba[green, blue * size + red, :3].astype(np.float32) / 65535.0
                )
    if not np.isfinite(table).all():
        raise ValueError("LUT contains NaN or Inf; all values must be finite")
    return table


def make_manifest(recipe: dict, recipe_raw: bytes, lut_bytes: bytes,
                  engine_build_info: str) -> dict:
    if not isinstance(engine_build_info, str) or not engine_build_info.strip():
        raise ValueError("engine_build_info must be a non-empty string")
    preview = recipe["preview"]
    return {
        "format": "spektralab.preview.rgb3d.v1",
        "recipe_id": recipe["id"],
        "recipe_revision": recipe["revision"],
        "recipe_sha256": recipe_sha256(recipe_raw),
        "lut_file": f"{recipe['id']}.rgba32f",
        "lut_sha256": hashlib.sha256(lut_bytes).hexdigest(),
        "lut_size": preview["lut_size"],
        "data_type": "float32",
        "endianness": "little",
        "channel_order": "RGB",
        "axis_order": "z=B,y=G,x=R; R fastest",
        "atlas_layout": "x=B*33+R,y=G",
        "bake_tier": "full",
        "bake_overrides": {
            "lut_mode": True,
            "input_color_space": preview["input_color_space"],
            "input_cctf_decoding": preview["input_cctf_decoding"],
            "output_color_space": preview["output_color_space"],
            "output_cctf_encoding": preview["output_cctf_encoding"],
        },
        "preview_seed": preview["seed"],
        "grain_strength": preview["grain_strength"],
        "halation_threshold": preview["halation_threshold"],
        "halation_strength": preview["halation_strength"],
        "halation_radius_px": preview["halation_radius_px"],
        "engine_build_info": engine_build_info,
        "asset_license": "CC BY-SA 4.0",
    }


def validate_lut_bytes(data: bytes, manifest: dict) -> None:
    try:
        size = manifest["lut_size"]
        expected_sha256 = manifest["lut_sha256"]
    except (KeyError, TypeError) as exc:
        raise ValueError(f"manifest lacks LUT validation metadata: {exc}") from exc
    if type(size) is not int or size <= 0:
        raise ValueError("manifest lut_size must be a positive integer")
    expected_length = size ** 3 * 3 * 4
    if len(data) != expected_length:
        raise ValueError(
            f"LUT length mismatch: expected {expected_length}, got {len(data)}")
    actual_sha256 = hashlib.sha256(data).hexdigest()
    if actual_sha256 != expected_sha256:
        raise ValueError(
            f"LUT sha256 mismatch: expected {expected_sha256}, got {actual_sha256}")
    values = np.frombuffer(data, dtype="<f4")
    if not np.isfinite(values).all():
        raise ValueError("LUT contains NaN or Inf; all values must be finite")


def check_assets(recipe_path: str | os.PathLike[str],
                 output_dir: str | os.PathLike[str]) -> dict:
    recipe_path = Path(recipe_path)
    output_dir = Path(output_dir)
    recipe_raw = recipe_path.read_bytes()
    recipe = _decode_canonical_recipe(recipe_raw)
    manifest_path = output_dir / f"{recipe['id']}.json"
    if not manifest_path.is_file():
        raise ValueError(f"missing preview manifest: {manifest_path}")
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"invalid preview manifest: {exc}") from exc
    if not isinstance(manifest, dict):
        raise ValueError("preview manifest root must be an object")

    lut_path = output_dir / f"{recipe['id']}.rgba32f"
    if not lut_path.is_file():
        raise ValueError(f"missing preview LUT: {lut_path}")
    data = lut_path.read_bytes()
    validate_lut_bytes(data, manifest)
    build_info = manifest.get("engine_build_info")
    expected = make_manifest(recipe, recipe_raw, data, build_info)
    if manifest != expected:
        raise ValueError(
            "preview manifest does not match the recipe, LUT, or bake contract")
    return manifest


def verify_pointwise(engine, atlas: np.ndarray, baked: np.ndarray,
                     delta: dict) -> None:
    probes = {
        "black": (0, 0),
        "white": (32, 1088),
        "red": (0, 32),
        "green": (32, 0),
        "blue": (0, 1056),
        "neutral_gray": (16, 16 * 33 + 16),
        "mixed_1": (7, 11 * 33 + 5),
        "mixed_2": (19, 4 * 33 + 27),
    }
    for name, (y, x) in probes.items():
        frame = np.broadcast_to(atlas[y, x], (8, 8, 3)).copy()
        with engine.open(frame, delta) as session:
            direct, _ = session.render("full")
        np.testing.assert_array_equal(
            direct[4, 4], baked[y, x],
            err_msg=f"{name}: atlas neighbours changed the direct-render centre pixel",
        )


def _cleanup_temporary(temporary: Path | None) -> None:
    if temporary is None:
        return
    try:
        temporary.unlink(missing_ok=True)
    except OSError:
        # Cleanup is best effort and must never replace the transaction error.
        pass


def _stage_file(destination: Path, data: bytes) -> Path:
    descriptor, name = tempfile.mkstemp(
        dir=destination.parent, prefix=f".{destination.name}.", suffix=".tmp")
    temporary = Path(name)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
    except Exception:
        _cleanup_temporary(temporary)
        raise
    return temporary


def _restore_file(destination: Path, old_data: bytes | None) -> None:
    if old_data is None:
        destination.unlink(missing_ok=True)
        return
    temporary = _stage_file(destination, old_data)
    try:
        os.replace(temporary, destination)
    finally:
        _cleanup_temporary(temporary)


def write_assets(output_dir: str | os.PathLike[str],
                 recipe_path: str | os.PathLike[str], lut_bytes: bytes,
                 engine_build_info: str) -> dict:
    recipe_path = Path(recipe_path)
    output_dir = Path(output_dir)
    recipe_raw = recipe_path.read_bytes()
    recipe = _decode_canonical_recipe(recipe_raw)
    manifest = make_manifest(recipe, recipe_raw, lut_bytes, engine_build_info)
    validate_lut_bytes(lut_bytes, manifest)
    manifest_bytes = canonical_recipe_bytes(manifest)

    output_dir.mkdir(parents=True, exist_ok=True)
    lut_path = output_dir / manifest["lut_file"]
    manifest_path = output_dir / f"{recipe['id']}.json"
    try:
        old_lut = lut_path.read_bytes()
    except FileNotFoundError:
        old_lut = None
    try:
        old_manifest = manifest_path.read_bytes()
    except FileNotFoundError:
        old_manifest = None
    previous = {lut_path: old_lut, manifest_path: old_manifest}

    lut_temporary = None
    manifest_temporary = None
    replaced = []
    try:
        lut_temporary = _stage_file(lut_path, lut_bytes)
        manifest_temporary = _stage_file(manifest_path, manifest_bytes)
        # Separate directory entries cannot be swapped atomically as a pair.
        # Roll back every completed replacement before surfacing a failure.
        os.replace(lut_temporary, lut_path)
        lut_temporary = None
        replaced.append(lut_path)
        os.replace(manifest_temporary, manifest_path)
        manifest_temporary = None
        replaced.append(manifest_path)
    except Exception as transaction_error:
        rollback_errors = []
        for destination in reversed(replaced):
            try:
                _restore_file(destination, previous[destination])
            except Exception as rollback_error:
                rollback_errors.append(f"{destination}: {rollback_error}")
        if rollback_errors:
            raise RuntimeError(
                "preview asset transaction failed and rollback was incomplete; "
                f"manual recovery paths: LUT={lut_path}; manifest={manifest_path}; "
                f"original error: {transaction_error}; "
                f"rollback errors: {'; '.join(rollback_errors)}"
            ) from transaction_error
        raise
    finally:
        _cleanup_temporary(lut_temporary)
        _cleanup_temporary(manifest_temporary)
    return manifest


def bake_and_write(library: str | os.PathLike[str],
                   resources: str | os.PathLike[str],
                   recipe_path: str | os.PathLike[str],
                   output_dir: str | os.PathLike[str]) -> dict:
    recipe = load_recipe(recipe_path)
    atlas = make_atlas(recipe["preview"]["lut_size"])

    from spk_ctypes import Engine

    with Engine(library=str(library), resources=str(resources)) as engine:
        with engine.open(atlas, bake_delta(recipe)) as session:
            rgba, _ = session.render("full")
        lut = atlas_to_lut(rgba, atlas.shape[0])
        verify_pointwise(engine, atlas, rgba, bake_delta(recipe))
        build_info = engine.build_info
    return write_assets(output_dir, recipe_path, lut.tobytes(order="C"), build_info)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", help="shipping engine dylib (write only)")
    parser.add_argument("--resources", help="shipping EngineResources directory (write only)")
    parser.add_argument("--recipe", required=True, help="canonical recipe JSON")
    parser.add_argument("--output", required=True, help="preview asset output directory")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--write", action="store_true", help="render, verify, and install assets")
    action.add_argument("--check", action="store_true", help="validate existing assets without rendering")
    args = parser.parse_args(argv)

    if args.write and (not args.library or not args.resources):
        parser.error("--write requires --library and --resources")
    try:
        if args.check:
            manifest = check_assets(args.recipe, args.output)
        else:
            manifest = bake_and_write(
                args.library, args.resources, args.recipe, args.output)
    except (OSError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(f"ok: {Path(args.output) / manifest['lut_file']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
