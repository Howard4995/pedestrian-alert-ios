#!/usr/bin/env python3
"""Hot-update pack builder / manifest signer / verifier.

Server side of the pedestrian native shell hot-update system.
Client contract: ../Sources/HotUpdate.swift (manifest fields, parameter
bounds, A/B slots). Canonical signing bytes are defined in README.md
§3 -- the client must build them the same way (do not rely on
JSONEncoder byte output).

Usage:
  hotupdate.py keygen --out ~/pedestrian-hotupdate-keys/  # once, OUTSIDE
      # the repo tree; then encrypt the seed offline with Howard's
      # own passphrase (see README §4 -- an agent cannot do that
      # backup for him) and prefer pipe-fed signing below so no
      # plaintext seed file rests on disk
  # Preferred signing: seed encrypted at rest, decrypted only
  # into a pipe at signing time (no plaintext file, no env, no
  # argv). The pipe carries the seed.b64 base64 text:
  age -d ~/pedestrian-hotupdate-keys/seed.b64.age | \
  hotupdate.py pack --src pack/ --version <newer-than-bundled> \
      --min-shell 0.1.4 --params /tmp/hotupdate-params.json \
      --seed-stdin \
      --pubkey ~/pedestrian-hotupdate-keys/public.b64 \
      --out hotupdate-dist/packs/
  # (--seed-fd N reads the same base64 text from an inherited
  # fd instead of stdin. --key <seed.b64> 0600-in-0700 remains
  # for a plaintext file Howard chooses to keep; never CI/chat.)
  hotupdate.py pack --src pack/ --version <newer-than-bundled> \
      --min-shell 0.1.4 --params /tmp/hotupdate-params.json \
      --key ~/pedestrian-hotupdate-keys/seed.b64 \
      --pubkey ~/pedestrian-hotupdate-keys/public.b64 \
      --out hotupdate-dist/packs/
  hotupdate.py verify --manifest hotupdate-dist/packs/2026.12.20-1/manifest.json \
      --pubkey ~/pedestrian-hotupdate-keys/public.b64 \
      --files-root hotupdate-dist/packs/2026.12.20-1
  # Root hosting layout (what the client actually fetches):
  # hotupdate-dist/{manifest.json,index.html,style.css,bridge.js}
  # plus packs/<version>/ archive copy. Verify the whole layout:
  hotupdate.py verify-dist --dist hotupdate-dist/
      # pubkey defaults to the shell trust anchor in
      # ../Sources/HotUpdate.swift; --pubkey must match it.
      # Version relation: dist >= bundled marker. If a last-
      # published source exists (hotupdate/last-published.json or
      # an explicit --release-record/--git-tags-from), a release
      # candidate must be strictly greater than that published
      # version. With no source, dist == marker is allowed only
      # when the signed content hash exactly matches the bundled
      # WebUI trio. --post-publish audits the already-served dist
      # instead: dist must equal the recorded published version
      # and manifest hash when a source exists.
"""
import argparse
import base64
import datetime
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
import unicodedata
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ed25519  # noqa: E402

# Must stay in sync with HotUpdater.parameterBounds in HotUpdate.swift.
# Adding a parameter requires a new shell release (by design).
# Tightened envelope (2026-12-20, client is the strict side and
# this signer mirrors it exactly -- ci/static_checks.py reds on
# any drift): vehicle 0.45-0.70, person 0.35-0.60, danger TTC
# 1.5-2.2s, caution TTC 2.4-3.8s. Cross-parameter, on EFFECTIVE
# values (absent key = shell default): caution-danger must be
# >= MIN_TTC_GAP_SECONDS (0.8s, client
# minimumCautionDangerGapSeconds) AND caution >= danger *
# MIN_CAUTION_DANGER_RATIO (1.4, client
# minimumCautionDangerRatio), so the two warning tiers cannot
# collapse into one. If the client tightens further, mirror it
# here; never loosen here alone.
PARAMETER_BOUNDS = {
    "vehicleNightThreshold": (0.45, 0.70),
    "personThreshold": (0.35, 0.60),
    "dangerTtcSeconds": (1.5, 2.2),
    "cautionTtcSeconds": (2.4, 3.8),
    "predictMissFrames": (1, 10),
    "warningTriggerFrames": (1, 5),
    "warningCancelFrames": (1, 10),
    # Road-ahead (display-only) keys, sync HotUpdate.swift:
    # radius 24-36, enter 8-10, exit 9-11.5 with cross rule
    # exit-enter >= MIN_ROAD_EXIT_ENTER_GAP_M, hold 0-5
    # (< freshness window 6s), query interval 8-30 (>=8 anti-429).
    "roadQueryRadiusM": (24, 36),
    "roadEnterM": (8, 10),
    "roadExitM": (9, 11.5),
    "roadHoldS": (0, 5),
    "roadQueryMinIntervalS": (8, 30),
    # Depth target fps (integer), sync HotUpdate.swift.
    "depthTargetFps": (1, 20),
    "detectionTargetFps": (1, 20),
}
MIN_ROAD_EXIT_ENTER_GAP_M = 0.5
MIN_TTC_GAP_SECONDS = 0.8
MIN_CAUTION_DANGER_RATIO = 1.4
# Shell defaults for the cross-parameter check: a parameter absent
# from the pack means the shell default (full replacement), so
# danger<caution must be judged on effective values, not only when
# both are present. Sync: HotUpdater.parameterDefaults in
# HotUpdate.swift (vehicle 0.55 / person 0.45 / danger 1.8 /
# caution 3.0).
PARAMETER_DEFAULTS = {
    "vehicleNightThreshold": 0.55,
    "personThreshold": 0.45,
    "dangerTtcSeconds": 1.8,
    "cautionTtcSeconds": 3.0,
    "predictMissFrames": 5,
    "warningTriggerFrames": 3,
    "warningCancelFrames": 5,
    "roadQueryRadiusM": 30,
    "roadEnterM": 9.5,
    "roadExitM": 10.5,
    "roadHoldS": 3,
    "roadQueryMinIntervalS": 12,
    "depthTargetFps": 20,
    "detectionTargetFps": 15,
}

# Resource/data extensions (sync: HotUpdater.allowedExtensions).
# html/css/js are NOT generally allowed: only the exact WebUI trio
# at pack root (UI_RESOURCE_PATHS, sync: HotUpdater.uiResourcePaths)
# may ship, matching the client's isValidPackPath exactly -- a pack
# the tool signs but the shell refuses is a release-day trap.
ALLOWED_EXTENSIONS = {
    ".zip", ".mlmodel", ".onnx", ".bin", ".json", ".plist",
    ".txt", ".strings", ".png", ".jpg", ".jpeg", ".webp",
}
UI_RESOURCE_PATHS = {"index.html", "style.css", "bridge.js"}
MAX_UI_FILE_BYTES = 5 * 1024 * 1024    # client cap for the trio
# Model hot-update is NOT enabled this phase (client
# modelUpdateEnabled=false rejects the whole pack). The signer
# refuses model files by default; --allow-model exists only to
# exercise zip-entry validation for a future phase.
MODEL_EXTENSIONS = {"zip", "mlmodel", "onnx", "bin"}
# Inside a model .zip nothing executable may hide, WebUI files
# included: a zip is a model container, not a UI bundle.
EXECUTABLE_ZIP_EXTENSIONS = {
    "js", "mjs", "cjs", "html", "htm", "css", "svg", "wasm",
    "swift", "dylib", "so", "dll", "exe", "com", "scr", "msi",
    "bat", "cmd", "ps1", "sh", "bash", "zsh", "py", "pyc", "rb",
    "pl", "php", "jar", "class", "dex", "elf", "node", "ipa",
    "apk", "app", "framework", "bundle", "zip", "tar", "gz",
    "tgz", "7z", "rar",
}
# Written by the signer/client into the pack/slot root. Compared
# case-insensitively: on a case-insensitive filesystem (APFS
# default) "Manifest.json" IS "manifest.json" and would collide
# with / overwrite the signed manifest or slot bookkeeping.
# HONESTY NOTE: this signer-side rule is deliberately STRICTER
# than the client's (the client need not reject every case variant
# or version.json for the pack to be safe on device; the signer
# refuses to mint such packs at all). Stricter-at-signing is the
# safe direction; do not "align" by loosening here.
RESERVED_ROOT_NAMES = {
    "manifest.json", "slot-complete.json", "parameters.json",
    "version.json",   # bundled-version marker written by the shell
}
# Limits must match the client (HotUpdate.swift verify): a pack the
# tool happily signs but the client refuses is a release-day trap.
MAX_FILE_BYTES = 64 * 1024 * 1024       # single file (client cap)
MAX_TOTAL_BYTES = 128 * 1024 * 1024     # whole pack (client cap)
MAX_FILES = 64                          # client cap
MAX_MANIFEST_BYTES = 1 << 20            # client manifest download cap
MAX_PARAMS_BYTES = 64 * 1024
MAX_TEXT_PAYLOAD_BYTES = 8 * 1024 * 1024  # .json/.txt/.strings (client)
MAX_PATH_CHARS = 512
MAX_COMPONENT_CHARS = 128
# Current shell (project.yml MARKETING_VERSION). A pack whose
# min-shell exceeds this can never install on the current shell;
# pack refuses it instead of failing silently on device. Update
# this constant with every shell release; pack/verify cross-check
# it against ../project.yml so drift fails loudly.
CURRENT_SHELL_VERSION = "0.1.5"
# Tool location anchors: the shell source / project file /
# bundled marker are resolved relative to THIS script
# (../Sources/HotUpdate.swift, ../project.yml,
# ../WebUI/version.json), never the caller's cwd.
TOOL_DIR = Path(__file__).resolve().parent
REPO_DIR = TOOL_DIR.parent
SHELL_SWIFT = REPO_DIR / "Sources" / "HotUpdate.swift"
PROJECT_YML = REPO_DIR / "project.yml"
BUNDLED_WEBUI_DIR = REPO_DIR / "WebUI"
BUNDLED_VERSION_JSON = BUNDLED_WEBUI_DIR / "version.json"
# Optional release ledger for verify-dist's "last truly
# published" baseline. Absent = no source (fallback relation);
# present-but-malformed = fail closed, never silently fallback.
# Schema: {"version": "YYYY.MM.DD-<seq>",
# "manifestSha256": "<root manifest.json bytes sha256>"}.
# The manifest hash is required: post-publish audit compares
# the served manifest bytes against the recorded release, so
# same-version re-signed content cannot pass as the release.
RELEASE_RECORD_JSON = TOOL_DIR / "last-published.json"
PUBLISHED_TAG_PREFIX = "hotupdate-"
# Replay floor + bundled marker. Sync points (client):
# HotUpdater.minimumPackVersion in ../Sources/HotUpdate.swift
# (pack/verify parse it and die on drift or if unreadable) and
# the bundle version.json marker. The client refuses packs
# below MINIMUM_PACK_VERSION (belowReplayFloor) and packs
# <= the bundled version can never win over the bundle;
# signing either is a release-day trap, so pack AND verify
# hard-refuse both. verify-dist is the one exception to the
# strict marker relation: static sync keeps marker == dist,
# so it accepts dist >= marker and instead requires dist >
# the last truly published version when a release source is
# available (equal-to-marker additionally needs an exact
# bundled-content hash match; see cmd_verify_dist). The
# bundled version is READ from ../WebUI/version.json at every
# check (bundled_pack_version) -- never hardcode it here: a
# stale copy silently lets the signer mint packs the current
# bundle already beats.
MINIMUM_PACK_VERSION = "2026.12.20-1"
# Known test keys (test_hotupdate.py / RFC 8032). The client trust
# anchor rejects these outright; the tool only warns, because the
# self-test signs with the test key. Never ship a shell whose
# publicKeyBase64 is one of these, and never sign a real pack
# with the test seed.
TEST_PUBLIC_KEYS = {
    bytes.fromhex("dd7ef0e6360bcd0e0b666ebf944a990ef3e08f11b20705be"
                  "010f6ea2841d2a82"),
    bytes.fromhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325"
                  "af021a68f707511a"),
}
TEST_SEED = bytes.fromhex(
    "2382556b501838c68b2f8fda0630be61f2fe1bc67e6e7f159b9bd4d8d15d5679")
