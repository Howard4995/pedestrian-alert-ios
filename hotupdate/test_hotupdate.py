#!/usr/bin/env python3
"""Self-test: Ed25519 vs OpenSSL vector, canonical bytes, pack/verify.
Run: python3 test_hotupdate.py"""
import base64
import json
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import ed25519  # noqa: E402
import hotupdate  # noqa: E402

# Cross-checked against OpenSSL 3.0.13 pkeyutl (2026-12-19).
SEED = bytes.fromhex(
    "2382556b501838c68b2f8fda0630be61f2fe1bc67e6e7f159b9bd4d8d15d5679")
PUB = bytes.fromhex(
    "dd7ef0e6360bcd0e0b666ebf944a990ef3e08f11b20705be010f6ea2841d2a82")
SIG = bytes.fromhex(
    "ec05eebf32cdd8a05f7838ef489165238f52a7e1599ae0923716fc9c2d68aab7"
    "11184bef43f07d3216974c403884505d42f89fe29badc8ee0eadd0d4ba858706")

assert ed25519.public_key(SEED) == PUB, "public key mismatch"
assert ed25519.sign(SEED, b"hello hotupdate") == SIG, "signature mismatch"
assert ed25519.verify(PUB, b"hello hotupdate", SIG)
assert not ed25519.verify(PUB, b"hello hotupdate!", SIG)
print("ed25519 ok (matches OpenSSL)")

manifest = {
    "version": "2026.12.20-1",
    "minShellVersion": "1.0",
    "files": [{"path": "model/detector.zip", "sha256": "ab" * 32,
               "size": 123}],
    "parameters": {"vehicleNightThreshold": 0.60, "dangerTtcSeconds": 1.8},
    "signature": "ignored-in-canonical",
}
expected = (
    b'{"files":[{"path":"model/detector.zip","sha256":"'
    + b"ab" * 32
    + b'","size":123}],"minShellVersion":"1.0",'
      b'"parameters":{"dangerTtcSeconds":1.8,"vehicleNightThreshold":0.6},'
      b'"signature":"","version":"2026.12.20-1"}'
)
assert hotupdate.canonical_bytes(manifest) == expected, \
    hotupdate.canonical_bytes(manifest)
print("canonical bytes ok")

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    (td / "pack/model").mkdir(parents=True)
    (td / "pack/ui").mkdir(parents=True)
    (td / "pack/model/detector.zip").write_bytes(b"fake-model-bytes")
    (td / "pack/ui/strings.json").write_text('{"danger":"danger"}')
    (td / "params.json").write_text(json.dumps(
        {"vehicleNightThreshold": 0.6, "dangerTtcSeconds": 1.8}))
    (td / "seed.b64").write_text(base64.b64encode(SEED).decode())
    (td / "pub.b64").write_text(base64.b64encode(PUB).decode())

    def run(*argv, expect=0):
        r = subprocess.run([sys.executable, str(HERE / "hotupdate.py"),
                            *argv], capture_output=True, text=True)
        assert r.returncode == expect, (argv, r.stdout, r.stderr)
        return r

    run("pack", "--src", str(td / "pack"), "--version", "2026.12.20-1",
        "--min-shell", "1.0", "--params", str(td / "params.json"),
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"))
    mpath = td / "dist/2026.12.20-1/manifest.json"
    run("verify", "--manifest", str(mpath), "--pubkey", str(td / "pub.b64"),
        "--files-root", str(td / "dist/2026.12.20-1"))

    # Tamper: parameter change must break signature.
    m = json.loads(mpath.read_text())
    m["parameters"]["dangerTtcSeconds"] = 2.5
    (td / "tampered.json").write_text(json.dumps(m))
    run("verify", "--manifest", str(td / "tampered.json"),
        "--pubkey", str(td / "pub.b64"), expect=1)

    # Out-of-bounds parameter must be refused at pack time.
    (td / "bad.json").write_text(json.dumps({"dangerTtcSeconds": 9.9}))
    run("pack", "--src", str(td / "pack"), "--version", "2026.12.20-2",
        "--min-shell", "1.0", "--params", str(td / "bad.json"),
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"), expect=1)

    # Executable content must be refused.
    (td / "pack/evil.js").write_text("alert(1)")
    run("pack", "--src", str(td / "pack"), "--version", "2026.12.20-3",
        "--min-shell", "1.0", "--key", str(td / "seed.b64"),
        "--out", str(td / "dist"), expect=1)
print("pack/verify/tamper/bounds/extension ok")
print("ALL PASS")
