#!/usr/bin/env python3
"""Hot-update pack builder / manifest signer / verifier.

Server side of the pedestrian native shell hot-update system.
Client contract: ../Sources/HotUpdate.swift (manifest fields, parameter
bounds, A/B slots). Canonical signing bytes are defined in README.md
§3 -- the client must build them the same way (do not rely on
JSONEncoder byte output).

Usage:
  hotupdate.py keygen --out keys/            # once; keep seed offline
  hotupdate.py pack --src pack/ --version 2026.12.20-1 \
      --min-shell 1.0 --params params.json \
      --key keys/hotupdate.seed.b64 --out dist/
  hotupdate.py verify --manifest dist/2026.12.20-1/manifest.json \
      --pubkey keys/hotupdate.pub.b64 --files-root dist/2026.12.20-1
"""
import argparse
import base64
import hashlib
import json
import os
import re
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ed25519  # noqa: E402

# Must stay in sync with HotUpdater.parameterBounds in HotUpdate.swift.
# Adding a parameter requires a new shell release (by design).
PARAMETER_BOUNDS = {
    "vehicleNightThreshold": (0.40, 0.80),
    "personThreshold": (0.30, 0.70),
    "dangerTtcSeconds": (1.2, 2.5),
    "cautionTtcSeconds": (2.0, 4.5),
}

# Resource/data only (Guideline 2.5.2). Anything executable is refused.
ALLOWED_EXTENSIONS = {
    ".zip", ".mlmodel", ".onnx", ".bin", ".json", ".plist",
    ".txt", ".strings", ".png", ".jpg", ".jpeg", ".webp",
}
MAX_FILE_BYTES = 200 * 1024 * 1024      # single file
MAX_TOTAL_BYTES = 400 * 1024 * 1024     # whole pack
VERSION_RE = re.compile(r"^\d{4}\.\d{2}\.\d{2}-\d+$")
SHELL_RE = re.compile(r"^\d+\.\d+(\.\d+)?$")


def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


# ---------------------------------------------------------------- canonical
def _fmt_number(v: float) -> str:
    """Parameter formatting for canonical bytes: <=4 decimal places,
    trailing zeros stripped, integer values without a decimal point."""
    if v != v or v in (float("inf"), float("-inf")):
        die("non-finite parameter value")
    s = f"{v:.4f}".rstrip("0").rstrip(".")
    return s if s not in ("-0", "") else "0"


def _json_string(s: str) -> str:
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif o < 0x20:
            out.append(f"\\u{o:04x}")
        else:
            out.append(ch)          # '/' NOT escaped; UTF-8 as-is
    out.append('"')
    return "".join(out)


def canonical_bytes(manifest: dict) -> bytes:
    """Exact bytes covered by the signature (README §3).

    Sorted keys, no whitespace, signature field present but empty,
    files in manifest order (pack sorts by path), parameters sorted.
    """
    files = ",".join(
        '{"path":%s,"sha256":%s,"size":%d}' % (
            _json_string(f["path"]), _json_string(f["sha256"]), f["size"])
        for f in manifest["files"])
    params = ",".join(
        "%s:%s" % (_json_string(k), _fmt_number(float(manifest["parameters"][k])))
        for k in sorted(manifest["parameters"]))
    text = (
        '{"files":[%s],"minShellVersion":%s,"parameters":{%s},'
        '"signature":"","version":%s}' % (
            files,
            _json_string(manifest["minShellVersion"]),
            params,
            _json_string(manifest["version"]),
        ))
    return text.encode("utf-8")


# ---------------------------------------------------------------- validation
def validate_parameters(params: dict) -> None:
    for key, value in params.items():
        if key not in PARAMETER_BOUNDS:
            die(f"parameter not in shell whitelist: {key} "
                "(adding one requires a new shell release)")
        if not isinstance(value, (int, float)) or isinstance(value, bool):
            die(f"parameter {key} must be a number")
        lo, hi = PARAMETER_BOUNDS[key]
        if not (lo <= float(value) <= hi):
            die(f"parameter {key}={value} outside [{lo}, {hi}]")
        if round(float(value), 4) != float(value):
            die(f"parameter {key}={value}: max 4 decimal places "
                "(canonical formatting limit)")


def collect_files(src: Path):
    entries = []
    total = 0
    for root, dirs, names in os.walk(src):
        dirs.sort()
        for name in sorted(names):
            path = Path(root) / name
            rel = path.relative_to(src).as_posix()
            if path.is_symlink():
                die(f"symlink not allowed in pack: {rel}")
            if name.startswith("."):
                die(f"hidden file not allowed in pack: {rel}")
            if path.suffix.lower() not in ALLOWED_EXTENSIONS:
                die(f"extension not allowed (resources only): {rel}")
            if ".." in rel.split("/") or rel.startswith("/"):
                die(f"unsafe path: {rel}")
            data = path.read_bytes()
            if len(data) == 0:
                die(f"empty file: {rel}")
            if len(data) > MAX_FILE_BYTES:
                die(f"file too large: {rel}")
            total += len(data)
            entries.append({
                "path": rel,
                "sha256": hashlib.sha256(data).hexdigest(),
                "size": len(data),
                "_src": path,
            })
    if not entries:
        die("pack directory is empty")
    if total > MAX_TOTAL_BYTES:
        die("pack too large")
    entries.sort(key=lambda e: e["path"])
    return entries