# seq: no leading zeros ("-01" and "-1" must not be two spellings
# of one version; failedVersion bookkeeping compares numerically
# but markers compare strings).
VERSION_RE = re.compile(r"^(\d{4})\.(\d{2})\.(\d{2})-([1-9]\d{0,5})$")
SHELL_RE = re.compile(r"^(0|[1-9]\d{0,4})(\.(0|[1-9]\d{0,4})){0,3}$")
PATH_CHARS_RE = re.compile(r"^[A-Za-z0-9._/-]+$")


def valid_version(v) -> bool:
    """Same rules as client packVersionKey: real month/day, seq >= 1."""
    if not isinstance(v, str):
        return False
    m = VERSION_RE.match(v)
    if not m:
        return False
    year, month, day, seq = (int(x) for x in m.groups())
    if not (1970 <= year <= 9999 and 1 <= month <= 12 and seq >= 1):
        return False
    # Real calendar day incl. leap years (same as client
    # packVersionKey): 2026.02.31 must not sign.
    leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)
    days = [31, 29 if leap else 28, 31, 30, 31, 30,
            31, 31, 30, 31, 30, 31][month - 1]
    return 1 <= day <= days


def valid_shell(v) -> bool:
    return isinstance(v, str) and bool(SHELL_RE.match(v))


def version_key(v):
    m = VERSION_RE.match(v) if isinstance(v, str) else None
    return tuple(int(x) for x in m.groups()) if m else None


def sane_version(v) -> bool:
    """Anti-lockout sanity cap (pack/verify CLI, not valid_version):
    a signed pack dated 9999.12.31-999999 would block every future
    update under the no-downgrade rule. Reject pack dates more
    than 31 days in the future (UTC, same window as the client)
    or before 2020. valid_version stays a pure format/calendar
    check so historical/test vectors keep parsing."""
    if not valid_version(v):
        return False
    year, month, day, _seq = version_key(v)
    d = datetime.date(year, month, day)
    today = datetime.datetime.now(datetime.timezone.utc).date()
    return datetime.date(2020, 1, 1) <= d <= today + datetime.timedelta(days=31)


def shell_key(v):
    return tuple(int(x) for x in v.split(".")) if valid_shell(v) else None


def shell_at_least(a, b) -> bool:
    ka, kb = shell_key(a), shell_key(b)
    if ka is None or kb is None:
        return False
    n = max(len(ka), len(kb))
    return ka + (0,) * (n - len(ka)) >= kb + (0,) * (n - len(kb))


def bundled_pack_version() -> str:
    """Bundled pack version from ../WebUI/version.json
    (relative to TOOL_DIR, never cwd). Fail-closed: unreadable,
    unparseable, wrong shape, or invalid version all die --
    without the real bundled marker the signer cannot know
    whether a pack can ever beat the bundle, and guessing a
    stale hardcoded value is exactly the trap this replaces."""
    try:
        with open(BUNDLED_VERSION_JSON, "rb") as f:
            raw = f.read(64 * 1024 + 1)
    except OSError as e:
        die(f"cannot read bundled version marker "
            f"{BUNDLED_VERSION_JSON}: {e}; refusing to sign/accept "
            "without knowing the bundled version")
    if len(raw) > 64 * 1024:
        die(f"bundled version marker too large: "
            f"{BUNDLED_VERSION_JSON}")
    if b"\\" in raw:
        # The marker is plain ASCII JSON; an escape only serves
        # parser-differential tricks (same rule as manifests).
        die(f"bundled version marker contains backslash escapes; "
            f"refusing: {BUNDLED_VERSION_JSON}")
    try:
        marker = json.loads(raw.decode("utf-8"),
                            object_pairs_hook=_reject_duplicate_keys)
    except SystemExit:
        raise
    except Exception as e:
        die(f"bundled version marker is not valid JSON "
            f"({BUNDLED_VERSION_JSON}): {e}; refusing to "
            "sign/accept")
    if not isinstance(marker, dict) \
            or set(marker) != {"version"} \
            or not valid_version(marker.get("version")):
        die(f"bundled version marker must be exactly "
            f'{{"version": "YYYY.MM.DD-<seq>"}} with a valid '
            f"version: {BUNDLED_VERSION_JSON}; refusing to "
            "sign/accept")
    return marker["version"]


def check_version_floor(version: str, ui_pack: bool = True,
                        allow_bundled_equal: bool = False) -> None:
    """Hard replay-floor gate for pack/verify (client:
    belowReplayFloor + bundled-version comparison). Model packs
    have their own version line: only the replay floor applies,
    not the bundled UI marker.

    allow_bundled_equal is verify-dist only: marker == dist is
    the static-sync steady state, so equality is not by itself
    stale there. cmd_verify_dist still rejects dist < marker,
    requires dist > last-published when a source exists, and
    hash-checks equality against the bundled trio. pack/verify
    never pass it -- a newly signed pack must beat the bundle."""
    key = version_key(version)
    if key is None:
        die(f"invalid version: {version!r}")
    if key < version_key(MINIMUM_PACK_VERSION):
        die(f"version {version} is below the replay floor "
            f"{MINIMUM_PACK_VERSION} (client minimumPackVersion); "
            "every shell would refuse it -- refusing to sign/accept")
    if not ui_pack:
        return
    bundled = bundled_pack_version()
    bundled_key = version_key(bundled)
    if key < bundled_key or (key == bundled_key
                             and not allow_bundled_equal):
        relation = "<" if allow_bundled_equal else "<="
        die(f"version {version} is {relation} the bundled version "
            f"{bundled} (WebUI/version.json); it can never "
            "replace the bundle -- refusing to sign/accept")


def _validate_published_version(version, source: str) -> str:
    """A last-published baseline must itself be a plausible,
    non-replay pack version. A bogus/ancient baseline would
    silently weaken verify-dist to the fallback relation."""
    if not valid_version(version) or not sane_version(version):
        die(f"last-published version from {source} is invalid or "
            f"implausible: {version!r}; refusing to verify-dist "
            "against an untrusted baseline")
    if version_key(version) < version_key(MINIMUM_PACK_VERSION):
        die(f"last-published version {version} from {source} is "
            f"below the replay floor {MINIMUM_PACK_VERSION}; "
            "refusing to verify-dist against an untrusted baseline")
    return version


def _published_from_release_record(path, explicit: bool):
    """(version, source, manifest_sha256) from a release-record
    JSON file, or (None, None, None) only when the default
    record is absent.
    An explicitly named record that is missing/malformed dies:
    asking for a source and silently falling back would turn a
    typo into a weaker check."""
    path = Path(path)
    if path.is_symlink():
        die(f"release record is a symlink; refusing: {path}")
    if not path.is_file():
        if explicit:
            die(f"release record missing: {path}; refusing to "
                "fall back silently from an explicit source")
        return None, None, None
    try:
        raw = _read_bounded(path, 64 * 1024, "release record")
    except OSError as e:
        die(f"cannot read release record {path}: {e}")
    if b"\\" in raw:
        die(f"release record contains backslash escapes; "
            f"refusing: {path}")
    try:
        record = json.loads(
            raw.decode("utf-8"),
            object_pairs_hook=_reject_duplicate_keys)
    except SystemExit:
        raise
    except Exception as e:
        die(f"release record is not valid JSON ({path}): {e}")
    if not isinstance(record, dict) \
            or set(record) != {"version", "manifestSha256"}:
        die(f'release record must be exactly {{"version": '
            f'"YYYY.MM.DD-<seq>", "manifestSha256": '
            f'"<64 lowercase hex>"}}: {path}')
    digest = record.get("manifestSha256")
    if not isinstance(digest, str) \
            or not re.fullmatch(r"[0-9a-f]{64}", digest):
        die(f"release record manifestSha256 must be 64 lowercase "
            f"hex chars: {path}")
    return (_validate_published_version(
                record.get("version"), f"release record {path}"),
            f"release record {path}", digest)


def _git(repo, *argv):
    """git subprocess with environment injection scrubbed:
    GIT_DIR/GIT_WORK_TREE/GIT_CONFIG_* from the caller must not
    redirect tag discovery to a fake repo, and repo config
    must not execute helpers (fsmonitor/hooks) during a check."""
    env = {k: v for k, v in os.environ.items()
           if not k.startswith("GIT_")}
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_TERMINAL_PROMPT"] = "0"
    try:
        return subprocess.run(
            ["git", "--no-pager",
             "-c", "core.fsmonitor=false",
             "-c", "core.hooksPath=/dev/null",
             "-C", str(repo), *argv],
            capture_output=True, text=True, timeout=30, env=env)
    except (OSError, subprocess.TimeoutExpired) as e:
        die(f"cannot run git in {repo}: {e}")


def _published_from_git_tags(repo):
    """(version, source, None) from hotupdate-<version> git
    tags in an explicitly named repo. No such tag dies (no
    silent fallback: a shallow checkout without fetched tags
    must not masquerade as "no source"). A prefix-matching but
    malformed tag also dies -- silently skipping it would
    lower the baseline. The highest tag must peel to a commit
    (a tag pointing at a blob/tree is not a release record).
    Tags carry no manifest hash, so post-publish audit against
    tags checks version equality only; the release record is
    the stronger source."""
    repo = Path(repo)
    if repo.is_symlink() or not repo.is_dir():
        die(f"--git-tags-from is not a directory (or is a "
            f"symlink): {repo}")
    proc = _git(repo, "tag", "--list", PUBLISHED_TAG_PREFIX + "*")
    if proc.returncode != 0:
        die(f"cannot list git tags in {repo}: "
            f"{proc.stderr.strip() or proc.returncode}")
    versions = []
    for tag in proc.stdout.splitlines():
        tag = tag.strip()
        if not tag.startswith(PUBLISHED_TAG_PREFIX):
            continue
        version = tag[len(PUBLISHED_TAG_PREFIX):]
        if not valid_version(version):
            die(f"malformed published tag {tag!r} in {repo}; "
                "refusing to silently lower the baseline by "
                "ignoring it")
        versions.append(version)
    if not versions:
        die(f"no {PUBLISHED_TAG_PREFIX}<version> git tags in "
            f"{repo}; refusing to fall back silently from "
            "an explicit source")
    version = max(versions, key=version_key)
    peel = _git(repo, "rev-parse", "--verify", "--quiet",
                f"refs/tags/{PUBLISHED_TAG_PREFIX}{version}"
                "^{commit}")
    if peel.returncode != 0 or not peel.stdout.strip():
        die(f"published tag {PUBLISHED_TAG_PREFIX}{version} in "
            f"{repo} does not peel to a commit; refusing it as "
            "a release record")
    return (_validate_published_version(
                version, f"git tags in {repo}"),
            f"git tag {PUBLISHED_TAG_PREFIX}{version} in {repo}",
            None)


