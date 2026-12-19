#!/usr/bin/env python3
"""Model-download pack builder / verifier (model channel).

Server side of Sources/ModelStore.swift. The model manifest uses
the SAME format and canonical signing bytes as the UI/parameter
hot-update manifest (hotupdate.py) and is signed with the same
Ed25519 key whose public half is the shell trust anchor
(HotUpdater.publicKeyBase64). Content contract differs: files are
exactly the two .mlpackage bundles' 6 files under model/, and
parameters must be empty. UI hot-update packs still refuse model
files; the two channels never mix.

Hosting: the source repo is private, so its release assets are not
fetchable unauthenticated. Publish to a PUBLIC dist repo's GitHub
Release instead (default Howard4995/pedestrian-alert-dist, the
shell's ModelStore.defaultManifestURLString). Release asset names
cannot contain "/", so assets are flat: path with "/" -> "__"
(ModelStore.assetName). The shell fetches
  https://github.com/<dist>/releases/latest/download/model-manifest.json
which redirects to the asset host; the shell allowlists that
redirect host and trusts only signature + per-file SHA-256.

Usage:
  model_pack.py pack --version 2026.12.20-1 --min-shell 0.1.0 \
      --key ~/workspace/pedestrian-hotupdate-keys/seed.b64 \
      --pubkey ~/workspace/pedestrian-hotupdate-keys/public.b64 \
      --out model-dist/
  # then create the release in the public dist repo (commands are
  # printed by pack; assets first / draft, publish last so
  # "latest" never points at a half-uploaded release):
  gh release create models-2026.12.20-1 --repo <dist> --draft \
      model-dist/2026.12.20-1/*
  gh release edit models-2026.12.20-1 --repo <dist> --draft=false
  model_pack.py verify \
      --manifest model-dist/2026.12.20-1/model-manifest.json \
      --assets-dir model-dist/2026.12.20-1
"""
import argparse
import base64
import json
import os
import shutil
import stat
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ed25519  # noqa: E402
import hotupdate  # noqa: E402
from hotupdate import die  # noqa: E402

# Sync: ModelStore.expectedPaths in ../Sources/ModelStore.swift.
EXPECTED_PATHS = {
    "model/YOLO26n.mlpackage/Manifest.json",
    "model/YOLO26n.mlpackage/Data/com.apple.CoreML/model.mlmodel",
    "model/YOLO26n.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
    "model/YOLO26nDepth.mlpackage/Manifest.json",
    "model/YOLO26nDepth.mlpackage/Data/com.apple.CoreML/model.mlmodel",
    "model/YOLO26nDepth.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
}
PACKAGE_FILES = [
    "Manifest.json",
    "Data/com.apple.CoreML/model.mlmodel",
    "Data/com.apple.CoreML/weights/weight.bin",
]
DEFAULT_DIST_REPO = "Howard4995/pedestrian-alert-dist"


def asset_name(path: str) -> str:
    """Sync: ModelStore.assetName(for:)."""
    return path.replace("/", "__")


def _check_package(pkg: Path, label: str) -> None:
    if pkg.is_symlink() or not pkg.is_dir():
        die(f"{label} is not a directory: {pkg}")
    found = set()
    for root, dirs, names in os.walk(pkg):
        for d in dirs:
            dpath = Path(root) / d
            if d.startswith(".") or dpath.is_symlink():
                die(f"hidden/symlink directory in {label}: {dpath}")
        for name in names:
            fpath = Path(root) / name
            rel = fpath.relative_to(pkg).as_posix()
            if fpath.is_symlink() or not stat.S_ISREG(
                    os.lstat(fpath).st_mode):
                die(f"non-regular file in {label}: {rel}")
            found.add(rel)
    if found != set(PACKAGE_FILES):
        die(f"{label} must contain exactly {PACKAGE_FILES}, "
            f"found {sorted(found)}")


def _validate_model_manifest(manifest) -> None:
    hotupdate._validate_manifest(manifest, allow_model=True)
    paths = {f["path"] for f in manifest["files"]}
    if paths != EXPECTED_PATHS:
        die(f"model manifest files must be exactly "
            f"{sorted(EXPECTED_PATHS)}, found {sorted(paths)}")
    if manifest["parameters"] != {}:
        die("model manifest parameters must be empty "
            "(parameters ship in the UI hot-update channel)")


