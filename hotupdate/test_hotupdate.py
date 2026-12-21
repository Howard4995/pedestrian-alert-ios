#!/usr/bin/env python3
"""Self-test: Ed25519 vs OpenSSL vector, canonical bytes, pack/verify.
Run: python3 test_hotupdate.py"""
import base64
import datetime
import hashlib
import json
import os
import shutil
import stat as stat_mod
import subprocess
import sys
import tempfile
import warnings
import zipfile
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
OTHER_PUB = bytes.fromhex(
    "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")

# Dangerous-flag double gates (offline test-key work): the test
# seed is a known TEST key and does not match the shell anchor,
# so every test pack/verify must say so explicitly, twice.
TK = ["--allow-test-key", "--i-understand-test-key",
      "--skip-shell-anchor-check"]
MODEL = ["--allow-model", "--i-understand-model-not-enabled"]
CLEAN_ENV = {k: v for k, v in os.environ.items()
             if not k.startswith("HOTUPDATE_")}

# Pack versions are DERIVED from the bundled marker
# (../WebUI/version.json via hotupdate.bundled_pack_version),
# never hardcoded: pack/verify refuse versions <= bundled, so
# a hardcoded test version rots the day the bundle marker
# moves past it (and would mask the refusal each test means
# to exercise). V(n) = bundled date, seq + n; V(1) is the
# first signable version, V(0) is the bundled version itself.
BUNDLED = hotupdate.bundled_pack_version()
_BUNDLED_DATE, _BUNDLED_SEQ = BUNDLED.rsplit("-", 1)


def _version_key(v):
    date, seq = v.rsplit("-", 1)
    return (date, int(seq))


# verify-dist takes the MAX of all last-published sources, so a
# weaker explicit --release-record cannot isolate test dists
# from the real hotupdate/last-published.json once it passes
# the bundled marker (marker -68 / published -70 broke V(2)).
# Test dist versions must therefore clear BOTH baselines;
# V(0) stays the bundled marker itself for floor-refusal cases.
_BASE = BUNDLED
_record = HERE / "last-published.json"
if _record.is_file():
    _published = json.loads(
        _record.read_text())["version"]
    if _version_key(_published) > _version_key(_BASE):
        _BASE = _published
_BASE_DATE, _BASE_SEQ = _BASE.rsplit("-", 1)


def V(offset):
    if offset == 0:
        return BUNDLED
    return f"{_BASE_DATE}-{int(_BASE_SEQ) + offset}"


def day_before(version):
    """A version strictly below `version` (previous day)."""
    date_part, _seq = version.rsplit("-", 1)
    d = datetime.date.fromisoformat(date_part.replace(".", "-"))
    return (d - datetime.timedelta(days=1)).strftime(
        "%Y.%m.%d") + "-1"


def write_seed(dirpath, seed=SEED, pub=PUB):
    """Seed file the way pack now demands: 0600 in a 0700 dir."""
    dirpath = Path(dirpath)
    dirpath.mkdir(parents=True, exist_ok=True)
    os.chmod(dirpath, 0o700)
    (dirpath / "seed.b64").write_text(base64.b64encode(seed).decode())
    os.chmod(dirpath / "seed.b64", 0o600)
    if pub is not None:
        (dirpath / "public.b64").write_text(
            base64.b64encode(pub).decode())
    return dirpath / "seed.b64"


def make_runner():
    # Baseline release record predating every test dist, so
    # verify-dist layout cases are isolated from any real
    # hotupdate/last-published.json the repo gains later.
    # Relation cases pass a source flag explicitly instead.
    baseline = tempfile.NamedTemporaryFile(
        "w", suffix=".json", delete=False)
    json.dump({"version": day_before(BUNDLED),
               "manifestSha256": "0" * 64}, baseline)
    baseline.close()

    def run(*argv, expect=0, env=None, stdin_text=None):
        if argv[:1] == ("verify-dist",) and not {
                "--release-record", "--git-tags-from",
                } & set(argv):
            argv = (*argv, "--release-record", baseline.name)
        r = subprocess.run([sys.executable, str(HERE / "hotupdate.py"),
                            *argv], capture_output=True, text=True,
                           env=env or CLEAN_ENV, input=stdin_text)
        assert r.returncode == expect, (argv, r.stdout, r.stderr)
        return r
    return run


assert ed25519.public_key(SEED) == PUB, "public key mismatch"
assert ed25519.sign(SEED, b"hello hotupdate") == SIG, "signature mismatch"
assert ed25519.verify(PUB, b"hello hotupdate", SIG)
assert not ed25519.verify(PUB, b"hello hotupdate!", SIG)
print("ed25519 ok (matches OpenSSL)")

