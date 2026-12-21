#!/usr/bin/env python3
"""Measure preview colour without substituting a fake shipping engine.

Display P3 encoded values are decoded with the sRGB CCTF before conversion to
CIELAB (D65) and CIEDE2000. P95 sorts ascending and linearly interpolates at
zero-based position (n - 1) * 0.95. Empty and non-finite samples are errors.

The fixed median <= 2.0 and P95 <= 5.0 budget applies independently to the
LUT-only ColorChecker and neutral-gray groups; the dense grid is summarized
separately. Raw product-full ProPhoto capture is explicitly partial: the CLI
returns nonzero until the real OutputTransformer and final P3 comparison exist.
The synthetic scene bands are numeric diagnostics, not aesthetic sample evidence.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

import numpy as np

import bake_preview_lut as bake

MEDIAN_BUDGET = 2.0
P95_BUDGET = 5.0
P95_DEFINITION = (
    "ascending sort; linear interpolation between floor and ceil at "
    "zero-based position (n - 1) * 0.95"
)

# CSS Color 4 Display P3 / sRGB linear RGB to CIE XYZ matrices. The P3 white
# is the matrix row sum so neutral P3 values remain exactly achromatic in Lab.
P3_TO_XYZ = np.array([
    [0.4865709486482162, 0.26566769316909306, 0.1982172852343625],
    [0.2289745640697488, 0.6917385218365064, 0.079286914093745],
    [0.0, 0.04511338185890264, 1.043944368900976],
], dtype=np.float64)
XYZ_TO_P3 = np.linalg.inv(P3_TO_XYZ)
P3_WHITE = P3_TO_XYZ.sum(axis=1)
SRGB_TO_XYZ = np.array([
    [0.41239079926595934, 0.357584339383878, 0.1804807884018343],
    [0.21263900587151027, 0.715168678767756, 0.07219231536073371],
    [0.01933081871559182, 0.11919477979462598, 0.9505321522496607],
], dtype=np.float64)
# Match the engine's linear ProPhoto colorants. Adapt between the whites implied
# by the two matrices: rounded D65/D50 constants from different sources otherwise
# leave a visible neutral error in the blue channel.
PROPHOTO_TO_XYZ_D50 = np.array([
    [0.7976749, 0.1351917, 0.0313534],
    [0.2880402, 0.7118741, 0.0000857],
    [0.0, 0.0, 0.8252100],
], dtype=np.float64)
BRADFORD = np.array([
    [0.8951, 0.2664, -0.1614],
    [-0.7502, 1.7135, 0.0367],
    [0.0389, -0.0685, 1.0296],
], dtype=np.float64)
BRADFORD_D65_TO_D50 = np.linalg.solve(
    BRADFORD,
    np.diag(
        (BRADFORD @ PROPHOTO_TO_XYZ_D50.sum(axis=1)) / (BRADFORD @ P3_WHITE)
    ),
) @ BRADFORD
P3_TO_PROPHOTO_LINEAR = (
    np.linalg.inv(PROPHOTO_TO_XYZ_D50) @ BRADFORD_D65_TO_D50 @ P3_TO_XYZ
)

COLORCHECKER_SRGB_8BIT = np.array([
    [115, 82, 68], [194, 150, 130], [98, 122, 157], [87, 108, 67],
    [133, 128, 177], [103, 189, 170], [214, 126, 44], [80, 91, 166],
    [193, 90, 99], [94, 60, 108], [157, 188, 64], [224, 163, 46],
    [56, 61, 150], [70, 148, 73], [175, 54, 60], [231, 199, 31],
    [187, 86, 149], [8, 133, 161], [243, 243, 242], [200, 200, 200],
    [160, 160, 160], [122, 122, 121], [85, 85, 85], [52, 52, 52],
], dtype=np.float64)
COLORCHECKER_NAMES = [
    "dark_skin", "light_skin", "blue_sky", "foliage", "blue_flower", "bluish_green",
    "orange", "purplish_blue", "moderate_red", "purple", "yellow_green", "orange_yellow",
    "blue", "green", "red", "yellow", "magenta", "cyan",
    "white_9_5", "neutral_8", "neutral_6_5", "neutral_5", "neutral_3_5", "black_2",
]

FIXTURE_BANDS = [
    "neutral_grayscale", "colorchecker", "skin", "sky", "foliage",
    "highlight_edge", "red_clothing", "mixed_illuminants",
    "point_lights_night", "grain_halation_100pct",
]
FIXTURE_BAND_HEIGHT = 16
FIXTURE_WIDTH = 64


def _finite_array(values, name: str) -> np.ndarray:
    array = np.asarray(values, dtype=np.float64)
    if not np.isfinite(array).all():
        raise ValueError(f"{name} must contain only finite values; NaN/Inf is not a sample")
    return array


def _rgb_array(values, name: str) -> np.ndarray:
    array = _finite_array(values, name)
    if array.ndim == 0 or array.shape[-1] != 3:
        raise ValueError(f"{name} must have shape (..., 3), got {array.shape}")
    return array


def decode_srgb_cctf(encoded) -> np.ndarray:
    encoded = _finite_array(encoded, "sRGB CCTF input")
    nonnegative = np.maximum(encoded, 0.0)
    return np.where(
        encoded <= 0.040449936,
        encoded / 12.92,
        ((nonnegative + 0.055) / 1.055) ** 2.4,
    )


def encode_srgb_cctf(linear) -> np.ndarray:
    linear = _finite_array(linear, "sRGB CCTF output")
    signed_power = np.sign(linear) * np.abs(linear) ** (1.0 / 2.4)
    return np.where(
        linear <= 0.0031308,
        12.92 * linear,
        1.055 * signed_power - 0.055,
    )


def _xyz_to_lab(xyz: np.ndarray, white: np.ndarray) -> np.ndarray:
    delta = 6.0 / 29.0
    relative = xyz / white
    f = np.where(
        relative > delta ** 3,
        np.cbrt(relative),
        relative / (3.0 * delta ** 2) + 4.0 / 29.0,
    )
    lab = np.stack(
        (116.0 * f[..., 1] - 16.0,
         500.0 * (f[..., 0] - f[..., 1]),
         200.0 * (f[..., 1] - f[..., 2])),
        axis=-1,
    )
    if not np.isfinite(lab).all():
        raise ValueError("Lab conversion produced NaN or Inf")
    return lab


def p3_encoded_to_lab(encoded) -> np.ndarray:
    rgb = _rgb_array(encoded, "Display P3 encoded input")
    linear = decode_srgb_cctf(rgb)
    xyz = linear @ P3_TO_XYZ.T
    return _xyz_to_lab(xyz, P3_WHITE)


def p3_encoded_to_prophoto_linear(encoded) -> np.ndarray:
    """Decode P3 RGB and adapt XYZ D65 to linear ProPhoto RGB D50."""
    rgb = _rgb_array(encoded, "Display P3 encoded input")
    linear = decode_srgb_cctf(rgb)
    result = linear @ P3_TO_PROPHOTO_LINEAR.T
    if not np.isfinite(result).all():
        raise ValueError("ProPhoto conversion produced NaN or Inf")
    return result


def colorchecker_display_p3() -> np.ndarray:
    """Convert the published sRGB ColorChecker values to Display P3 encoded."""
    srgb_linear = decode_srgb_cctf(COLORCHECKER_SRGB_8BIT / 255.0)
    xyz = srgb_linear @ SRGB_TO_XYZ.T
    p3_linear = xyz @ XYZ_TO_P3.T
    p3 = encode_srgb_cctf(p3_linear)
    if not np.isfinite(p3).all() or np.any(p3 < -1e-12) or np.any(p3 > 1 + 1e-12):
        raise ValueError("ColorChecker conversion left the Display P3 encoded domain")
    return np.clip(p3, 0.0, 1.0)


def delta_e_2000(lab1, lab2):
    """Vectorized CIEDE2000, including the neutral-chroma hue rules."""
    first = _rgb_array(lab1, "Lab1")
    second = _rgb_array(lab2, "Lab2")
    try:
        first, second = np.broadcast_arrays(first, second)
    except ValueError as exc:
        raise ValueError(f"Lab shapes are not broadcast-compatible: {first.shape}, {second.shape}") from exc

    l1, a1, b1 = np.moveaxis(first, -1, 0)
    l2, a2, b2 = np.moveaxis(second, -1, 0)
    c1 = np.hypot(a1, b1)
    c2 = np.hypot(a2, b2)
    c_mean = (c1 + c2) / 2.0
    c_mean7 = c_mean ** 7
    g = 0.5 * (1.0 - np.sqrt(c_mean7 / (c_mean7 + 25.0 ** 7)))
    a1p = (1.0 + g) * a1
    a2p = (1.0 + g) * a2
    c1p = np.hypot(a1p, b1)
    c2p = np.hypot(a2p, b2)
    h1p = np.mod(np.arctan2(b1, a1p), 2.0 * np.pi)
    h2p = np.mod(np.arctan2(b2, a2p), 2.0 * np.pi)

    delta_lp = l2 - l1
    delta_cp = c2p - c1p
    chroma_product = c1p * c2p
    nonzero_chroma = chroma_product != 0.0
    delta_hp = h2p - h1p
    delta_hp = np.where(nonzero_chroma & (delta_hp > np.pi), delta_hp - 2.0 * np.pi, delta_hp)
    delta_hp = np.where(nonzero_chroma & (delta_hp < -np.pi), delta_hp + 2.0 * np.pi, delta_hp)
    delta_hp = np.where(nonzero_chroma, delta_hp, 0.0)
    delta_big_hp = 2.0 * np.sqrt(chroma_product) * np.sin(delta_hp / 2.0)

    mean_lp = (l1 + l2) / 2.0
    mean_cp = (c1p + c2p) / 2.0
    hue_sum = h1p + h2p
    hue_difference = np.abs(h1p - h2p)
    mean_hp = np.where(
        hue_difference <= np.pi,
        hue_sum / 2.0,
        np.where(hue_sum < 2.0 * np.pi, (hue_sum + 2.0 * np.pi) / 2.0,
                 (hue_sum - 2.0 * np.pi) / 2.0),
    )
    mean_hp = np.where(nonzero_chroma, mean_hp, hue_sum)
    degrees = np.pi / 180.0
    t = (1.0
         - 0.17 * np.cos(mean_hp - 30.0 * degrees)
         + 0.24 * np.cos(2.0 * mean_hp)
         + 0.32 * np.cos(3.0 * mean_hp + 6.0 * degrees)
         - 0.20 * np.cos(4.0 * mean_hp - 63.0 * degrees))
    delta_theta = 30.0 * degrees * np.exp(-((mean_hp - 275.0 * degrees) / (25.0 * degrees)) ** 2)
    mean_cp7 = mean_cp ** 7
    rc = 2.0 * np.sqrt(mean_cp7 / (mean_cp7 + 25.0 ** 7))
    sl = 1.0 + 0.015 * (mean_lp - 50.0) ** 2 / np.sqrt(20.0 + (mean_lp - 50.0) ** 2)
    sc = 1.0 + 0.045 * mean_cp
    sh = 1.0 + 0.015 * mean_cp * t
    rt = -np.sin(2.0 * delta_theta) * rc
    lightness_term = delta_lp / sl
    chroma_term = delta_cp / sc
    hue_term = delta_big_hp / sh
    delta_squared = (lightness_term ** 2 + chroma_term ** 2 + hue_term ** 2
                     + rt * chroma_term * hue_term)
    result = np.sqrt(np.maximum(delta_squared, 0.0))
    if not np.isfinite(result).all():
        raise ValueError("CIEDE2000 produced NaN or Inf")
    return float(result) if result.ndim == 0 else result


def percentile_linear(values, probability: float) -> float:
    values = _finite_array(values, "percentile samples").reshape(-1)
    if values.size == 0:
        raise ValueError("empty sample set has no percentile")
    if not np.isfinite(probability) or not 0.0 <= probability <= 1.0:
        raise ValueError("percentile probability must be finite and in [0, 1]")
    ordered = np.sort(values)
    position = (ordered.size - 1) * float(probability)
    lower = int(np.floor(position))
    upper = int(np.ceil(position))
    fraction = position - lower
    return float(ordered[lower] * (1.0 - fraction) + ordered[upper] * fraction)


def _summarize_flat_samples(samples: list[dict]) -> dict:
    if not samples:
        raise ValueError("empty sample set cannot produce a colour report")
    values = _finite_array([sample["delta_e00"] for sample in samples], "delta E samples")
    worst_index = int(np.argmax(values))
    return {
        "sample_count": len(samples),
        "median": percentile_linear(values, 0.5),
        "p95": percentile_linear(values, 0.95),
        "max": float(values[worst_index]),
        "worst_sample": samples[worst_index],
    }


def summarize_samples(samples) -> dict:
    samples = list(samples)
    summary = _summarize_flat_samples(samples)
    categories = {}
    for sample in samples:
        category = str(sample.get("category", "uncategorized"))
        categories.setdefault(category, []).append(sample)
    summary["by_category"] = {
        category: _summarize_flat_samples(category_samples)
        for category, category_samples in categories.items()
    }
    return summary


def build_delta_report(reference, candidate, *, names=None, categories=None, inputs=None) -> dict:
    reference = _rgb_array(reference, "reference encoded RGB")
    candidate = _rgb_array(candidate, "candidate encoded RGB")
    if reference.shape != candidate.shape:
        raise ValueError(f"reference/candidate shapes differ: {reference.shape}, {candidate.shape}")
    inputs = reference if inputs is None else _rgb_array(inputs, "input encoded RGB")
    if inputs.shape != reference.shape:
        raise ValueError(f"input/reference shapes differ: {inputs.shape}, {reference.shape}")
    shape = reference.shape
    reference = reference.reshape(-1, 3)
    candidate = candidate.reshape(-1, 3)
    inputs = inputs.reshape(-1, 3)
    if reference.shape[0] == 0:
        raise ValueError("empty sample set cannot produce a colour report")
    names = [f"sample_{index:06d}" for index in range(reference.shape[0])] if names is None else list(names)
    categories = ["uncategorized"] * reference.shape[0] if categories is None else list(categories)
    if len(names) != reference.shape[0] or len(categories) != reference.shape[0]:
        raise ValueError("names/categories must match the sample count")

    lab_reference = p3_encoded_to_lab(reference)
    lab_candidate = p3_encoded_to_lab(candidate)
    delta = np.asarray(delta_e_2000(lab_reference, lab_candidate)).reshape(-1)
    samples = []
    for index, value in enumerate(delta):
        samples.append({
            "name": str(names[index]),
            "category": str(categories[index]),
            "input_p3": inputs[index].tolist(),
            "reference_p3": reference[index].tolist(),
            "candidate_p3": candidate[index].tolist(),
            "delta_e00": float(value),
        })
    summary = summarize_samples(samples)
    return {**summary, "p95_definition": P95_DEFINITION, "samples": samples, "sample_shape": list(shape[:-1])}


def evaluate_lut_budget(summary: dict) -> dict:
    groups = summary.get("by_category")
    if not isinstance(groups, dict):
        raise ValueError("LUT budget requires independent category summaries")
    evaluated = {}
    for name in ("colorchecker", "neutral_gray"):
        if name not in groups:
            raise ValueError(f"LUT budget requires the {name} sample group")
        group = groups[name]
        median = float(group["median"])
        p95 = float(group["p95"])
        if not np.isfinite([median, p95]).all():
            raise ValueError(f"LUT budget inputs for {name} must be finite")
        evaluated[name] = {
            **group,
            "median_limit": MEDIAN_BUDGET,
            "p95_limit": P95_BUDGET,
            "passed": bool(median <= MEDIAN_BUDGET and p95 <= P95_BUDGET),
        }
    return {
        "median_limit": MEDIAN_BUDGET,
        "p95_limit": P95_BUDGET,
        "passed": all(group["passed"] for group in evaluated.values()),
        "scope": "independent ColorChecker and neutral-gray LUT-only budgets; dense grid is reported separately",
        "groups": evaluated,
    }


def trilinear_lut(table, rgb) -> np.ndarray:
    table = np.asarray(table)
    if (table.ndim != 4 or table.shape[-1] != 3
            or len(set(table.shape[:3])) != 1 or table.shape[0] < 2):
        raise ValueError(f"LUT shape must be (N, N, N, 3) with N >= 2, got {table.shape}")
    if not np.isfinite(table).all():
        raise ValueError("LUT must contain only finite values")
    rgb = _rgb_array(rgb, "LUT input")
    if np.any(rgb < 0.0) or np.any(rgb > 1.0):
        raise ValueError("LUT input is outside the encoded [0, 1] domain")
    original_shape = rgb.shape
    rgb = rgb.reshape(-1, 3)
    size = table.shape[0]
    coordinates = rgb * (size - 1)
    lower = np.floor(coordinates).astype(np.int64)
    upper = np.minimum(lower + 1, size - 1)
    fraction = coordinates - lower
    result = np.zeros((rgb.shape[0], 3), dtype=np.float64)
    # Asset order is table[B, G, R], with R fastest in serialized storage.
    for blue in (0, 1):
        for green in (0, 1):
            for red in (0, 1):
                indices = (lower[:, 2] if blue == 0 else upper[:, 2],
                           lower[:, 1] if green == 0 else upper[:, 1],
                           lower[:, 0] if red == 0 else upper[:, 0])
                weight = (fraction[:, 2] if blue else 1.0 - fraction[:, 2])
                weight = weight * (fraction[:, 1] if green else 1.0 - fraction[:, 1])
                weight = weight * (fraction[:, 0] if red else 1.0 - fraction[:, 0])
                result += weight[:, None] * table[indices]
    if not np.isfinite(result).all():
        raise ValueError("LUT interpolation produced NaN or Inf")
    return result.reshape(original_shape)


def load_validated_lut(recipe_path, preview_dir) -> tuple[dict, np.ndarray]:
    manifest = bake.check_assets(recipe_path, preview_dir)
    data = (Path(preview_dir) / manifest["lut_file"]).read_bytes()
    size = manifest["lut_size"]
    table = np.frombuffer(data, dtype="<f4").reshape(size, size, size, 3).copy()
    return manifest, table


def make_lut_probe_atlas() -> np.ndarray:
    # The same atlas construction as the baker; 17 levels include 17 neutrals,
    # RGB/CMY corners and off-33-grid interpolation probes.
    return bake.make_atlas(17)


def render_full_resolved(engine, frame: np.ndarray, delta: dict) -> tuple[np.ndarray, dict]:
    """Render full tier and retain the engine's strictly checked resolved params."""
    rgba, params = bake.render_full(engine, frame, delta)
    rgb = rgba[..., :3].astype(np.float64) / 65535.0
    if not np.isfinite(rgb).all():
        raise ValueError("full render contains NaN or Inf")
    return rgb, params


