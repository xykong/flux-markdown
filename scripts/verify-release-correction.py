#!/usr/bin/env python3
"""Explicit, optimization-safe release verification and correction helpers (B03, B05).

All checks use explicit comparisons and nonzero exits (never Python `assert`), so
running under `PYTHONOPTIMIZE=1` or `python3 -O` never removes safeguards.
"""
from __future__ import annotations

import argparse
import ctypes
import errno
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


def _fsync_dir(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def _atomic_write_text(dest: Path, text: str) -> None:
    """B-02 & R55 B-01: Write UTF-8 text atomically via temp file + fsync + replace + parent-dir fsync."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{dest.name}.", suffix=".tmp", dir=str(dest.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, dest)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    _fsync_dir(dest.parent)


def _require_positive_release_id(release: dict, label: str) -> int:
    raw_id = release.get("id")
    if type(raw_id) is not int or raw_id <= 0:
        _fail(f"Missing or invalid positive integer release id in {label}: {raw_id!r}")
    return raw_id


def _validate_release_snapshot_fields(release: dict, label: str, *, require_body: bool = True) -> None:
    """R62 RC-F18: Require explicit presence and valid types for every required release metadata
    field and `body` before comparing two release snapshots so omitted fields can never compare
    equal or be conflated with explicit null."""
    _require_positive_release_id(release, label)
    for field in ("id", "tag_name", "target_commitish", "name", "draft", "prerelease"):
        if field not in release:
            _fail(f"Missing required release metadata field {field!r} in {label}")
    tag_name = release.get("tag_name")
    if not isinstance(tag_name, str) or not tag_name.strip():
        _fail(f"Invalid tag_name in {label}: {tag_name!r}")
    target_commitish = release.get("target_commitish")
    if not isinstance(target_commitish, str) or not target_commitish.strip():
        _fail(f"Invalid target_commitish in {label}: {target_commitish!r}")
    name = release.get("name")
    if name is not None and not isinstance(name, str):
        _fail(f"Invalid name in {label}: {name!r}")
    if type(release.get("draft")) is not bool:
        _fail(f"Invalid draft flag in {label}: {release.get('draft')!r}")
    if type(release.get("prerelease")) is not bool:
        _fail(f"Invalid prerelease flag in {label}: {release.get('prerelease')!r}")
    if "published_at" in release:
        pub_at = release.get("published_at")
        if pub_at is not None and not isinstance(pub_at, str):
            _fail(f"Invalid published_at in {label}: {pub_at!r}")
    if require_body:
        if "body" not in release:
            _fail(f"Missing required release field 'body' in {label}")
        body_val = release.get("body")
        if body_val is not None and not isinstance(body_val, str):
            _fail(f"Invalid release 'body' type in {label}: {type(body_val).__name__}")


def _fail(msg: str) -> None:
    sys.stderr.write(f"❌ {msg}\n")
    raise SystemExit(1)


def _no_dup_pairs(pairs: list[tuple[str, object]]) -> dict:
    out: dict = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out


def _load_json_dict(path: Path, label: str) -> dict:
    if not path.is_file() or path.is_symlink():
        _fail(f"Missing or invalid {label}: {path}")
    try:
        obj = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=_no_dup_pairs)
    except Exception as exc:
        _fail(f"Failed to parse {label} ({path}): {exc}")
    if not isinstance(obj, dict):
        _fail(f"{label} root must be a JSON object: {path}")
    return obj


def _resolve_manifest_dmg(version: str, manifest_path: Path, artifacts_dir: Path) -> tuple[Path, str, str]:
    if not manifest_path.is_file() or manifest_path.is_symlink():
        _fail(f"Missing or invalid release manifest: {manifest_path}")
    manifest_bytes = manifest_path.read_bytes()
    manifest_sha = hashlib.sha256(manifest_bytes).hexdigest()
    try:
        manifest = json.loads(manifest_bytes.decode("utf-8"), object_pairs_hook=_no_dup_pairs)
    except Exception as exc:
        _fail(f"Failed to parse release manifest ({manifest_path}): {exc}")
    if not isinstance(manifest, dict):
        _fail(f"release manifest root must be a JSON object: {manifest_path}")
    manifest_ver = str(manifest.get("version") or "").strip()
    if manifest_ver != version:
        _fail(f"Manifest version mismatch: expected {version!r}, found {manifest_ver!r} in {manifest_path}")

    # B01: Share the publisher's strict canonical manifest schema (`dmg_path` + `sha256[dmg_path]`),
    # reject ambiguous or conflicting bindings across canonical & legacy fields, and verify file hash!
    candidates: list[tuple[str, str, str]] = []
    sha_map = manifest.get("sha256")
    if sha_map is not None:
        if not isinstance(sha_map, dict):
            _fail(f"Release manifest {manifest_path} has non-object sha256 map")
        explicit_dmg_path = manifest.get("dmg_path")
        if explicit_dmg_path is not None:
            if not isinstance(explicit_dmg_path, str) or not explicit_dmg_path.strip():
                _fail(f"Release manifest {manifest_path} has invalid dmg_path ({explicit_dmg_path!r})")
            dmg_key = explicit_dmg_path
        else:
            dmg_keys = [k for k in sha_map if isinstance(k, str) and k.endswith(".dmg")]
            if len(dmg_keys) != 1:
                _fail(f"Release manifest {manifest_path} has ambiguous or missing DMG sha256 entries ({dmg_keys!r})")
            dmg_key = dmg_keys[0]
        canonical_sha = sha_map.get(dmg_key)
        if not (isinstance(canonical_sha, str) and re.fullmatch(r"[0-9a-f]{64}", canonical_sha)):
            _fail(
                f"Release manifest {manifest_path} lacks a valid 64-hex DMG sha256 for {dmg_key!r} "
                f"(got {canonical_sha!r})"
            )
        candidates.append(("sha256", dmg_key, canonical_sha))

    artifacts = manifest.get("artifacts")
    if isinstance(artifacts, dict) and isinstance(artifacts.get("dmg"), dict):
        dmg_entry = artifacts["dmg"]
        p = dmg_entry.get("path")
        s = dmg_entry.get("sha256")
        if isinstance(p, str) and p.strip() and isinstance(s, str) and re.fullmatch(r"[0-9a-f]{64}", s.strip().lower()):
            candidates.append(("artifacts.dmg", p.strip(), s.strip().lower()))
        else:
            _fail(f"Release manifest {manifest_path} has malformed artifacts.dmg entry")
    if isinstance(manifest.get("dmg"), dict):
        dmg_entry = manifest["dmg"]
        p = dmg_entry.get("path")
        s = dmg_entry.get("sha256")
        if isinstance(p, str) and p.strip() and isinstance(s, str) and re.fullmatch(r"[0-9a-f]{64}", s.strip().lower()):
            candidates.append(("dmg", p.strip(), s.strip().lower()))
        else:
            _fail(f"Release manifest {manifest_path} has malformed dmg entry")
    if manifest.get("dmg_sha256") is not None:
        p = manifest.get("dmg_path")
        s = manifest.get("dmg_sha256")
        if isinstance(p, str) and p.strip() and isinstance(s, str) and re.fullmatch(r"[0-9a-f]{64}", s.strip().lower()):
            candidates.append(("dmg_sha256", p.strip(), s.strip().lower()))
        else:
            _fail(f"Release manifest {manifest_path} has malformed dmg_path/dmg_sha256 fields")

    if not candidates:
        _fail(f"Release manifest {manifest_path} is missing bound DMG path and valid 64-hex DMG sha256")

    def _resolve_disk_path(rel_or_abs: str) -> Path:
        p = Path(rel_or_abs)
        if not p.is_absolute():
            if not p.exists():
                alt = artifacts_dir.parent.parent / p
                if alt.exists():
                    p = alt
        return p

    dmg_rel = candidates[0][1]
    expected_sha = candidates[0][2]
    resolved_first = _resolve_disk_path(dmg_rel).resolve()
    for label, other_rel, other_sha in candidates[1:]:
        if other_sha != expected_sha or _resolve_disk_path(other_rel).resolve() != resolved_first:
            _fail(
                f"Release manifest {manifest_path} has conflicting DMG bindings between "
                f"{candidates[0][0]} and {label}"
            )

    dmg_path = _resolve_disk_path(dmg_rel)
    if not dmg_path.is_file() or dmg_path.is_symlink():
        _fail(f"Manifest-bound DMG does not exist or is a symlink: {dmg_path}")
    actual_sha = hashlib.sha256(dmg_path.read_bytes()).hexdigest()
    if actual_sha != expected_sha:
        _fail(
            f"Manifest-bound DMG digest mismatch for v{version} ({dmg_path}): "
            f"actual={actual_sha}, manifest={expected_sha}"
        )
    return dmg_path, expected_sha, manifest_sha


def _select_manifest_path(version: str, explicit_manifest: str, artifacts_dir: Path) -> Path:
    """R62 RC-F14: Prefer versioned `release-manifest-v<version>.json` (failing closed if present
    but symlinked/invalid), falling back to `release-manifest.json` only when the versioned file
    is absent (downstream `_resolve_manifest_dmg` still requires exact version and digest match)."""
    if explicit_manifest:
        return Path(explicit_manifest)
    versioned = artifacts_dir / f"release-manifest-v{version}.json"
    if versioned.exists() or versioned.is_symlink():
        return versioned
    latest = artifacts_dir / "release-manifest.json"
    if latest.is_file() and not latest.is_symlink():
        return latest
    return versioned


def cmd_resolve_manifest_dmg(args: argparse.Namespace) -> int:
    artifacts_dir = Path(args.artifacts_dir)
    manifest_path = _select_manifest_path(args.version, args.manifest, artifacts_dir)
    dmg_path, sha, manifest_sha = _resolve_manifest_dmg(args.version, manifest_path, artifacts_dir)
    print(json.dumps({
        "version": args.version,
        "dmg_path": str(dmg_path),
        "dmg_sha256": sha,
        "manifest_sha256": manifest_sha,
    }))
    return 0


def _parse_cask_top_level_metadata(content: str) -> dict[str, list[str]]:
    """R44 F-13: Depth- and heredoc-aware top-level cask metadata reader matching
    `scripts/update-homebrew-cask.sh` so alignment spaces/tabs are accepted while
    heredocs, comments, nested blocks, and duplicate fields are handled identically."""
    top_versions: list[str] = []
    top_hashes: list[str] = []
    depth = 0
    heredoc_end: str | None = None

    for raw_line in content.splitlines():
        if heredoc_end is not None:
            if raw_line.strip() == heredoc_end:
                heredoc_end = None
            continue

        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue

        hd_match = re.search(r'<<[-~]?[\'"]?([A-Za-z_][A-Za-z0-9_]*)[\'"]?', stripped)
        if hd_match:
            heredoc_end = hd_match.group(1)

        if re.match(r'^end\b', stripped):
            if depth > 0:
                depth -= 1
            continue

        if depth == 0 and re.match(r'^cask[ \t]+"[^"]+"[ \t]+do\b', stripped):
            depth = 1
            continue

        if depth >= 1 and re.search(r'\bdo\b(?:\s*\|[^|]*\|)?\s*$', stripped):
            depth += 1
            continue

        if depth == 1:
            vm = re.match(r'^version[ \t]+"([^"]+)"[ \t]*$', stripped)
            if vm:
                top_versions.append(vm.group(1))
                continue
            sm = re.match(r'^sha256[ \t]+"([^"]+)"[ \t]*$', stripped)
            if sm:
                top_hashes.append(sm.group(1))
                continue

    return {"versions": top_versions, "sha256": top_hashes}


def _load_appcast_writer_module():
    import importlib.util
    writer_path = Path(__file__).resolve().parent / "write-appcast-item.py"
    spec = importlib.util.spec_from_file_location("flux_write_appcast_item", str(writer_path))
    if spec is None or spec.loader is None:
        _fail(f"Unable to load appcast validator from {writer_path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def cmd_verify_homebrew(args: argparse.Namespace) -> int:
    version = args.version.strip()
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        _fail(f"Invalid release version: {version!r}")
    artifacts_dir = Path(args.artifacts_dir)
    tap_dir = Path(args.tap_dir)
    manifest_path = _select_manifest_path(version, args.manifest, artifacts_dir)
    _, checksum, manifest_sha = _resolve_manifest_dmg(version, manifest_path, artifacts_dir)

    rendered_digests: dict[str, str] = {}
    for rel in ("Casks/flux-markdown.rb", "Drafts/flux-markdown-official.rb"):
        cask_path = tap_dir / rel
        if not cask_path.is_file() or cask_path.is_symlink():
            _fail(f"Missing cask file: {cask_path}")
        raw_bytes = cask_path.read_bytes()
        rendered_digests[rel] = hashlib.sha256(raw_bytes).hexdigest()
        text = raw_bytes.decode("utf-8")
        meta = _parse_cask_top_level_metadata(text)
        versions = meta["versions"]
        shas = meta["sha256"]
        if versions != [version]:
            _fail(f"Cask {rel} version mismatch: expected {[version]!r}, found {versions!r}")
        if shas != [checksum]:
            _fail(f"Cask {rel} sha256 mismatch: expected {[checksum]!r}, found {shas!r}")

    pending = tap_dir / f".flux-cask-pending-v{version}.json"
    if pending.exists() or pending.is_symlink():
        _fail(f"Pending Homebrew handoff still exists: {pending}")

    # B10: Enforce the exact canonical receipt and checkpoint contract required by finalization!
    canonical_tap_repo = "xykong/homebrew-tap"
    verified = artifacts_dir / f"homebrew-verified-v{version}.json"
    verified_obj = _load_json_dict(verified, "Homebrew verified receipt")
    if verified_obj.get("version") != version:
        _fail(f"Homebrew verified receipt version mismatch: {verified_obj!r}")
    rec_tap_repo = verified_obj.get("tap_repo")
    if not isinstance(rec_tap_repo, str) or rec_tap_repo.strip().lower() != canonical_tap_repo:
        _fail(f"Homebrew verified receipt tap_repo ({rec_tap_repo!r}) is not canonical {canonical_tap_repo!r}")
    if verified_obj.get("canonical_origin_verified") is not True or verified_obj.get("local_test_origin") is not False:
        _fail(f"Homebrew verified receipt {verified} was not verified against canonical remote {canonical_tap_repo}")
    rec_mf_sha = verified_obj.get("manifest_sha256")
    if not (isinstance(rec_mf_sha, str) and re.fullmatch(r"[0-9a-f]{64}", rec_mf_sha)) or rec_mf_sha != manifest_sha:
        _fail(f"Homebrew verified receipt manifest_sha256 ({rec_mf_sha!r}) disagrees with manifest ({manifest_sha})")
    rec_dmg_sha = verified_obj.get("dmg_sha256")
    if not (isinstance(rec_dmg_sha, str) and re.fullmatch(r"[0-9a-f]{64}", rec_dmg_sha)) or rec_dmg_sha != checksum:
        _fail(f"Homebrew verified receipt dmg_sha256 ({rec_dmg_sha!r}) disagrees with manifest ({checksum})")
    remote_oid = verified_obj.get("remote_master_oid")
    if not (isinstance(remote_oid, str) and re.fullmatch(r"[0-9a-f]{40}", remote_oid)):
        _fail(f"Homebrew verified receipt {verified} has invalid remote_master_oid ({remote_oid!r})")
    rec_tap_sha = verified_obj.get("rendered_tap_sha256")
    if not (isinstance(rec_tap_sha, str) and re.fullmatch(r"[0-9a-f]{64}", rec_tap_sha)) or rec_tap_sha != rendered_digests["Casks/flux-markdown.rb"]:
        _fail(f"Homebrew verified receipt rendered_tap_sha256 ({rec_tap_sha!r}) disagrees with Casks/flux-markdown.rb ({rendered_digests['Casks/flux-markdown.rb']})")
    rec_off_sha = verified_obj.get("rendered_official_sha256")
    if not (isinstance(rec_off_sha, str) and re.fullmatch(r"[0-9a-f]{64}", rec_off_sha)) or rec_off_sha != rendered_digests["Drafts/flux-markdown-official.rb"]:
        _fail(f"Homebrew verified receipt rendered_official_sha256 ({rec_off_sha!r}) disagrees with Drafts/flux-markdown-official.rb ({rendered_digests['Drafts/flux-markdown-official.rb']})")

    checkpoint = artifacts_dir / f"publication-checkpoint-v{version}.json"
    cp = _load_json_dict(checkpoint, "publication checkpoint")
    if cp.get("version") != version or cp.get("manifest_sha256") != manifest_sha:
        _fail(f"Publication checkpoint {checkpoint} does not match v{version} manifest {manifest_sha[:12]}: {cp!r}")
    for channel in ("github", "sparkle", "homebrew"):
        if cp.get(channel) != "complete":
            _fail(f"Publication checkpoint {checkpoint} does not record {channel}=complete for v{version}: {cp!r}")

    print(f"PASS both casks, canonical receipt, checkpoint, and retired handoff verified for v{version}")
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

    # R44 F-12: Reuse write-appcast-item.py's canonical normalized shortVersionString reader and
    # whole-feed uniqueness checks (covering element + enclosure attributes, conflicting values,
    # duplicate elements, and duplicate normalized versions) before comparing descriptions!
    writer_mod = _load_appcast_writer_module()
    try:
        writer_mod.validate_feed_uniqueness(before_root, context=f"before appcast ({before_path})")
        writer_mod.validate_feed_uniqueness(after_root, context=f"after appcast ({after_path})")
    except Exception as exc:
        _fail(str(exc))

    before_channel = before_root.find("./channel")
    after_channel = after_root.find("./channel")
    if before_channel is None or after_channel is None:
        _fail("Appcast XML missing required <channel> element")

    for ver in target_versions:
        try:
            b_items = [
                i for i in before_channel.findall("item")
                if writer_mod._normalized_short_version(i) == ver
            ]
            a_items = [
                i for i in after_channel.findall("item")
                if writer_mod._normalized_short_version(i) == ver
            ]
        except Exception as exc:
            _fail(f"Invalid item version identity in appcast XML: {exc}")
        if len(b_items) != 1:
            _fail(f"Expected exactly 1 existing target item for v{ver} in {before_path}, found {len(b_items)}")
        if len(a_items) != 1:
            _fail(f"Expected exactly 1 target item for v{ver} in {after_path}, found {len(a_items)}")
        old_descs = b_items[0].findall("description")
        new_descs = a_items[0].findall("description")
        if len(old_descs) != 1 or len(new_descs) != 1:
            _fail(
                f"Expected exactly 1 <description> element for target version v{ver} "
                f"(before={len(old_descs)}, after={len(new_descs)})"
            )
        old_desc = old_descs[0]
        new_desc = new_descs[0]
        # R43 F-25: Reject empty, whitespace-only, or child-element-only replacement descriptions
        # BEFORE masking target text so a blank description can never pass pre-push invariance.
        if len(list(new_desc)) > 0:
            _fail(f"Target <description> for v{ver} must contain text/CDATA only (found child elements)")
        if not (new_desc.text or "").strip():
            _fail(f"Target <description> for v{ver} must be non-empty")
        new_desc.text = old_desc.text

    if ET.tostring(before_root, encoding="unicode") != ET.tostring(after_root, encoding="unicode"):
        _fail("Non-target description or appcast metadata changed")

    print(f"PASS: only target description(s) {target_versions} may differ")
    return 0


_ASSET_SHA256_DIGEST_RE = re.compile(r"^sha256:[0-9a-fA-F]{64}$")


def _load_verified_asset_file_records(
    entries: list[str] | None,
) -> dict[str, tuple[int, str, int, int, str]]:
    """Load verified local asset files with `(size, sha256, st_dev, st_ino, canonical_path)` so
    caller checks can reject same-file / path-alias / hard-link reuse across current & baseline sets (R60 B-F06)."""
    verified: dict[str, tuple[int, str, int, int, str]] = {}
    for raw in entries or []:
        if "=" not in raw:
            _fail(f"Invalid --verified-asset-file value (expected NAME=PATH): {raw!r}")
        name, raw_path = raw.split("=", 1)
        name = name.strip()
        if not name or "/" in name or "\\" in name:
            _fail(f"Invalid asset name in --verified-asset-file: {raw!r}")
        if name in verified:
            _fail(f"Duplicate --verified-asset-file entry for {name!r}")
        p = Path(raw_path)
        if not p.is_file() or p.is_symlink():
            _fail(f"Verified asset file for {name!r} is missing or not a regular file: {p}")
        st = os.lstat(p)
        canon = os.path.realpath(str(p))
        data = p.read_bytes()
        verified[name] = (len(data), hashlib.sha256(data).hexdigest(), st.st_dev, st.st_ino, canon)
    return verified


def _load_verified_asset_files(entries: list[str] | None) -> dict[str, tuple[int, str]]:
    return {
        name: (size, sha)
        for name, (size, sha, _dev, _ino, _canon) in _load_verified_asset_file_records(entries).items()
    }


def _reject_verified_asset_aliases(
    current_records: dict[str, tuple[int, str, int, int, str]],
    baseline_records: dict[str, tuple[int, str, int, int, str]],
) -> None:
    """R60 B-F06: Reject identical paths, path aliases, or hard links between `--verified-asset-file`
    and `--verified-baseline-asset-file` so one file can never certify itself as unchanged."""
    for name, cur_rec in current_records.items():
        base_rec = baseline_records.get(name)
        if base_rec is None:
            continue
        _cs, _ch, cur_dev, cur_ino, cur_canon = cur_rec
        _bs, _bh, base_dev, base_ino, base_canon = base_rec
        if (cur_dev, cur_ino) == (base_dev, base_ino) or cur_canon == base_canon:
            _fail(
                f"Refusing aliased --verified-asset-file and --verified-baseline-asset-file for {name!r}: "
                f"both resolve to the same file/inode ({cur_canon!r} vs {base_canon!r}); "
                "supply independent baseline evidence"
            )


def _verify_explicit_baseline_matches_frozen(
    frozen_path: Path,
    release_id: int,
    frozen_map: dict[str, tuple[int, str]],
    explicit_map: dict[str, tuple[int, str]],
) -> None:
    """R60 B-F06: When a frozen baseline already exists for `release_id`, require any explicit
    `--verified-baseline-asset-file` entries to agree byte-for-byte with that frozen baseline."""
    for name, (f_size, f_sha) in frozen_map.items():
        if name not in explicit_map:
            _fail(
                f"Explicit --verified-baseline-asset-file is missing asset {name!r} present in existing "
                f"frozen baseline {frozen_path} for release {release_id}"
            )
        e_size, e_sha = explicit_map[name]
        if (e_size, e_sha) != (f_size, f_sha):
            _fail(
                f"Explicit --verified-baseline-asset-file for {name!r} disagrees with existing frozen "
                f"baseline {frozen_path} for release {release_id} "
                f"(explicit={e_size}/{e_sha[:12]}, frozen={f_size}/{f_sha[:12]}); "
                "refusing to overwrite or override frozen baseline evidence"
            )


def _normalized_assets(
    release: dict,
    label: str,
    *,
    allow_unavailable_digest: bool = False,
    verified_asset_files: dict[str, tuple[int, str]] | None = None,
) -> list[dict]:
    assets = release.get("assets")
    if not isinstance(assets, list):
        _fail(f"Missing or non-list assets in {label}")
    out: list[dict] = []
    seen_ids: set[int] = set()
    seen_names: set[str] = set()
    verified_map = verified_asset_files or {}
    for idx, asset in enumerate(assets):
        if not isinstance(asset, dict):
            _fail(f"Malformed asset entry #{idx} in {label}: {asset!r}")
        aid = asset.get("id")
        if type(aid) is not int or aid <= 0:
            _fail(f"Missing or invalid positive integer asset id at assets[{idx}] in {label}: {aid!r}")
        if aid in seen_ids:
            _fail(f"Duplicate asset id {aid} in {label}")
        seen_ids.add(aid)

        name = asset.get("name")
        if not isinstance(name, str) or not name.strip() or name != name.strip() or "/" in name or "\\" in name:
            _fail(f"Missing or invalid asset name at assets[{idx}] in {label}: {name!r}")
        if name in seen_names:
            _fail(f"Duplicate asset name {name!r} in {label}")
        seen_names.add(name)

        size = asset.get("size")
        if type(size) is not int or size < 0:
            _fail(f"Missing or invalid non-negative integer asset size for {name!r} in {label}: {size!r}")

        digest = asset.get("digest")
        if isinstance(digest, str):
            if not _ASSET_SHA256_DIGEST_RE.fullmatch(digest):
                _fail(f"Invalid asset digest format for {name!r} in {label}: {digest!r} (expected sha256:<64 hex>)")
            norm_digest = digest.lower()
        elif digest is None and allow_unavailable_digest:
            if name not in verified_map:
                _fail(
                    f"Asset {name!r} in {label} has unavailable digest (null); "
                    f"supply --verified-asset-file {name}=<local-path> for alternative byte verification"
                )
            local_size, local_sha = verified_map[name]
            if local_size != size:
                _fail(
                    f"Verified local byte size mismatch for {name!r} in {label}: "
                    f"release size={size}, local size={local_size}"
                )
            norm_digest = f"verified-local-sha256:{local_sha}"
        else:
            _fail(
                f"Missing or invalid asset digest for {name!r} in {label}: {digest!r} "
                f"(expected sha256:<64 hex>, or pass --allow-unavailable-digest with --verified-asset-file for historical null digests)"
            )

        out.append({"id": aid, "name": name, "size": size, "digest": norm_digest})
    return out


_BASELINE_ASSETS_FILENAME = "verified-baseline-assets.json"


def _has_null_asset_digest(release: dict) -> bool:
    assets = release.get("assets")
    return isinstance(assets, list) and any(isinstance(a, dict) and a.get("digest") is None for a in assets)


def _load_frozen_baseline_assets(root: Path, release_id: int) -> dict[str, tuple[int, int, str]]:
    frozen_path = root / _BASELINE_ASSETS_FILENAME
    if not frozen_path.is_file() or frozen_path.is_symlink():
        _fail(
            f"Missing frozen baseline asset evidence {frozen_path}; "
            "run prepare-release-patch first or supply --verified-baseline-asset-file NAME=PATH"
        )
    data = _load_json_dict(frozen_path, _BASELINE_ASSETS_FILENAME)
    if data.get("schema_version") != 1 or data.get("release_id") != release_id:
        _fail(
            f"Frozen baseline asset evidence {frozen_path} disagrees with release id {release_id}: "
            f"schema={data.get('schema_version')!r}, release_id={data.get('release_id')!r}"
        )
    assets_obj = data.get("assets")
    if not isinstance(assets_obj, dict) or not assets_obj:
        _fail(f"Frozen baseline asset evidence {frozen_path} has missing or empty assets map")
    out: dict[str, tuple[int, int, str]] = {}
    for name, entry in assets_obj.items():
        if not isinstance(name, str) or not isinstance(entry, dict):
            _fail(f"Malformed frozen baseline asset entry for {name!r} in {frozen_path}")
        aid = entry.get("id")
        size = entry.get("size")
        sha = entry.get("sha256")
        if type(aid) is not int or aid <= 0 or type(size) is not int or size < 0:
            _fail(f"Invalid frozen baseline id/size for {name!r} in {frozen_path}")
        if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{64}", sha):
            _fail(f"Invalid frozen baseline sha256 for {name!r} in {frozen_path}")
        out[name] = (aid, size, sha)
    return out


def _rename_excl(src: str, dst: str) -> str:
    """Atomic create-only rename using macOS `renamex_np(..., RENAME_EXCL)`.
    Returns `'created'` on success, `'exists'` on EEXIST, or raises OSError if unsupported."""
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    renamex_np = getattr(libc, "renamex_np", None)
    if renamex_np is None:
        raise OSError(errno.ENOSYS, "renamex_np unavailable")
    renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    renamex_np.restype = ctypes.c_int
    rc = renamex_np(os.fsencode(src), os.fsencode(dst), 0x00000004)  # RENAME_EXCL
    if rc == 0:
        return "created"
    err = ctypes.get_errno()
    if err == errno.EEXIST:
        return "exists"
    raise OSError(err, os.strerror(err), src, None, dst)


def _create_only_write_text(dest: Path, text: str) -> bool:
    """R61 B-F05 & R62 RC-F17: Publish UTF-8 text strictly with atomic create-only semantics
    (never replacing an already-frozen destination and never exposing a partial/empty file at
    `dest` before syncing). Returns True if this call created `dest`, or False if a concurrent
    writer created `dest` first (EEXIST)."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{dest.name}.", suffix=".tmp", dir=str(dest.parent))
    tmp_moved = False
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        try:
            os.link(tmp, dest)
        except FileExistsError:
            return False
        except OSError as link_err:
            # Filesystem without hard-link support: publish the fully synced temp file atomically
            # via macOS RENAME_EXCL instead of opening `dest` with O_CREAT|O_EXCL (which would
            # expose an empty/partial file on crash before flush). Fail closed if unavailable.
            try:
                status = _rename_excl(tmp, str(dest))
            except OSError as ren_err:
                raise OSError(
                    ren_err.errno or errno.ENOTSUP,
                    f"Atomic create-only publication unavailable for {dest} (link: {link_err}; renamex_np: {ren_err})",
                ) from ren_err
            if status == "exists":
                return False
            tmp_moved = True
    finally:
        if not tmp_moved:
            try:
                os.unlink(tmp)
            except OSError:
                pass
    _fsync_dir(dest.parent)
    return True