def cmd_pack(args) -> None:
    hotupdate.canonical_test_vectors()
    if not hotupdate.valid_version(args.version):
        die("version must look like 2026.12.20-1 (real date, seq >= 1)")
    if not hotupdate.sane_version(args.version):
        die("version date is implausible (>31 days future or pre-2020)")
    hotupdate.check_version_floor(args.version)
    if not hotupdate.valid_shell(args.min_shell):
        die("min-shell must look like 0.1.0 (1-4 numeric parts)")
    if not hotupdate.shell_at_least(
            hotupdate.CURRENT_SHELL_VERSION, args.min_shell) \
            and not args.allow_future_min_shell:
        die(f"min-shell {args.min_shell} exceeds current shell "
            f"{hotupdate.CURRENT_SHELL_VERSION}; pass "
            "--allow-future-min-shell to acknowledge pre-signing")
    models_dir = Path(args.models_dir)
    detector = Path(args.detector) if args.detector \
        else models_dir / "YOLO26n.mlpackage"
    depth = Path(args.depth) if args.depth \
        else models_dir / "YOLO26nDepth.mlpackage"
    _check_package(detector, "detector .mlpackage")
    _check_package(depth, "depth .mlpackage")

    seed = hotupdate._load_seed(args)
    derived_pub = ed25519.public_key(seed)
    if seed == hotupdate.TEST_SEED \
            or derived_pub in hotupdate.TEST_PUBLIC_KEYS:
        hotupdate._require_test_key_flags(args, "signing key")
    hotupdate.validate_public_key(
        derived_pub, "signing public key",
        allow_test_key=bool(args.allow_test_key
                            and args.i_understand_test_key))
    hotupdate._check_pubkey_binding(args, derived_pub)
    hotupdate.check_client_sync(args.skip_shell_anchor_check,
                                derived_pub)

    dest = Path(args.out) / args.version
    if dest.exists() or dest.is_symlink():
        die(f"{dest} exists; versions are immutable, bump the version")

    # Stage model/<pkg>/... tree, collect+hash+payload-check with
    # the shared hot-update collector (seed scan included).
    with tempfile.TemporaryDirectory(prefix="model-pack-") as td:
        stage = Path(td) / "stage"
        for pkg, name in ((detector, "YOLO26n.mlpackage"),
                          (depth, "YOLO26nDepth.mlpackage")):
            for rel in PACKAGE_FILES:
                target = stage / "model" / name / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                src_fd = os.open(pkg / rel, os.O_RDONLY
                                 | getattr(os, "O_NOFOLLOW", 0))
                with os.fdopen(src_fd, "rb") as fin, \
                        open(target, "xb") as fout:
                    shutil.copyfileobj(fin, fout)
        entries = hotupdate.collect_files(
            stage, allow_model=True, seed=seed)
        if {e["path"] for e in entries} != EXPECTED_PATHS:
            die("staged model tree does not match the expected "
                "6-file contract")
        manifest = {
            "version": args.version,
            "minShellVersion": args.min_shell,
            "files": [{k: e[k] for k in ("path", "sha256", "size")}
                      for e in entries],
            "parameters": {},
            "signature": "",
        }
        _validate_model_manifest(manifest)
        sig = ed25519.sign(seed, hotupdate.canonical_bytes(manifest))
        manifest["signature"] = base64.b64encode(sig).decode()

        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = Path(tempfile.mkdtemp(
            prefix=dest.name + ".tmp-", dir=str(dest.parent)))
        try:
            for e in entries:
                target = tmp / asset_name(e["path"])
                src_fd = os.open(e["_src"], os.O_RDONLY
                                 | getattr(os, "O_NOFOLLOW", 0))
                with os.fdopen(src_fd, "rb") as fin, \
                        open(target, "xb") as fout:
                    shutil.copyfileobj(fin, fout)
                digest, size = hotupdate._hash_file(target)
                if digest != e["sha256"] or size != e["size"]:
                    die(f"source changed during pack: {e['path']}")
            (tmp / "model-manifest.json").write_text(
                json.dumps(manifest, indent=2, ensure_ascii=False)
                + "\n")
            for dirpath, _dirs, filenames in os.walk(tmp):
                os.chmod(dirpath, 0o755)
                for name in filenames:
                    os.chmod(Path(dirpath) / name, 0o644)
            if dest.exists():
                die(f"{dest} exists; versions are immutable")
            tmp.rename(dest)
        except BaseException:
            shutil.rmtree(tmp, ignore_errors=True)
            raise
    total = sum(e["size"] for e in entries)
    print(f"packed models {args.version}: {len(entries)} files, "
          f"{total} bytes")
    print(f"manifest: {dest / 'model-manifest.json'}")
    print("publish (public dist repo; draft first, publish last so "
          "'latest' never points at a half-uploaded release; the "
          "release must be the repo's latest non-prerelease):")
    print(f"  gh release create models-{args.version} "
          f"--repo {args.dist_repo} --draft --title "
          f"\"models {args.version}\" {dest}/*")
    print(f"  gh release edit models-{args.version} "
          f"--repo {args.dist_repo} --draft=false")
    print(f"then verify: model_pack.py verify --manifest "
          f"{dest / 'model-manifest.json'} --assets-dir {dest}")