manifest = {
    "version": V(1),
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
      b'"signature":"","version":"' + V(1).encode() + b'"}'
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
    write_seed(td)
    run = make_runner()

    # Model pack needs the --allow-model DOUBLE flag (client
    # rejects models this phase); single flag or none refuses.
    run("pack", "--src", str(td / "pack"), "--version", V(1),
        "--min-shell", "0.1.0", "--params", str(td / "params.json"),
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)
    run("pack", "--src", str(td / "pack"), "--version", V(1),
        "--min-shell", "0.1.0", "--params", str(td / "params.json"),
        "--allow-model",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)
    # Placeholder (non-PK) zip also hard-fails without its flag.
    run("pack", "--src", str(td / "pack"), "--version", V(1),
        "--min-shell", "0.1.0", "--params", str(td / "params.json"),
        *MODEL,
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)
    run("pack", "--src", str(td / "pack"), "--version", V(1),
        "--min-shell", "0.1.0", "--params", str(td / "params.json"),
        *MODEL, "--allow-placeholder-zip",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"), *TK)
    mpath = td / "dist" / V(1) / "manifest.json"
    run("verify", "--manifest", str(mpath),
        "--pubkey", str(td / "public.b64"),
        *MODEL, "--allow-placeholder-zip",
        "--files-root", str(td / "dist" / V(1)), *TK)

    # Tamper: parameter change must break signature.
    m = json.loads(mpath.read_text())
    m["parameters"]["dangerTtcSeconds"] = 2.5
    (td / "tampered.json").write_text(json.dumps(m))
    run("verify", "--manifest", str(td / "tampered.json"),
        "--pubkey", str(td / "public.b64"),
        "--signature-only", *TK, expect=1)
    # verify without --files-root / --signature-only refuses:
    # signature-only-by-omission must not look like a full pass.
    run("verify", "--manifest", str(mpath),
        "--pubkey", str(td / "public.b64"), *TK, expect=1)

    # Out-of-bounds parameter must be refused at pack time.
    (td / "bad.json").write_text(json.dumps({"dangerTtcSeconds": 9.9}))
    run("pack", "--src", str(td / "pack"), "--version", V(2),
        "--min-shell", "0.1.0", "--params", str(td / "bad.json"),
        *MODEL, "--allow-placeholder-zip",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)

    # params inside --src would be packed as a resource:
    # hard-refused (examples keep params outside src).
    (td / "pack/params.json").write_text(
        json.dumps({"dangerTtcSeconds": 1.8}))
    run("pack", "--src", str(td / "pack"), "--version", V(2),
        "--min-shell", "0.1.0",
        "--params", str(td / "pack/params.json"),
        *MODEL, "--allow-placeholder-zip",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)
    (td / "pack/params.json").unlink()

    # Native executable content must be refused. (.js is allowed:
    # it is the signed WebUI layer, see WebUI pack test below.)
    (td / "pack/evil.sh").write_text("echo hi")
    run("pack", "--src", str(td / "pack"), "--version", V(3),
        "--min-shell", "0.1.0", *MODEL, "--allow-placeholder-zip",
        "--key", str(td / "seed.b64"),
        "--out", str(td / "dist"), *TK, expect=1)
print("pack/verify/tamper/bounds/extension ok")

# Client-alignment guards: invalid date version, hidden dir, traversal
# in verify manifest, and small-order / off-curve verify rejection.
assert not hotupdate.valid_version("2026.99.99-1")
assert not hotupdate.valid_version(f"{_BUNDLED_DATE}-0")
assert hotupdate.valid_version(V(10))
assert not hotupdate.valid_pack_path("../evil.zip")
assert not hotupdate.valid_pack_path(".hidden/model.zip")
assert not hotupdate.valid_pack_path("model/evil.sh")
assert hotupdate.valid_pack_path("bridge.js")   # signed WebUI layer
assert hotupdate.valid_pack_path("index.html")
assert hotupdate.valid_pack_path("style.css")
# ...but exactly the trio, root, case-exact (client sync):
assert not hotupdate.valid_pack_path("Bridge.js")
assert not hotupdate.valid_pack_path("ui/bridge.js")
assert not hotupdate.valid_pack_path("other.js")
assert not hotupdate.valid_pack_path("page.html")
assert not hotupdate.valid_pack_path("version.json")
assert not hotupdate.valid_pack_path("VERSION.JSON")
assert hotupdate.valid_pack_path("model/detector.zip")
assert not ed25519.verify(bytes(32), b"hello hotupdate", SIG)
assert not ed25519.verify(PUB, b"hello hotupdate", bytes(64))
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    (td / "pack/.hidden").mkdir(parents=True)
    (td / "pack/.hidden/model.zip").write_bytes(b"x")
    write_seed(td)
    r = subprocess.run([sys.executable, str(HERE / "hotupdate.py"), "pack",
                        "--src", str(td / "pack"), "--version",
                        V(9), "--min-shell", "0.1.0",
                        "--key", str(td / "seed.b64"),
                        "--out", str(td / "dist"), *TK],
                       capture_output=True, text=True, env=CLEAN_ENV)
    assert r.returncode == 1, (r.stdout, r.stderr)
assert not hotupdate.valid_version("2026.02.31-1")
assert not hotupdate.valid_version("2026.02.29-1")   # 2026 not leap
assert hotupdate.valid_version("2028.02.29-1")       # 2028 leap
assert not hotupdate.valid_pack_path("manifest.json")
assert not hotupdate.valid_pack_path("slot-complete.json")
try:
    hotupdate.validate_parameters(
        {"dangerTtcSeconds": 2.2, "cautionTtcSeconds": 2.4})
    raise AssertionError("collapsed TTC parameters accepted")
except SystemExit:
    pass
print("client-alignment guards ok")

# --- P1: reserved names are case-insensitive (root component) ---
for reserved in ("Manifest.json", "MANIFEST.JSON", "Parameters.json",
                 "slot-complete.JSON", "Manifest.json/evil.json"):
    assert not hotupdate.valid_pack_path(reserved), reserved
assert hotupdate.valid_pack_path("ui/manifest.json")  # nested is fine
print("reserved-name case-insensitivity ok")

# --- P1/P2: cross-parameter check uses shell defaults; envelope ---
# Tightened envelope (client HotUpdate.swift is the strict side):
# vehicle 0.45-0.70, person 0.35-0.60, danger 1.5-2.2,
# caution 2.4-3.8; effective caution-danger >= 0.8 AND
# caution >= danger * 1.4 (absent key = shell default).
assert hotupdate.PARAMETER_DEFAULTS == {
    "vehicleNightThreshold": 0.55, "personThreshold": 0.45,
    "dangerTtcSeconds": 1.8, "cautionTtcSeconds": 3.0,
    "predictMissFrames": 5, "warningTriggerFrames": 3,
    "warningCancelFrames": 5,
    "roadQueryRadiusM": 30, "roadEnterM": 9.5,
    "roadExitM": 10.5, "roadHoldS": 3,
    "roadQueryMinIntervalS": 12, "depthTargetFps": 20, "detectionTargetFps": 15}
assert hotupdate.PARAMETER_BOUNDS == {
    "vehicleNightThreshold": (0.45, 0.70),
    "personThreshold": (0.35, 0.60),
    "dangerTtcSeconds": (1.5, 2.2),
    "cautionTtcSeconds": (2.4, 3.8),
    "predictMissFrames": (1, 10),
    "warningTriggerFrames": (1, 5),
    "warningCancelFrames": (1, 10),
    "roadQueryRadiusM": (24, 36),
    "roadEnterM": (8, 10),
    "roadExitM": (9, 11.5),
    "roadHoldS": (0, 5),
    "roadQueryMinIntervalS": (8, 30),
    "depthTargetFps": (1, 20),
    "detectionTargetFps": (1, 20)}
assert hotupdate.MIN_TTC_GAP_SECONDS == 0.8
assert hotupdate.MIN_CAUTION_DANGER_RATIO == 1.4


def params_rejected(params, needle=None):
    """validate_parameters must die (SystemExit via die()); when
    needle is given the refusal must name that rule, so a case
    meant to trip the ratio rule cannot pass by tripping gap."""
    import contextlib
    import io
    err = io.StringIO()
    try:
        with contextlib.redirect_stderr(err):
            hotupdate.validate_parameters(params)
    except SystemExit:
        if needle is not None:
            assert needle in err.getvalue(), (params, err.getvalue())
        return
    raise AssertionError(f"bad parameters accepted: {params}")


hotupdate.validate_parameters({})
# Each parameter exactly at its bounds passes (danger/caution
# extremes paired so the cross-parameter rules also hold).
for good in ({"vehicleNightThreshold": 0.45},
             {"vehicleNightThreshold": 0.70},
             {"personThreshold": 0.35},
             {"personThreshold": 0.60},
             {"dangerTtcSeconds": 1.5},          # vs def caution 3.0
             {"dangerTtcSeconds": 2.2,
              "cautionTtcSeconds": 3.8},
             {"dangerTtcSeconds": 1.5,
              "cautionTtcSeconds": 2.4},         # gap 0.9, ratio 1.6
             {"cautionTtcSeconds": 3.8},         # vs def danger 1.8
             # All four at one end of the envelope at once.
             {"vehicleNightThreshold": 0.45, "personThreshold": 0.60,
              "dangerTtcSeconds": 1.5, "cautionTtcSeconds": 2.4},
             {"vehicleNightThreshold": 0.70, "personThreshold": 0.35,
              "dangerTtcSeconds": 2.2, "cautionTtcSeconds": 3.8}):
    hotupdate.validate_parameters(good)
# Just outside each bound is refused (old envelope values
# included: vehicle 0.40/0.80, person 0.30/0.70, danger
# 1.2/2.5, caution 2.0/4.5 must all be dead now).
for bad in ({"vehicleNightThreshold": 0.44},
            {"vehicleNightThreshold": 0.40},
            {"vehicleNightThreshold": 0.71},
            {"vehicleNightThreshold": 0.80},
            {"personThreshold": 0.34},
            {"personThreshold": 0.30},
            {"personThreshold": 0.61},
            {"personThreshold": 0.70},
            {"dangerTtcSeconds": 1.49},
            {"dangerTtcSeconds": 1.2},
            {"dangerTtcSeconds": 2.21, "cautionTtcSeconds": 3.8},
            {"dangerTtcSeconds": 2.5, "cautionTtcSeconds": 3.8},
            {"dangerTtcSeconds": 1.5, "cautionTtcSeconds": 2.39},
            {"dangerTtcSeconds": 1.5, "cautionTtcSeconds": 2.0},
            {"cautionTtcSeconds": 3.81},
            {"cautionTtcSeconds": 4.5}):
    params_rejected(bad, "outside")
# Gap boundary, ratio comfortably satisfied both sides:
# 1.7 -> 2.49 is gap 0.79 (refuse), 1.7 -> 2.5 is gap 0.80.
params_rejected({"dangerTtcSeconds": 1.7,
                 "cautionTtcSeconds": 2.49}, "by at least")
hotupdate.validate_parameters({"dangerTtcSeconds": 1.7,
                               "cautionTtcSeconds": 2.5})
# Ratio boundary, gap satisfied both sides: danger 2.1,
# caution 2.919 is exactly 1.39x (gap 0.819, refuse on ratio),
# caution 2.94 is exactly 1.4x (gap 0.84, pass).
params_rejected({"dangerTtcSeconds": 2.1,
                 "cautionTtcSeconds": 2.919}, "ratio")
hotupdate.validate_parameters({"dangerTtcSeconds": 2.1,
                               "cautionTtcSeconds": 2.94})
# Missing-key effective values: only danger 2.2 given, caution
# falls back to the 3.0 default -- gap 0.8 passes but ratio
# 3.0/2.2 = 1.36 < 1.4, so it must refuse on the ratio rule.
params_rejected({"dangerTtcSeconds": 2.2}, "ratio")
# Only caution 2.4 given vs default danger 1.8: gap 0.6 < 0.8.
params_rejected({"cautionTtcSeconds": 2.4}, "by at least")
# Inverted / collapsed tiers inside the bounds.
params_rejected({"dangerTtcSeconds": 2.2,
                 "cautionTtcSeconds": 2.4})
# Road keys (item 30): bounds + exit-enter gap on effective
# values (absent = shell default 9.5/10.5).
for good in ({"roadQueryRadiusM": 24}, {"roadQueryRadiusM": 36},
             {"roadEnterM": 8}, {"roadEnterM": 10},
             {"roadExitM": 11.5}, {"roadHoldS": 0},
             {"roadHoldS": 5}, {"roadQueryMinIntervalS": 8},
             {"roadQueryMinIntervalS": 30},
             {"roadEnterM": 10, "roadExitM": 10.5}):
    hotupdate.validate_parameters(good)
for bad in ({"roadQueryRadiusM": 23.9},
            {"roadQueryRadiusM": 36.1},
            {"roadEnterM": 7.9}, {"roadEnterM": 10.1},
            {"roadExitM": 8.9}, {"roadExitM": 11.6},
            {"roadHoldS": -0.1}, {"roadHoldS": 5.1},
            {"roadQueryMinIntervalS": 7.9},
            {"roadQueryMinIntervalS": 30.1}):
    params_rejected(bad, "outside")
params_rejected({"roadEnterM": 10, "roadExitM": 10.4},
                "road hysteresis")
params_rejected({"roadExitM": 9.9}, "road hysteresis")
print("cross-parameter effective values + envelope ok")

# --- P1: replay floor / bundled / UI trio unit gates ---
hotupdate.check_version_floor(V(1))
for below in (V(0), day_before(BUNDLED),
              day_before(hotupdate.MINIMUM_PACK_VERSION)):
    try:
        hotupdate.check_version_floor(below)
        raise AssertionError(f"below-floor version accepted: {below}")
    except SystemExit:
        pass
hotupdate.check_ui_trio([], "unit")
hotupdate.check_ui_trio(
    ["index.html", "style.css", "bridge.js", "ui/strings.json"], "unit")
for partial in (["index.html"], ["index.html", "bridge.js"]):
    try:
        hotupdate.check_ui_trio(partial, "unit")
        raise AssertionError(f"partial trio accepted: {partial}")
    except SystemExit:
        pass
print("replay floor + UI trio unit gates ok")

# --- verify-dist version relation unit gates (Howard 2026-12-21) ---
# pack/verify stay strict > marker; verify-dist alone may allow
# equality, and only with identical bundled content (CLI cases
# below). Below-marker is refused in both relations.
hotupdate.check_version_floor(V(0), allow_bundled_equal=True)
for below in (day_before(BUNDLED),):
    try:
        hotupdate.check_version_floor(
            below, allow_bundled_equal=True)
        raise AssertionError(
            f"below-marker version accepted: {below}")
    except SystemExit:
        pass
# Aggregate content hash: order-independent, content-sensitive.
_entries = [("bridge.js", "a" * 64, 3),
            ("index.html", "b" * 64, 4),
            ("style.css", "c" * 64, 5)]
assert hotupdate._content_digest(_entries) == \
    hotupdate._content_digest(list(reversed(_entries)))
assert hotupdate._content_digest(_entries) != \
    hotupdate._content_digest(
        [("bridge.js", "d" * 64, 3)] + _entries[1:])
# Equal-to-marker with parameters/extra files/wrong minShell
# is different content by definition (bundle carries neither
# parameters nor a different shell floor).
for _manifest in (
        {"version": BUNDLED,
         "minShellVersion": hotupdate.CURRENT_SHELL_VERSION,
         "parameters": {"dangerTtcSeconds": 1.8},
         "files": []},
        {"version": BUNDLED,
         "minShellVersion": hotupdate.CURRENT_SHELL_VERSION,
         "parameters": {},
         "files": [{"path": "ui/strings.json",
                    "sha256": "a" * 64, "size": 2}]},
        {"version": BUNDLED, "minShellVersion": "0.1.0",
         "parameters": {}, "files": []}):
    try:
        hotupdate.check_bundled_equal_content(_manifest, BUNDLED)
        raise AssertionError(
            f"equal-marker different content accepted: {_manifest}")
    except SystemExit:
        pass
# No-source fallback resolution: default record absent ->
# (None, ...) so cmd_verify_dist applies >= marker + equal
# content hash; a present-but-malformed default record dies
# instead of silently falling back.
with tempfile.TemporaryDirectory() as _td:
    _orig_record = hotupdate.RELEASE_RECORD_JSON
    try:
        hotupdate.RELEASE_RECORD_JSON = Path(_td) / "absent.json"
        _args = type("Args", (), {"release_record": None,
                                  "git_tags_from": None})()
        assert hotupdate.resolve_last_published(_args)[0] is None
        (Path(_td) / "absent.json").write_text('{"version": "x"}')
        try:
            hotupdate.resolve_last_published(_args)
            raise AssertionError(
                "malformed default release record fell back")
        except SystemExit:
            pass
    finally:
        hotupdate.RELEASE_RECORD_JSON = _orig_record
# Source resolution takes the MAX: an explicit weaker record
# cannot bypass a newer default record.
with tempfile.TemporaryDirectory() as _td:
    _td = Path(_td)
    _orig_record = hotupdate.RELEASE_RECORD_JSON
    try:
        (_td / "default.json").write_text(json.dumps(
            {"version": BUNDLED, "manifestSha256": "a" * 64}))
        (_td / "explicit.json").write_text(json.dumps(
            {"version": day_before(BUNDLED),
             "manifestSha256": "b" * 64}))
        hotupdate.RELEASE_RECORD_JSON = _td / "default.json"
        _args = type("Args", (), {
            "release_record": str(_td / "explicit.json"),
            "git_tags_from": None})()
        assert hotupdate.resolve_last_published(_args)[0] == BUNDLED
    finally:
        hotupdate.RELEASE_RECORD_JSON = _orig_record
# Equal-to-marker identical content passes the hash check
# (isolated bundled trio; CLI candidate relation additionally
# depends on the real release record).
with tempfile.TemporaryDirectory() as _td:
    _td = Path(_td)
    _trio = [("index.html", b"<html></html>"),
             ("style.css", b"body{}"),
             ("bridge.js", b"void 0")]
    for _name, _data in _trio:
        (_td / _name).write_bytes(_data)
    _orig_webui = hotupdate.BUNDLED_WEBUI_DIR
    try:
        hotupdate.BUNDLED_WEBUI_DIR = _td
        hotupdate.check_bundled_equal_content(
            {"version": BUNDLED,
             "minShellVersion": hotupdate.CURRENT_SHELL_VERSION,
             "parameters": {},
             "files": [{"path": n,
                        "sha256": hashlib.sha256(d).hexdigest(),
                        "size": len(d)} for n, d in _trio]},
            BUNDLED)
    finally:
        hotupdate.BUNDLED_WEBUI_DIR = _orig_webui
print("verify-dist version relation unit gates ok")

# --- P0: bundled version is read from WebUI/version.json ---
# No hardcoded copy may exist, the value must equal the marker
# file read independently here, and an unreadable/malformed
# marker must die (fail-closed), never fall back to a guess.
assert not hasattr(hotupdate, "BUNDLED_PACK_VERSION")
_marker = json.loads(
    (HERE.parent / "WebUI" / "version.json").read_text())
assert hotupdate.bundled_pack_version() == _marker["version"] == BUNDLED
assert hotupdate.BUNDLED_VERSION_JSON == \
    HERE.parent / "WebUI" / "version.json"
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    _orig_marker = hotupdate.BUNDLED_VERSION_JSON
    try:
        for bad_marker in (None, "not json", '{"version": "x"}',
                           '{"version": "' + V(1) + '", "extra": 1}',
                           '{"version": "' + V(1) + '",'
                           ' "version": "' + V(2) + '"}'):
            if bad_marker is None:
                hotupdate.BUNDLED_VERSION_JSON = td / "missing.json"
            else:
                (td / "version.json").write_text(bad_marker)
                hotupdate.BUNDLED_VERSION_JSON = td / "version.json"
            try:
                hotupdate.bundled_pack_version()
                raise AssertionError(
                    f"bad bundled marker accepted: {bad_marker!r}")
            except SystemExit:
                pass
            try:
                hotupdate.check_version_floor(V(1))
                raise AssertionError(
                    "check_version_floor passed with bad marker")
            except SystemExit:
                pass
    finally:
        hotupdate.BUNDLED_VERSION_JSON = _orig_marker
# check_client_sync is fail-closed: unreadable shell source /
# project.yml die even with --skip-shell-anchor-check (the
# skip covers ONLY the anchor comparison).
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    _orig_swift = hotupdate.SHELL_SWIFT
    _orig_yml = hotupdate.PROJECT_YML
    try:
        hotupdate.SHELL_SWIFT = td / "missing.swift"
        try:
            hotupdate.check_client_sync(skip_anchor=True)
            raise AssertionError(
                "check_client_sync passed without HotUpdate.swift")
        except SystemExit:
            pass
        hotupdate.SHELL_SWIFT = _orig_swift
        hotupdate.PROJECT_YML = td / "missing.yml"
        try:
            hotupdate.check_client_sync(skip_anchor=True)
            raise AssertionError(
                "check_client_sync passed without project.yml")
        except SystemExit:
            pass
    finally:
        hotupdate.SHELL_SWIFT = _orig_swift
        hotupdate.PROJECT_YML = _orig_yml
hotupdate.check_client_sync(skip_anchor=True)  # real files pass
print("bundled marker + check_client_sync fail-closed ok")


def signed_manifest(path, version, files, min_shell="0.1.0"):
    """Craft a correctly-signed manifest (test key) for verify
    negative tests: files = [(path, bytes), ...]."""
    manifest = {
        "version": version, "minShellVersion": min_shell,
        "files": [{"path": p,
                   "sha256": hashlib.sha256(b).hexdigest(),
                   "size": len(b)} for p, b in files],
        "parameters": {}, "signature": "",
    }
    manifest["signature"] = base64.b64encode(
        ed25519.sign(SEED, hotupdate.canonical_bytes(manifest))
    ).decode()
    Path(path).write_text(json.dumps(manifest))
    return path


with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    (td / "pack").mkdir()
    (td / "pack/index.html").write_text("<html></html>")
    (td / "pack/style.css").write_text("body{}")
    (td / "pack/bridge.js").write_text("void 0")
    write_seed(td)
    run = make_runner()

    # Test key needs BOTH flags: one flag alone refuses.
    run("pack", "--src", str(td / "pack"), "--version",
        V(1), "--min-shell", "0.1.0",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        "--allow-test-key", "--skip-shell-anchor-check", expect=1)
    # WebUI trio packs + verifies (sibling public.b64 binding).
    run("pack", "--src", str(td / "pack"), "--version",
        V(1), "--min-shell", "0.1.0",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"), *TK)
    vdir = td / "dist" / V(1)
    run("verify", "--manifest", str(vdir / "manifest.json"),
        "--pubkey", str(td / "public.b64"),
        "--files-root", str(vdir), *TK)
    # Packed output modes normalized for static hosting.
    assert stat_mod.S_IMODE(os.stat(vdir).st_mode) == 0o755
    assert stat_mod.S_IMODE(
        os.stat(vdir / "manifest.json").st_mode) == 0o644
    assert stat_mod.S_IMODE(
        os.stat(vdir / "index.html").st_mode) == 0o644
    # Verifying against the test pubkey WITHOUT the anchor skip
    # must fail: it is not the shell trust anchor (no false
    # assurance from a random public.b64).
    run("verify", "--manifest", str(vdir / "manifest.json"),
        "--pubkey", str(td / "public.b64"),
        "--files-root", str(vdir),
        "--allow-test-key", "--i-understand-test-key", expect=1)

    # P1: extra file in dist (seed dropped in) -> verify refuses.
    (vdir / "seed.b64").write_text("AAAA")
    run("verify", "--manifest", str(vdir / "manifest.json"),
        "--pubkey", str(td / "public.b64"),
        "--files-root", str(vdir), *TK, expect=1)
    (vdir / "seed.b64").unlink()
    (vdir / "stray.txt").write_text("x")
    run("verify", "--manifest", str(vdir / "manifest.json"),
        "--pubkey", str(td / "public.b64"),
        "--files-root", str(vdir), *TK, expect=1)
    (vdir / "stray.txt").unlink()

    # P1: min-shell above current shell hard-fails without the
    # flag (and leaves no version dir), succeeds with it.
    run("pack", "--src", str(td / "pack"), "--version",
        V(2), "--min-shell", "1.0",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)
    assert not (td / "dist" / V(2)).exists()
    run("pack", "--src", str(td / "pack"), "--version",
        V(2), "--min-shell", "1.0",
        "--allow-future-min-shell",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"), *TK)
    # P0: verify / verify-dist of a future-min-shell pack also
    # hard-fail without the flag (no warning-only "verified"
    # for a pack no current shell can install), pass with it.
    future_dir = td / "dist" / V(2)
    run("verify", "--manifest", str(future_dir / "manifest.json"),
        "--pubkey", str(td / "public.b64"),
        "--files-root", str(future_dir), *TK, expect=1)
    r = run("verify", "--manifest",
            str(future_dir / "manifest.json"),
            "--pubkey", str(td / "public.b64"),
            "--files-root", str(future_dir),
            "--allow-future-min-shell", *TK)
    assert "WARNING" in r.stderr and "minShell" in r.stderr
    future_dist = td / "hosting-future/dist"
    future_archive = future_dist / "packs" / V(2)
    future_archive.mkdir(parents=True)
    for name in ("index.html", "style.css", "bridge.js",
                 "manifest.json"):
        shutil.copyfile(future_dir / name, future_dist / name)
        shutil.copyfile(future_dir / name, future_archive / name)
    run("verify-dist", "--dist", str(future_dist),
        "--pubkey", str(td / "public.b64"), *TK, expect=1)
    run("verify-dist", "--dist", str(future_dist),
        "--pubkey", str(td / "public.b64"),
        "--allow-future-min-shell", *TK)

    # P1: wrong-seed guard -- explicit mismatched pubkey, sibling
    # mismatched public.b64, and no binding source at all.
    (td / "other.b64").write_text(
        base64.b64encode(OTHER_PUB).decode())
    run("pack", "--src", str(td / "pack"), "--version",
        V(3), "--min-shell", "0.1.0",
        "--key", str(td / "seed.b64"),
        "--pubkey", str(td / "other.b64"),
        "--out", str(td / "dist"), *TK, expect=1)
    write_seed(td / "wrongkeys", pub=OTHER_PUB)
    run("pack", "--src", str(td / "pack"), "--version",
        V(3), "--min-shell", "0.1.0",
        "--key", str(td / "wrongkeys/seed.b64"),
        "--out", str(td / "dist"), *TK, expect=1)
    write_seed(td / "lonely", pub=None)
    run("pack", "--src", str(td / "pack"), "--version",
        V(3), "--min-shell", "0.1.0",
        "--key", str(td / "lonely/seed.b64"),
        "--out", str(td / "dist"), *TK, expect=1)

    # P1: zip entries -- duplicate, case-duplicate, executable
    # extension, executable bit all refused; clean model zip ok.
    def zip_pack(seq, entries, expect):
        src = td / f"zpack{seq}"
        src.mkdir()
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            with zipfile.ZipFile(src / "model.zip", "w") as zf:
                for name, data, ext_attr in entries:
                    info = zipfile.ZipInfo(name)
                    if ext_attr is not None:
                        info.external_attr = ext_attr
                    zf.writestr(info, data)
        run("pack", "--src", str(src), "--version",
            V(seq), "--min-shell", "0.1.0",
            *MODEL,
            "--key", str(td / "seed.b64"),
            "--out", str(td / "dist"), *TK, expect=expect)

    zip_pack(4, [("weights.bin", b"a", None),
                 ("weights.bin", b"b", None)], expect=1)
    zip_pack(5, [("Weights.bin", b"a", None),
                 ("weights.BIN", b"b", None)], expect=1)
    zip_pack(6, [("evil.js", b"alert(1)", None)], expect=1)
    zip_pack(7, [("run.sh", b"echo hi", None)], expect=1)
    zip_pack(8, [("weights.bin", b"a", 0o755 << 16)], expect=1)
    zip_pack(9, [("Detector.mlpackage/Manifest.json", b"{}", None),
                 ("Detector.mlpackage/Data/weights.bin", b"a",
                  None)], expect=0)

    # --- Review 3/5 P1: trio incomplete / below floor / NUL ---
    (td / "partial").mkdir()
    (td / "partial/index.html").write_text("<html></html>")
    (td / "partial/style.css").write_text("body{}")
    run("pack", "--src", str(td / "partial"), "--version",
        V(20), "--min-shell", "0.1.0",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)
    trio_files = [("index.html", b"<html></html>"),
                  ("style.css", b"body{}"),
                  ("bridge.js", b"void 0")]
    signed_manifest(td / "partial-manifest.json", V(20),
                    trio_files[:2])
    run("verify", "--manifest", str(td / "partial-manifest.json"),
        "--pubkey", str(td / "public.b64"),
        "--signature-only", *TK, expect=1)
    for below in (V(0), day_before(BUNDLED)):
        run("pack", "--src", str(td / "pack"), "--version", below,
            "--min-shell", "0.1.0",
            "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
            *TK, expect=1)
        signed_manifest(td / "below-manifest.json", below, trio_files)
        run("verify", "--manifest", str(td / "below-manifest.json"),
            "--pubkey", str(td / "public.b64"),
            "--signature-only", *TK, expect=1)
    (td / "nulpack").mkdir()
    for name, data in trio_files:
        (td / "nulpack" / name).write_bytes(
            data + (b"\x00" if name == "bridge.js" else b""))
    run("pack", "--src", str(td / "nulpack"), "--version",
        V(20), "--min-shell", "0.1.0",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)

    # --- P1: seed leak surface ---
    (td / "leakpack").mkdir()
    for name, data in trio_files:
        (td / "leakpack" / name).write_bytes(data)
    seed_b64 = base64.b64encode(SEED).decode()
    (td / "leakpack/notes.txt").write_text(f"backup: {seed_b64}\n")
    r = run("pack", "--src", str(td / "leakpack"), "--version",
            V(20), "--min-shell", "0.1.0",
            "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
            *TK, expect=1)
    assert seed_b64 not in r.stdout + r.stderr  # never echo the seed
    # Seed file group/other-readable: hard refuse (was warning).
    os.chmod(td / "seed.b64", 0o644)
    run("pack", "--src", str(td / "pack"), "--version",
        V(20), "--min-shell", "0.1.0",
        "--key", str(td / "seed.b64"), "--out", str(td / "dist"),
        *TK, expect=1)
    os.chmod(td / "seed.b64", 0o600)
    # Seed directory not 0700: hard refuse.
    write_seed(td / "openkeys2")
    os.chmod(td / "openkeys2", 0o755)
    run("pack", "--src", str(td / "pack"), "--version",
        V(20), "--min-shell", "0.1.0",
        "--key", str(td / "openkeys2/seed.b64"),
        "--out", str(td / "dist"), *TK, expect=1)
    # --key through a symlink: refuse.
    (td / "seed-link.b64").symlink_to(td / "seed.b64")
    run("pack", "--src", str(td / "pack"), "--version",
        V(20), "--min-shell", "0.1.0",
        "--key", str(td / "seed-link.b64"),
        "--out", str(td / "dist"), *TK, expect=1)
    # Env seed: refused by default, explicit flag + warning only.
    env = dict(CLEAN_ENV, HOTUPDATE_ED25519_SEED_B64=seed_b64)
    run("pack", "--src", str(td / "pack"), "--version",
        V(21), "--min-shell", "0.1.0",
        "--pubkey", str(td / "public.b64"),
        "--out", str(td / "dist"), *TK, expect=1, env=env)
    r = run("pack", "--src", str(td / "pack"), "--version",
            V(21), "--min-shell", "0.1.0",
            "--pubkey", str(td / "public.b64"),
            "--allow-env-seed",
            "--out", str(td / "dist"), *TK, env=env)
    assert "WARNING" in r.stderr

    # --- P0: pipe-fed seed (--seed-stdin / --seed-fd) ---
    # Encrypted-at-rest signing: decryption pipes the seed.b64
    # base64 text straight in, no plaintext file. Pipe mode
    # has no sibling public.b64, so --pubkey binding is
    # required; multiple seed sources refuse; garbage input
    # refuses without echoing it.
    run("pack", "--src", str(td / "pack"), "--version",
        V(30), "--min-shell", "0.1.0", "--seed-stdin",
        "--pubkey", str(td / "public.b64"),
        "--out", str(td / "dist"), *TK,
        stdin_text=seed_b64 + "\n")
    run("verify",
        "--manifest", str(td / "dist" / V(30) / "manifest.json"),
        "--pubkey", str(td / "public.b64"),
        "--files-root", str(td / "dist" / V(30)), *TK)
    _rfd, _wfd = os.pipe()
    os.write(_wfd, (seed_b64 + "\n").encode())
    os.close(_wfd)
    try:
        r = subprocess.run(
            [sys.executable, str(HERE / "hotupdate.py"), "pack",
             "--src", str(td / "pack"), "--version", V(31),
             "--min-shell", "0.1.0", "--seed-fd", str(_rfd),
             "--pubkey", str(td / "public.b64"),
             "--out", str(td / "dist"), *TK],
            capture_output=True, text=True, env=CLEAN_ENV,
            pass_fds=(_rfd,))
    finally:
        os.close(_rfd)
    assert r.returncode == 0, (r.stdout, r.stderr)
    assert seed_b64 not in r.stdout + r.stderr
    # No pubkey binding in pipe mode: refuse.
    run("pack", "--src", str(td / "pack"), "--version",
        V(32), "--min-shell", "0.1.0", "--seed-stdin",
        "--out", str(td / "dist"), *TK, expect=1,
        stdin_text=seed_b64 + "\n")
    # Two seed sources at once: refuse to guess.
    run("pack", "--src", str(td / "pack"), "--version",
        V(32), "--min-shell", "0.1.0", "--seed-stdin",
        "--key", str(td / "seed.b64"),
        "--pubkey", str(td / "public.b64"),
        "--out", str(td / "dist"), *TK, expect=1,
        stdin_text=seed_b64 + "\n")
    run("pack", "--src", str(td / "pack"), "--version",
        V(32), "--min-shell", "0.1.0", "--seed-stdin",
        "--pubkey", str(td / "public.b64"),
        "--out", str(td / "dist"), *TK, expect=1, env=env,
        stdin_text=seed_b64 + "\n")
    # Garbage / oversized pipe input: refuse, never echo it.
    r = run("pack", "--src", str(td / "pack"), "--version",
            V(32), "--min-shell", "0.1.0", "--seed-stdin",
            "--pubkey", str(td / "public.b64"),
            "--out", str(td / "dist"), *TK, expect=1,
            stdin_text="not-a-seed!!\n")
    assert "not-a-seed" not in r.stdout + r.stderr
    run("pack", "--src", str(td / "pack"), "--version",
        V(32), "--min-shell", "0.1.0", "--seed-stdin",
        "--pubkey", str(td / "public.b64"),
        "--out", str(td / "dist"), *TK, expect=1,
        stdin_text="A" * 5000)
    assert not (td / "dist" / V(32)).exists()

    # --- P1: verify-dist root layout + drift ---
    dist = td / "hosting/dist"
    archive = dist / "packs" / V(1)
    archive.mkdir(parents=True)
    for name in ("index.html", "style.css", "bridge.js",
                 "manifest.json"):
        shutil.copyfile(vdir / name, dist / name)
        shutil.copyfile(vdir / name, archive / name)
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"), *TK)
    # Root file drift.
    (dist / "index.html").write_text("<html>drift</html>")
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"), *TK, expect=1)
    shutil.copyfile(vdir / "index.html", dist / "index.html")
    # Archive manifest byte drift (same JSON, different bytes).
    orig = (archive / "manifest.json").read_bytes()
    (archive / "manifest.json").write_text(
        json.dumps(json.loads(orig), indent=4))
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"), *TK, expect=1)
    (archive / "manifest.json").write_bytes(orig)
    # Extra root file / seed beside dist / wrong archive version.
    (dist / "stray.txt").write_text("x")
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"), *TK, expect=1)
    (dist / "stray.txt").unlink()
    (td / "hosting/seed.b64").write_text("AAAA")
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"), *TK, expect=1)
    (td / "hosting/seed.b64").unlink()
    archive.rename(dist / "packs" / V(99))
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"), *TK, expect=1)
    (dist / "packs" / V(99)).rename(archive)
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"), *TK)

    # --- verify-dist last-published relation (Howard 2026-12-21) ---
    # With a source, a candidate dist must be strictly greater
    # than the last truly published version; equal/older
    # re-publish refuses. Explicit missing/malformed sources
    # refuse instead of falling back.
    record = td / "last-published.json"
    def write_record(version, manifest_sha256="0" * 64):
        # Same-version explicit record must not contradict the
        # real default record's manifest identity (source
        # resolution dies on conflicting records by design).
        _default = HERE / "last-published.json"
        if manifest_sha256 == "0" * 64 and _default.is_file():
            _real = json.loads(_default.read_text())
            if _real.get("version") == version:
                manifest_sha256 = _real["manifestSha256"]
        record.write_text(json.dumps(
            {"version": version,
             "manifestSha256": manifest_sha256}))
    write_record(V(0))
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), *TK)
    for published in (V(1), V(2), "not-a-version"):
        write_record(published)
        run("verify-dist", "--dist", str(dist),
            "--pubkey", str(td / "public.b64"),
            "--release-record", str(record), *TK, expect=1)
    record.write_text('{"version": "' + V(0) + '"}')
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), *TK, expect=1)
    record.write_text('{"version": "' + V(0) + '", '
                      '"manifestSha256": "' + "0" * 64 + '", '
                      '"extra": 1}')
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), *TK, expect=1)
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(td / "missing-record.json"),
        *TK, expect=1)
    # Post-publish audit: dist must BE the recorded release
    # (same version + manifest bytes hash); lagging/leading
    # record or same-version different manifest reds.
    dist_manifest_sha256 = hashlib.sha256(
        (dist / "manifest.json").read_bytes()).hexdigest()
    write_record(V(1), dist_manifest_sha256)
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), "--post-publish", *TK)
    write_record(V(1))
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), "--post-publish",
        *TK, expect=1)
    for published in (V(0), V(2)):
        write_record(published, dist_manifest_sha256)
        run("verify-dist", "--dist", str(dist),
            "--pubkey", str(td / "public.b64"),
            "--release-record", str(record), "--post-publish",
            *TK, expect=1)
    # Git tag source: highest hotupdate-<version> tag is the
    # baseline; explicit repo without such a tag refuses.
    tag_repo = td / "tag-repo"
    tag_repo.mkdir()
    def git(*argv):
        subprocess.run(["git", "-C", str(tag_repo), *argv],
                       check=True, capture_output=True, text=True)
    git("init", "-q")
    (tag_repo / "README").write_text("x")
    git("add", "README")
    git("-c", "user.name=test", "-c", "user.email=test@example.invalid",
        "commit", "-qm", "init")
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--git-tags-from", str(tag_repo), *TK, expect=1)
    git("tag", f"hotupdate-{V(0)}")
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--git-tags-from", str(tag_repo), *TK)
    git("tag", f"hotupdate-{V(1)}")
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--git-tags-from", str(tag_repo), *TK, expect=1)
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--git-tags-from", str(tag_repo), "--post-publish", *TK)
    git("tag", "hotupdate-not-a-version")
    run("verify-dist", "--dist", str(dist),
        "--pubkey", str(td / "public.b64"),
        "--git-tags-from", str(tag_repo), *TK, expect=1)

    # dist == bundled marker: identical signed content passes,
    # different content reds -- in fallback (runner baseline
    # record predates the marker) and with an older published
    # baseline alike. Equal to the last published version
    # still refuses for a candidate (strict > with a source).
    def build_equal_dist(name, trio):
        equal_dist = td / name / "dist"
        equal_archive = equal_dist / "packs" / BUNDLED
        equal_archive.mkdir(parents=True)
        for fname, data in trio:
            (equal_dist / fname).write_bytes(data)
            (equal_archive / fname).write_bytes(data)
        signed_manifest(equal_dist / "manifest.json", BUNDLED, trio,
                        min_shell=hotupdate.CURRENT_SHELL_VERSION)
        shutil.copyfile(equal_dist / "manifest.json",
                        equal_archive / "manifest.json")
        return equal_dist

    bundled_trio = [
        (name, (HERE.parent / "WebUI" / name).read_bytes())
        for name in ("index.html", "style.css", "bridge.js")]
    equal_dist = build_equal_dist("hosting-equal", bundled_trio)
    # Candidate outcome depends on the real default record
    # (source resolution takes the max, explicit weaker record
    # cannot bypass it): identical content passes only when no
    # recorded release has reached the marker yet. The hash
    # identity itself is pinned by the unit case above.
    _default_record = HERE / "last-published.json"
    _recorded = None
    if _default_record.is_file():
        _recorded = json.loads(
            _default_record.read_text()).get("version")
    _equal_candidate_ok = (
        _recorded is None
        or hotupdate.version_key(_recorded)
        < hotupdate.version_key(BUNDLED))
    r = run("verify-dist", "--dist", str(equal_dist),
            "--pubkey", str(td / "public.b64"), *TK,
            expect=0 if _equal_candidate_ok else 1)
    if _equal_candidate_ok:
        assert "bundled-equal content hash ok" in r.stdout
    write_record(day_before(BUNDLED))
    run("verify-dist", "--dist", str(equal_dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), *TK,
        expect=0 if _equal_candidate_ok else 1)
    write_record(BUNDLED, hashlib.sha256(
        (equal_dist / "manifest.json").read_bytes()).hexdigest())
    run("verify-dist", "--dist", str(equal_dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), *TK, expect=1)
    # Post-publish passes only if the explicit record is not
    # contradicted by a same-version default record hash.
    _post_ok = (_recorded is None
                or hotupdate.version_key(_recorded)
                < hotupdate.version_key(BUNDLED)
                or (_recorded == BUNDLED and json.loads(
        _default_record.read_text()).get("manifestSha256") == \
        hashlib.sha256(
            (equal_dist / "manifest.json").read_bytes()).hexdigest()))
    run("verify-dist", "--dist", str(equal_dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), "--post-publish", *TK,
        expect=0 if _post_ok else 1)
    drift_trio = [(name, data + b"\n<!-- drift -->"
                   if name == "bridge.js" else data)
                  for name, data in bundled_trio]
    drift_dist = build_equal_dist("hosting-equal-drift", drift_trio)
    r = run("verify-dist", "--dist", str(drift_dist),
            "--pubkey", str(td / "public.b64"), *TK, expect=1)
    if _equal_candidate_ok:
        assert "content hash differs" in r.stderr
    write_record(day_before(BUNDLED))
    run("verify-dist", "--dist", str(drift_dist),
        "--pubkey", str(td / "public.b64"),
        "--release-record", str(record), *TK, expect=1)
    print("verify-dist last-published/fallback relation ok")

    # keygen: seed.b64 (0600) + public.b64 in a 0700 directory,
    # pair matches, and packs/verifies end to end.
    r = run("keygen", "--out", str(td / "keys"))
    # Keygen closing message must match README §4: encrypted
    # offline backup with Howard's own passphrase (agent
    # cannot do it), pipe-fed signing, never a CI secret.
    assert "Howard himself" in r.stdout
    assert "agent cannot" in r.stdout
    assert "--seed-stdin" in r.stdout
    assert "NEVER put the seed in a CI secret" in r.stdout
    assert "CI secret only" not in r.stdout
    assert stat_mod.S_IMODE(os.stat(td / "keys").st_mode) == 0o700
    assert stat_mod.S_IMODE(
        os.stat(td / "keys/seed.b64").st_mode) == 0o600
    gen_seed = base64.b64decode(
        (td / "keys/seed.b64").read_text().strip())
    gen_pub = base64.b64decode(
        (td / "keys/public.b64").read_text().strip())
    assert ed25519.public_key(gen_seed) == gen_pub
    run("keygen", "--out", str(td / "keys"), expect=1)  # no overwrite
    (td / "openkeys").mkdir()
    os.chmod(td / "openkeys", 0o755)
    run("keygen", "--out", str(td / "openkeys"), expect=1)
    # Generated (non-anchor) key: pack without anchor skip fails,
    # with the explicit skip it packs/verifies.
    run("pack", "--src", str(td / "pack"), "--version",
        V(10), "--min-shell", "0.1.0",
        "--key", str(td / "keys/seed.b64"),
        "--pubkey", str(td / "keys/public.b64"),
        "--out", str(td / "dist"), expect=1)
    run("pack", "--src", str(td / "pack"), "--version",
        V(10), "--min-shell", "0.1.0",
        "--key", str(td / "keys/seed.b64"),
        "--pubkey", str(td / "keys/public.b64"),
        "--skip-shell-anchor-check",
        "--out", str(td / "dist"))
    run("verify",
        "--manifest", str(td / "dist" / V(10) / "manifest.json"),
        "--pubkey", str(td / "keys/public.b64"),
        "--skip-shell-anchor-check",
        "--files-root", str(td / "dist" / V(10)))

    # --- P1: keygen repo/symlink/rotation guards ---
    repo_keys = HERE.parent / "keys-should-not-exist"
    run("keygen", "--out", str(repo_keys), expect=1)
    assert not repo_keys.exists()
    run("keygen", "--out", str(td / "pedestrian-native/keys"),
        expect=1)
    assert not (td / "pedestrian-native").exists()
    run("keygen", "--out", str(td / "hotupdate-dist/keys"), expect=1)
    (td / "realparent").mkdir()
    (td / "linkparent").symlink_to(td / "realparent",
                                   target_is_directory=True)
    run("keygen", "--out", str(td / "linkparent/keys"), expect=1)
    # Rotation: --force alone refuses and keeps the old seed;
    # double flag rotates.
    before = (td / "keys/seed.b64").read_bytes()
    r = run("keygen", "--out", str(td / "keys"), "--force", expect=1)
    assert "ROTAT" in r.stderr
    assert (td / "keys/seed.b64").read_bytes() == before
    run("keygen", "--out", str(td / "keys"), "--force",
        "--i-understand-rotation")
    assert (td / "keys/seed.b64").read_bytes() != before
    # Pub exists, seed lost: same rotation gate.
    (td / "keys/seed.b64").unlink()
    run("keygen", "--out", str(td / "keys"), "--force", expect=1)
    run("keygen", "--out", str(td / "keys"), "--force",
        "--i-understand-rotation")
    # Stale keygen temp (may contain seed) is swept.
    (td / "stalekeys").mkdir()
    os.chmod(td / "stalekeys", 0o700)
    (td / "stalekeys/seed.b64.tmp-stale").write_text("AAAA")
    run("keygen", "--out", str(td / "stalekeys"))
    assert not (td / "stalekeys/seed.b64.tmp-stale").exists()