def _save_frozen_baseline_assets(root: Path, release_id: int, norm_old: list[dict]) -> None:
    frozen_assets: dict[str, dict] = {}
    for item in norm_old:
        dg = str(item["digest"])
        if dg.startswith("verified-local-sha256:"):
            frozen_assets[item["name"]] = {
                "id": item["id"],
                "name": item["name"],
                "size": item["size"],
                "sha256": dg.split(":", 1)[1],
            }
    if not frozen_assets:
        return
    payload = json.dumps(
        {
            "schema_version": 1,
            "release_id": release_id,
            "assets": frozen_assets,
        },
        indent=2,
        sort_keys=True,
    ) + "\n"
    frozen_path = root / _BASELINE_ASSETS_FILENAME
    if _create_only_write_text(frozen_path, payload):
        return
    # R61 B-F05: Another concurrent invocation froze verified-baseline-assets.json first!
    # Load and compare release ID, asset IDs, sizes, and digests strictly before allowing payload.json.
    winning = _load_frozen_baseline_assets(root, release_id)
    expected = {
        name: (entry["id"], entry["size"], entry["sha256"])
        for name, entry in frozen_assets.items()
    }
    if set(winning.keys()) != set(expected.keys()):
        _fail(
            f"Concurrent first-time frozen baseline at {frozen_path} recorded different asset set "
            f"({sorted(winning.keys())!r} != {sorted(expected.keys())!r}); preserving frozen baseline untouched"
        )
    for name in sorted(expected.keys()):
        if winning[name] != expected[name]:
            _fail(
                f"Concurrent first-time frozen baseline at {frozen_path} disagrees on {name!r}: "
                f"frozen={winning[name]!r}, candidate={expected[name]!r}; preserving frozen baseline untouched"
            )


