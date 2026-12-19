#!/usr/bin/env python3
"""Self-test: model_pack pack/verify with the known TEST key.
Run: python3 test_model_pack.py"""
import base64
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import hotupdate  # noqa: E402
import model_pack  # noqa: E402

TK = ["--allow-test-key", "--i-understand-test-key",
      "--skip-shell-anchor-check"]
CLEAN_ENV = {k: v for k, v in os.environ.items()
             if not k.startswith("HOTUPDATE_")}


def run(*argv, expect=0):
    r = subprocess.run(
        [sys.executable, str(HERE / "model_pack.py"), *argv],
        capture_output=True, text=True, env=CLEAN_ENV)
    assert (r.returncode == 0) == (expect == 0), \
        f"{argv}: rc={r.returncode}\n{r.stdout}\n{r.stderr}"
    return r


def make_models(root: Path) -> Path:
    models = root / "Models"
    for pkg in ("YOLO26n.mlpackage", "YOLO26nDepth.mlpackage"):
        for rel in model_pack.PACKAGE_FILES:
            p = models / pkg / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            if rel == "Manifest.json":
                p.write_text('{"fileFormatVersion": "1.0.0"}\n')
            else:
                p.write_bytes(b"\x00\x01model-bytes-" + pkg.encode()
                              + rel.encode())
    return models


# Swift/Python contract sync: expected paths + asset naming +
# default dist URL must match ModelStore.swift.
swift = (HERE.parent / "Sources" / "ModelStore.swift").read_text()
for path in model_pack.EXPECTED_PATHS:
    assert f'"{path}"' in swift, f"{path} missing in ModelStore.swift"
assert "pedestrian-alert-dist" in swift
assert model_pack.asset_name(
    "model/YOLO26n.mlpackage/Manifest.json") == \
    "model__YOLO26n.mlpackage__Manifest.json"

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    models = make_models(td)
    keys = td / "keys"
    keys.mkdir()
    os.chmod(keys, 0o700)
    (keys / "seed.b64").write_text(
        base64.b64encode(hotupdate.TEST_SEED).decode())
    os.chmod(keys / "seed.b64", 0o600)
    pub = bytes.fromhex(
        "dd7ef0e6360bcd0e0b666ebf944a990ef3e08f11b20705be"
        "010f6ea2841d2a82")
    (keys / "public.b64").write_text(base64.b64encode(pub).decode())

    out = td / "model-dist"
    r = run("pack", "--version", "2026.12.20-1",
            "--min-shell", "0.1.0",
            "--models-dir", str(models),
            "--key", str(keys / "seed.b64"),
            "--pubkey", str(keys / "public.b64"),
            "--out", str(out), *TK)
    assert "gh release create models-2026.12.20-1" in r.stdout
    pack_dir = out / "2026.12.20-1"
    manifest = json.loads(
        (pack_dir / "model-manifest.json").read_text())
    assert {f["path"] for f in manifest["files"]} == \
        model_pack.EXPECTED_PATHS
    assert manifest["parameters"] == {}
    # Flat assets only (release asset names cannot contain "/").
    assert {p.name for p in pack_dir.iterdir()} == \
        {model_pack.asset_name(p) for p in model_pack.EXPECTED_PATHS} \
        | {"model-manifest.json"}

    run("verify", "--manifest", str(pack_dir / "model-manifest.json"),
        "--assets-dir", str(pack_dir),
        "--pubkey", str(keys / "public.b64"), *TK)

    # Byte-identical external manifest copy verifies; a copy
    # differing only by a trailing newline (same JSON, same
    # signature) must refuse -- the assets copy is what ships.
    external = td / "external-manifest.json"
    external.write_bytes(
        (pack_dir / "model-manifest.json").read_bytes())
    run("verify", "--manifest", str(external),
        "--assets-dir", str(pack_dir),
        "--pubkey", str(keys / "public.b64"), *TK)
    external.write_bytes(external.read_bytes() + b"\n")
    run("verify", "--manifest", str(external),
        "--assets-dir", str(pack_dir),
        "--pubkey", str(keys / "public.b64"), *TK, expect=1)

    # Immutable version: re-pack same version refuses.
    run("pack", "--version", "2026.12.20-1",
        "--min-shell", "0.1.0", "--models-dir", str(models),
        "--key", str(keys / "seed.b64"),
        "--pubkey", str(keys / "public.b64"),
        "--out", str(out), *TK, expect=1)

    # Tampered asset: hash mismatch refuses.
    victim = pack_dir / model_pack.asset_name(
        "model/YOLO26n.mlpackage/Data/com.apple.CoreML/"
        "weights/weight.bin")
    original = victim.read_bytes()
    victim.write_bytes(original[:-1] + b"X")
    run("verify", "--manifest", str(pack_dir / "model-manifest.json"),
        "--assets-dir", str(pack_dir),
        "--pubkey", str(keys / "public.b64"), *TK, expect=1)
    victim.write_bytes(original)

    # Extra file in assets dir refuses (never publish stray files).
    (pack_dir / "seed.b64").write_text("AAAA")
    run("verify", "--manifest", str(pack_dir / "model-manifest.json"),
        "--assets-dir", str(pack_dir),
        "--pubkey", str(keys / "public.b64"), *TK, expect=1)
    (pack_dir / "seed.b64").unlink()

    # Extra file inside a .mlpackage refuses at pack time.
    (models / "YOLO26n.mlpackage" / "extra.txt").write_text("x")
    run("pack", "--version", "2026.12.20-2",
        "--min-shell", "0.1.0", "--models-dir", str(models),
        "--key", str(keys / "seed.b64"),
        "--pubkey", str(keys / "public.b64"),
        "--out", str(out), *TK, expect=1)

print("model pack/verify ok")
print("ALL PASS")