def resolve_last_published(args):
    """Last truly published version for verify-dist: the MAX
    of every available source, so an explicit weaker source
    can only raise the floor, never bypass the default record.

    Sources: explicit --release-record / --git-tags-from
    (argparse enforces at most one) and the default release
    ledger hotupdate/last-published.json. There is deliberately
    no --last-published-version flag (a typed-in lower version
    would be a fake-pass entry) and no auto git-tag discovery
    (a shallow checkout without fetched tags is indistinguishable
    from "no tags" and would silently fall back). Equal-version
    records with different manifest hashes die (conflicting
    release identity).
    Returns (version|None, source, manifest_sha256|None)."""
    candidates = []
    record = getattr(args, "release_record", None)
    tags_from = getattr(args, "git_tags_from", None)
    if record:
        candidates.append(_published_from_release_record(
            record, explicit=True))
    elif tags_from:
        candidates.append(_published_from_git_tags(tags_from))
    default = _published_from_release_record(
        RELEASE_RECORD_JSON, explicit=False)
    if default[0] is not None:
        # Default record wins ties (its manifest hash is the
        # stronger identity); append last for max() stability
        # only after the conflict check below.
        for version, source, digest in candidates:
            if version == default[0] and digest is not None \
                    and default[2] is not None \
                    and digest != default[2]:
                die(f"conflicting release records for "
                    f"{version}: {source} manifestSha256 "
                    f"{digest} != {default[1]} {default[2]}")
        candidates.append(default)
    if not candidates:
        return None, "no release record source", None
    return max(candidates, key=lambda c: version_key(c[0]))


def _content_digest(entries) -> str:
    """Aggregate content hash over (path, sha256, size) entries.
    Domain-separated and order-independent; this is the hash
    compared when dist version == bundled marker."""
    h = hashlib.sha256()
    h.update(b"pedestrian-hotupdate-content-v1\0")
    for path, digest, size in sorted(entries):
        h.update(path.encode("utf-8") + b"\0"
                 + digest.encode("ascii") + b"\0"
                 + str(size).encode("ascii") + b"\n")
    return h.hexdigest()


def check_bundled_equal_content(manifest, bundled: str) -> None:
    """dist == bundled marker only passes with identical content.

    The bundle carries exactly the WebUI trio and no parameters,
    so an equal-version dist must sign exactly that trio with
    parameters {}, minShell pinned to the current shell, and
    per-file hashes equal to ../WebUI. Any
    extra file or parameter is content the bundle does not have
    at the same version -- same version, different content is
    precisely the drift this check exists to red on. Actual
    dist bytes were already hash-verified against the manifest
    by _verify_files_tree before this runs."""
    if manifest["version"] != bundled:
        return
    if manifest["minShellVersion"] != CURRENT_SHELL_VERSION:
        die(f"dist version {manifest['version']} equals the "
            f"bundled marker {bundled} but minShellVersion "
            f"{manifest['minShellVersion']} != current shell "
            f"{CURRENT_SHELL_VERSION}; an equal-version pack "
            "with a different shell floor splits the fleet "
            "(old shells install it, new shells ignore it) -- "
            "bump the pack version")
    if manifest["parameters"]:
        die(f"dist version {manifest['version']} equals the "
            f"bundled marker {bundled} but carries parameters "
            f"{sorted(manifest['parameters'])}; the bundle has "
            "no parameters at that version (same version, "
            "different content) -- bump the pack version")
    manifest_entries = [(f["path"], f["sha256"], f["size"])
                        for f in manifest["files"]]
    if {p for p, _d, _s in manifest_entries} != UI_RESOURCE_PATHS:
        die(f"dist version {manifest['version']} equals the "
            f"bundled marker {bundled} but its files "
            f"{sorted(p for p, _d, _s in manifest_entries)} are "
            f"not exactly the bundled WebUI trio "
            f"{sorted(UI_RESOURCE_PATHS)} (same version, "
            "different content) -- bump the pack version")
    bundled_entries = []
    for name in sorted(UI_RESOURCE_PATHS):
        path = BUNDLED_WEBUI_DIR / name
        if path.is_symlink() or not path.is_file():
            die(f"bundled WebUI file missing/symlink: {path}; "
                "cannot hash-check dist == bundled marker")
        digest, size = _hash_file(path)
        bundled_entries.append((name, digest, size))
    dist_digest = _content_digest(manifest_entries)
    bundled_digest = _content_digest(bundled_entries)
    if dist_digest != bundled_digest:
        by_path = {p: (d, s) for p, d, s in manifest_entries}
        drift = [name for name, digest, size in bundled_entries
                 if by_path.get(name) != (digest, size)]
        die(f"dist version {manifest['version']} equals the "
            f"bundled marker {bundled} but content hash differs "
            f"(dist {dist_digest} != bundled {bundled_digest}; "
            f"drifted: {', '.join(drift)}); same version must "
            "mean same content -- bump the pack version or sync "
            "the bundled trio")
    print(f"bundled-equal content hash ok: {dist_digest}")


def check_ui_trio(paths, where: str) -> None:
    """UI trio is all-or-none (client contract): a partial trio is
    refused as a whole pack on device, so never sign/accept one.
    Zero UI files (params/resource-only pack) is allowed."""
    present = UI_RESOURCE_PATHS & set(paths)
    if present and present != UI_RESOURCE_PATHS:
        die(f"UI trio incomplete in {where}: present "
            f"{sorted(present)}, missing "
            f"{sorted(UI_RESOURCE_PATHS - present)}; the client "
            "requires index.html/style.css/bridge.js all-or-none "
            "and refuses the whole pack otherwise")


def _parse_swift_constant(name: str):
    """Read a `static let <name> = "..."` string constant from the
    shell source. Returns None if the file/constant is absent."""
    try:
        text = SHELL_SWIFT.read_text(encoding="utf-8")
    except OSError:
        return None
    m = re.search(r'static\s+let\s+' + re.escape(name)
                  + r'\s*=\s*"([^"]*)"', text)
    return m.group(1) if m else None


def shell_anchor_pubkey() -> bytes:
    """The trust anchor compiled into the shell. Dies if it cannot
    be read: without it, pubkey binding is guesswork."""
    anchor = _parse_swift_constant("publicKeyBase64")
    if not anchor:
        die(f"cannot read publicKeyBase64 from {SHELL_SWIFT}; "
            "refusing to proceed without the shell trust anchor "
            "(pass --skip-shell-anchor-check only for offline "
            "test-key work, never for a real release)")
    return _b64decode_strict(anchor, "shell publicKeyBase64")


def check_client_sync(skip_anchor: bool, expected_pub=None) -> None:
    """Cross-check tool constants against the shell sources so
    signer/client drift fails at pack/verify time, not on device:
    publicKeyBase64 (trust anchor), minimumPackVersion (replay
    floor), project.yml MARKETING_VERSION (current shell).
    --skip-shell-anchor-check skips ONLY the anchor comparison
    (test-key/offline work) and prints a loud warning. Floor,
    shell-version and bundled-marker checks are fail-closed:
    unreadable/unparseable sources die, never silently skip --
    a signer that cannot see the shell it signs for must not
    mint packs on assumptions."""
    floor = _parse_swift_constant("minimumPackVersion")
    if floor is None:
        die(f"cannot read minimumPackVersion from {SHELL_SWIFT}; "
            "refusing to proceed without the client replay floor "
            "(--skip-shell-anchor-check does not skip this)")
    if floor != MINIMUM_PACK_VERSION:
        die(f"replay-floor drift: HotUpdate.swift "
            f"minimumPackVersion={floor} but tool "
            f"MINIMUM_PACK_VERSION={MINIMUM_PACK_VERSION}; "
            "update both together")
    try:
        yml = PROJECT_YML.read_text(encoding="utf-8")
    except OSError as e:
        die(f"cannot read {PROJECT_YML}: {e}; refusing to "
            "proceed without the current shell version "
            "(--skip-shell-anchor-check does not skip this)")
    versions = re.findall(
        r'^\s*MARKETING_VERSION:\s*"?([^"\s#]+)"?', yml, re.M)
    if len(versions) != 1:
        die(f"project.yml must define MARKETING_VERSION "
            f"exactly once, found {len(versions)}")
    if versions[0] != CURRENT_SHELL_VERSION:
        die(f"shell-version drift: project.yml "
            f"MARKETING_VERSION={versions[0]} but tool "
            f"CURRENT_SHELL_VERSION={CURRENT_SHELL_VERSION}; "
            "update both together")
    bundled_pack_version()   # marker must exist and parse
    if skip_anchor:
        print("WARNING: --skip-shell-anchor-check: NOT comparing "
              "against the shell trust anchor in "
              "Sources/HotUpdate.swift. A pack signed/verified "
              "this way may be refused by every real shell. "
              "Never use for a real release.", file=sys.stderr)
        return
    if expected_pub is not None and expected_pub != shell_anchor_pubkey():
        die("public key does not match the shell trust anchor "
            "(publicKeyBase64 in Sources/HotUpdate.swift); "
            "signing/verifying against any other key gives false "
            "assurance -- every shell would refuse this pack. "
            "Pass --skip-shell-anchor-check only for offline "
            "test-key work.")


def valid_pack_path(rel: str) -> bool:
    """Same rules as client isValidPackPath."""
    if rel in UI_RESOURCE_PATHS:
        return True
    parts = rel.split("/")
    # The trio names anywhere else (case variant, subdirectory)
    # are refused, exactly as the client does.
    if parts and unicodedata.normalize("NFC", parts[-1]).casefold() \
            in UI_RESOURCE_PATHS:
        return False
    # Reserved root names (case-insensitive, root component only --
    # ui/manifest.json is a legitimate nested file): manifest.json
    # would be overwritten by the signed manifest in the output
    # dir; slot-complete.json / parameters.json are written by the
    # client into the slot. "Manifest.JSON" collides with all of
    # these on a case-insensitive filesystem, and a directory named
    # e.g. "Manifest.json/" collides just as hard.
    if not parts or len(parts) > 8:
        return False
    if unicodedata.normalize("NFC", parts[0]).casefold() \
            in RESERVED_ROOT_NAMES:
        return False
    # ASCII-only path charset (same as client): no %, #, ?, :,
    # backslash, control/DEL or non-ASCII, so URL construction,
    # canonical bytes and case-folding cannot diverge between
    # signer, client and filesystem.
    if len(rel) > MAX_PATH_CHARS or not PATH_CHARS_RE.match(rel):
        return False
    for c in parts:
        if not c or c in (".", "..") or c.startswith("."):
            return False
        if len(c) > MAX_COMPONENT_CHARS:
            return False
    name = parts[-1]
    if "." not in name:
        return False
    return name.rsplit(".", 1)[1].lower() in {
        e.lstrip(".") for e in ALLOWED_EXTENSIONS}


def is_model_path(rel: str) -> bool:
    """Sync: HotUpdater.isModelFilePath."""
    parts = rel.split("/")
    if any(p.casefold() in ("model", "models") for p in parts):
        return True
    return "." in parts[-1] and \
        parts[-1].rsplit(".", 1)[1].lower() in MODEL_EXTENSIONS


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
        if 0xD800 <= o <= 0xDFFF:
            # Lone surrogate (from a "\ud800" JSON escape): not
            # encodable as UTF-8, canonical bytes would crash or
            # diverge from the client. Refuse, never sign it.
            die("string contains lone surrogate; refusing to sign")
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


def canonical_test_vectors():
    """Pinned canonical-byte vectors; HotUpdate.swift canonicalData
    must produce exactly these bytes (verify in Xcode/CI before
    activation). Checked on every pack/verify so a tool edit that
    breaks the spec fails loudly instead of signing unverifiable
    packs. Covers: '/' unescaped, sorted parameters, integer
    parameter without decimal point, 4-decimal parameter."""
    cases = [
        ({"version": "2026.12.20-1", "minShellVersion": "0.1.0",
          "files": [{"path": "model/detector.zip",
                     "sha256": "ab" * 32, "size": 123}],
          "parameters": {"vehicleNightThreshold": 0.6,
                         "dangerTtcSeconds": 1.8},
          "signature": "ignored"},
         b'{"files":[{"path":"model/detector.zip","sha256":"'
         + b"ab" * 32
         + b'","size":123}],"minShellVersion":"0.1.0",'
           b'"parameters":{"dangerTtcSeconds":1.8,'
           b'"vehicleNightThreshold":0.6},"signature":"",'
           b'"version":"2026.12.20-1"}'),
        ({"version": "2026.12.20-2", "minShellVersion": "0.1.0",
          "files": [{"path": "ui/strings.json",
                     "sha256": "00" * 32, "size": 2}],
          "parameters": {"dangerTtcSeconds": 2,
                         "personThreshold": 0.1234},
          "signature": ""},
         b'{"files":[{"path":"ui/strings.json","sha256":"'
         + b"00" * 32
         + b'","size":2}],"minShellVersion":"0.1.0",'
           b'"parameters":{"dangerTtcSeconds":2,'
           b'"personThreshold":0.1234},"signature":"",'
           b'"version":"2026.12.20-2"}'),
    ]
    for manifest, expected in cases:
        if canonical_bytes(manifest) != expected:
            die("canonical bytes self-test failed; tool/spec drift")
    return cases