def _baseline_map_from_frozen(
    release: dict,
    frozen: dict[str, tuple[int, int, str]],
    label: str,
) -> dict[str, tuple[int, str]]:
    assets = release.get("assets")
    if not isinstance(assets, list):
        _fail(f"Missing or non-list assets in {label}")
    out: dict[str, tuple[int, str]] = {}
    for asset in assets:
        if not isinstance(asset, dict) or asset.get("digest") is not None:
            continue
        name = asset.get("name")
        aid = asset.get("id")
        if name not in frozen:
            _fail(f"Frozen baseline evidence is missing null-digest asset {name!r} from {label}")
        f_aid, f_size, f_sha = frozen[name]
        if f_aid != aid:
            _fail(
                f"Frozen baseline asset id mismatch for {name!r} in {label}: "
                f"frozen id={f_aid}, release id={aid}"
            )
        out[name] = (f_size, f_sha)
    return out


def cmd_prepare_release_patch(args: argparse.Namespace) -> int:
    root = Path(args.dir)
    old = _load_json_dict(root / "release-before.json", "release-before.json")
    current = _load_json_dict(root / "release-current.json", "release-current.json")
    notes_path = root / "notes-after.md"
    if not notes_path.is_file() or notes_path.is_symlink():
        _fail(f"Missing notes-after.md in {root}")

    allow_unavail = bool(getattr(args, "allow_unavailable_digest", False))
    verified_records = _load_verified_asset_file_records(getattr(args, "verified_asset_file", None))
    verified_files = {name: (size, sha) for name, (size, sha, _d, _i, _c) in verified_records.items()}
    explicit_baseline_entries = getattr(args, "verified_baseline_asset_file", None) or []
    old_id = _require_positive_release_id(old, "release-before.json")
    _validate_release_snapshot_fields(old, "release-before.json", require_body=True)
    _validate_release_snapshot_fields(current, "release-current.json", require_body=True)
    if current["body"] != old["body"]:
        _fail("Concurrent body edit detected: merge latest release body before publishing")
    for field in RELEASE_METADATA_FIELDS:
        if (field in old) != (field in current):
            _fail(f"Concurrent release metadata presence change in field {field!r}: before={field in old}, current={field in current}")
        if field in old and current[field] != old[field]:
            _fail(f"Concurrent release metadata change in field {field!r}: {old[field]!r} -> {current[field]!r}")

    # R46 F-18 & R60 B-F06: Never compare one file/inode with itself across current and baseline
    # inputs, and NEVER overwrite an already-frozen baseline during routine prepare-release-patch!
    baseline_files = verified_files
    frozen_path = root / _BASELINE_ASSETS_FILENAME
    need_freeze = False
    if allow_unavail and (_has_null_asset_digest(old) or _has_null_asset_digest(current)):
        has_existing_frozen = frozen_path.exists() or frozen_path.is_symlink()
        if explicit_baseline_entries:
            baseline_records = _load_verified_asset_file_records(explicit_baseline_entries)
            _reject_verified_asset_aliases(verified_records, baseline_records)
            baseline_files = {name: (size, sha) for name, (size, sha, _d, _i, _c) in baseline_records.items()}
            if has_existing_frozen:
                frozen = _load_frozen_baseline_assets(root, old_id)
                frozen_map = _baseline_map_from_frozen(old, frozen, "release-before.json")
                _verify_explicit_baseline_matches_frozen(frozen_path, old_id, frozen_map, baseline_files)
                need_freeze = False
            else:
                need_freeze = True
        elif has_existing_frozen:
            frozen = _load_frozen_baseline_assets(root, old_id)
            baseline_files = _baseline_map_from_frozen(old, frozen, "release-before.json")
        else:
            need_freeze = True

    norm_current = _normalized_assets(
        current,
        "release-current.json",
        allow_unavailable_digest=allow_unavail,
        verified_asset_files=verified_files,
    )
    norm_old = _normalized_assets(
        old,
        "release-before.json",
        allow_unavailable_digest=allow_unavail,
        verified_asset_files=baseline_files,
    )
    if norm_current != norm_old:
        _fail("Release assets changed concurrently: review before publishing")

    notes_body = notes_path.read_text(encoding="utf-8")
    if not notes_body.strip():
        _fail("Refusing to prepare release PATCH with an empty or whitespace-only notes-after.md")

    if need_freeze:
        _save_frozen_baseline_assets(root, old_id, norm_old)

    payload = json.dumps({"body": notes_body})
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
    if not expected_body.strip():
        _fail("Refusing release readback verification for an empty or whitespace-only notes-after.md")

    allow_unavail = bool(getattr(args, "allow_unavailable_digest", False))
    verified_records = _load_verified_asset_file_records(getattr(args, "verified_asset_file", None))
    verified_files = {name: (size, sha) for name, (size, sha, _d, _i, _c) in verified_records.items()}
    explicit_baseline_entries = getattr(args, "verified_baseline_asset_file", None) or []
    old_id = _require_positive_release_id(old, "release-before.json")
    _validate_release_snapshot_fields(old, "release-before.json", require_body=True)
    _validate_release_snapshot_fields(new, "release-after.json", require_body=True)
    actual_body = new["body"]
    if not isinstance(actual_body, str) or not actual_body.strip():
        _fail("Post-PATCH readback body is missing, empty, or whitespace-only")
    if actual_body != expected_body:
        _fail("Post-PATCH readback body differs from notes-after.md")
    for field in RELEASE_METADATA_FIELDS:
        if (field in old) != (field in new):
            _fail(f"Post-PATCH metadata field presence change in {field!r}: before={field in old}, after={field in new}")
        if field in old and new[field] != old[field]:
            _fail(f"Post-PATCH metadata field {field!r} changed unexpectedly: {old[field]!r} -> {new[field]!r}")

    # R46 F-18 & R60 B-F06: Readback MUST compare fresh post-PATCH `--verified-asset-file` bytes
    # against independent baseline evidence — rejecting path/hard-link aliases AND requiring any
    # explicit `--verified-baseline-asset-file` to agree with an existing frozen baseline!
    baseline_files: dict[str, tuple[int, str]] = {}
    frozen_path = root / _BASELINE_ASSETS_FILENAME
    if allow_unavail and (_has_null_asset_digest(old) or _has_null_asset_digest(new)):
        has_existing_frozen = frozen_path.exists() or frozen_path.is_symlink()
        if explicit_baseline_entries:
            baseline_records = _load_verified_asset_file_records(explicit_baseline_entries)
            _reject_verified_asset_aliases(verified_records, baseline_records)
            baseline_files = {name: (size, sha) for name, (size, sha, _d, _i, _c) in baseline_records.items()}
            if has_existing_frozen:
                frozen = _load_frozen_baseline_assets(root, old_id)
                frozen_map = _baseline_map_from_frozen(old, frozen, "release-before.json")
                _verify_explicit_baseline_matches_frozen(frozen_path, old_id, frozen_map, baseline_files)
        else:
            frozen = _load_frozen_baseline_assets(root, old_id)
            baseline_files = _baseline_map_from_frozen(old, frozen, "release-before.json")

    norm_new = _normalized_assets(
        new,
        "release-after.json",
        allow_unavailable_digest=allow_unavail,
        verified_asset_files=verified_files,
    )
    norm_old = _normalized_assets(
        old,
        "release-before.json",
        allow_unavailable_digest=allow_unavail,
        verified_asset_files=baseline_files,
    )
    if norm_new != norm_old:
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
    p_patch.add_argument("--allow-unavailable-digest", action="store_true", help="Allow historical null asset digests when paired with --verified-asset-file.")
    p_patch.add_argument("--verified-asset-file", action="append", default=[], help="Local verified current file NAME=PATH for historical assets with null digest.")
    p_patch.add_argument("--verified-baseline-asset-file", action="append", default=[], help="Optional separate baseline file NAME=PATH for release-before.json when comparing null-digest assets.")
    p_patch.set_defaults(func=cmd_prepare_release_patch)

    p_rb = sub.add_parser("verify-release-readback", help="Verify post-PATCH release readback matches notes-after.md.")
    p_rb.add_argument("--dir", required=True)
    p_rb.add_argument("--allow-unavailable-digest", action="store_true", help="Allow historical null asset digests when paired with --verified-asset-file.")
    p_rb.add_argument("--verified-asset-file", action="append", default=[], help="Local verified post-PATCH file NAME=PATH for historical assets with null digest.")
    p_rb.add_argument("--verified-baseline-asset-file", action="append", default=[], help="Optional explicit baseline file NAME=PATH (defaults to frozen verified-baseline-assets.json).")
    p_rb.set_defaults(func=cmd_verify_release_readback)

    ns = parser.parse_args(argv)
    return ns.func(ns)


if __name__ == "__main__":
    raise SystemExit(main())
