"""Shipping-engine checks for the open-only pointwise LUT bake mode.

Run against the actual macOS dylib and its matching resources. These checks do
not generate or install a LUT: the atlas is only test input, and every pixel is
read back through the normal full-render C ABI.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import numpy as np

ENGINE = Path(__file__).resolve().parents[1]
ROOT = ENGINE.parent
RECIPE = ROOT / "ios/FilmCamera/Resources/Recipes/original.daylight_250d.json"
sys.path.insert(0, str(ENGINE / "tests"))

from spk_test_paths import add_engine_arguments, engine_options


def make_atlas(size: int = 33) -> np.ndarray:
    y, x = np.indices((size, size * size), dtype=np.float32)
    red = np.mod(x, size) / (size - 1)
    green = y / (size - 1)
    blue = np.floor(x / size) / (size - 1)
    return np.ascontiguousarray(np.stack((red, green, blue), axis=-1), dtype=np.float32)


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


def assert_pointwise_params(params: dict) -> None:
    expected = {
        "auto_exposure": False,
        "exposure_compensation_ev": 0,
        "grain_active": False,
        "halation_active": False,
        "glare_active": False,
        "scanner_white_correction": False,
        "scanner_black_correction": False,
        "print_exposure": 1,
    }
    for name, value in expected.items():
        assert params[name] == value, f"{name}: expected {value!r}, got {params[name]!r}"
    assert "lut_mode" not in params, "open-only key leaked into resolved params"
    # digest() deliberately does not rewrite grain_sublayers_active itself:
    # grain_active=false and stochastic deactivation are the actual contract.


def check_schema_excludes_open_mode(engine) -> None:
    names = {field["name"] for field in engine.params_schema()["fields"]}
    assert "lut_mode" not in names, "lut_mode became a mutable params_schema field"


def check_false_is_identical_to_default(engine, recipe: dict) -> None:
    frame = np.random.default_rng(250).random((8, 8, 3), dtype=np.float32)
    delta = bake_delta(recipe)
    delta.pop("lut_mode")
    # Exclude unseeded effects from this transport-equivalence check. Production
    # full-wire defaults are checked independently by the canonical recipe tests.
    delta.update({"auto_exposure": False, "grain_active": False,
                  "grain_sublayers_active": False, "halation_active": False,
                  "glare_active": False})
    with engine.open(frame, delta) as session:
        implicit, _ = session.render("full")
        implicit_params = session.reply["params"]
    with engine.open(frame, {**delta, "lut_mode": False}) as session:
        explicit, _ = session.render("full")
        explicit_params = session.reply["params"]
    np.testing.assert_array_equal(explicit, implicit)
    assert explicit_params == implicit_params


def check_rejects_non_boolean_open_values(engine, atlas: np.ndarray) -> None:
    from spk_ctypes import EngineError

    for value in ("true", 1, None):
        try:
            engine.open(atlas, {"lut_mode": value})
        except EngineError as exc:
            message = str(exc)
            assert "lut_mode" in message and "boolean" in message, (
                f"lut_mode={value!r}: wrong error: {message}")
        else:
            raise AssertionError(f"lut_mode={value!r} was accepted")


def check_pointwise_params_and_stock_rebuild(engine, atlas: np.ndarray, recipe: dict) -> None:
    delta = bake_delta(recipe)
    with engine.open(atlas, delta) as session:
        assert_pointwise_params(session.reply["params"])
        baked, _ = session.render("full")
        # A same-ID stock edit still takes the rebuild path. Deliberately carry
        # non-pointwise values into it: without restoring debug.lut_mode before
        # digest(), these assertions and the rebuilt pixels both fail.
        reply = session.set_params({
            "film_stock": delta["film_stock"],
            "auto_exposure": True,
            "exposure_compensation_ev": 1.25,
            "grain_active": True,
            "grain_sublayers_active": True,
            "halation_active": True,
            "glare_active": True,
            "scanner_white_correction": True,
            "scanner_black_correction": True,
            "print_exposure": 1.4,
        })
        assert_pointwise_params(reply["params"])
        rebuilt, _ = session.render("full")
        np.testing.assert_array_equal(rebuilt, baked)

        from spk_ctypes import EngineError
        try:
            session.set_params({"lut_mode": False})
        except EngineError as exc:
            assert "lut_mode" in str(exc), f"open-only refusal did not name its key: {exc}"
        else:
            raise AssertionError("spk_set_params accepted open-only lut_mode")


def check_pointwise_pixels_match_uniform_renders(engine, atlas: np.ndarray, recipe: dict) -> None:
    delta = bake_delta(recipe)
    with engine.open(atlas, delta) as session:
        baked, _ = session.render("full")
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
            err_msg=f"{name}: atlas neighbours changed the direct-render centre pixel")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    add_engine_arguments(parser)
    args = parser.parse_args()

    from spk_ctypes import Engine

    recipe = json.loads(RECIPE.read_text(encoding="utf-8"))
    atlas = make_atlas()
    checks = [
        ("params_schema excludes lut_mode", check_schema_excludes_open_mode,
         lambda engine: check_schema_excludes_open_mode(engine)),
        ("default equals explicit false", check_false_is_identical_to_default,
         lambda engine: check_false_is_identical_to_default(engine, recipe)),
        ("non-boolean open values rejected", check_rejects_non_boolean_open_values,
         lambda engine: check_rejects_non_boolean_open_values(engine, atlas)),
        ("pointwise params survive stock rebuild", check_pointwise_params_and_stock_rebuild,
         lambda engine: check_pointwise_params_and_stock_rebuild(engine, atlas, recipe)),
        ("atlas cells equal direct uniform renders", check_pointwise_pixels_match_uniform_renders,
         lambda engine: check_pointwise_pixels_match_uniform_renders(engine, atlas, recipe)),
    ]
    failures = 0
    with Engine(**engine_options(args)) as engine:
        for name, _function, run in checks:
            try:
                run(engine)
            except Exception as exc:
                failures += 1
                print(f"FAIL {name}: {exc}")
            else:
                print(f"ok   {name}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