def render_full(engine, frame: np.ndarray, delta: dict) -> np.ndarray:
    rgb, _ = render_full_resolved(engine, frame, delta)
    return rgb


def run_lut_only(engine, recipe: dict, table: np.ndarray) -> dict:
    delta = bake.bake_delta(recipe)
    atlas = make_lut_probe_atlas()
    direct_atlas = render_full(engine, atlas, delta)
    colors = atlas.reshape(-1, 3)
    direct = [direct_atlas.reshape(-1, 3)]
    names = []
    categories = []
    for y, x in np.ndindex(atlas.shape[:2]):
        red, green, blue = atlas[y, x]
        names.append(f"grid17/y={y}/x={x}/R={red:.6f},G={green:.6f},B={blue:.6f}")
        categories.append("neutral_gray" if red == green == blue else "dense_grid")
    inputs = [colors]

    chart = colorchecker_display_p3()
    chart_direct = []
    for rgb in chart:
        frame = np.broadcast_to(rgb, (8, 8, 3)).copy()
        chart_direct.append(render_full(engine, frame, delta)[4, 4])
    inputs.append(chart)
    direct.append(np.asarray(chart_direct))
    names.extend(f"colorchecker/{name}" for name in COLORCHECKER_NAMES)
    categories.extend(["colorchecker"] * 24)

    encoded_input = np.concatenate(inputs)
    encoded_direct = np.concatenate(direct)
    encoded_lut = trilinear_lut(table, encoded_input)
    comparison = build_delta_report(
        encoded_direct, encoded_lut, names=names, categories=categories, inputs=encoded_input,
    )
    return {
        "group": "LUT-only",
        "reference": "shipping engine full direct, Display P3 encoded",
        "candidate": "formal 33-cubed LUT, CPU trilinear, Display P3 encoded",
        "tier": "full",
        "cctf": "sRGB piecewise decode before Display P3 linear to Lab D65",
        "sample_count": comparison["sample_count"],
        "p95_definition": comparison["p95_definition"],
        "sample_shape": comparison["sample_shape"],
        "samples": comparison["samples"],
        "category_summaries": comparison["by_category"],
        "budget": evaluate_lut_budget(comparison),
    }


