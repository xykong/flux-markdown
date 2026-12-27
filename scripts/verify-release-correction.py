#!/usr/bin/env python3
"""Explicit, optimization-safe release verification and correction helpers (B03, B05).

All checks use explicit comparisons and nonzero exits (never Python `assert`), so
running under `PYTHONOPTIMIZE=1` or `python3 -O` never removes safeguards.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

SPARKLE_NS = {"s": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
RELEASE_METADATA_FIELDS = (
    "id",
    "tag_name",
    "target_commitish",
    "name",
    "draft",
    "prerelease",
    "published_at",
)
POST_PATCH_METADATA_FIELDS = (
    "tag_name",
    "target_commitish",
    "name",
    "draft",
    "prerelease",
    "published_at",
)


def _fail(msg: str) -> None:
    sys.stderr.write(f"❌ {msg}\n")
    raise SystemExit(1)


def _load_json_dict(path: Path, label: str) -> dict:
    if not path.is_file() or path.is_symlink():
        _fail(f"Missing or invalid {label}: {path}")
    try:
        obj = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        _fail(f"Failed to parse {label} ({path}): {exc}")
    if not isinstance(obj, dict):
        _fail(f"{label} root must be a JSON object: {path}")
    return obj


def _atomic_write_text(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _resolve_manifest_dmg(version: str, manifest_path: Path, artifacts_dir: Path) -> tuple[Path, str]:
    manifest = _load_json_dict(manifest_path, "release manifest")
    manifest_ver = str(manifest.get("version") or "").strip()
    if manifest_ver != version:
        _fail(f"Manifest version mismatch: expected {version!r}, found {manifest_ver!r} in {manifest_path}")
    dmg_rel = None
    expected_sha = None
    artifacts = manifest.get("artifacts")
    if isinstance(artifacts, dict):
        dmg_entry = artifacts.get("dmg")
        if isinstance(dmg_entry, dict):
            dmg_rel = dmg_entry.get("path")
            expected_sha = dmg_entry.get("sha256")
    if not dmg_rel and isinstance(manifest.get("dmg"), dict):
        dmg_rel = manifest["dmg"].get("path")
        expected_sha = manifest["dmg"].get("sha256")
    if not dmg_rel:
        dmg_rel = manifest.get("dmg_path")
    if not expected_sha:
        expected_sha = manifest.get("dmg_sha256")

    if not isinstance(dmg_rel, str) or not dmg_rel.strip():
        _fail(f"Release manifest {manifest_path} is missing bound DMG path")
    if not isinstance(expected_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", expected_sha.strip().lower()):
        _fail(f"Release manifest {manifest_path} is missing valid 64-hex DMG sha256")
    expected_sha = expected_sha.strip().lower()

    dmg_path = Path(dmg_rel)
    if not dmg_path.is_absolute():
        if not dmg_path.exists():
            alt = artifacts_dir.parent.parent / dmg_path
            if alt.exists():
                dmg_path = alt
    if not dmg_path.is_file() or dmg_path.is_symlink():
        _fail(f"Manifest-bound DMG does not exist or is a symlink: {dmg_path}")
    actual_sha = hashlib.sha256(dmg_path.read_bytes()).hexdigest()
    if actual_sha != expected_sha:
        _fail(
            f"Manifest-bound DMG digest mismatch for v{version} ({dmg_path}): "
            f"actual={actual_sha}, manifest={expected_sha}"
        )
    return dmg_path, expected_sha


def cmd_resolve_manifest_dmg(args: argparse.Namespace) -> int:
    artifacts_dir = Path(args.artifacts_dir)
    manifest_path = Path(args.manifest) if args.manifest else (artifacts_dir / f"release-manifest-v{args.version}.json")
    dmg_path, sha = _resolve_manifest_dmg(args.version, manifest_path, artifacts_dir)
    print(json.dumps({"version": args.version, "dmg_path": str(dmg_path), "dmg_sha256": sha}))
    return 0


def cmd_verify_homebrew(args: argparse.Namespace) -> int:
    version = args.version.strip()
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        _fail(f"Invalid release version: {version!r}")
    artifacts_dir = Path(args.artifacts_dir)
    tap_dir = Path(args.tap_dir)
    manifest_path = Path(args.manifest) if args.manifest else (artifacts_dir / f"release-manifest-v{version}.json")
    _, checksum = _resolve_manifest_dmg(version, manifest_path, artifacts_dir)

    for rel in ("Casks/flux-markdown.rb", "Drafts/flux-markdown-official.rb"):
        cask_path = tap_dir / rel
        if not cask_path.is_file() or cask_path.is_symlink():
            _fail(f"Missing cask file: {cask_path}")
        text = cask_path.read_text(encoding="utf-8")
        versions = re.findall(r'^\s*version "([^"]+)"', text, re.M)
        shas = re.findall(r'^\s*sha256 "([^"]+)"', text, re.M)
        if versions != [version]:
            _fail(f"Cask {rel} version mismatch: expected {[version]!r}, found {versions!r}")
        if shas != [checksum]:
            _fail(f"Cask {rel} sha256 mismatch: expected {[checksum]!r}, found {shas!r}")

    pending = tap_dir / f".flux-cask-pending-v{version}.json"
    if pending.exists() or pending.is_symlink():
        _fail(f"Pending Homebrew handoff still exists: {pending}")

    verified = artifacts_dir / f"homebrew-verified-v{version}.json"
    verified_obj = _load_json_dict(verified, "Homebrew verified receipt")
    if verified_obj.get("version") != version:
        _fail(f"Homebrew verified receipt version mismatch: {verified_obj!r}")
    receipt_sha = verified_obj.get("dmg_sha256") or verified_obj.get("sha256")
    if receipt_sha is not None and str(receipt_sha).strip().lower() != checksum:
        _fail(f"Homebrew verified receipt sha256 mismatch: {receipt_sha!r} != {checksum!r}")

    checkpoint = artifacts_dir / f"publication-checkpoint-v{version}.json"
    cp = _load_json_dict(checkpoint, "publication checkpoint")
    if cp.get("version") != version or cp.get("homebrew") != "complete":
        _fail(f"Publication checkpoint does not record homebrew=complete for v{version}: {cp!r}")

    print(f"PASS both casks, checkpoint, and retired handoff verified for v{version}")
    return 0


def cmd_verify_appcast_invariance(args: argparse.Namespace) -> int:
    before_path = Path(args.before)
    after_path = Path(args.after)
    if not before_path.is_file() or not after_path.is_file():
        _fail(f"Missing appcast XML file(s): before={before_path}, after={after_path}")
    target_versions = [v.strip() for v in args.version if v.strip()]
    if not target_versions:
        _fail("At least one --version is required")
    if len(set(target_versions)) != len(target_versions):
        _fail(f"Duplicate --version values specified: {target_versions!r}")

    try:
        before_root = ET.parse(before_path).getroot()
        after_root = ET.parse(after_path).getroot()
    except Exception as exc:
        _fail(f"Failed to parse appcast XML: {exc}")

    for ver in target_versions:
        b_items = [
            i for i in before_root.findall("./channel/item")
            if i.findtext("s:shortVersionString", namespaces=SPARKLE_NS) == ver
        ]
        a_items = [
            i for i in after_root.findall("./channel/item")
            if i.findtext("s:shortVersionString", namespaces=SPARKLE_NS) == ver
        ]
        if len(b_items) != 1:
            _fail(f"Expected exactly 1 existing target item for v{ver} in {before_path}, found {len(b_items)}")
        if len(a_items) != 1:
            _fail(f"Expected exactly 1 target item for v{ver} in {after_path}, found {len(a_items)}")
        old_desc = b_items[0].find("description")
        new_desc = a_items[0].find("description")
        if old_desc is None or new_desc is None:
            _fail(f"Missing <description> element for target version v{ver}")
        new_desc.text = old_desc.text

    if ET.tostring(before_root, encoding="unicode") != ET.tostring(after_root, encoding="unicode"):
        _fail("Non-target description or appcast metadata changed")

    print(f"PASS: only target description(s) {target_versions} may differ")
    return 0


def _normalized_assets(release: dict, label: str) -> list[dict]:
    assets = release.get("assets")
    if not isinstance(assets, list):
        _fail(f"Missing or non-list assets in {label}")
    out = []
    for asset in assets:
        if not isinstance(asset, dict):
            _fail(f"Malformed asset entry in {label}: {asset!r}")
        out.append({k: asset.get(k) for k in ("id", "name", "size", "digest")})
    return out


def cmd_prepare_release_patch(args: argparse.Namespace) -> int:
    root = Path(args.dir)
    old = _load_json_dict(root / "release-before.json", "release-before.json")
    current = _load_json_dict(root / "release-current.json", "release-current.json")
    notes_path = root / "notes-after.md"
    if not notes_path.is_file() or notes_path.is_symlink():
        _fail(f"Missing notes-after.md in {root}")

    if current.get("body") != old.get("body"):
        _fail("Concurrent body edit detected: merge latest release body before publishing")
    for field in RELEASE_METADATA_FIELDS:
        if current.get(field) != old.get(field):
            _fail(f"Concurrent release metadata change in field {field!r}: {old.get(field)!r} -> {current.get(field)!r}")
    if _normalized_assets(current, "release-current.json") != _normalized_assets(old, "release-before.json"):
        _fail("Release assets changed concurrently: review before publishing")

    payload = json.dumps({"body": notes_path.read_text(encoding="utf-8")})
    _atomic_write_text(root / "payload.json", payload)
    print(f"PASS: verified unchanged live release and wrote {root / 'payload.json'}")
    return 0


def cmd_verify_release_readback(args: argparse.Namespace) -> int:
    root = Path(args.dir)
    old = _load_json_dict(root / "release-before.json", "release-before.json")
    new = _load_json_dict(root / "release-after.json", "release-after.json")
    notes_path = root / "notes-after.md"
    if not notes_path.is_file() or notes_path.is_symlink():
        _fail(f"Missing notes-after.md in {root}")
    expected_body = notes_path.read_text(encoding="utf-8")

    if new.get("body") != expected_body:
        _fail("Post-PATCH readback body differs from notes-after.md")
    for field in POST_PATCH_METADATA_FIELDS:
        if new.get(field) != old.get(field):
            _fail(f"Post-PATCH metadata field {field!r} changed unexpectedly: {old.get(field)!r} -> {new.get(field)!r}")
    if _normalized_assets(new, "release-after.json") != _normalized_assets(old, "release-before.json"):
        _fail("Post-PATCH release assets changed unexpectedly")

    print("PASS: body read back exactly; release metadata and assets unchanged")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Optimization-safe release correction and acceptance verifier.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_dmg = sub.add_parser("resolve-manifest-dmg", help="Resolve version-bound DMG path and verified sha256 from manifest.")
    p_dmg.add_argument("--version", required=True)
    p_dmg.add_argument("--manifest", default="")
    p_dmg.add_argument("--artifacts-dir", default="build/artifacts")
    p_dmg.set_defaults(func=cmd_resolve_manifest_dmg)

    p_hb = sub.add_parser("verify-homebrew", help="Verify Homebrew casks, checkpoint, receipt, and retired handoff.")
    p_hb.add_argument("--version", required=True)
    p_hb.add_argument("--tap-dir", default="../homebrew-tap")
    p_hb.add_argument("--manifest", default="")
    p_hb.add_argument("--artifacts-dir", default="build/artifacts")
    p_hb.set_defaults(func=cmd_verify_homebrew)

    p_ac = sub.add_parser("verify-appcast-invariance", help="Verify only target appcast description(s) changed.")
    p_ac.add_argument("--before", required=True)
    p_ac.add_argument("--after", required=True)
    p_ac.add_argument("--version", action="append", required=True)
    p_ac.set_defaults(func=cmd_verify_appcast_invariance)

    p_patch = sub.add_parser("prepare-release-patch", help="Validate unchanged live release and write payload.json.")
    p_patch.add_argument("--dir", required=True)
    p_patch.set_defaults(func=cmd_prepare_release_patch)

    p_rb = sub.add_parser("verify-release-readback", help="Verify post-PATCH release readback matches notes-after.md.")
    p_rb.add_argument("--dir", required=True)
    p_rb.set_defaults(func=cmd_verify_release_readback)

    ns = parser.parse_args(argv)
    return ns.func(ns)


if __name__ == "__main__":
    raise SystemExit(main())
