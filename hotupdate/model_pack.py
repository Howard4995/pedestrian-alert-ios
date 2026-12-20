#!/usr/bin/env python3
"""Model-download pack builder / verifier (model channel).

Server side of Sources/ModelStore.swift. The model manifest uses
the SAME format and canonical signing bytes as the UI/parameter
hot-update manifest (hotupdate.py) and is signed with the same
Ed25519 key whose public half is the shell trust anchor
(HotUpdater.publicKeyBase64). Content contract differs: files are
exactly the two .mlpackage bundles' 6 files under model/, and
parameters must be empty. UI hot-update packs still refuse model
files; the two channels never mix. Model pack minShell stays
0.1.3 independently: the model IO contract did not change
when the UI shell moved to 0.1.4 for openNativeControl, so
do not bump model min-shell with UI releases.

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
  model_pack.py pack --version 2026.12.20-1 --min-shell 0.1.3 \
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
import re
import shutil
import stat
import sys
import tempfile
import unicodedata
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
# Basic model I/O contract (sync: Detector/DepthEstimator
# validateInterface + ci/verify_models.py IO_EXPECT). Both
# models take exactly one required image input named "image"
# detector 640x640 / depth 768x768; detector outputs coordinates +
# confidence, depth exactly one multiArray output (any name).
# Checked dependency-free by parsing the CoreML spec protobuf
# (model.mlmodel field 2 = description, inputs field 1,
# outputs field 10) so a wrong-imgsz / swapped / renamed
# model is refused at pack/verify time, not on device.
MODEL_INPUT_SIDES = {"detector": 640, "depth": 768}
# FeatureType oneof field numbers in the CoreML spec proto.
_FT_DOUBLE = 2
_FT_IMAGE = 4
_FT_MULTI_ARRAY = 5
_FT_IS_OPTIONAL = 1000
# Model oneof / NMS layer field numbers (CoreML spec proto):
# Model.pipeline=202, Pipeline.models=1,
# Model.nonMaximumSuppression=610; NMS params:
# iouThreshold=110, confidenceThreshold=111 (double),
# iouThresholdInputFeatureName=202,
# confidenceThresholdInputFeatureName=203,
# confidenceOutputFeatureName=210,
# coordinatesOutputFeatureName=211.
_MODEL_PIPELINE = 202
_MODEL_NMS = 610
# NMS contract: baked-in defaults fixed iou=0.5/conf=0.25.
NMS_WANT_DEFAULTS = {"iouThreshold": 0.5,
                     "confidenceThreshold": 0.25}
# ArrayFeatureType.ArrayDataType float values
# (MLMultiArrayDataType: 0x10000 | bits).
_FLOAT_ARRAY_TYPES = {0x10000 | 16, 0x10000 | 32, 0x10000 | 64}


COCO_CLASS_LABELS = [
    "person", "bicycle", "car", "motorcycle", "airplane", "bus",
    "train", "truck", "boat", "traffic light", "fire hydrant",
    "stop sign", "parking meter", "bench", "bird", "cat", "dog",
    "horse", "sheep", "cow", "elephant", "bear", "zebra",
    "giraffe", "backpack", "umbrella", "handbag", "tie",
    "suitcase", "frisbee", "skis", "snowboard", "sports ball",
    "kite", "baseball bat", "baseball glove", "skateboard",
    "surfboard", "tennis racket", "bottle", "wine glass", "cup",
    "fork", "knife", "spoon", "bowl", "banana", "apple",
    "sandwich", "orange", "broccoli", "carrot", "hot dog",
    "pizza", "donut", "cake", "chair", "couch", "potted plant",
    "bed", "dining table", "toilet", "tv", "laptop", "mouse",
    "remote", "keyboard", "cell phone", "microwave", "oven",
    "toaster", "sink", "refrigerator", "book", "clock", "vase",
    "scissors", "teddy bear", "hair drier", "toothbrush",
]


def canonical_label(label: str) -> str:
    """Mirror Detector.canonicalLabel: trim + NFC + lower."""
    return unicodedata.normalize(
        "NFC", label.strip().lower()).strip()


def class_labels_canonical_ok(labels) -> bool:
    canon = [canonical_label(v) for v in labels]
    return canon == COCO_CLASS_LABELS \
        and len(set(canon)) == len(canon)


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


def _proto_varint(data: bytes, pos: int):
    result = 0
    for shift in range(0, 70, 7):
        if pos >= len(data):
            raise ValueError("truncated varint")
        byte = data[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            if result >= 1 << 64:
                raise ValueError("varint overflow")
            return result, pos
    raise ValueError("varint too long")


def _proto_fields(data: bytes):
    """Strict protobuf wire parse -> [(field, wire, value)].

    value is int for wire 0, bytes otherwise. Only used on the
    spec description subtree; large pipeline fields at the top
    level are skipped by length, never recursed into.
    """
    fields = []
    pos = 0
    while pos < len(data):
        if len(fields) > 100000:
            raise ValueError("too many protobuf fields")
        tag, pos = _proto_varint(data, pos)
        number, wire = tag >> 3, tag & 7
        if number == 0:
            raise ValueError("protobuf field number 0")
        if wire == 0:
            value, pos = _proto_varint(data, pos)
        elif wire == 2:
            length, pos = _proto_varint(data, pos)
            if length > len(data) - pos:
                raise ValueError("truncated length-delimited field")
            value = data[pos:pos + length]
            pos += length
        elif wire == 5:
            value = data[pos:pos + 4]
            if len(value) != 4:
                raise ValueError("truncated 32-bit field")
            pos += 4
        elif wire == 1:
            value = data[pos:pos + 8]
            if len(value) != 8:
                raise ValueError("truncated 64-bit field")
            pos += 8
        else:
            raise ValueError(f"unsupported protobuf wire type {wire}")
        fields.append((number, wire, value))
    return fields


def _signed(value: int) -> int:
    return value - (1 << 64) if value >= 1 << 63 else value


def _feature_description(data: bytes):
    """-> (name, type_fields, is_optional) or raise ValueError."""
    name = None
    type_msgs = []
    for number, wire, value in _proto_fields(data):
        if number == 1 and wire == 2:
            name = value.decode("utf-8")
        elif number == 3 and wire == 2:
            type_msgs.append(value)
    if not name:
        raise ValueError("feature without a name")
    if len(type_msgs) != 1:
        raise ValueError(f"feature {name!r} has no single type")
    type_fields = _proto_fields(type_msgs[0])
    is_optional = any(
        n == _FT_IS_OPTIONAL and w == 0 and v == 1
        for n, w, v in type_fields)
    return name, type_fields, is_optional


def _feature_kind(type_fields):
    kinds = [n for n, _w, _v in type_fields if n != _FT_IS_OPTIONAL]
    return kinds[0] if len(kinds) == 1 else None


def _image_size(type_fields):
    for number, wire, value in type_fields:
        if number == _FT_IMAGE and wire == 2:
            dims = {n: v for n, w, v in _proto_fields(value)
                    if w == 0}
            return dims.get(1), dims.get(2)
    return None, None


def _multi_array_shape(type_fields):
    """-> (shape list or None, data_type or None)."""
    for number, wire, value in type_fields:
        if number == _FT_MULTI_ARRAY and wire == 2:
            shape = []
            data_type = None
            for n, w, v in _proto_fields(value):
                if n == 1 and w == 2:  # packed repeated int64
                    pos = 0
                    while pos < len(v):
                        dim, pos = _proto_varint(v, pos)
                        shape.append(_signed(dim))
                elif n == 1 and w == 0:
                    shape.append(_signed(v))
                elif n == 2 and w == 0:
                    data_type = v
            return shape, data_type
    return None, None


def _nms_errors(data: bytes, label: str):
    """Exact NMS contract by raw proto parse: spec must be
    a pipeline with exactly one nonMaximumSuppression
    layer, iou/confidence feature names exactly
    iouThreshold/confidenceThreshold, baked-in defaults
    exactly iou=0.5/conf=0.25, output names exactly
    coordinates/confidence. Any mismatch refuses
    pack/sign/verify (Vision path cannot fill thresholds
    at runtime, so the packaged proto is the evidence)."""
    import struct
    try:
        pipelines = [v for n, w, v in _proto_fields(data)
                     if n == _MODEL_PIPELINE and w == 2]
        if len(pipelines) != 1:
            return [f"{label}: expected pipeline spec with "
                    f"baked-in NMS, found {len(pipelines)} "
                    "pipeline fields"]
        layers = []
        for n, w, sub in _proto_fields(pipelines[0]):
            if n != 1 or w != 2:
                continue
            for sn, sw, sv in _proto_fields(sub):
                if sn == _MODEL_NMS and sw == 2:
                    layers.append(sv)
        if len(layers) != 1:
            return [f"{label}: expected exactly 1 "
                    f"nonMaximumSuppression layer, found "
                    f"{len(layers)}"]
        doubles = {}
        names = {}
        for n, w, v in _proto_fields(layers[0]):
            if w == 1 and n in (110, 111):
                doubles[n] = struct.unpack("<d", v)[0]
            elif w == 2 and n in (202, 203, 210, 211):
                names[n] = v.decode("utf-8")
    except Exception as exc:
        return [f"{label}: cannot parse NMS pipeline: {exc}"]
    defaults = {names.get(202): doubles.get(110),
                names.get(203): doubles.get(111)}
    errors = []
    if defaults != NMS_WANT_DEFAULTS:
        errors.append(
            f"{label}: NMS threshold defaults {defaults}, "
            f"expected exactly {NMS_WANT_DEFAULTS} "
            "(iou=0.5/conf=0.25 contract)")
    outputs = {names.get(210), names.get(211)}
    if outputs != {"coordinates", "confidence"}:
        errors.append(
            f"{label}: NMS output feature names "
            f"{sorted(map(str, outputs))}, expected exactly "
            "['confidence', 'coordinates']")
    return errors


def _package_manifest_errors(manifest_path: Path, label: str):
    """.mlpackage/Manifest.json structure (root model +
    weights entries CoreML expects)."""
    try:
        raw = hotupdate._read_bounded(
            manifest_path, 1024 * 1024, f"{label} Manifest.json")
        def no_dupes(pairs):
            obj = {}
            for key, val in pairs:
                if key in obj:
                    raise ValueError(f"duplicate key {key!r}")
                obj[key] = val
            return obj
        doc = json.loads(raw.decode("utf-8"),
                         object_pairs_hook=no_dupes)
    except SystemExit:
        raise
    except Exception as exc:
        return [f"{label}: Manifest.json unparseable: {exc}"]
    errors = []
    if not isinstance(doc, dict):
        return [f"{label}: Manifest.json is not an object"]
    if doc.get("fileFormatVersion") != "1.0.0":
        errors.append(
            f"{label}: Manifest.json fileFormatVersion "
            f"{doc.get('fileFormatVersion')!r}, expected '1.0.0'")
    entries = doc.get("itemInfoEntries")
    if not isinstance(entries, dict) or not entries:
        errors.append(
            f"{label}: Manifest.json itemInfoEntries missing")
        return errors
    paths = {}
    for entry in entries.values():
        if isinstance(entry, dict):
            paths[entry.get("path")] = entry
    if set(paths) != {"com.apple.CoreML/model.mlmodel",
                      "com.apple.CoreML/weights"}:
        errors.append(
            f"{label}: Manifest.json entries must be exactly "
            f"model.mlmodel + weights, found {sorted(map(str, paths))}")
    root = entries.get(doc.get("rootModelIdentifier"))
    if not isinstance(root, dict) or root.get("path") != \
            "com.apple.CoreML/model.mlmodel":
        errors.append(
            f"{label}: Manifest.json rootModelIdentifier does "
            "not point at com.apple.CoreML/model.mlmodel")
    return errors


def _model_io_errors(manifest_path: Path, mlmodel_path: Path,
                     weight_size: int, kind: str, label: str):
    """Basic I/O check: Manifest structure + spec input/output
    names, image imgsz by kind, output kinds/shapes, and for
    the detector the exact NMS contract (pipeline defaults
    iou=0.5/conf=0.25 + feature names, threshold inputs
    present/optional/double). Returns a list of errors
    (empty = ok). Full interface validation (class labels,
    smoke inference) remains ci/verify_model_io.swift +
    on-device load smoke."""
    errors = _package_manifest_errors(manifest_path, label)
    if weight_size <= 0:
        errors.append(f"{label}: weights/weight.bin is empty")
    try:
        data = hotupdate._read_bounded(
            mlmodel_path, hotupdate.MAX_FILE_BYTES,
            f"{label} model.mlmodel")
        descriptions = [v for n, w, v in _proto_fields(data)
                        if n == 2 and w == 2]
        if len(descriptions) != 1:
            raise ValueError(
                f"expected exactly 1 spec description, "
                f"found {len(descriptions)}")
        inputs = []
        outputs = []
        for number, wire, value in _proto_fields(descriptions[0]):
            if wire != 2:
                continue
            if number == 1:
                inputs.append(_feature_description(value))
            elif number == 10:
                outputs.append(_feature_description(value))
    except SystemExit:
        raise
    except Exception as exc:
        return errors + [f"{label}: model.mlmodel spec "
                         f"unparseable: {exc}"]
    # Inputs: exactly one required image named "image" (detector 640 / depth 768);
    # detector may add optional iou/confidence thresholds only.
    image_inputs = [(name, tf) for name, tf, _o in inputs
                    if _feature_kind(tf) == _FT_IMAGE]
    if len(image_inputs) != 1 or image_inputs[0][0] != "image":
        errors.append(
            f"{label}: expected exactly one image input named "
            f"'image', inputs={sorted(n for n, _t, _o in inputs)}")
    else:
        width, height = _image_size(image_inputs[0][1])
        side = MODEL_INPUT_SIDES[kind]
        if (width, height) != (side, side):
            errors.append(
                f"{label}: image input is {width}x{height}, "
                f"expected {side}x{side} "
                "(wrong imgsz?)")
    allowed_optional = {"iouThreshold", "confidenceThreshold"} \
        if kind == "detector" else set()
    for name, type_fields, is_optional in inputs:
        if _feature_kind(type_fields) == _FT_IMAGE:
            if is_optional:
                errors.append(
                    f"{label}: image input must not be optional")
            continue
        if name not in allowed_optional or not is_optional:
            errors.append(
                f"{label}: unexpected/required non-image input "
                f"{name!r} (app never fills it)")
    if kind == "detector":
        # NMS threshold inputs must both exist, be optional
        # and double-typed (bundled/dist verified double+
        # optional); input set exactly image + thresholds.
        by_name = {name: (tf, opt) for name, tf, opt in inputs}
        if set(by_name) != {"image", "iouThreshold",
                            "confidenceThreshold"}:
            errors.append(
                f"{label}: inputs {sorted(by_name)}, expected "
                "exactly [confidenceThreshold, image, "
                "iouThreshold]")
        for thr in ("iouThreshold", "confidenceThreshold"):
            if thr not in by_name:
                errors.append(
                    f"{label}: NMS input {thr!r} missing")
            else:
                tf, opt = by_name[thr]
                if _feature_kind(tf) != _FT_DOUBLE or not opt:
                    errors.append(
                        f"{label}: NMS input {thr!r} must be "
                        "optional double")
        errors += _nms_errors(data, label)
        errors += _detector_label_errors(data, label)
    # Outputs.
    out_names = [name for name, _t, _o in outputs]
    if kind == "detector":
        if sorted(out_names) != ["confidence", "coordinates"]:
            errors.append(
                f"{label}: outputs must be exactly coordinates "
                f"+ confidence, found {sorted(out_names)}")
    elif len(outputs) != 1:
        errors.append(
            f"{label}: expected exactly one output, "
            f"found {sorted(out_names)}")
    for name, type_fields, _o in outputs:
        if _feature_kind(type_fields) != _FT_MULTI_ARRAY:
            errors.append(
                f"{label}: output {name!r} is not multiArray")
            continue
        shape, data_type = _multi_array_shape(type_fields)
        if data_type not in _FLOAT_ARRAY_TYPES:
            errors.append(
                f"{label}: output {name!r} dataType "
                f"{data_type} is not float")
        if kind == "depth" and shape:
            if not 2 <= len(shape) <= 4 or any(
                    d not in (1, -1) for d in shape[:-2]) or any(
                    d not in (MODEL_INPUT_SIDES["depth"], -1)
                    for d in shape[-2:]):
                errors.append(
                    f"{label}: depth output shape {shape}, "
                    f"expected [.., {MODEL_INPUT_SIDES['depth']}, "
                    f"{MODEL_INPUT_SIDES['depth']}] (wrong imgsz?)")
    return errors


def _detector_label_errors(data: bytes, label: str):
    """Detector classLabels/names must canonicalize to
    COCO-80 in order (mirror Detector.canonicalLabel);
    non-canonical labels are normalized, duplicates or
    wrong order refuse pack/verify."""
    strings = [m.group(0).decode("utf-8", "ignore")
               for m in re.finditer(rb"[\x20-\x7e]{2,}", data)]
    canon = [canonical_label(v) for v in strings]
    for i in range(len(canon) - 79):
        if canon[i:i + 80] == COCO_CLASS_LABELS:
            return []
    for text in strings:
        pairs = re.findall(r"(\d+)\s*:\s*'([^']*)'", text)
        if [int(k) for k, _ in pairs] == list(range(80)) \
                and class_labels_canonical_ok(
                    [v for _, v in pairs]):
            return []
    return [f"{label}: classLabels/names not COCO-80 in "
            "canonical order; Detector would reject"]


def _enforce_model_io(errors, test_key: bool) -> None:
    """Real-key pack/verify: I/O errors are fatal. Test-key
    packs can never activate on device (shell trust anchor
    rejects test keys), so self-test placeholder models only
    warn -- loudly, never silently."""
    if not errors:
        return
    if test_key:
        for error in errors:
            print(f"WARNING: model I/O (test key, placeholder "
                  f"models allowed): {error}", file=sys.stderr)
        return
    for error in errors:
        print(f"model I/O: {error}", file=sys.stderr)
    die("model I/O check failed; refusing to pack/verify a "
        "model the shell would reject on device")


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
    hotupdate.check_version_floor(args.version, ui_pack=False)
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
    # Basic I/O check before signing (Manifest structure,
    # image imgsz by kind, input/output names/kinds): a swapped
    # or wrong-imgsz model must die here, not on device.
    io_errors = []
    for pkg, kind, label in (
            (detector, "detector", "detector .mlpackage"),
            (depth, "depth", "depth .mlpackage")):
        io_errors += _model_io_errors(
            pkg / "Manifest.json",
            pkg / "Data/com.apple.CoreML/model.mlmodel",
            (pkg / "Data/com.apple.CoreML/weights/weight.bin")
            .stat().st_size, kind, label)

    seed = hotupdate._load_seed(args)
    derived_pub = ed25519.public_key(seed)
    test_key = seed == hotupdate.TEST_SEED \
        or derived_pub in hotupdate.TEST_PUBLIC_KEYS
    if test_key:
        hotupdate._require_test_key_flags(args, "signing key")
    _enforce_model_io(io_errors, test_key)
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
    # The manifest verified here must be byte-identical to the
    # model-manifest.json inside the assets dir -- that copy is
    # what gets published/fetched, so verifying a different
    # (even semantically equal) file proves nothing about the
    # published bytes.
    if hotupdate._read_bounded(
            args.manifest, hotupdate.MAX_MANIFEST_BYTES,
            "manifest") != hotupdate._read_bounded(
                assets / "model-manifest.json",
                hotupdate.MAX_MANIFEST_BYTES,
                "assets model-manifest.json"):
        die("--manifest and assets-dir/model-manifest.json are "
            "not byte-identical (verify the exact manifest that "
            "will be published; re-copy it, do not hand-edit "
            "either)")
    for f in manifest["files"]:
        p = assets / asset_name(f["path"])
        digest, size = hotupdate._hash_file(p)
        if size != f["size"] or digest != f["sha256"]:
            die(f"size/sha256 mismatch: {f['path']}")
        hotupdate._check_payload(p, f["path"], size)
    # Same basic I/O check on the flat assets (post-hash, so
    # what is checked is exactly what would be published).
    sizes = {f["path"]: f["size"] for f in manifest["files"]}
    io_errors = []
    for pkg, kind, label in (
            ("YOLO26n.mlpackage", "detector", "detector .mlpackage"),
            ("YOLO26nDepth.mlpackage", "depth",
             "depth .mlpackage")):
        base = f"model/{pkg}"
        io_errors += _model_io_errors(
            assets / asset_name(f"{base}/Manifest.json"),
            assets / asset_name(
                f"{base}/Data/com.apple.CoreML/model.mlmodel"),
            sizes[f"{base}/Data/com.apple.CoreML/weights/"
                  "weight.bin"], kind, label)
    _enforce_model_io(io_errors, pub in hotupdate.TEST_PUBLIC_KEYS)
    print(f"model files ok ({len(manifest['files'])})")
    print(f"version {manifest['version']} "
          f"minShell {manifest['minShellVersion']}")


def _add_key_flags(p, verify_side: bool = False) -> None:
    if not verify_side:
        p.add_argument("--key", help="seed.b64 path (0600 in a "
                                     "0700 directory, outside repo)")
        p.add_argument("--seed-stdin", action="store_true",
                       help="read seed.b64 base64 from stdin pipe "
                            "(encrypted-at-rest workflow)")
        p.add_argument("--seed-fd", type=int, default=None,
                       help="read seed.b64 base64 from inherited fd N")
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
