#!/usr/bin/env python3
"""Load the canonical fixed LookRecipe catalog and recipe JSON files."""
from __future__ import annotations

import json
from pathlib import Path


def canonical_bytes(value: dict) -> bytes:
    """Match bake_preview_lut.py, including exactly one trailing LF."""
    return (json.dumps(value, sort_keys=True, separators=(",", ":"),
                       ensure_ascii=False) + "\n").encode("utf-8")


def _load_canonical(path: Path, label: str) -> dict:
    raw = Path(path).read_bytes()
    try:
        value = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"invalid {label} JSON: {exc}") from exc
    if not isinstance(value, dict):
        raise ValueError(f"{label} root must be an object")
    if canonical_bytes(value) != raw:
        raise ValueError(f"{label} is not in canonical serialized form")
    return value


def load_catalog(path: Path) -> dict:
    return _load_canonical(path, "catalog")


def load_recipe(path: Path) -> dict:
    return _load_canonical(path, "recipe")
