#!/usr/bin/env python3
"""Stage shipping resources from Git bytes and lock the recipe material closure."""
from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path, PurePosixPath, PureWindowsPath

from recipe_catalog import canonical_bytes, load_catalog, load_recipe

BASE_ROOT = "engine/resources"
PRODUCT_ROOT = "engine/resources_product"
SHARED_MATERIALS = frozenset({
    "minilab/index.json",
    "neutral_print_filters.json",
    "neutral_print_filters_colour.json",
    "print_luts.json",
    "spektralab_constants.bin",
})


def _git(repo: Path, arguments: list[str]) -> bytes:
    result = subprocess.run(
        ["git", "-C", str(repo), *arguments],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.returncode:
        message = result.stderr.decode("utf-8", "replace").strip()
        raise ValueError(f"git {' '.join(arguments[:1])} failed: {message}")
    return result.stdout


def stage_resources(repo: Path, revision: str, output: Path) -> int:
    """Reproduce the iOS resource overlay without reading worktree file bytes."""
    repo = Path(repo).resolve()
    output = Path(output).resolve()
    for source_root in (BASE_ROOT, PRODUCT_ROOT):
        resolved_source = (repo / source_root).resolve()
        if output == resolved_source or resolved_source in output.parents:
            raise ValueError(
                f"staging output resolves to a material source root or its descendant: {output}")
    dirty = _git(repo, [
        "status", "--porcelain", "-z", "--", BASE_ROOT, PRODUCT_ROOT,
    ])
    if dirty:
        raise ValueError(
            "uncommitted material changes under engine/resources or "
            "engine/resources_product; commit or restore them before staging")

    listing = _git(repo, [
        "ls-tree", "-r", "-z", "--name-only", revision, "--", BASE_ROOT, PRODUCT_ROOT,
    ])
    source_paths = [path.decode("utf-8") for path in listing.split(b"\0") if path]
    copied = 0

    def copy_blob(source: str, destination: str) -> None:
        nonlocal copied
        target = output.joinpath(*destination.split("/"))
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(_git(repo, ["show", f"{revision}:{source}"]))
        copied += 1

    for source in source_paths:
        if not source.startswith(BASE_ROOT + "/"):
            continue
        relative = source[len(BASE_ROOT) + 1:]
        if PurePosixPath(relative).suffix in {".metallib", ".metalar"}:
            continue
        copy_blob(source, relative)

    for source in source_paths:
        if not source.startswith(PRODUCT_ROOT + "/"):
            continue
        relative = source[len(PRODUCT_ROOT) + 1:]
        path = PurePosixPath(relative)
        if path.parent.as_posix() == "profiles" and path.suffix == ".json":
            copy_blob(source, relative)
        elif relative == "NOTICE.md":
            copy_blob(source, "PRODUCT_PROFILES_NOTICE.md")
        elif relative == "neutral_print_filters_colour.json":
            copy_blob(source, relative)
    return copied


def _validate_relative_path(relative: object) -> str:
    if not isinstance(relative, str) or not relative or "\\" in relative:
        raise ValueError(f"unsafe material path: {relative!r}")
    posix = PurePosixPath(relative)
    windows = PureWindowsPath(relative)
    parts = relative.split("/")
    if (posix.is_absolute() or windows.is_absolute() or windows.drive or
            any(part in {"", ".", ".."} for part in parts)):
        raise ValueError(f"unsafe material path: {relative!r}")
    return relative


class _ResourceReader:
    def __init__(self, roots: list[Path]):
        self.roots = [Path(root) for root in roots]
        self.cache: dict[str, bytes] = {}

    def read(self, relative: str) -> bytes:
        _validate_relative_path(relative)
        if relative in self.cache:
            return self.cache[relative]
        matches = []
        for root in self.roots:
            path = root.joinpath(*relative.split("/"))
            if path.is_file():
                matches.append((path, path.read_bytes()))
        if not matches:
            raise FileNotFoundError(f"missing locked material: {relative}")
        first_path, first = matches[0]
        for path, raw in matches[1:]:
            if raw != first:
                raise ValueError(
                    f"conflicting resource bytes for {relative}: "
                    f"{first_path} != {path}")
        self.cache[relative] = first
        return first


def _recipe_pairs(catalog_path: Path) -> list[tuple[str, str]]:
    catalog = load_catalog(catalog_path)
    pairs = []
    for recipe_id in catalog["recipe_ids"]:
        if not isinstance(recipe_id, str) or not recipe_id or any(
                token in recipe_id for token in ("/", "\\", "..")):
            raise ValueError(f"unsafe recipe id: {recipe_id!r}")
        recipe = load_recipe(catalog_path.parent / f"{recipe_id}.json")
        if recipe.get("id") != recipe_id:
            raise ValueError(f"recipe id mismatch: {recipe_id}")
        wire = recipe["wire"]
        film = wire["film_stock"]
        paper = wire["print_stock"]
        if not isinstance(film, str) or not isinstance(paper, str):
            raise ValueError(f"stock pair must be strings: {recipe_id}")
        for stock in (film, paper):
            if (not stock or "/" in stock or "\\" in stock or
                    stock in {".", ".."}):
                raise ValueError(f"unsafe stock id: {stock!r}")
        pairs.append((film, paper))
    return pairs


def _required_materials(catalog_path: Path, resources: _ResourceReader) -> set[str]:
    pairs = _recipe_pairs(catalog_path)
    required = set(SHARED_MATERIALS)
    for film, paper in pairs:
        required.add(f"profiles/{film}.json")
        required.add(f"profiles/{paper}.json")

    raw_index = resources.read("minilab/index.json")
    try:
        index = json.loads(raw_index.decode("utf-8"))
        entries_by_pair = index["pairs"]
    except (UnicodeDecodeError, json.JSONDecodeError, KeyError, TypeError) as exc:
        raise ValueError(f"invalid minilab index: {exc}") from exc
    if not isinstance(entries_by_pair, dict):
        raise ValueError("invalid minilab index: pairs must be an object")
    for film, paper in pairs:
        spaces = entries_by_pair.get(f"{film}|{paper}")
        if spaces is None:
            continue
        if not isinstance(spaces, dict):
            raise ValueError(f"invalid minilab pair: {film}|{paper}")
        for color_space, entry in spaces.items():
            if not isinstance(entry, dict):
                raise ValueError(
                    f"invalid minilab entry: {film}|{paper} {color_space} must be an object")
            name = entry.get("file")
            _validate_relative_path(name)
            if PurePosixPath(name).name != name:
                raise ValueError(f"unsafe minilab LUT path: {name!r}")
            required.add(f"minilab/{name}")
    return required


def build_lock(catalog_path: Path, resources: list[Path]) -> dict:
    reader = _ResourceReader(resources)
    required = _required_materials(Path(catalog_path), reader)
    files = {
        relative: hashlib.sha256(reader.read(relative)).hexdigest()
        for relative in sorted(required)
    }
    return {"files": files, "schema_version": 1}


def write_lock(catalog_path: Path, resources: list[Path], output: Path) -> dict:
    lock = build_lock(catalog_path, resources)
    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(canonical_bytes(lock))
    return lock


def _load_lock(path: Path) -> dict:
    raw = Path(path).read_bytes()
    try:
        lock = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"invalid material lock JSON: {exc}") from exc
    if not isinstance(lock, dict) or canonical_bytes(lock) != raw:
        raise ValueError("material lock is not canonical serialized JSON")
    if set(lock) != {"files", "schema_version"} or lock["schema_version"] != 1:
        raise ValueError("unsupported material lock schema")
    if not isinstance(lock["files"], dict):
        raise ValueError("material lock files must be an object")
    for relative, digest in lock["files"].items():
        _validate_relative_path(relative)
        if not isinstance(digest, str) or len(digest) != 64 or any(
                character not in "0123456789abcdef" for character in digest):
            raise ValueError(f"invalid SHA-256 for {relative}")
    return lock