# ---------------------------------------------------------------- commands
def cmd_keygen(args):
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    seed_path = out / "hotupdate.seed.b64"
    pub_path = out / "hotupdate.pub.b64"
    if seed_path.exists() and not args.force:
        die(f"{seed_path} exists; refusing to overwrite (use --force)")
    seed = os.urandom(32)
    pub = ed25519.public_key(seed)
    seed_path.write_text(base64.b64encode(seed).decode() + "\n")
    os.chmod(seed_path, 0o600)
    pub_path.write_text(base64.b64encode(pub).decode() + "\n")
    print(f"seed (PRIVATE, keep offline / CI secret only): {seed_path}")
    print(f"public key (paste into HotUpdate.swift publicKeyBase64):")
    print(base64.b64encode(pub).decode())


def _load_seed(path: str) -> bytes:
    raw = os.environ.get("HOTUPDATE_ED25519_SEED_B64")
    if raw:
        seed = base64.b64decode(raw.strip())
    elif path:
        seed = base64.b64decode(Path(path).read_text().strip())
    else:
        die("provide --key <seed.b64> or env HOTUPDATE_ED25519_SEED_B64")
    if len(seed) != 32:
        die("seed must decode to 32 bytes")
    return seed


def cmd_pack(args):
    if not VERSION_RE.match(args.version):
        die("version must look like 2026.12.20-1 (date-seq, sorts as string)")
    if not SHELL_RE.match(args.min_shell):
        die("min-shell must look like 1.0 or 1.0.0")
    src = Path(args.src)
    if not src.is_dir():
        die(f"--src not a directory: {src}")
    params = {}
    if args.params:
        params = json.loads(Path(args.params).read_text())
        if not isinstance(params, dict):
            die("params file must be a JSON object")
    validate_parameters(params)

    entries = collect_files(src)
    manifest = {
        "version": args.version,
        "minShellVersion": args.min_shell,
        "files": [{k: e[k] for k in ("path", "sha256", "size")}
                  for e in entries],
        "parameters": params,
        "signature": "",
    }
    seed = _load_seed(args.key)
    sig = ed25519.sign(seed, canonical_bytes(manifest))
    manifest["signature"] = base64.b64encode(sig).decode()

    dest = Path(args.out) / args.version
    if dest.exists():
        die(f"{dest} exists; versions are immutable, bump the version")
    for e in entries:
        target = dest / e["path"]
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(e["_src"], target)
    (dest / "manifest.json").write_text(
        json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    total = sum(e["size"] for e in entries)
    print(f"packed {args.version}: {len(entries)} files, {total} bytes")
    print(f"manifest: {dest / 'manifest.json'}")
    print("publish order: upload files first, manifest pointer last (README §5)")


def cmd_verify(args):
    manifest = json.loads(Path(args.manifest).read_text())
    for field in ("version", "minShellVersion", "files", "parameters",
                  "signature"):
        if field not in manifest:
            die(f"manifest missing field: {field}")
    extra = set(manifest) - {"version", "minShellVersion", "files",
                             "parameters", "signature"}
    if extra:
        die(f"manifest has unsigned extra fields: {sorted(extra)}")
    validate_parameters(manifest["parameters"])
    pub = base64.b64decode(Path(args.pubkey).read_text().strip())
    sig = base64.b64decode(manifest["signature"])
    if not ed25519.verify(pub, canonical_bytes(manifest), sig):
        die("signature INVALID")
    print("signature ok")
    if args.files_root:
        root = Path(args.files_root)
        for f in manifest["files"]:
            p = root / f["path"]
            if not p.is_file():
                die(f"missing file: {f['path']}")
            data = p.read_bytes()
            if len(data) != f["size"]:
                die(f"size mismatch: {f['path']}")
            if hashlib.sha256(data).hexdigest() != f["sha256"]:
                die(f"sha256 mismatch: {f['path']}")
        print(f"files ok ({len(manifest['files'])})")
    print(f"version {manifest['version']} "
          f"minShell {manifest['minShellVersion']}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("keygen", help="generate Ed25519 keypair")
    p.add_argument("--out", required=True)
    p.add_argument("--force", action="store_true")
    p.set_defaults(fn=cmd_keygen)

    p = sub.add_parser("pack", help="build + sign a hot-update pack")
    p.add_argument("--src", required=True, help="pack source directory")
    p.add_argument("--version", required=True, help="e.g. 2026.12.20-1")
    p.add_argument("--min-shell", required=True, help="e.g. 1.0")
    p.add_argument("--params", help="JSON object of whitelisted parameters")
    p.add_argument("--key", help="seed.b64 path (or env "
                                 "HOTUPDATE_ED25519_SEED_B64)")
    p.add_argument("--out", required=True, help="dist directory")
    p.set_defaults(fn=cmd_pack)

    p = sub.add_parser("verify", help="verify manifest signature + files")
    p.add_argument("--manifest", required=True)
    p.add_argument("--pubkey", required=True)
    p.add_argument("--files-root", help="also check file size/sha256")
    p.set_defaults(fn=cmd_verify)

    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
