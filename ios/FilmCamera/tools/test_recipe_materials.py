#!/usr/bin/env python3
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import recipe_materials as materials
from recipe_catalog import canonical_bytes

HERE = Path(__file__).resolve().parent
APP = HERE.parent
ROOT = APP.parents[1]
RECIPE_DIR = APP / "Resources/Recipes"
CATALOG = RECIPE_DIR / "catalog.json"
COMMITTED_LOCK = RECIPE_DIR / "materials.lock.json"
TOOL = HERE / "recipe_materials.py"
EXPECTED_FILES = {
    "profiles/kodak_2383.json",
    "profiles/kodak_portra_400.json",
    "profiles/kodak_portra_endura.json",
    "profiles/kodak_vision3_250d.json",
    "profiles/kodak_vision3_500t.json",
    "minilab/index.json",
    "minilab/kodak_portra_400__kodak_portra_endura.lut3d",
    "minilab/kodak_portra_400__kodak_portra_endura_pp.lut3d",
    "neutral_print_filters.json",
    "neutral_print_filters_colour.json",
    "print_luts.json",
    "spektralab_constants.bin",
}


def run_cli(*arguments: object) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(
        [sys.executable, str(TOOL), *(str(argument) for argument in arguments)],
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )


def git_bytes(repo: Path, revision: str, path: str) -> bytes:
    return subprocess.check_output(
        ["git", "-C", str(repo), "show", f"{revision}:{path}"])


def make_fixture_resources(root: Path) -> None:
    index = json.loads(git_bytes(ROOT, "HEAD", "engine/resources/minilab/index.json"))
    for relative in sorted(EXPECTED_FILES):
        path = root.joinpath(*relative.split("/"))
        path.parent.mkdir(parents=True, exist_ok=True)
        if relative == "minilab/index.json":
            path.write_bytes(canonical_bytes(index))
        else:
            path.write_bytes(f"fixture:{relative}\n".encode("utf-8"))


class MaterialLockTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.resources = Path(self.temporary.name) / "resources"
        make_fixture_resources(self.resources)
        self.lock = Path(self.temporary.name) / "materials.lock.json"
        self.lock.write_bytes(canonical_bytes(materials.build_lock(
            CATALOG, [self.resources])))

    def tearDown(self):
        self.temporary.cleanup()

    def test_lock_covers_exact_recipe_minilab_and_shared_material_closure(self):
        locked = json.loads(self.lock.read_text(encoding="utf-8"))
        self.assertEqual({"schema_version", "files"}, set(locked))
        self.assertEqual(1, locked["schema_version"])
        self.assertEqual(EXPECTED_FILES, set(locked["files"]))
        for relative, digest in locked["files"].items():
            with self.subTest(relative=relative):
                self.assertRegex(digest, r"^[0-9a-f]{64}$")
                self.assertNotIn("\\", relative)
                self.assertNotIn("..", Path(relative).parts)
                self.assertFalse(Path(relative).is_absolute())
        materials.check_lock(CATALOG, self.lock, [self.resources])

    def test_every_locked_material_mutation_is_rejected(self):
        for relative in sorted(EXPECTED_FILES):
            with self.subTest(relative=relative):
                path = self.resources.joinpath(*relative.split("/"))
                original = path.read_bytes()
                try:
                    path.write_bytes(original + b"\n")
                    with self.assertRaises((ValueError, FileNotFoundError)):
                        materials.check_lock(CATALOG, self.lock, [self.resources])
                finally:
                    path.write_bytes(original)
        materials.check_lock(CATALOG, self.lock, [self.resources])

    def test_missing_locked_material_is_rejected(self):
        target = self.resources / "spektralab_constants.bin"
        target.unlink()
        with self.assertRaises(FileNotFoundError):
            materials.check_lock(CATALOG, self.lock, [self.resources])

    def test_conflicting_bytes_for_same_path_across_resource_roots_are_rejected(self):
        other = Path(self.temporary.name) / "other-resources"
        conflict = other / "profiles/kodak_2383.json"
        conflict.parent.mkdir(parents=True)
        conflict.write_bytes(b"conflicting profile bytes\n")
        with self.assertRaisesRegex(ValueError, "conflicting"):
            materials.check_lock(CATALOG, self.lock, [self.resources, other])

    def test_unsafe_lock_paths_are_rejected(self):
        for relative in ("../outside", "profiles\\kodak_2383.json", "/absolute/path", "C:/absolute/path"):
            with self.subTest(relative=relative):
                unsafe = {"schema_version": 1, "files": {relative: "0" * 64}}
                self.lock.write_bytes(canonical_bytes(unsafe))
                with self.assertRaisesRegex(ValueError, "unsafe"):
                    materials.check_lock(CATALOG, self.lock, [self.resources])


    def invalid_minilab_indexes(self):
        pair = "kodak_portra_400|kodak_portra_endura"
        return [
            ("pairs", {"version": 1, "pairs": []}),
            ("entry", {"version": 1, "pairs": {pair: {"sRGB": []}}}),
        ]

    def test_non_object_minilab_structures_raise_value_error(self):
        index_path = self.resources / "minilab/index.json"
        original = index_path.read_bytes()
        for label, index in self.invalid_minilab_indexes():
            with self.subTest(invalid=label):
                index_path.write_bytes(canonical_bytes(index))
                with self.assertRaisesRegex(ValueError, "invalid minilab"):
                    materials.build_lock(CATALOG, [self.resources])
        index_path.write_bytes(original)

    def test_cli_non_object_minilab_structures_do_not_traceback(self):
        index_path = self.resources / "minilab/index.json"
        original = index_path.read_bytes()
        for label, index in self.invalid_minilab_indexes():
            with self.subTest(invalid=label):
                index_path.write_bytes(canonical_bytes(index))
                result = run_cli(
                    "check-lock", "--catalog", CATALOG, "--lock", self.lock,
                    "--resources", self.resources,
                )
                self.assertEqual(1, result.returncode)
                self.assertNotIn(b"Traceback", result.stderr)
                self.assertIn(b"invalid minilab", result.stderr)
        index_path.write_bytes(original)