def check_lock(catalog_path: Path, lock_path: Path, resources: list[Path]) -> dict:
    locked = _load_lock(Path(lock_path))
    expected = build_lock(Path(catalog_path), resources)
    if locked != expected:
        if locked["files"].keys() != expected["files"].keys():
            raise ValueError("material lock closure mismatch")
        for relative in sorted(expected["files"]):
            if locked["files"][relative] != expected["files"][relative]:
                raise ValueError(f"material SHA-256 mismatch: {relative}")
        raise ValueError("material lock mismatch")
    return locked


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)

    stage = commands.add_parser("stage", help="stage raw Git blob resources")
    stage.add_argument("--repo", required=True, type=Path)
    stage.add_argument("--revision", required=True)
    stage.add_argument("--output", required=True, type=Path)

    write = commands.add_parser("write-lock", help="write the material SHA-256 lock")
    write.add_argument("--catalog", required=True, type=Path)
    write.add_argument("--resources", required=True, action="append", type=Path)
    write.add_argument("--output", required=True, type=Path)

    check = commands.add_parser("check-lock", help="verify the material SHA-256 lock")
    check.add_argument("--catalog", required=True, type=Path)
    check.add_argument("--lock", required=True, type=Path)
    check.add_argument("--resources", required=True, action="append", type=Path)
    return parser


def main(argv: list[str] | None = None) -> int:
    arguments = build_parser().parse_args(argv)
    try:
        if arguments.command == "stage":
            count = stage_resources(arguments.repo, arguments.revision, arguments.output)
            print(f"staged {count} Git blobs -> {arguments.output}")
        elif arguments.command == "write-lock":
            lock = write_lock(arguments.catalog, arguments.resources, arguments.output)
            print(f"material lock: {len(lock['files'])} files -> {arguments.output}")
        else:
            lock = check_lock(arguments.catalog, arguments.lock, arguments.resources)
            print(f"material lock: {len(lock['files'])} files - OK")
    except (OSError, ValueError) as exc:
        print(f"recipe_materials.py: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