def make_end_to_end_fixture() -> np.ndarray:
    height = FIXTURE_BAND_HEIGHT * len(FIXTURE_BANDS)
    fixture = np.zeros((height, FIXTURE_WIDTH, 3), dtype=np.float64)
    x = np.arange(FIXTURE_WIDTH)
    for band, name in enumerate(FIXTURE_BANDS):
        target = fixture[band * FIXTURE_BAND_HEIGHT:(band + 1) * FIXTURE_BAND_HEIGHT]
        if name == "neutral_grayscale":
            target[:] = np.linspace(0.0, 1.0, FIXTURE_WIDTH)[None, :, None]
        elif name == "colorchecker":
            chart = colorchecker_display_p3()
            for y in range(FIXTURE_BAND_HEIGHT):
                for xpos in range(FIXTURE_WIDTH):
                    patch = min(y * 4 // FIXTURE_BAND_HEIGHT, 3) * 6 + min(xpos * 6 // FIXTURE_WIDTH, 5)
                    target[y, xpos] = chart[patch]
        elif name == "skin":
            target[:] = colorchecker_display_p3()[0]
            target[..., 1] *= np.linspace(0.85, 1.1, FIXTURE_WIDTH)[None, :]
        elif name == "sky":
            target[..., 0] = 0.25
            target[..., 1] = np.linspace(0.35, 0.65, FIXTURE_WIDTH)[None, :]
            target[..., 2] = np.linspace(0.75, 1.0, FIXTURE_WIDTH)[None, :]
        elif name == "foliage":
            target[:] = colorchecker_display_p3()[3]
            target[..., 1] *= np.linspace(0.7, 1.25, FIXTURE_WIDTH)[None, :]
        elif name == "highlight_edge":
            target[:] = 0.02
            target[:, FIXTURE_WIDTH // 2:] = 1.0
            target[:, FIXTURE_WIDTH // 2 - 1:FIXTURE_WIDTH // 2 + 1] = [1.0, 0.55, 0.1]
        elif name == "red_clothing":
            target[:] = [0.62, 0.075, 0.055]
            folds = 0.82 + 0.18 * np.sin(np.linspace(0.0, 4.0 * np.pi, FIXTURE_WIDTH))
            target *= folds[None, :, None]
        elif name == "mixed_illuminants":
            warm = np.array([0.72, 0.48, 0.28])
            cool = np.array([0.26, 0.42, 0.72])
            mix = np.clip((x - 24.0) / 16.0, 0.0, 1.0)
            target[:] = warm * (1.0 - mix[None, :, None]) + cool * mix[None, :, None]
        elif name == "point_lights_night":
            target[:] = [0.004, 0.006, 0.012]
            xx, yy = np.meshgrid(np.arange(FIXTURE_WIDTH), np.arange(FIXTURE_BAND_HEIGHT))
            for cx, cy, rgb in (
                (10, 5, [1.0, 0.82, 0.48]),
                (31, 10, [0.52, 0.72, 1.0]),
                (52, 4, [1.0, 1.0, 1.0]),
            ):
                target[(xx - cx) ** 2 + (yy - cy) ** 2 <= 4] = rgb
        elif name == "grain_halation_100pct":
            xx, yy = np.meshgrid(np.arange(FIXTURE_WIDTH), np.arange(FIXTURE_BAND_HEIGHT))
            texture = 0.5 + 0.22 * np.sin(xx * 1.7 + yy * 2.3) + 0.12 * np.cos(xx * 0.31 - yy)
            target[:] = np.clip(texture[..., None] * np.array([0.8, 0.9, 1.0]), 0.0, 1.0)
            target[5:11, 27:37] = 1.0
    fixture = np.clip(fixture, 0.0, 1.0)
    return np.ascontiguousarray(fixture, dtype=np.float32)


def _fixture_categories() -> np.ndarray:
    categories = np.empty((FIXTURE_BAND_HEIGHT * len(FIXTURE_BANDS), FIXTURE_WIDTH), dtype=object)
    for band, name in enumerate(FIXTURE_BANDS):
        categories[band * FIXTURE_BAND_HEIGHT:(band + 1) * FIXTURE_BAND_HEIGHT, :] = name
    return categories


def _write_fixture_crops(output_dir: Path, fixture, direct, lut, product) -> list[str]:
    crops = output_dir / "crops"
    crops.mkdir(parents=True, exist_ok=True)
    written = []
    for band, name in enumerate(FIXTURE_BANDS):
        rows = slice(band * FIXTURE_BAND_HEIGHT, (band + 1) * FIXTURE_BAND_HEIGHT)
        path = crops / f"{name}_direct_lut_and_raw_product.npz"
        np.savez_compressed(
            path,
            input_display_p3_encoded=fixture[rows],
            direct_display_p3_encoded=direct[rows],
            lut_display_p3_encoded=lut[rows],
            product_prophoto_encoded_pre_output_transform=product[rows],
        )
        written.append(str(path.relative_to(output_dir)))
    return written


def run_end_to_end(engine, recipe: dict, table: np.ndarray, output_dir=None) -> dict:
    fixture = make_end_to_end_fixture()
    direct = render_full(engine, fixture, bake.bake_delta(recipe))
    lut = trilinear_lut(table, fixture)
    count = fixture.shape[0] * fixture.shape[1]
    comparison = build_delta_report(
        direct, lut,
        names=[f"fixture/pixel_{index:06d}" for index in range(count)],
        categories=list(_fixture_categories().reshape(-1)),
        inputs=fixture,
    )
    product_wire = dict(recipe["wire"])
    product, product_params = render_full_resolved(
        engine,
        p3_encoded_to_prophoto_linear(fixture),
        product_wire,
    )
    result = {
        "status": "partial",
        "incomplete_reasons": [
            "the real OutputTransformer has not been applied to raw product-full output",
            "final Display P3 product output and its delta E comparison are not implemented",
        ],
        "direct_lut_comparison": comparison,
        "shipping_full_direct": {
            "sample_count": count,
            "tier": "full",
            "output_color_space": "Display P3",
            "purpose": "same P3 bake override as the formal LUT; direct/LUT interpolation only",
        },
        "product_full": {
            "status": "partial",
            "stage": "pre-output-transform",
            "sample_count": count,
            "tier": "full",
            "film_stock": product_params["film_stock"],
            "print_stock": product_params["print_stock"],
            "grain_seed": product_params["grain_seed"],
            "input_color_space": product_params["input_color_space"],
            "input_cctf_decoding": product_params["input_cctf_decoding"],
            "output_color_space": product_params["output_color_space"],
            "output_cctf_encoding": product_params["output_cctf_encoding"],
            "auto_exposure_method": product_params["auto_exposure_method"],
            "output_transform": {
                "name": "withoutLightness",
                "target": "Display P3",
                "applied": False,
                "delta_e00": None,
                "reason": "raw encoded ProPhoto product-full output is stored separately and is not mixed into P3 delta E",
            },
        },
        "approximation_differences": {
            "spatial_effects": "product full retains the complete spatial model; bake LUT is pointwise",
            "random_effects": "product full retains product grain/glare behavior and its own seed",
            "auto_exposure": "product full retains balanced auto exposure; direct uses the P3 bake override",
        },
    }
    if output_dir is not None:
        result["crop_files"] = _write_fixture_crops(Path(output_dir), fixture, direct, lut, product)
    return result


def generate_report(library, resources, recipe_path, preview_dir, output_dir, mode="both") -> dict:
    if mode not in {"both", "lut-only", "end-to-end"}:
        raise ValueError(f"unknown report mode: {mode}")
    recipe = bake.load_recipe(recipe_path)
    material_lock_path = Path(recipe_path).parent / "materials.lock.json"
    material_lock_sha256 = hashlib.sha256(material_lock_path.read_bytes()).hexdigest()
    manifest, table = load_validated_lut(recipe_path, preview_dir)
    if table.shape != (33, 33, 33, 3):
        raise ValueError(f"formal preview LUT must be 33 cubed, got {table.shape}")

    # No engine substitute: a formal report requires the actual shipping ABI.
    from spk_ctypes import Engine

    report = {
        "schema_version": 1,
        "recipe_id": recipe["id"],
        "recipe_revision": recipe["revision"],
        "recipe_sha256": manifest["recipe_sha256"],
        "material_lock_sha256": material_lock_sha256,
        "lut_sha256": manifest["lut_sha256"],
        "asset_engine_build_info": manifest["engine_build_info"],
        "p95_definition": P95_DEFINITION,
        "delta_e": "CIEDE2000",
        "groups": {},
    }
    with Engine(library=str(library), resources=str(resources)) as engine:
        report["report_engine_build_info"] = engine.build_info
        if mode in {"both", "lut-only"}:
            report["groups"]["lut_only"] = run_lut_only(engine, recipe, table)
        if mode in {"both", "end-to-end"}:
            report["groups"]["end_to_end"] = run_end_to_end(
                engine, recipe, table, output_dir=Path(output_dir),
            )
    partial = any(group.get("status") == "partial" for group in report["groups"].values())
    report["status"] = "partial" if partial else "complete"
    if partial:
        report["incomplete_reasons"] = [
            reason
            for group in report["groups"].values()
            for reason in group.get("incomplete_reasons", [])
        ]
    return report


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", required=True, help="real shipping engine dylib")
    parser.add_argument("--resources", required=True, help="shipping EngineResources directory")
    parser.add_argument("--recipe", required=True, help="canonical recipe JSON")
    parser.add_argument("--preview", required=True, help="formal preview asset directory")
    parser.add_argument("--output", required=True, help="ignored validation output directory")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--lut-only", dest="mode", action="store_const", const="lut-only")
    mode.add_argument("--end-to-end", dest="mode", action="store_const", const="end-to-end")
    parser.set_defaults(mode="both")
    return parser


def main(argv=None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    output = Path(args.output)
    try:
        report = generate_report(
            args.library, args.resources, args.recipe, args.preview, output, args.mode,
        )
        output.mkdir(parents=True, exist_ok=True)
        destination = output / "report.json"
        destination.write_text(
            json.dumps(report, ensure_ascii=False, indent=2, sort_keys=True, allow_nan=False) + "\n",
            encoding="utf-8",
        )
    except (ImportError, OSError, ValueError, RuntimeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    lut_only = report["groups"].get("lut_only")
    if lut_only is not None and not lut_only["budget"]["passed"]:
        print(f"failed: LUT-only delta E budget exceeded; see {destination}", file=sys.stderr)
        return 2
    if report.get("status") != "complete":
        reasons = "; ".join(report.get("incomplete_reasons", [])) or "unfinished report group"
        print(f"partial: {reasons}; see {destination}", file=sys.stderr)
        return 3
    print(f"ok: {destination}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