# ---------------------------------------------------------------- validation
def validate_parameters(params: dict) -> None:
    # Merge semantics are defined client-side as FULL REPLACEMENT:
    # a parameter absent from the pack means the shell default,
    # never "keep the previous pack's value". Sign packs with the
    # complete intended parameter set.
    if len(params) > len(PARAMETER_BOUNDS):
        die("too many parameters")
    for key, value in params.items():
        if key not in PARAMETER_BOUNDS:
            die(f"parameter not in shell whitelist: {key} "
                "(adding one requires a new shell release)")
        if not isinstance(value, (int, float)) or isinstance(value, bool):
            die(f"parameter {key} must be a number")
        lo, hi = PARAMETER_BOUNDS[key]
        if not (lo <= float(value) <= hi):
            die(f"parameter {key}={value} outside [{lo}, {hi}]")
        if (key.endswith("Frames") or key in ("depthTargetFps", "detectionTargetFps")) and float(value) != int(float(value)):
            die(f"parameter {key}={value}: frame counts must be integers")
        if round(float(value), 4) != float(value):
            die(f"parameter {key}={value}: max 4 decimal places "
                "(canonical formatting limit)")
    # Cross-parameter consistency on EFFECTIVE values: an absent
    # parameter means the shell default (full replacement), so
    # e.g. cautionTtcSeconds alone is judged against the default
    # danger value, not skipped. Bounds overlap, so individually
    # valid values can still invert the semantics.
    danger = float(params.get("dangerTtcSeconds",
                              PARAMETER_DEFAULTS["dangerTtcSeconds"]))
    caution = float(params.get("cautionTtcSeconds",
                               PARAMETER_DEFAULTS["cautionTtcSeconds"]))
    if caution - danger < MIN_TTC_GAP_SECONDS - 1e-9:
        die(f"effective cautionTtcSeconds ({caution}) must exceed "
            f"effective dangerTtcSeconds ({danger}) by at least "
            f"{MIN_TTC_GAP_SECONDS}s (warning tiers must not "
            "collapse); absent parameters take shell defaults "
            f"(danger {PARAMETER_DEFAULTS['dangerTtcSeconds']}, "
            f"caution {PARAMETER_DEFAULTS['cautionTtcSeconds']})")
    # Ratio rule (client minimumCautionDangerRatio): the gap
    # alone lets danger=2.2/caution=3.0 through (gap 0.8), but
    # the tiers are then only 1.36x apart -- too close at the
    # high-danger end. Same effective values, same 1e-9 float
    # tolerance as the gap check (2.1*1.4 == 2.94 must pass).
    if caution < danger * MIN_CAUTION_DANGER_RATIO - 1e-9:
        die(f"effective cautionTtcSeconds ({caution}) must be at "
            f"least {MIN_CAUTION_DANGER_RATIO}x effective "
            f"dangerTtcSeconds ({danger}) (caution/danger ratio "
            "rule; warning tiers must not collapse); absent "
            "parameters take shell defaults "
            f"(danger {PARAMETER_DEFAULTS['dangerTtcSeconds']}, "
            f"caution {PARAMETER_DEFAULTS['cautionTtcSeconds']})")
    # Road hysteresis band on EFFECTIVE values (absent =
    # shell default): exit must exceed enter by >=0.5m or
    # the 10m display latch flaps at the boundary.
    road_enter = float(params.get(
        "roadEnterM", PARAMETER_DEFAULTS["roadEnterM"]))
    road_exit = float(params.get(
        "roadExitM", PARAMETER_DEFAULTS["roadExitM"]))
    if road_exit - road_enter < MIN_ROAD_EXIT_ENTER_GAP_M - 1e-9:
        die(f"effective roadExitM ({road_exit}) must exceed "
            f"effective roadEnterM ({road_enter}) by at least "
            f"{MIN_ROAD_EXIT_ENTER_GAP_M}m (road hysteresis "
            "band must not collapse); absent parameters take "
            "shell defaults (enter "
            f"{PARAMETER_DEFAULTS['roadEnterM']}, exit "
            f"{PARAMETER_DEFAULTS['roadExitM']})")


def _reject_duplicate_keys(pairs):
    obj = {}
    for k, v in pairs:
        if k in obj:
            die(f"duplicate JSON key: {k!r}")
        obj[k] = v
    return obj


def _read_bounded(path, cap: int, what: str) -> bytes:
    """Bounded read: never slurp an unbounded manifest/params/key
    file into memory. Symlinks are followed here (CI secret mounts
    are symlinks); callers that must not follow check beforehand."""
    with open(path, "rb") as f:
        data = f.read(cap + 1)
    if len(data) > cap:
        die(f"{what} too large (> {cap} bytes): {path}")
    return data


def _load_json_bounded(path, cap: int, what: str):
    raw = _read_bounded(path, cap, what)
    if b"\\" in raw and what == "manifest":
        # The signer never emits escapes (ASCII paths/versions,
        # base64 signature). An escape in a manifest only serves
        # parser-differential tricks (e.g. "\u0076ersion" as a
        # second version key); the client rejects it too.
        die("manifest contains backslash escapes; refusing")
    try:
        return json.loads(raw.decode("utf-8"),
                          object_pairs_hook=_reject_duplicate_keys)
    except SystemExit:
        raise
    except Exception as e:
        die(f"{what} is not valid JSON: {e}")


def _check_payload(path: Path, rel: str, size: int,
                   allow_placeholder_zip: bool = False) -> None:
    """Payload sanitisation beyond extension (same rules as the
    client): JSON payloads must parse, text must be UTF-8 with no
    NUL bytes (the client refuses NUL in UI/text payloads), images
    must carry their magic bytes, and a real (PK) zip's entries
    must not traverse/symlink/bomb. A non-PK .zip hard-fails:
    placeholder bytes must never be signed as a model; tests that
    need them pass --allow-placeholder-zip explicitly."""
    ext = rel.rsplit(".", 1)[1].lower()
    if rel in UI_RESOURCE_PATHS and size > MAX_UI_FILE_BYTES:
        die(f"WebUI file too large (client cap 5MB): {rel}")
    if ext in ("json", "txt", "strings", "html", "css", "js"):
        if size > MAX_TEXT_PAYLOAD_BYTES:
            die(f"text payload too large (client cap): {rel}")
        raw = _read_bounded(path, MAX_TEXT_PAYLOAD_BYTES, rel)
        if b"\x00" in raw:
            die(f"text/UI payload contains NUL byte (client "
                f"refuses it): {rel}")
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            die(f"payload is not UTF-8: {rel}")
        if ext == "json":
            try:
                json.loads(text,
                           object_pairs_hook=_reject_duplicate_keys)
            except SystemExit:
                raise
            except Exception as e:
                die(f"JSON payload does not parse: {rel}: {e}")
    elif ext in ("png", "jpg", "jpeg", "webp"):
        with open(path, "rb") as f:
            head = f.read(16)
        magic_ok = (
            (ext == "png" and head.startswith(b"\x89PNG\r\n\x1a\n"))
            or (ext in ("jpg", "jpeg") and head.startswith(b"\xff\xd8\xff"))
            or (ext == "webp" and head[:4] == b"RIFF"
                and head[8:12] == b"WEBP"))
        if not magic_ok:
            die(f"image payload magic mismatch: {rel}")
    elif ext == "zip":
        with open(path, "rb") as f:
            head = f.read(4)
        if head[:2] != b"PK":
            if not allow_placeholder_zip:
                die(f"{rel} is not a real zip (no PK header); "
                    "placeholder bytes must not be signed as a "
                    "model (pass --allow-placeholder-zip only for "
                    "offline tests)")
            print(f"WARNING: {rel} is not a real zip (no PK "
                  "header); placeholder bytes allowed only by "
                  "--allow-placeholder-zip, never ship this",
                  file=sys.stderr)
            return
        try:
            with zipfile.ZipFile(path) as zf:
                infos = zf.infolist()
                if len(infos) > 512:
                    die(f"zip has too many entries: {rel}")
                total_uncompressed = 0
                seen_names = set()
                seen_folded = set()
                for info in infos:
                    name = info.filename
                    parts = name.split("/")
                    if (name.startswith("/") or "\\" in name
                            or any(ord(c) < 0x20 or ord(c) == 0x7f
                                   for c in name)
                            or any(part in ("", ".", "..")
                                   for part in parts if part)
                            or any(part.startswith(".")
                                   for part in parts if part)
                            or (len(name) > 1 and name[1] == ":")):
                        die(f"unsafe zip entry {name!r} in {rel}")
                    # Duplicate entries (exact or case-insensitive)
                    # make extraction order decide which bytes win
                    # -- a classic smuggling shape. A directory
                    # entry "a/" and a file "a" also collide.
                    norm = name.rstrip("/")
                    folded = unicodedata.normalize(
                        "NFC", norm).casefold()
                    if norm in seen_names or folded in seen_folded:
                        die(f"duplicate zip entry {name!r} in {rel}")
                    seen_names.add(norm)
                    seen_folded.add(folded)
                    is_dir = name.endswith("/")
                    if is_dir and info.file_size != 0:
                        die(f"zip directory entry with data "
                            f"{name!r} in {rel}")
                    if not is_dir:
                        base = parts[-1]
                        ext = (base.rsplit(".", 1)[1].lower()
                               if "." in base else "")
                        bundle = any(
                            part.rsplit(".", 1)[-1].lower()
                            in ("framework", "app", "bundle")
                            and "." in part
                            for part in parts if part)
                        if ext in EXECUTABLE_ZIP_EXTENSIONS or bundle:
                            die(f"executable zip entry {name!r} "
                                f"in {rel}")
                    mode = info.external_attr >> 16
                    if stat.S_ISLNK(mode):
                        die(f"symlink zip entry {name!r} in {rel}")
                    if not is_dir and mode & 0o111:
                        die(f"executable-bit zip entry {name!r} "
                            f"in {rel}")
                    if info.flag_bits & 0x1:
                        die(f"encrypted zip entry {name!r} in {rel}")
                    total_uncompressed += info.file_size
                    if total_uncompressed > 256 * 1024 * 1024:
                        die(f"zip uncompressed size too large: {rel}")
                    if (info.compress_size > 0 and info.file_size
                            > 100 * info.compress_size
                            and info.file_size > 1024 * 1024):
                        die(f"zip entry compression ratio too high: "
                            f"{name!r} in {rel}")
        except zipfile.BadZipFile:
            die(f"corrupt zip payload: {rel}")


def _hash_file(path: Path):
    h = hashlib.sha256()
    size = 0
    # O_NOFOLLOW: a path swapped for a symlink after the walk
    # check must not redirect the hash (or block on a FIFO).
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
                 | getattr(os, "O_NONBLOCK", 0))
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            die(f"not a regular file: {path}")
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
            size += len(chunk)
            if size > MAX_FILE_BYTES:
                die(f"file too large: {path}")
    return h.hexdigest(), size