print("P1 pack/verify/keygen/verify-dist guards ok")

# --- G4: shell-upgrade trial + corrupt pending hardening ---
# Behaviour itself runs in ci/hotupdate_state_check.swift
# (macOS swiftc harness, subprocess phases); here we pin the
# client contract so the mechanisms cannot be silently
# removed on platforms where the Swift harness does not run.
_swift = (HERE.parent / "Sources" / "HotUpdate.swift").read_text(
    encoding="utf-8")
_harness = (HERE.parent / "ci"
            / "hotupdate_state_check.swift").read_text(
                encoding="utf-8")
for _needle, _label in [
        ('confirmedShellKey = "hotUpdate.confirmedShell"',
         "confirmedShell state record"),
        ("func shellIdentity(", "shell version+build identity"),
        ('"CFBundleVersion"', "shell build read from bundle"),
        ("func beginShellTrialIfNeeded(",
         "shell-change trial synthesis"),
        ("func handleCorruptPendingTrial(",
         "corrupt pending clear + retreat bundled"),
        ("func seedShellTrialForRollbackTarget(",
         "rollback target shell-trial seeding"),
        ("func invalidateKnownGoodProof(",
         "exhausted shell-trial LKG proof invalidation"),
        ("pendingTrialAttemptsCap",
         "pending attempts clamp cap"),
        ("pendingTrialFirstEpochCap",
         "pending firstEpoch clamp cap"),
        ("min(attempts, pendingTrialAttemptsCap)",
         "attempts clamped at parse"),
        ("epoch.isFinite, epoch >= 0",
         "non-finite firstEpoch discarded, not corrupt"),
        ("writeConfirmedShell(state: state, identity: identity",
         "promotion records confirmed shell"),
        ("isConfirmedUnderShell(state: state",
         "shell mismatch checked before trial/confirm")]:
    assert _needle in _swift, f"G4 contract missing: {_label}"
