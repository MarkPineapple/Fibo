#!/usr/bin/env python3
"""Export the exact synthetic frame and oracle output used by the iOS XCTest."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

import numpy as np

ENGINE = Path(__file__).resolve().parents[1]
REPO = ENGINE.parent

from parity_render import BASE, Case, compare, load_frame, reference_render
from spk_test_paths import add_engine_arguments, engine_options
from spk_ctypes import Engine

WIDTH = 1152
HEIGHT = 864


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser()
    add_engine_arguments(parser)
    parser.add_argument(
        "--output",
        type=Path,
        default=REPO / "ios" / "EngineHarness" / "Fixtures",
    )
    args = parser.parse_args()

    frame = load_frame(HEIGHT)
    if frame.shape != (HEIGHT, WIDTH, 3):
        raise RuntimeError(f"unexpected input shape: {frame.shape}")

    with Engine(**engine_options(args)) as engine:
        with engine.open(frame, BASE) as session:
            got, _ = session.render("full")
            output_space = session.reply["params"]["output_color_space"]

    want = reference_render(frame, BASE, output_space)
    if not compare(Case("ios_reference"), got, want, verbose=True):
        print("refusing to export: the Mac engine failed the reference gate")
        return 1

    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    input_path = out / "input_864.rgb32"
    reference_path = out / "reference_864.rgb32"
    np.asarray(frame, dtype=np.float32).astype("<f4", copy=False).tofile(input_path)
    np.asarray(want, dtype=np.float32).astype("<f4", copy=False).tofile(reference_path)

    metadata = {
        "width": WIDTH,
        "height": HEIGHT,
        "channels": 3,
        "encoding": "little-endian float32, row-major RGB",
        "generator": "parity_render.load_frame(864)",
        "params": BASE,
        "output_color_space": output_space,
        "input_sha256": sha256(input_path),
        "reference_sha256": sha256(reference_path),
        "float_tolerance": 3e-5,
        "count_tolerance": 1.0,
        "count_outlier_fraction": 1e-5,
    }
    (out / "reference_864.json").write_text(
        json.dumps(metadata, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    print(f"exported {WIDTH}x{HEIGHT} fixtures to {out}")
    print(f"output color space: {output_space}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