class GitStagingTests(unittest.TestCase):
    def init_repo(self, root: Path) -> None:
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        subprocess.run(["git", "-C", str(root), "config", "user.email", "tests@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(root), "config", "user.name", "Recipe Tests"], check=True)
        subprocess.run(["git", "-C", str(root), "config", "core.autocrlf", "false"], check=True)

    def commit_all(self, root: Path) -> None:
        subprocess.run(["git", "-C", str(root), "add", "engine"], check=True)
        subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "fixture"], check=True)

    def test_stage_applies_product_overlay_and_excludes_metal_archives(self):
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary) / "repo"
            files = {
                "engine/resources/profiles/example.json": b'{"source":"base"}\n',
                "engine/resources/neutral_print_filters.json": b"base filters\n",
                "engine/resources/spektralab.metallib": b"metal library\n",
                "engine/resources/spektralab.metalar": b"metal archive\n",
                "engine/resources_product/profiles/example.json": b'{"source":"product"}\n',
                "engine/resources_product/profiles/only_product.json": b'{"product":true}\n',
                "engine/resources_product/neutral_print_filters_colour.json": b"colour filters\n",
                "engine/resources_product/neutral_print_filters.json": b"must not overlay\n",
                "engine/resources_product/NOTICE.md": b"product notice\n",
            }
            for relative, raw in files.items():
                path = repo / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(raw)
            self.init_repo(repo)
            self.commit_all(repo)
            output = Path(temporary) / "staged"
            materials.stage_resources(repo, "HEAD", output)
            self.assertEqual(files["engine/resources_product/profiles/example.json"],
                             (output / "profiles/example.json").read_bytes())
            self.assertEqual(files["engine/resources_product/profiles/only_product.json"],
                             (output / "profiles/only_product.json").read_bytes())
            self.assertEqual(files["engine/resources_product/neutral_print_filters_colour.json"],
                             (output / "neutral_print_filters_colour.json").read_bytes())
            self.assertEqual(files["engine/resources/neutral_print_filters.json"],
                             (output / "neutral_print_filters.json").read_bytes())
            self.assertEqual(b"product notice\n", (output / "PRODUCT_PROFILES_NOTICE.md").read_bytes())
            self.assertFalse(list(output.rglob("*.metallib")))
            self.assertFalse(list(output.rglob("*.metalar")))
            self.assertEqual(b'{"source":"base"}\n',
                             (repo / "engine/resources/profiles/example.json").read_bytes())

    def test_stage_rejects_uncommitted_material_changes(self):
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary) / "repo"
            source = repo / "engine/resources/profiles/example.json"
            source.parent.mkdir(parents=True)
            source.write_bytes(b"committed\n")
            self.init_repo(repo)
            self.commit_all(repo)
            source.write_bytes(b"uncommitted\n")
            with self.assertRaisesRegex(ValueError, "uncommitted"):
                materials.stage_resources(repo, "HEAD", Path(temporary) / "staged")
            self.assertEqual(b"uncommitted\n", source.read_bytes())

    def make_clean_source_repo(self, repo: Path) -> bytes:
        source = repo / "engine/resources/profiles/example.json"
        source.parent.mkdir(parents=True)
        source.write_bytes(b'{"source":"base"}\n')
        (repo / materials.PRODUCT_ROOT).mkdir(parents=True)
        self.init_repo(repo)
        self.commit_all(repo)
        return source.read_bytes()

    def make_directory_alias(self, link: Path, target: Path) -> None:
        try:
            link.symlink_to(target, target_is_directory=True)
        except OSError:
            if os.name != "nt":
                raise
            result = subprocess.run(
                ["cmd", "/c", "mklink", "/J", str(link), str(target)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
            )
            if result.returncode:
                self.fail("cannot create directory alias: " +
                          result.stderr.decode("utf-8", "replace"))

    def test_stage_rejects_output_at_or_below_either_source_root(self):
        for source_root in (materials.BASE_ROOT, materials.PRODUCT_ROOT):
            for descendant in (False, True):
                with self.subTest(source_root=source_root, descendant=descendant):
                    with tempfile.TemporaryDirectory() as temporary:
                        repo = Path(temporary) / "repo"
                        original = self.make_clean_source_repo(repo)
                        output = repo / source_root
                        if descendant:
                            output = output / "new/nested/staging"
                        with self.assertRaisesRegex(ValueError, "source"):
                            materials.stage_resources(repo, "HEAD", output)
                        self.assertEqual(original,
                                         (repo / "engine/resources/profiles/example.json").read_bytes())
                        if descendant:
                            self.assertFalse(output.exists())

    def test_stage_rejects_symlinked_output_at_or_below_source_root(self):
        for source_root in (materials.BASE_ROOT, materials.PRODUCT_ROOT):
            for descendant in (False, True):
                with self.subTest(source_root=source_root, descendant=descendant):
                    with tempfile.TemporaryDirectory() as temporary:
                        repo = Path(temporary) / "repo"
                        original = self.make_clean_source_repo(repo)
                        alias = Path(temporary) / "source-alias"
                        self.make_directory_alias(alias, repo / source_root)
                        output = alias / "new-staging" if descendant else alias
                        with self.assertRaisesRegex(ValueError, "source"):
                            materials.stage_resources(repo, "HEAD", output)
                        self.assertEqual(original,
                                         (repo / "engine/resources/profiles/example.json").read_bytes())
                        if descendant:
                            self.assertFalse((repo / source_root / "new-staging").exists())

    def test_stage_allows_normal_ios_build_output(self):
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary) / "repo"
            self.make_clean_source_repo(repo)
            output = repo / "ios/build/recipe-EngineResources"
            self.assertEqual(1, materials.stage_resources(repo, "HEAD", output))
            self.assertEqual(b'{"source":"base"}\n',
                             (output / "profiles/example.json").read_bytes())

    def test_real_cli_stages_git_bytes_and_writes_and_checks_real_lock(self):
        with tempfile.TemporaryDirectory() as temporary:
            staged = Path(temporary) / "EngineResources"
            generated = Path(temporary) / "materials.lock.json"
            before = subprocess.check_output([
                "git", "-C", str(ROOT), "status", "--porcelain", "--",
                "engine/resources", "engine/resources_product",
            ])
            result = run_cli("stage", "--repo", ROOT, "--revision", "HEAD", "--output", staged)
            self.assertEqual(0, result.returncode, result.stderr.decode("utf-8", "replace"))

            relative = "engine/resources/profiles/kodak_portra_400.json"
            git_raw = git_bytes(ROOT, "HEAD", relative)
            staged_raw = (staged / "profiles/kodak_portra_400.json").read_bytes()
            self.assertEqual(git_raw, staged_raw)
            self.assertNotIn(b"\r\n", staged_raw)
            product_notice = git_bytes(ROOT, "HEAD", "engine/resources_product/NOTICE.md")
            self.assertEqual(product_notice, (staged / "PRODUCT_PROFILES_NOTICE.md").read_bytes())
            product_filters = git_bytes(
                ROOT, "HEAD", "engine/resources_product/neutral_print_filters_colour.json")
            self.assertEqual(product_filters,
                             (staged / "neutral_print_filters_colour.json").read_bytes())
            self.assertFalse(list(staged.rglob("*.metallib")))
            self.assertFalse(list(staged.rglob("*.metalar")))

            result = run_cli(
                "write-lock", "--catalog", CATALOG,
                "--resources", staged, "--output", generated,
            )
            self.assertEqual(0, result.returncode, result.stderr.decode("utf-8", "replace"))
            self.assertEqual(COMMITTED_LOCK.read_bytes(), generated.read_bytes())
            self.assertEqual(canonical_bytes(json.loads(generated.read_text(encoding="utf-8"))),
                             generated.read_bytes())
            result = run_cli(
                "check-lock", "--catalog", CATALOG, "--lock", COMMITTED_LOCK,
                "--resources", staged,
            )
            self.assertEqual(0, result.returncode, result.stderr.decode("utf-8", "replace"))
            self.assertIn(b"12 files", result.stdout)
            after = subprocess.check_output([
                "git", "-C", str(ROOT), "status", "--porcelain", "--",
                "engine/resources", "engine/resources_product",
            ])
            self.assertEqual(before, after)


if __name__ == "__main__":
    unittest.main()