# Corrupt pending must not fall through as nil/noPending:
# beginLaunchTrialCheck checks record presence vs parse.
assert "defaults.object(forKey: pendingTrialKey) != nil" in _swift
assert "return handleCorruptPendingTrial" in _swift
# Attempts overflow path must stay clamped: the old saturating
# Int.max special case is gone because parse clamps first.
assert "pending.attempts >= Int.max" not in _swift
# Harness behaviour cases for shell trial / corrupt / clamp.
for _phase in ("shelltrial", "shellconfirmed", "shellchange",
               "shellexhaust", "corruptpending", "hugepending",
               "epochpending"):
    assert f'"{_phase}"' in _harness, \
        f"hotupdate_state_check phase missing: {_phase}"
print("G4 shell-trial + corrupt-pending contract ok")

# --- G4 item 3: onAppear order vs F1 background prepare ---
# ContentView.onAppear still calls engine.prepare() before
# hot.onAppear; that is safe only while prepare() dispatches
# model loading to the background (F1) instead of blocking
# the main thread and starving the hot-update check.
_content = (HERE.parent / "App" / "ContentView.swift").read_text(
    encoding="utf-8")
_engine = (HERE.parent / "Sources"
           / "WarningEngine.swift").read_text(encoding="utf-8")
_onappear = _content.index(".onAppear {")
_prepare_at = _content.index("engine.prepare()", _onappear)
_hot_at = _content.index("hot.onAppear(", _onappear)
# Either order is safe if prepare() stays non-blocking; the
# dangerous combination is prepare-first + synchronous model
# load. Pin that combination out, not the exact order.
assert 'dispatchModelLoad(origin: "prepare",' in _engine
assert "startupSafe: true" in _engine
assert "DispatchQueue.global(qos: .utility).async" in _engine
_prepare_body = _engine[_engine.index("func prepare() {"):]
_prepare_body = _prepare_body[:_prepare_body.index(
    "haptics.setFailureHandler")]
if _prepare_at < _hot_at:
    assert "loadModels(" not in _prepare_body, \
        "prepare() loads models synchronously again " \
        "(F1 regressed); engine.prepare() before " \
        "hot.onAppear would starve hot update"
print("G4 onAppear order + F1 background prepare ok")
print("ALL PASS")
