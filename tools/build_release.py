"""Build and verify one complete SBG payload for clean installs and updates.

This does not install, activate, or modify an existing installation. Install the
verified RBZ through SketchUp's Extension Manager, then restart the host.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import subprocess
import zipfile


MANIFEST = "sbg-release.json"
PRESERVED = ["solid_building_group_build/company_defaults.json"]
PRIVATE_ASSETS = {"solid_building_group_build/icons/company-report-logo.png"}
TEXT_SUFFIXES = {".rb", ".py", ".json", ".html", ".js", ".css", ".svg", ".txt", ".csv", ".yml", ".yaml", ".md"}
EXECUTABLE_SUFFIXES = {".rb", ".rbe", ".rbs", ".py", ".pyc", ".js"}
REQUIRED = {"solid_building_group_build.rb", "solid_building_group_build/main.rb", "solid_building_group_build/release_entry.rb"}


def safe_path(value: str) -> str:
    path = PurePosixPath(value)
    if (not value or "\\" in value or ":" in value or "\0" in value
            or path.is_absolute() or any(part in {".", "..", ""} for part in value.split("/"))):
        raise ValueError(f"Unsafe release path: {value!r}")
    if value != "solid_building_group_build.rb" and not value.startswith("solid_building_group_build/"):
        raise ValueError(f"Not an SBG runtime path: {value}")
    return value


def production_paths(root: Path) -> list[str]:
    tracked = subprocess.check_output(
        ["git", "ls-files", "-z", "--", "solid_building_group_build.rb", "solid_building_group_build/"], cwd=root
    ).decode("utf-8").split("\0")
    return sorted(path for path in tracked if path and path not in PRESERVED and path not in PRIVATE_ASSETS
                  and not any(part in {"fixtures", "__pycache__"} for part in PurePosixPath(path).parts)
                  and not PurePosixPath(path).name.startswith("test_")
                  and PurePosixPath(path).suffix != ".pyc")


def release_id(files: dict[str, str]) -> str:
    inventory = "".join(f"{path}\0{digest}\n" for path, digest in sorted(files.items()))
    return hashlib.sha256(inventory.encode("utf-8")).hexdigest()


def read_manifest(raw: bytes, *, require_entry: bool = True) -> dict:
    def unique_pairs(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError(f"Duplicate manifest key: {key}")
            result[key] = value
        return result

    manifest = json.loads(raw, object_pairs_hook=unique_pairs)
    if manifest.get("schema_version") != 1 or not isinstance(manifest.get("files"), dict):
        raise ValueError("Unsupported release manifest")
    files = manifest["files"]
    required = REQUIRED if require_entry else REQUIRED - {'solid_building_group_build/release_entry.rb'}
    if not required.issubset(files):
        raise ValueError("Release loader, recovery entry or main entry point is missing")
    for path, digest in files.items():
        safe_path(path)
        if not isinstance(digest, str) or len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
            raise ValueError(f"Invalid digest: {path}")
    folded = [path.casefold() for path in files]
    if len(set(folded)) != len(folded):
        raise ValueError("Release paths collide on Windows")
    if manifest.get("preserved_paths") != PRESERVED or set(files) & set(PRESERVED):
        raise ValueError("Release must preserve local company defaults")
    if set(files) & PRIVATE_ASSETS:
        raise ValueError("Private company assets cannot be distributed")
    if manifest.get("release_id") != release_id(files):
        raise ValueError("Release identity does not match its inventory")
    return manifest


def verify_package(package: Path) -> dict:
    with zipfile.ZipFile(package) as archive:
        names = archive.namelist()
        if len(names) != len(set(names)):
            raise ValueError("Duplicate release archive entries")
        manifest = read_manifest(archive.read(MANIFEST))
        if set(names) != set(manifest["files"]) | {MANIFEST}:
            raise ValueError("Archive contents differ from the complete release inventory")
        for path, expected in manifest["files"].items():
            if (archive.getinfo(path).external_attr >> 16) & 0o170000 == 0o120000:
                raise ValueError(f"Symlink in release: {path}")
            if hashlib.sha256(archive.read(path)).hexdigest() != expected:
                raise ValueError(f"Release file failed verification: {path}")
        return manifest


def verify_installation(root: Path, *, require_entry: bool = True) -> dict:
    root = root.resolve()
    manifest = read_manifest((root / MANIFEST).read_bytes(), require_entry=require_entry)
    for relative, expected in manifest["files"].items():
        path = root / relative
        if not path.resolve().is_relative_to(root) or any(parent.is_symlink() for parent in [path, *path.parents] if parent != root):
            raise ValueError(f"Release path crosses a symlink: {relative}")
        if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError(f"Installed file is missing or changed: {relative}")
    for path in (root / "solid_building_group_build").rglob("*"):
        relative = path.relative_to(root).as_posix()
        if "__pycache__" in path.parts and path.suffix == ".pyc":
            continue
        if path.is_file() and path.suffix.lower() in EXECUTABLE_SUFFIXES and relative not in manifest["files"]:
            raise ValueError(f"Unexpected old or local executable needs review: {relative}")
    return manifest


def build(root: Path, output: Path, paths: list[str] | None = None) -> dict:
    root = root.resolve()
    paths = production_paths(root) if paths is None else paths
    payload = {}
    for relative in sorted(paths):
        safe_path(relative)
        if relative in PRESERVED or relative in PRIVATE_ASSETS or relative in payload:
            raise ValueError(f"Invalid duplicate or local-config payload: {relative}")
        path = root / relative
        if not path.resolve().is_relative_to(root) or any(parent.is_symlink() for parent in [path, *path.parents] if parent != root):
            raise ValueError(f"Release source crosses a symlink: {relative}")
        raw = path.read_bytes()
        if path.suffix.lower() in TEXT_SUFFIXES:
            raw.decode("utf-8-sig")  # Reject unintended local binary data in text sources.
            raw = raw.replace(b"\r\n", b"\n")
        payload[relative] = raw
    files = {path: hashlib.sha256(raw).hexdigest() for path, raw in payload.items()}
    manifest = {"schema_version": 1, "release_id": release_id(files), "files": files, "preserved_paths": PRESERVED}
    encoded = (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode("utf-8")
    read_manifest(encoded)
    output = output.resolve()
    if output.exists() or output in [root / path for path in payload]:
        raise ValueError("Choose a new package output file; existing files are never overwritten")
    output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(output, "x", compression=zipfile.ZIP_DEFLATED) as archive:
        for path, raw in sorted({**payload, MANIFEST: encoded}.items()):
            info = zipfile.ZipInfo(path, date_time=(2020, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o100644 << 16
            archive.writestr(info, raw)
    return verify_package(output)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--output", type=Path, help="Build a new complete RBZ; never install it")
    group.add_argument("--verify-package", type=Path, help="Read-only package verification")
    group.add_argument("--verify-installation", type=Path, help="Read-only installed-payload verification")
    args = parser.parse_args()
    if args.output:
        result = build(args.root, args.output)
    elif args.verify_package:
        result = verify_package(args.verify_package)
    else:
        result = verify_installation(args.verify_installation)
    print(json.dumps({"release_id": result["release_id"], "verified_files": len(result["files"])}))


if __name__ == "__main__":
    main()