def cmd_verify(args) -> None:
    hotupdate.canonical_test_vectors()
    manifest = hotupdate._load_json_bounded(
        args.manifest, hotupdate.MAX_MANIFEST_BYTES, "manifest")
    _validate_model_manifest(manifest)
    if args.pubkey:
        pub = hotupdate._load_pubkey_arg(args)
    else:
        pub = hotupdate.shell_anchor_pubkey()
        hotupdate.validate_public_key(pub, "shell trust anchor")
        hotupdate.check_client_sync(args.skip_shell_anchor_check, pub)
    hotupdate._verify_signature(manifest, pub)
    assets = Path(args.assets_dir)
    if not assets.is_dir() or assets.is_symlink():
        die(f"--assets-dir is not a directory: {assets}")
    expected = {asset_name(f["path"]) for f in manifest["files"]}
    expected.add("model-manifest.json")
    actual = set()
    for entry in assets.iterdir():
        if entry.is_symlink() or not stat.S_ISREG(
                os.lstat(entry).st_mode):
            die(f"non-regular file in assets dir: {entry.name}")
        actual.add(entry.name)
    if actual != expected:
        die(f"assets dir must contain exactly {sorted(expected)}, "
            f"found {sorted(actual)} (extra files must never "
            "reach the public release)")
    for f in manifest["files"]:
        p = assets / asset_name(f["path"])
        digest, size = hotupdate._hash_file(p)
        if size != f["size"] or digest != f["sha256"]:
            die(f"size/sha256 mismatch: {f['path']}")
        hotupdate._check_payload(p, f["path"], size)
    print(f"model files ok ({len(manifest['files'])})")
    print(f"version {manifest['version']} "
          f"minShell {manifest['minShellVersion']}")


def _add_key_flags(p, verify_side: bool = False) -> None:
    if not verify_side:
        p.add_argument("--key", help="seed.b64 path (0600 in a "
                                     "0700 directory, outside repo)")
        p.add_argument("--allow-env-seed", action="store_true",
                       help="take seed from env (refused by "
                            "default; ephemeral rigs only)")
        p.add_argument("--allow-future-min-shell",
                       action="store_true")
    p.add_argument("--pubkey", help="public.b64 (must match the "
                                    "shell trust anchor)")
    p.add_argument("--allow-test-key", action="store_true")
    p.add_argument("--i-understand-test-key", action="store_true")
    p.add_argument("--skip-shell-anchor-check", action="store_true",
                   help="offline test-key work only; never a "
                        "real release")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("pack", help="build + sign a model pack "
                                    "(flat release assets)")
    p.add_argument("--version", required=True,
                   help="e.g. 2026.12.20-1")
    p.add_argument("--min-shell", required=True, help="e.g. 0.1.0")
    p.add_argument("--models-dir",
                   default=str(hotupdate.REPO_DIR / "Models"),
                   help="directory holding YOLO26n.mlpackage + "
                        "YOLO26nDepth.mlpackage (default: repo "
                        "Models/)")
    p.add_argument("--detector", help="detector .mlpackage path "
                                      "(overrides --models-dir)")
    p.add_argument("--depth", help="depth .mlpackage path "
                                   "(overrides --models-dir)")
    p.add_argument("--out", required=True,
                   help="output root; pack lands in <out>/<version>/")
    p.add_argument("--dist-repo", default=DEFAULT_DIST_REPO,
                   help="public dist repo for the printed gh "
                        "release commands")
    _add_key_flags(p)
    p.set_defaults(fn=cmd_pack)

    p = sub.add_parser("verify", help="verify model manifest "
                                      "signature + flat assets")
    p.add_argument("--manifest", required=True)
    p.add_argument("--assets-dir", required=True)
    _add_key_flags(p, verify_side=True)
    p.set_defaults(fn=cmd_verify)

    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