def _scan_for_seed(path: Path, rel: str, seed: bytes) -> None:
    """Refuse to sign the seed itself into a pack under any name.
    Compares IN MEMORY ONLY against the actual seed value in its
    plausible encodings (canonical/urlsafe base64 -- the 44-char
    seed.b64 shape -- hex, and raw bytes); the seed value is
    never printed. A random 44-char base64 string that is not the
    seed passes; the seed under a renamed .txt does not."""
    needles = {
        base64.b64encode(seed),
        base64.urlsafe_b64encode(seed),
        seed.hex().encode(),
        seed.hex().upper().encode(),
        seed,
    }
    overlap = max(len(n) for n in needles)
    tail = b""
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    with os.fdopen(fd, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            window = tail + chunk
            if any(n in window for n in needles):
                die(f"pack file {rel} contains the signing seed "
                    "(value withheld); refusing to sign the seed "
                    "into a pack under any name")
            tail = window[-overlap:]


def collect_files(src: Path, allow_model: bool = False,
                  seed: bytes = None,
                  allow_placeholder_zip: bool = False):
    entries = []
    total = 0
    seen_lower = set()
    for root, dirs, names in os.walk(src):
        # Hidden / symlinked directories must not be silently skipped
        # or descended into: refuse the pack so the operator notices.
        for d in list(dirs):
            dpath = Path(root) / d
            rel_d = dpath.relative_to(src).as_posix()
            if d.startswith("."):
                die(f"hidden directory not allowed in pack: {rel_d}")
            if dpath.is_symlink():
                die(f"symlink directory not allowed in pack: {rel_d}")
        dirs.sort()
        if root != str(src) and not dirs and not names:
            # Empty dirs are not represented in the manifest;
            # silently dropping one hides operator mistakes.
            die(f"empty directory in pack: {Path(root).relative_to(src)}")
        for name in sorted(names):
            path = Path(root) / name
            rel = path.relative_to(src).as_posix()
            if path.is_symlink():
                die(f"symlink not allowed in pack: {rel}")
            if not stat.S_ISREG(os.lstat(path).st_mode):
                die(f"not a regular file in pack: {rel}")
            if not valid_pack_path(rel):
                die(f"path/extension not allowed (resources only): {rel}")
            if is_model_path(rel) and not allow_model:
                die(f"model file in pack: {rel} (model hot-update "
                    "not enabled this phase; client rejects the "
                    "whole pack)")
            if unicodedata.normalize("NFC", rel).casefold() in seen_lower:
                die(f"case-insensitive duplicate path in pack: {rel}")
            seen_lower.add(unicodedata.normalize("NFC", rel).casefold())
            digest, size = _hash_file(path)
            if size == 0:
                die(f"empty file: {rel}")
            if seed is not None:
                _scan_for_seed(path, rel, seed)
            _check_payload(path, rel, size,
                           allow_placeholder_zip=allow_placeholder_zip)
            total += size
            entries.append({
                "path": rel,
                "sha256": digest,
                "size": size,
                "_src": path,
            })
    if not entries:
        die("pack directory is empty")
    if len(entries) > MAX_FILES:
        die(f"too many files: {len(entries)} > {MAX_FILES} (client cap)")
    if total > MAX_TOTAL_BYTES:
        die("pack too large (client cap 128MB)")
    check_ui_trio([e["path"] for e in entries], "pack source")
    entries.sort(key=lambda e: e["path"])
    return entries


# ---------------------------------------------------------------- commands
def _atomic_write(path: Path, data: bytes, mode: int) -> None:
    """Write via an O_EXCL temp file in the same directory, then
    rename. The destination never exists with wrong permissions
    (the old --force path truncated the existing seed file in
    place, keeping its old mode until a later chmod) and a
    pre-planted symlink at the destination is replaced itself,
    never followed to its target."""
    if path.is_symlink():
        die(f"refusing to write through symlink: {path}")
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent),
                                    prefix=path.name + ".tmp-")
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.rename(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _is_in_repo_tree(path: Path) -> bool:
    """True if path (resolved) is inside this repo / a repo-shaped
    tree: the tool's own repo, any ancestor carrying the repo
    markers (Sources/HotUpdate.swift or project.yml), or any path
    component naming the repo / dist. Keys must never be generated
    where a stray `git add -A` or dist upload can publish them."""
    resolved = path.resolve()
    if resolved == REPO_DIR or REPO_DIR in resolved.parents:
        return True
    if any(part in ("pedestrian-native", "hotupdate-dist")
           for part in resolved.parts):
        return True
    for ancestor in [resolved, *resolved.parents]:
        # project.yml alone is too common a name to be a marker;
        # require the shell source, or project.yml together with
        # this tool's own layout.
        if (ancestor / "Sources" / "HotUpdate.swift").is_file() \
                or ((ancestor / "project.yml").is_file()
                    and (ancestor / "hotupdate"
                         / "hotupdate.py").is_file()):
            return True
    return False


def cmd_keygen(args):
    out = Path(args.out)
    if out.is_symlink():
        die(f"--out is a symlink; refusing to place keys through it: {out}")
    if out.parent != out and out.parent.is_symlink():
        die(f"--out parent is a symlink; refusing to place keys "
            f"through it: {out.parent}")
    if _is_in_repo_tree(out):
        die(f"--out {out} is inside the repo / hotupdate-dist "
            "tree; the seed must live outside the repo (e.g. "
            "~/pedestrian-hotupdate-keys/) so it can never be "
            "committed or uploaded with the dist")
    if not out.exists():
        out.mkdir(parents=True, mode=0o700)
        os.chmod(out, 0o700)   # umask must not widen/narrow this
    if not out.is_dir():
        die(f"--out not a directory: {out}")
    if stat.S_IMODE(os.lstat(out).st_mode) & 0o077:
        die(f"--out directory must be mode 0700 (group/other must "
            f"have no access to the seed's directory): {out}")
    # Legacy names from the first tool draft: a second keypair
    # beside them invites signing with one and shipping the other.
    for legacy in ("hotupdate.seed.b64", "hotupdate.pub.b64"):
        if (out / legacy).exists():
            die(f"legacy key file {out / legacy} exists; move it "
                "away before keygen (current names: seed.b64 / "
                "public.b64)")
    seed_path = out / "seed.b64"
    pub_path = out / "public.b64"
    for path in (seed_path, pub_path):
        if path.is_symlink():
            die(f"refusing to overwrite symlink: {path}")
    if seed_path.exists() and not args.force:
        die(f"{seed_path} exists; refusing to overwrite (use --force)")
    if pub_path.exists() and not seed_path.exists() and not args.force:
        die(f"{pub_path} exists without seed; refusing to desync keypair")
    if args.force and (seed_path.exists() or pub_path.exists()):
        # Rotation is destructive and one-way: there is no backup
        # (a backup seed is a second leak surface) and no undo.
        print("WARNING: --force ROTATES the keypair. Shells in "
              "the field trust ONLY the old public key "
              "(publicKeyBase64 in the shipped shell); every pack "
              "signed with the new seed will be REFUSED by them "
              "until a new shell ships with the new public key. "
              "The old seed is overwritten and CANNOT be "
              "recovered -- packs for old shells can never be "
              "signed again.", file=sys.stderr)
        if pub_path.exists() and not seed_path.exists():
            print("WARNING: public.b64 exists but seed.b64 is "
                  "missing (seed lost?); rotating desyncs from "
                  "the shipped shell exactly as above.",
                  file=sys.stderr)
        if not args.i_understand_rotation:
            die("refusing silent rotation: re-run with "
                "--force --i-understand-rotation if you really "
                "mean to rotate (see warning above)")
    # Sweep stale atomic-write temps from a crashed keygen: they
    # may contain seed bytes and must not linger in the key dir.
    for stale in list(out.glob("seed.b64.tmp-*")) \
            + list(out.glob("public.b64.tmp-*")):
        if stale.is_symlink() or stale.is_file():
            stale.unlink()
            print(f"removed stale keygen temp: {stale}",
                  file=sys.stderr)
    seed = os.urandom(32)
    pub = ed25519.public_key(seed)
    validate_public_key(pub, "generated public key")
    # Seed first (0600 from creation, atomic rename), then pub.
    # A crash between the two leaves a mismatched pair that the
    # no-force checks above refuse to silently "fix".
    _atomic_write(seed_path, base64.b64encode(seed) + b"\n", 0o600)
    _atomic_write(pub_path, base64.b64encode(pub) + b"\n", 0o644)
    print(f"seed (PRIVATE): {seed_path}")
    print("Next, Howard himself must make an ENCRYPTED offline "
          "backup (age/GPG symmetric encryption with HIS OWN "
          "passphrase, ciphertext and passphrase stored apart, "
          "plus a restore drill -- README §4). An agent cannot "
          "do that backup for him: it must not know or choose "
          "the passphrase, and a backup it could decrypt would "
          "not be offline. Once the encrypted backup is "
          "verified, prefer deleting this plaintext seed.b64 "
          "and signing by piping the decryption straight into "
          "pack --seed-stdin (or --seed-fd N), so the seed "
          "rests encrypted and never lands in a plaintext "
          "file. If the plaintext file is kept, it stays ONLY "
          "in this 0700 directory outside the repo (0600). "
          "NEVER put the seed in a CI secret, the repo, env, "
          "argv, or chat -- signing is a local, offline "
          "operation (README §4).")
    print("public key (paste into HotUpdate.swift publicKeyBase64):")
    print(base64.b64encode(pub).decode())


def _b64decode_strict(text: str, what: str) -> bytes:
    stripped = text.strip()
    try:
        decoded = base64.b64decode(stripped, validate=True)
    except Exception:
        die(f"{what} is not valid base64")
    # Canonical base64 only: correct padding, no whitespace, no
    # alternate encodings of the same bytes (client checks too).
    if base64.b64encode(decoded).decode() != stripped:
        die(f"{what} is not canonical base64")
    return decoded


def validate_public_key(pub: bytes, what: str,
                        allow_test_key: bool = False) -> None:
    """Reject trust anchors that must never be accepted: wrong
    length, all-zero/repeated bytes, non-canonical y >= p,
    x=0 with sign bit, off-curve, and small-order / mixed-order
    points (only prime-order subgroup points pass: [L]P == id
    and P != id and [8]P != id). Known test keys hard-fail unless
    the caller explicitly allowed them (offline self-test); the
    client trust anchor rejects them outright."""
    if len(pub) != 32:
        die(f"{what} must decode to 32 bytes")
    if len(set(pub)) == 1:
        die(f"{what} is a repeated-byte placeholder, not a key")
    if pub in TEST_PUBLIC_KEYS:
        if not allow_test_key:
            die(f"{what} is a known TEST key; the client trust "
                "anchor rejects it and it must never ship or "
                "sign a real pack (offline tests: pass "
                "--allow-test-key --i-understand-test-key)")
        print(f"WARNING: {what} is a known TEST key; the client "
              "trust anchor rejects it and it must never ship",
              file=sys.stderr)
    try:
        point = ed25519._decode_point(pub)
    except ValueError:
        die(f"{what} is not a valid Ed25519 point")
    if point == (0, 1) \
            or ed25519._scalarmult(point, ed25519._L) != (0, 1) \
            or ed25519._scalarmult(point, 8) == (0, 1):
        die(f"{what} is a small-order/mixed-order point; refusing")


def _require_test_key_flags(args, what: str) -> None:
    """Dangerous-flag double gate: one flag can be copy-pasted by
    accident; two differently-named flags cannot."""
    if not (getattr(args, "allow_test_key", False)
            and getattr(args, "i_understand_test_key", False)):
        die(f"{what} is a known TEST key; refusing. Offline "
            "tests only: pass BOTH --allow-test-key and "
            "--i-understand-test-key")
    print(f"WARNING: {what} is a known TEST key; the client "
          "trust anchor rejects it -- this pack can never "
          "install on a real shell", file=sys.stderr)


def _read_seed_from_fd(fd: int, what: str) -> bytes:
    """Read seed.b64 base64 text from an inherited fd / stdin
    pipe, bounded. This is the encrypted-at-rest signing path:
    `age -d seed.b64.age | hotupdate.py pack --seed-stdin ...`
    decrypts straight into the pipe, so no plaintext seed file
    ever rests on disk. A tty is refused (typed seed would
    echo / land in scrollback); the fd is not closed (caller
    owns it). Content is never echoed in errors."""
    if not isinstance(fd, int) or isinstance(fd, bool) or fd < 0:
        die(f"{what}: invalid fd {fd!r}")
    try:
        if os.isatty(fd):
            die(f"{what} is a terminal; refusing to read a seed "
                "typed at a tty (echo/scrollback). Pipe the "
                "decryption in instead, e.g. "
                "age -d seed.b64.age | hotupdate.py pack "
                "--seed-stdin ...")
    except OSError as e:
        die(f"{what}: cannot inspect fd {fd}: {e}")
    chunks = []
    total = 0
    try:
        while True:
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            total += len(chunk)
            if total > 4096:
                die(f"{what} too large (> 4096 bytes); expected "
                    "the seed.b64 base64 text only")
            chunks.append(chunk)
    except OSError as e:
        die(f"{what}: read failed: {e}")
    try:
        text = b"".join(chunks).decode("utf-8")
    except UnicodeDecodeError:
        die(f"{what} is not UTF-8 base64 text (pipe the "
            "seed.b64 contents, not raw seed bytes)")
    return _b64decode_strict(text, what)


def _load_seed(args) -> bytes:
    path = getattr(args, "key", None)
    seed_fd = getattr(args, "seed_fd", None)
    seed_stdin = bool(getattr(args, "seed_stdin", False))
    raw = os.environ.get("HOTUPDATE_ED25519_SEED_B64")
    sources = [name for name, present in (
        ("--key", bool(path)),
        ("--seed-fd", seed_fd is not None),
        ("--seed-stdin", seed_stdin),
        ("env HOTUPDATE_ED25519_SEED_B64", bool(raw)),
    ) if present]
    if len(sources) > 1:
        die(f"multiple seed sources set ({', '.join(sources)}); "
            "refusing to guess which key signs -- pass exactly "
            "one of --seed-stdin / --seed-fd N (preferred, "
            "pipe-fed from encrypted-at-rest) or --key "
            "<seed.b64>")
    if seed_stdin:
        seed = _read_seed_from_fd(0, "--seed-stdin")
    elif seed_fd is not None:
        seed = _read_seed_from_fd(seed_fd, "--seed-fd")
    elif raw:
        # Env seeds leak via /proc, crash dumps, CI logs and child
        # processes, and contradict the "seed never enters CI
        # secrets" rule. Default-refuse; explicit flag + warning
        # is the documented trade-off for ephemeral test rigs.
        if not getattr(args, "allow_env_seed", False):
            die("env HOTUPDATE_ED25519_SEED_B64 is set but env "
                "seeds are refused by default (leak surface: "
                "/proc, CI logs, child processes; the seed must "
                "not enter CI secrets). Pipe the decryption in "
                "with --seed-stdin / --seed-fd N (preferred) or "
                "use --key <seed.b64> (0600 in a 0700 dir), or "
                "pass --allow-env-seed to acknowledge the risk "
                "for an ephemeral rig")
        print("WARNING: seed taken from environment "
              "(--allow-env-seed); it is visible to child "
              "processes and may land in logs/crash dumps. "
              "Never do this with the production seed in CI.",
              file=sys.stderr)
        seed = _b64decode_strict(raw, "env seed")
    elif path:
        seed_file = Path(path)
        if seed_file.is_symlink():
            die(f"--key is a symlink; refusing to read the seed "
                f"through it: {path}")
        if seed_file.parent.is_symlink():
            die(f"--key parent directory is a symlink; refusing: "
                f"{seed_file.parent}")
        try:
            st = os.lstat(seed_file)
        except OSError as e:
            die(f"cannot stat seed file {path}: {e}")
        if not stat.S_ISREG(st.st_mode):
            die(f"seed file is not a regular file: {path}")
        mode = stat.S_IMODE(st.st_mode)
        if mode & 0o077:
            die(f"seed file {path} is group/other-accessible "
                f"(mode {mode:o}); refusing to sign -- chmod 600 "
                "and treat the seed as potentially exposed")
        dir_mode = stat.S_IMODE(
            os.lstat(seed_file.parent).st_mode)
        if dir_mode != 0o700:
            die(f"seed directory {seed_file.parent} must be mode "
                f"0700 (found {dir_mode:o}); refusing to sign -- "
                "the seed's directory must not be listable/"
                "readable by group/other")
        seed = _b64decode_strict(
            _read_bounded(seed_file, 4096, "seed file").decode(),
            "seed file")
    else:
        die("provide a seed source: --seed-stdin or --seed-fd N "
            "(preferred: pipe the seed.b64 base64 text from "
            "decrypting the encrypted-at-rest backup, no "
            "plaintext file), or --key <seed.b64> (0600 in a "
            "0700 directory)")
    if len(seed) != 32:
        die("seed must decode to 32 bytes")
    if len(set(seed)) == 1:
        die("seed is a repeated-byte placeholder, not a key")
    return seed


def _check_pubkey_binding(args, derived_pub: bytes) -> None:
    """The seed must provably correspond to the public key that
    ships in the shell -- signing with the wrong seed produces a
    pack every device refuses, discovered only after release.
    Every available binding source must agree with the derived
    key, and at least one source is required: --pubkey, env
    HOTUPDATE_ED25519_PUB_B64, or public.b64 beside the seed file
    (keygen layout; pipe-fed --seed-stdin/--seed-fd has no
    sibling file, so it requires --pubkey or the env pubkey)."""
    candidates = {}
    if getattr(args, "pubkey", None):
        if Path(args.pubkey).is_symlink():
            die(f"--pubkey is a symlink; refusing: {args.pubkey}")
        candidates[f"--pubkey {args.pubkey}"] = _b64decode_strict(
            _read_bounded(args.pubkey, 4096, "pubkey").decode(),
            "pubkey")
    env_pub = os.environ.get("HOTUPDATE_ED25519_PUB_B64")
    if env_pub:
        candidates["env HOTUPDATE_ED25519_PUB_B64"] = \
            _b64decode_strict(env_pub, "env pubkey")
    if getattr(args, "key", None):
        sibling = Path(args.key).parent / "public.b64"
        if sibling.exists():
            candidates[f"public.b64 beside seed ({sibling})"] = \
                _b64decode_strict(
                    _read_bounded(sibling, 4096,
                                  "public.b64").decode(),
                    "public.b64")
    if not candidates:
        die("pack requires a public-key binding (wrong-seed "
            "guard): pass --pubkey <public.b64> (required with "
            "--seed-stdin/--seed-fd, which have no sibling "
            "public.b64), set env HOTUPDATE_ED25519_PUB_B64, or "
            "keep public.b64 beside the --key seed file")
    for source, pub in candidates.items():
        validate_public_key(
            pub, source,
            allow_test_key=bool(getattr(args, "allow_test_key", False)
                                and getattr(
                                    args, "i_understand_test_key",
                                    False)))
        if pub != derived_pub:
            die(f"seed does not match {source}; refusing to sign "
                "with the wrong seed")


def cmd_pack(args):
    canonical_test_vectors()
    if not valid_version(args.version):
        die("version must look like 2026.12.20-1 (real date, seq >= 1)")
    if not sane_version(args.version):
        die("version date is implausible (>31 days future or "
            "pre-2020); a far-future version would lock out all "
            "later updates under the no-downgrade rule")
    check_version_floor(args.version)
    if args.allow_model and not args.i_understand_model_not_enabled:
        die("--allow-model alone is not enough: model hot-update "
            "is NOT enabled (client rejects the whole pack). "
            "Offline zip-validation tests only: pass BOTH "
            "--allow-model and --i-understand-model-not-enabled")
    if args.allow_model:
        print("WARNING: signing a pack with model files "
              "(--allow-model); current shells reject it whole",
              file=sys.stderr)
    if not valid_shell(args.min_shell):
        die("min-shell must look like 0.1.0 (1-4 numeric parts)")
    if not shell_at_least(CURRENT_SHELL_VERSION, args.min_shell) \
            and not args.allow_future_min_shell:
        # Hard failure, not a warning: pre-signing for a future
        # shell is legitimate, but an accidental 1.0 against shell
        # 0.1.0 must never look like a successful release that
        # devices silently refuse.
        die(f"min-shell {args.min_shell} exceeds current shell "
            f"{CURRENT_SHELL_VERSION}; no currently installed "
            "shell can apply this pack. Pass "
            "--allow-future-min-shell to acknowledge pre-signing "
            "for a future shell.")
    src = Path(args.src)
    if not src.is_dir():
        die(f"--src not a directory: {src}")
    # Output inside source (or vice versa) would pack previous
    # dist output into the next pack / overwrite source files.
    src_resolved = src.resolve()
    out_resolved = Path(args.out).resolve()
    if out_resolved == src_resolved \
            or src_resolved in out_resolved.parents \
            or out_resolved in src_resolved.parents:
        die("--out must not be inside --src or contain --src")
    params = {}
    if args.params:
        # params 檔放 --src 內會被 collect_files 當一般
        # .json 資源簽進包（多餘檔案、參數雙份真相）：
        # 硬拒，範例一律把 params 放 src 外。
        params_resolved = Path(args.params).resolve()
        if params_resolved == src_resolved or \
                src_resolved in params_resolved.parents:
            die("--params file must live OUTSIDE --src "
                "(inside src it would be packed as a resource "
                "file); move it out, e.g. /tmp/hotupdate-params.json")
        params = _load_json_bounded(args.params, MAX_PARAMS_BYTES,
                                    "params")
        if not isinstance(params, dict):
            die("params file must be a JSON object")
    validate_parameters(params)

    # Load the seed BEFORE collecting so pack contents can be
    # scanned against the actual seed value (renamed-seed leak).
    seed = _load_seed(args)
    derived_pub = ed25519.public_key(seed)
    if seed == TEST_SEED or derived_pub in TEST_PUBLIC_KEYS:
        _require_test_key_flags(args, "signing key")
    validate_public_key(
        derived_pub, "signing public key",
        allow_test_key=bool(args.allow_test_key
                            and args.i_understand_test_key))
    _check_pubkey_binding(args, derived_pub)
    # The derived key must be the shell's trust anchor, not merely
    # self-consistent with a public.b64 someone handed us.
    check_client_sync(args.skip_shell_anchor_check, derived_pub)
    if args.params:
        _scan_for_seed(Path(args.params), "--params file", seed)

    entries = collect_files(
        src, allow_model=args.allow_model, seed=seed,
        allow_placeholder_zip=args.allow_placeholder_zip)
    manifest = {
        "version": args.version,
        "minShellVersion": args.min_shell,
        "files": [{k: e[k] for k in ("path", "sha256", "size")}
                  for e in entries],
        "parameters": params,
        "signature": "",
    }
    sig = ed25519.sign(seed, canonical_bytes(manifest))
    manifest["signature"] = base64.b64encode(sig).decode()

    dest = Path(args.out) / args.version
    if dest.exists():
        die(f"{dest} exists; versions are immutable, bump the version")
    # Build in a temp sibling then rename: a failed copy must not
    # leave a half pack occupying the immutable version directory,
    # and copied bytes are re-hashed (source may change after the
    # collect-time hash; manifest must describe shipped bytes).
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.is_symlink():
        die(f"{dest} is a symlink; versions are immutable")
    # Unpredictable temp sibling (mkdtemp, 0700): a predictable
    # pid-based name could be pre-planted as a symlink.
    tmp = Path(tempfile.mkdtemp(prefix=dest.name + ".tmp-",
                                dir=str(dest.parent)))
    try:
        for e in entries:
            target = tmp / e["path"]
            target.parent.mkdir(parents=True, exist_ok=True)
            # Copy without following a swapped-in symlink, then
            # re-hash below: shipped bytes must match manifest.
            src_fd = os.open(e["_src"], os.O_RDONLY
                             | getattr(os, "O_NOFOLLOW", 0))
            with os.fdopen(src_fd, "rb") as fin, \
                    open(target, "xb") as fout:
                shutil.copyfileobj(fin, fout)
            digest, size = _hash_file(target)
            if digest != e["sha256"] or size != e["size"]:
                die(f"source changed during pack: {e['path']}")
        (tmp / "manifest.json").write_text(
            json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
        # Normalize modes for static hosting: mkdtemp made tmp
        # 0700 and copied files inherit umask; a 0700 pack dir
        # breaks some hosting/rsync setups and looks like a
        # secret. Public pack = dirs 0755, files 0644.
        for dirpath, _dirnames, filenames in os.walk(tmp):
            os.chmod(dirpath, 0o755)
            for name in filenames:
                os.chmod(Path(dirpath) / name, 0o644)
        if dest.exists():
            die(f"{dest} exists; versions are immutable, bump the version")
        tmp.rename(dest)
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    total = sum(e["size"] for e in entries)
    print(f"packed {args.version}: {len(entries)} files, {total} bytes")
    print(f"manifest: {dest / 'manifest.json'}")
    print("publish order: upload files first, manifest pointer last (README §5)")


def _validate_manifest(manifest, allow_model: bool,
                       allow_future_min_shell: bool = False,
                       allow_bundled_equal: bool = False) -> None:
    """Structural + client-contract validation shared by verify
    and verify-dist (and model_pack verify, which passes no
    future-min-shell allowance): fields, version floor, UI
    trio, paths, model gate, sizes, parameters. A minShell
    above the current shell hard-fails unless the caller
    explicitly acknowledged a future-shell pack with
    --allow-future-min-shell -- a warning-only pass here is
    how an uninstallable pack gets published as "verified"."""
    if not isinstance(manifest, dict):
        die("manifest must be a JSON object")
    for field in ("version", "minShellVersion", "files", "parameters",
                  "signature"):
        if field not in manifest:
            die(f"manifest missing field: {field}")
    extra = set(manifest) - {"version", "minShellVersion", "files",
                             "parameters", "signature"}
    if extra:
        die(f"manifest has unsigned extra fields: {sorted(extra)}")
    if not isinstance(manifest["version"], str) \
            or not valid_version(manifest["version"]):
        die(f"invalid version: {manifest['version']!r}")
    if not sane_version(manifest["version"]):
        die(f"implausible version date (anti-lockout cap): "
            f"{manifest['version']!r}")
    check_version_floor(manifest["version"],
                        ui_pack=not allow_model,
                        allow_bundled_equal=allow_bundled_equal)
    if not isinstance(manifest["minShellVersion"], str) \
            or not valid_shell(manifest["minShellVersion"]):
        die(f"invalid minShellVersion: {manifest['minShellVersion']!r}")
    if not shell_at_least(CURRENT_SHELL_VERSION,
                          manifest["minShellVersion"]):
        if not allow_future_min_shell:
            die(f"minShellVersion {manifest['minShellVersion']} "
                f"exceeds current shell {CURRENT_SHELL_VERSION}; "
                "no currently installed shell can apply this "
                "pack -- refusing to call it verified. Pass "
                "--allow-future-min-shell only to acknowledge "
                "a pack pre-signed for a future shell.")
        print(f"WARNING: minShellVersion "
              f"{manifest['minShellVersion']} exceeds current "
              f"shell {CURRENT_SHELL_VERSION} "
              "(--allow-future-min-shell); current shells will "
              "refuse this pack", file=sys.stderr)
    if not isinstance(manifest["parameters"], dict):
        die("parameters must be an object")
    if not isinstance(manifest["files"], list) or not manifest["files"]:
        die("files must be a non-empty list")
    if len(manifest["files"]) > MAX_FILES:
        die("too many files (client cap)")
    seen_lower = set()
    total = 0
    for f in manifest["files"]:
        if not isinstance(f, dict) or set(f) != {"path", "sha256", "size"}:
            die(f"file entry must have exactly path/sha256/size: {f!r}")
        if not isinstance(f["path"], str) or not valid_pack_path(f["path"]):
            die(f"unsafe/disallowed file path: {f['path']!r}")
        if is_model_path(f["path"]) and not allow_model:
            die(f"model file in manifest: {f['path']} (model "
                "hot-update not enabled this phase)")
        if unicodedata.normalize("NFC", f["path"]).casefold() in seen_lower:
            die(f"duplicate file path: {f['path']}")
        seen_lower.add(unicodedata.normalize("NFC", f["path"]).casefold())
        if not isinstance(f["size"], int) or isinstance(f["size"], bool) \
                or not 0 < f["size"] <= MAX_FILE_BYTES:
            die(f"invalid file size: {f['path']}")
        total += f["size"]
        if not isinstance(f["sha256"], str) \
                or not re.fullmatch(r"[0-9a-f]{64}", f["sha256"]):
            die(f"invalid sha256 (lowercase hex required): {f['path']}")
    if total > MAX_TOTAL_BYTES:
        die("pack too large (client cap)")
    check_ui_trio([f["path"] for f in manifest["files"]], "manifest")
    validate_parameters(manifest["parameters"])


def _verify_signature(manifest, pub: bytes) -> None:
    if not isinstance(manifest["signature"], str):
        die("signature must be a base64 string")
    sig = _b64decode_strict(manifest["signature"], "signature")
    if len(sig) != 64:
        die("signature must decode to 64 bytes")
    if not ed25519.verify(pub, canonical_bytes(manifest), sig):
        die("signature INVALID")
    print("signature ok")


def _load_pubkey_arg(args) -> bytes:
    """--pubkey file -> bytes, with symlink/test-key/anchor gates.
    The anchor comparison is the point: verifying against a
    random public.b64 proves nothing about what shells accept."""
    if Path(args.pubkey).is_symlink():
        die(f"--pubkey is a symlink; refusing: {args.pubkey}")
    pub = _b64decode_strict(
        _read_bounded(args.pubkey, 4096, "pubkey").decode(), "pubkey")
    if pub in TEST_PUBLIC_KEYS:
        _require_test_key_flags(args, "--pubkey")
    validate_public_key(
        pub, "pubkey",
        allow_test_key=bool(getattr(args, "allow_test_key", False)
                            and getattr(args,
                                        "i_understand_test_key",
                                        False)))
    check_client_sync(args.skip_shell_anchor_check, pub)
    return pub


def _verify_files_tree(files_root, manifest, manifest_path,
                       allow_placeholder_zip: bool = False,
                       extra_expected=frozenset()) -> None:
    """The tree must contain EXACTLY the signed files plus the
    manifest itself (plus extra_expected, used by verify-dist for
    the packs/ archive subtree). Anything else -- above all a
    seed.b64 dropped there by mistake -- would be uploaded to
    static hosting with the pack."""
    files_root = Path(files_root)
    root = files_root.resolve()
    expected = {f["path"] for f in manifest["files"]}
    manifest_resolved = Path(manifest_path).resolve()
    if root in manifest_resolved.parents:
        expected.add(manifest_resolved.relative_to(root).as_posix())
    expected |= set(extra_expected)
    for dirpath, dirnames, filenames in os.walk(files_root):
        # Do not descend into expected archive subtrees; the
        # caller verifies those separately.
        rel_dir = Path(dirpath).relative_to(files_root).as_posix()
        dirnames[:] = [
            d for d in dirnames
            if (d if rel_dir == "." else f"{rel_dir}/{d}")
            not in {e.split("/")[0] for e in extra_expected
                    if "/" in e}
            or rel_dir != "."]
        for d in list(dirnames):
            dpath = Path(dirpath) / d
            if dpath.is_symlink():
                die(f"symlink directory in dist: "
                    f"{dpath.relative_to(files_root)}")
            if d.startswith("."):
                die(f"hidden directory in dist: "
                    f"{dpath.relative_to(files_root)}")
        if Path(dirpath) != files_root \
                and not dirnames and not filenames \
                and rel_dir not in {e.rsplit("/", 1)[0]
                                    for e in extra_expected}:
            die(f"empty directory in dist: "
                f"{Path(dirpath).relative_to(files_root)}")
        for name in filenames:
            fpath = Path(dirpath) / name
            rel = fpath.relative_to(files_root).as_posix()
            if fpath.is_symlink() \
                    or not stat.S_ISREG(os.lstat(fpath).st_mode):
                die(f"non-regular file in dist: {rel}")
            if rel not in expected:
                die(f"extra file in dist not in signed "
                    f"manifest: {rel} (refusing -- a seed or "
                    "secret dropped into dist must never "
                    "reach static hosting)")
    for f in manifest["files"]:
        p = (root / f["path"]).resolve()
        if root not in p.parents:
            die(f"file escapes files-root: {f['path']}")
        cursor = files_root
        for part in f["path"].split("/"):
            cursor = cursor / part
            if cursor.is_symlink():
                die(f"symlink in files-root path: {f['path']}")
        if not p.is_file():
            die(f"missing file: {f['path']}")
        digest, size = _hash_file(p)
        if size != f["size"]:
            die(f"size mismatch: {f['path']}")
        if digest != f["sha256"]:
            die(f"sha256 mismatch: {f['path']}")
        _check_payload(p, f["path"], size,
                       allow_placeholder_zip=allow_placeholder_zip)
    print(f"files ok ({len(manifest['files'])})")


def _check_model_flags(args) -> None:
    if getattr(args, "allow_model", False) and not getattr(
            args, "i_understand_model_not_enabled", False):
        die("--allow-model alone is not enough: model hot-update "
            "is NOT enabled (client rejects the whole pack). "
            "Offline tests only: pass BOTH --allow-model and "
            "--i-understand-model-not-enabled")


def cmd_verify(args):
    canonical_test_vectors()
    _check_model_flags(args)
    if not args.files_root and not args.signature_only:
        die("verify requires --files-root <pack dir> so file "
            "hashes and extra dist files are checked; a "
            "signature-only pass proves nothing about the bytes "
            "that will be hosted. Pass --signature-only to "
            "acknowledge checking the signature alone")
    manifest = _load_json_bounded(args.manifest, MAX_MANIFEST_BYTES,
                                  "manifest")
    _validate_manifest(
        manifest, args.allow_model,
        allow_future_min_shell=getattr(
            args, "allow_future_min_shell", False))
    pub = _load_pubkey_arg(args)
    _verify_signature(manifest, pub)
    if args.files_root:
        _verify_files_tree(args.files_root, manifest, args.manifest,
                           allow_placeholder_zip=
                           args.allow_placeholder_zip)
    else:
        print("WARNING: --signature-only: file hashes and extra "
              "dist files were NOT checked", file=sys.stderr)
    print(f"version {manifest['version']} "
          f"minShell {manifest['minShellVersion']}")


def cmd_verify_dist(args):
    """Verify the ROOT hosting layout the client actually fetches:
      <dist>/manifest.json + the signed files at root (UI trio)
      <dist>/packs/<version>/manifest.json + same files (archive)
    Root manifest must be byte-identical to the archive manifest,
    the archive dir name must equal the manifest version, root
    files must hash-match, and nothing else may live in the tree
    (a seed dropped in dist -- or beside it -- fails here).

    Version relation (Howard 2026-12-21): dist >= bundled
    marker always. When a last-published source exists (release
    record / git tag / explicit flag), dist must be strictly
    greater than that published version. With no source the
    relation falls back to >= marker, and dist == marker only
    passes when the signed content hash exactly matches the
    bundled WebUI trio -- same version, different content reds.
    --post-publish instead audits the served dist: equal to the
    recorded version/manifest hash. pack/verify keep the strict
    > marker rule for new packs."""
    canonical_test_vectors()
    _check_model_flags(args)
    dist = Path(args.dist)
    if dist.is_symlink() or not dist.is_dir():
        die(f"--dist is not a directory (or is a symlink): {dist}")
    # Seed beside the dist (repo root) is one `git add -A` from
    # publication; name-only check, content is never read.
    for sibling in dist.parent.iterdir():
        if sibling.is_file() and (
                sibling.name == "seed.b64"
                or sibling.name.endswith(".b64")
                or "seed" in sibling.name.casefold()):
            die(f"suspicious key material beside dist: {sibling} "
                "(seed/*.b64 must live outside the repo tree, "
                "e.g. ~/pedestrian-hotupdate-keys/)")
    root_manifest = dist / "manifest.json"
    if root_manifest.is_symlink() or not root_manifest.is_file():
        die(f"root manifest missing: {root_manifest}")
    manifest = _load_json_bounded(root_manifest, MAX_MANIFEST_BYTES,
                                  "manifest")
    _validate_manifest(
        manifest, args.allow_model,
        allow_future_min_shell=getattr(
            args, "allow_future_min_shell", False),
        allow_bundled_equal=True)
    version = manifest["version"]
    # Model packs have their own version line (see
    # check_version_floor): no bundled-marker or last-published
    # UI relation applies to an --allow-model verify-dist.
    bundled = None if args.allow_model else bundled_pack_version()
    if args.allow_model:
        print("version relation: skipped for --allow-model "
              "(model version line is independent)")
    else:
        (last_published, published_source,
         published_manifest_sha256) = resolve_last_published(args)
        post_publish = getattr(args, "post_publish", False)
        if last_published is not None and post_publish:
            # Audit of the already-served dist: it must BE the
            # recorded release -- same version and, for a
            # release record, byte-identical manifest. A lagging
            # record (dist newer) reds until the record commit
            # lands; that red is the unfinished release step,
            # not noise to bypass.
            if version != last_published:
                die(f"post-publish audit: dist version {version} "
                    f"!= last published {last_published} "
                    f"({published_source}); update the release "
                    "record after publishing, or investigate "
                    "which copy is actually served")
            if published_manifest_sha256 is not None:
                manifest_sha256 = hashlib.sha256(_read_bounded(
                    root_manifest, MAX_MANIFEST_BYTES,
                    "manifest")).hexdigest()
                if manifest_sha256 != published_manifest_sha256:
                    die(f"post-publish audit: dist manifest "
                        f"sha256 {manifest_sha256} != recorded "
                        f"{published_manifest_sha256} "
                        f"({published_source}); same version, "
                        "different served manifest -- refusing")
            print(f"version relation: post-publish dist "
                  f"{version} == last published "
                  f"({published_source}); bundled marker {bundled}")
        elif last_published is not None:
            if version_key(version) <= version_key(last_published):
                die(f"dist version {version} is not greater than "
                    f"the last published version {last_published} "
                    f"({published_source}); verify-dist requires "
                    "a newer dist than the last truly published "
                    "one -- bump the pack version (re-publishing "
                    "the same/older version is refused)")
            print(f"version relation: dist {version} > last "
                  f"published {last_published} "
                  f"({published_source}); bundled marker {bundled}")
        else:
            print(f"WARNING: no last-published source "
                  f"({published_source}); fallback version "
                  f"relation dist {version} >= bundled marker "
                  f"{bundled}"
                  + (" with bundled-equal content hash check"
                     if version == bundled else ""),
                  file=sys.stderr)
    if args.pubkey:
        pub = _load_pubkey_arg(args)
    else:
        # Default: the shell trust anchor itself -- the only key
        # whose verification means anything on device.
        check_client_sync(args.skip_shell_anchor_check)
        if args.skip_shell_anchor_check:
            die("verify-dist without --pubkey needs the shell "
                "trust anchor; --skip-shell-anchor-check "
                "requires an explicit --pubkey")
        pub = shell_anchor_pubkey()
        validate_public_key(pub, "shell trust anchor")
        print("pubkey: shell trust anchor "
              "(Sources/HotUpdate.swift publicKeyBase64)")
    _verify_signature(manifest, pub)
    packs_dir = dist / "packs"
    if packs_dir.is_symlink() or not packs_dir.is_dir():
        die(f"archive dir missing: {packs_dir} (expected "
            f"packs/{version}/ beside the root manifest)")
    archive_names = sorted(p.name for p in packs_dir.iterdir())
    if archive_names != [version]:
        die(f"packs/ must contain exactly the root manifest "
            f"version dir {version!r}, found {archive_names} "
            "(version relation broken or stray files in dist)")
    archive = packs_dir / version
    if archive.is_symlink() or not archive.is_dir():
        die(f"archive pack dir missing/symlink: {archive}")
    archive_manifest = archive / "manifest.json"
    if archive_manifest.is_symlink() \
            or not archive_manifest.is_file():
        die(f"archive manifest missing: {archive_manifest}")
    if _read_bounded(root_manifest, MAX_MANIFEST_BYTES, "manifest") \
            != _read_bounded(archive_manifest, MAX_MANIFEST_BYTES,
                             "archive manifest"):
        die("root manifest and packs/<version>/manifest.json are "
            "not byte-identical (layout drift: re-copy the pack "
            "manifest to the dist root, do not hand-edit either)")
    # Root tree: signed files + root manifest + packs/ subtree.
    archive_expected = {
        f"packs/{version}/{f['path']}" for f in manifest["files"]}
    archive_expected.add(f"packs/{version}/manifest.json")
    print("root layout:")
    _verify_files_tree(dist, manifest, root_manifest,
                       allow_placeholder_zip=args.allow_placeholder_zip,
                       extra_expected=archive_expected)
    print("archive layout:")
    _verify_files_tree(archive, manifest, archive_manifest,
                       allow_placeholder_zip=args.allow_placeholder_zip)
    # Equal-to-marker content identity, after actual dist bytes
    # are hash-verified against the signed manifest above.
    check_bundled_equal_content(manifest, bundled)
    print(f"dist ok: version {version} "
          f"minShell {manifest['minShellVersion']} "
          f"(root + packs/{version}/ byte-identical manifest)")


def _add_dangerous_flags(p, verify_side: bool = False):
    p.add_argument("--allow-model", action="store_true",
                   help="allow model files (future phase only; "
                        "current shell rejects them; requires "
                        "--i-understand-model-not-enabled)")
    p.add_argument("--i-understand-model-not-enabled",
                   action="store_true",
                   help="acknowledge current shells reject model "
                        "packs whole (offline tests only)")
    p.add_argument("--allow-placeholder-zip", action="store_true",
                   help="allow non-PK placeholder .zip bytes "
                        "(offline tests only; never ship)")
    p.add_argument("--allow-test-key", action="store_true",
                   help="allow a known test key (requires "
                        "--i-understand-test-key; offline only)")
    p.add_argument("--i-understand-test-key", action="store_true",
                   help="acknowledge shells reject test keys")
    p.add_argument("--skip-shell-anchor-check", action="store_true",
                   help="do NOT compare the key against "
                        "Sources/HotUpdate.swift publicKeyBase64 "
                        "(offline test-key work only; prints a "
                        "warning, never for a real release)")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("keygen", help="generate Ed25519 keypair")
    p.add_argument("--out", required=True,
                   help="key directory OUTSIDE the repo tree "
                        "(0700; seed.b64 0600 + public.b64)")
    p.add_argument("--force", action="store_true",
                   help="rotate an existing keypair (requires "
                        "--i-understand-rotation)")
    p.add_argument("--i-understand-rotation", action="store_true",
                   help="acknowledge rotation: old shells refuse "
                        "new packs, old seed unrecoverable")
    p.set_defaults(fn=cmd_keygen)

    p = sub.add_parser("pack", help="build + sign a hot-update pack")
    p.add_argument("--src", required=True, help="pack source directory")
    p.add_argument("--version", required=True,
                   help="YYYY.MM.DD-<seq>, must exceed the bundled "
                        "version in ../WebUI/version.json")
    p.add_argument("--min-shell", required=True, help="e.g. 0.1.4 (current UI shell; model pack stays 0.1.3)")
    p.add_argument("--params", help="JSON object of whitelisted parameters")
    p.add_argument("--key", help="seed.b64 path (0600 file in a "
                                 "0700 directory, outside the repo)")
    p.add_argument("--seed-stdin", action="store_true",
                   help="read seed.b64 base64 text from stdin "
                        "(preferred: pipe the decryption of the "
                        "encrypted-at-rest seed straight in, no "
                        "plaintext file; requires --pubkey)")
    p.add_argument("--seed-fd", type=int, metavar="N",
                   help="read seed.b64 base64 text from inherited "
                        "fd N (same pipe-fed mode as --seed-stdin; "
                        "requires --pubkey)")
    p.add_argument("--allow-env-seed", action="store_true",
                   help="take seed from env HOTUPDATE_ED25519_SEED_B64 "
                        "(refused by default; leak surface, "
                        "ephemeral rigs only)")
    p.add_argument("--pubkey", help="public.b64 the seed must match "
                                    "(or env HOTUPDATE_ED25519_PUB_B64, "
                                    "or public.b64 beside the seed); "
                                    "must also match the shell anchor")
    p.add_argument("--out", required=True,
                   help="packs directory (e.g. hotupdate-dist/packs)")
    p.add_argument("--allow-future-min-shell", action="store_true",
                   help="pre-sign for a shell newer than "
                        + CURRENT_SHELL_VERSION)
    _add_dangerous_flags(p)
    p.set_defaults(fn=cmd_pack)

    p = sub.add_parser("verify", help="verify manifest signature + files")
    p.add_argument("--manifest", required=True)
    p.add_argument("--pubkey", required=True)
    p.add_argument("--files-root", help="pack dir to check file "
                                        "size/sha256 and refuse "
                                        "extra dist files "
                                        "(required unless "
                                        "--signature-only)")
    p.add_argument("--signature-only", action="store_true",
                   help="check signature alone (loud warning; "
                        "file bytes NOT verified)")
    p.add_argument("--allow-future-min-shell", action="store_true",
                   help="acknowledge a pack pre-signed for a shell "
                        "newer than " + CURRENT_SHELL_VERSION
                        + " (default: minShell above the current "
                        "shell hard-fails verification)")
    _add_dangerous_flags(p, verify_side=True)
    p.set_defaults(fn=cmd_verify)

    p = sub.add_parser("verify-dist",
                       help="verify root hosting layout "
                            "(dist/manifest.json + root files + "
                            "packs/<version>/ archive)")
    p.add_argument("--dist", required=True,
                   help="dist root, e.g. hotupdate-dist")
    p.add_argument("--pubkey",
                   help="public.b64 (default: shell trust anchor "
                        "from Sources/HotUpdate.swift; must match "
                        "the anchor unless "
                        "--skip-shell-anchor-check)")
    p.add_argument("--allow-future-min-shell", action="store_true",
                   help="acknowledge a pack pre-signed for a shell "
                        "newer than " + CURRENT_SHELL_VERSION
                        + " (default: minShell above the current "
                        "shell hard-fails verification)")
    published = p.add_mutually_exclusive_group()
    published.add_argument(
        "--release-record",
        help='release-record JSON {"version": "YYYY.MM.DD-'
             '<seq>", "manifestSha256": "<hex>"} naming the '
             "last truly published version (default: hotupdate/"
             "last-published.json if present, else fallback "
             ">= bundled marker with equal-content hash check); "
             "missing/malformed refuses, never falls back")
    published.add_argument(
        "--git-tags-from",
        help="repo whose hotupdate-<version> git tags name the "
             "last truly published version (highest wins); "
             "no such tag refuses, never falls back")
    p.add_argument(
        "--post-publish", action="store_true",
        help="audit the already-served dist instead of a "
             "release candidate: with a published source, dist "
             "must equal the recorded version (and manifest "
             "hash for a release record); without one, the "
             "fallback >= bundled marker relation applies")
    _add_dangerous_flags(p, verify_side=True)
    p.set_defaults(fn=cmd_verify_dist)

    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
