#!/usr/bin/env python3
"""YOLO26n 偵測 + YOLO26n-depth → CoreML（.mlpackage）。

自用情境（AGPL 不散布不觸發；上架須換 Apache-2.0 模型，見授權文件）。
- 偵測：yolo26n.pt，imgsz 640（定案；舊 416 模型被 Swift/CI
  契約 fail-closed 拒載），nms=True 烘進模型 → Vision
  VNRecognizedObjectObservation 直接可用（Detector.swift）。
- 深度：yolo26n-depth.pt，imgsz 768（官方訓練/建議尺寸：
  有效內容 432×768、細柱/落差邊緣解析度優先；像素量為 416
  的約 3.41 倍，排程降為 nominal 約 1.4Hz＋推論耗時自適應、
  圖齡上限 1.2s，不可維持 416 的 2.5Hz 背靠背節奏），輸出
  公尺深度圖（DepthEstimator.swift）。舊 416 深度模型同樣
  被契約 fail-closed 拒載。

版本必須鎖定（見 ci/requirements-coreml.txt）：未鎖版時 pip 裝最新
torch（2.16）超出 coremltools 9.0 支援範圍，轉換在 coremltools _cast
丟 TypeError: only 0-dimensional arrays can be converted to Python scalars。
2026-12-19 本機實測成功組合：Python 3.12.3 / ultralytics 8.4.249 /
coremltools 9.0 / numpy 2.3.5 / torch 2.7.0（coremltools 官方測試最新版）/
torchvision 0.22.0。torch 2.9.1 亦可轉但 coremltools 明示未測試，不採用。

權重：--detect-weights / --depth-weights 可給本機路徑；預設依
ci/weights.lock.json 的固定 release URL 下載，下載後先驗 SHA-256+size
才交給 ultralytics 載入（.pt 是 pickle，未驗證的檔案不載入）。
禁止交由 ultralytics 自動下載：它抓 latest release，權重會悄悄換版，
且下載內容無雜湊把關。本機路徑同樣驗雜湊（檔名須對應 lock 條目）。
轉換先進暫存目錄、以 verify_models.verify_io() 斷言 I/O 介面，
通過才整批換入 --out；中途失敗不留半套模型蓋掉 bundled 模型。
"""
import argparse
import hashlib
import json
import shutil
import sys
import tempfile
import urllib.parse
import urllib.request
from pathlib import Path

CI_DIR = Path(__file__).resolve().parent
WEIGHTS_LOCK = CI_DIR / "weights.lock.json"

# 與 ci/requirements-coreml.txt 一致；版本不符直接失敗，避免 CI 又裝到
# 不相容組合後在 _cast 深處爆掉、難以判讀。
PINNED = {
    "ultralytics": "8.4.249",
    "coremltools": "9.0",
    "numpy": "2.3.5",
    "torch": "2.7.0",
    "torchvision": "0.22.0",
}


def check_versions() -> None:
    import importlib.metadata as md

    bad = []
    for pkg, want in PINNED.items():
        try:
            got = md.version(pkg).split("+")[0]  # 去掉 +cpu 等 local version
        except md.PackageNotFoundError:
            got = "(未安裝)"
        print(f"[ver] {pkg}=={got} (pinned {want})")
        if got != want:
            bad.append(f"{pkg}=={got} != {want}")
    if bad:
        raise SystemExit(
            "版本不符，請先 pip install -r ci/requirements-coreml.txt：\n  "
            + "\n  ".join(bad)
        )


def dir_size(path: Path) -> int:
    return sum(f.stat().st_size for f in path.rglob("*") if f.is_file())


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def load_lock() -> dict:
    """讀 weights lock 並嚴格驗格式（URL+hash+size 缺一不可）。

    lock 被改壞/改成浮動 URL 時在此 fail，不等下載後才發現；
    恰兩條權重（detect/depth），多一條少一條都代表 lock 與
    轉換契約漂移。
    """
    import re

    lock = json.loads(WEIGHTS_LOCK.read_text())
    entries = {k: v for k, v in lock.items() if not k.startswith("_")}
    if set(entries) != {"yolo26n.pt", "yolo26n-depth.pt"}:
        raise SystemExit(
            f"::error::ci/weights.lock.json entries "
            f"{sorted(entries)}, expected exactly yolo26n.pt + "
            "yolo26n-depth.pt")
    for name, entry in entries.items():
        url = entry.get("url", "")
        if not url.startswith(
                "https://github.com/ultralytics/assets/releases/") \
                or name not in url:
            raise SystemExit(
                f"::error::weights lock {name} url not a pinned "
                f"GitHub release asset: {url!r}")
        if not re.fullmatch(r"[0-9a-f]{64}", entry.get("sha256", "")):
            raise SystemExit(
                f"::error::weights lock {name} sha256 malformed")
        if not isinstance(entry.get("size"), int) \
                or entry["size"] <= 0:
            raise SystemExit(
                f"::error::weights lock {name} size invalid")
    return entries


def verify_weights_file(path: Path, entry: dict) -> None:
    size = path.stat().st_size
    digest = sha256_file(path)
    if size != entry["size"] or digest != entry["sha256"]:
        raise SystemExit(
            f"::error::weights hash mismatch for {path}: "
            f"size={size} sha256={digest}, expected size={entry['size']} "
            f"sha256={entry['sha256']} (ci/weights.lock.json). "
            "Refusing to load unverified .pt (pickle).")
    print(f"[weights] {path} verified sha256={digest[:16]}… size={size}")


def resolve_weights(arg: str, lock: dict, download_dir: Path) -> Path:
    """回傳已驗雜湊的本機權重路徑。arg 是既有檔案就驗它；否則視為
    lock 內的檔名，依固定 URL 下載到 download_dir 後驗雜湊。"""
    path = Path(arg)
    entry = lock.get(path.name)
    if entry is None:
        raise SystemExit(
            f"::error::{arg}: no entry in ci/weights.lock.json; "
            "add the pinned URL+sha256 there first (no unpinned weights).")
    if path.is_file():
        verify_weights_file(path, entry)
        return path
    url = entry["url"]
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or parsed.hostname != "github.com":
        raise SystemExit(
            f"::error::weights URL must be https://github.com/...: {url}")
    download_dir.mkdir(parents=True, exist_ok=True)
    dest = download_dir / path.name
    print(f"[weights] downloading {url} -> {dest}")
    tmp = dest.with_suffix(dest.suffix + ".part")
    # 串流下載並封頂（lock size + 1MB 餘裕）：伺服器/重導向異常時
    # 不把 runner 磁碟灌爆；最終 URL 仍須在 github.com 網域族
    # （release asset 會 302 到 objects.githubusercontent.com，允許）。
    limit = int(entry["size"]) + (1 << 20)
    written = 0
    with urllib.request.urlopen(url, timeout=300) as resp, \
            tmp.open("wb") as fh:
        final_host = urllib.parse.urlparse(resp.geturl()).hostname or ""
        if not (final_host == "github.com"
                or final_host.endswith(".githubusercontent.com")):
            tmp.unlink(missing_ok=True)
            raise SystemExit(
                f"::error::weights download redirected off GitHub: "
                f"{resp.geturl()}")
        while True:
            chunk = resp.read(1 << 20)
            if not chunk:
                break
            written += len(chunk)
            if written > limit:
                tmp.unlink(missing_ok=True)
                raise SystemExit(
                    f"::error::weights download exceeds locked size "
                    f"({written} > {limit}): {url}")
            fh.write(chunk)
    try:
        verify_weights_file(tmp, entry)  # 不符就丟棄，絕不載入
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
    tmp.replace(dest)
    return dest


def export(weights: str, imgsz: int, out_dir: Path, dest_name: str, nms: bool = False) -> Path:
    from ultralytics import YOLO

    model = YOLO(weights)
    kwargs = dict(format="coreml", imgsz=imgsz, quantize=16)  # FP16，ANE 友善
    if nms:
        kwargs["nms"] = True
    exported = Path(model.export(**kwargs))
    dest = out_dir / dest_name
    if dest.resolve() != exported.resolve():
        if dest.exists():
            shutil.rmtree(dest) if dest.is_dir() else dest.unlink()
        shutil.move(str(exported), dest)
    if not (dest / "Manifest.json").is_file():
        raise SystemExit(f"匯出產物不完整，缺 Manifest.json：{dest}")
    print(f"[ok] {weights} imgsz={imgsz} -> {dest} ({dir_size(dest)} bytes)")
    return dest


def mark_nms_thresholds_optional(pkg: Path) -> None:
    """把偵測模型 iouThreshold/confidenceThreshold 標為 optional。

    ultralytics 的 NMS pipeline 匯出漏設 FeatureType.isOptional
    （兩路輸入描述只寫 "(optional) ... override (default: ...)"，
    NMS 層本身帶預設值 iou=0.5/conf=0.25，實測 bundled 模型
    pipeline.models[].nonMaximumSuppression）。proto 上不標
    optional，Swift 端 Detector.validateInterface 與
    ci/verify_model_io.swift 的「非 image 輸入須 optional」契約
    就會拒載、ci/verify_models.py 也會判必填輸入。就地改
    model.mlmodel proto 這兩個欄位（權重 weight.bin 與
    Manifest.json 不動，Manifest 不含雜湊）；改前精確
    斷言 NMS 契約（pipeline 恰一個 nonMaximumSuppression、
    iou/confidence feature 名稱恰 iouThreshold/
    confidenceThreshold、烘入預設值恰 iou=0.5/conf=0.25、
    輸出名稱恰 coordinates/confidence、兩路 double 輸入
    恰各一），不符拒絕轉換，不猜、不放寬。
    """
    from coremltools.proto import Model_pb2

    mlmodel = pkg / "Data" / "com.apple.CoreML" / "model.mlmodel"
    spec = Model_pb2.Model()
    spec.ParseFromString(mlmodel.read_bytes())
    if spec.WhichOneof("Type") != "pipeline":
        raise SystemExit(
            f"::error::{pkg}: expected pipeline spec with NMS, "
            f"got {spec.WhichOneof('Type')!r}")
    nms_layers = [sub.nonMaximumSuppression
                  for sub in spec.pipeline.models
                  if sub.WhichOneof("Type")
                  == "nonMaximumSuppression"]
    if len(nms_layers) != 1:
        raise SystemExit(
            f"::error::{pkg}: expected exactly 1 "
            f"nonMaximumSuppression layer, found "
            f"{len(nms_layers)}; refusing conversion")
    nms = nms_layers[0]
    # NMS 契約固定 iou=0.5/conf=0.25：feature 名稱與
    # 烘入預設值精確斷言（0.5/0.25 為二進位精確值，
    # proto double 逐值相等），不符拒絕轉換。
    nms_defaults = {
        nms.iouThresholdInputFeatureName: nms.iouThreshold,
        nms.confidenceThresholdInputFeatureName:
            nms.confidenceThreshold,
    }
    want_defaults = {"iouThreshold": 0.5,
                     "confidenceThreshold": 0.25}
    if nms_defaults != want_defaults:
        raise SystemExit(
            f"::error::{pkg}: NMS threshold contract violated: "
            f"defaults {nms_defaults}, expected exactly "
            f"{want_defaults}; refusing conversion")
    nms_outputs = {
        nms.coordinatesOutputFeatureName,
        nms.confidenceOutputFeatureName,
    }
    if nms_outputs != {"coordinates", "confidence"}:
        raise SystemExit(
            f"::error::{pkg}: NMS output feature names "
            f"{sorted(nms_outputs)}, expected exactly "
            "['confidence', 'coordinates']; refusing conversion")
    want = {"iouThreshold", "confidenceThreshold"}
    marked = []
    for feat in spec.description.input:
        if feat.name in want:
            if feat.type.WhichOneof("Type") != "doubleType":
                raise SystemExit(
                    f"::error::{pkg}: input {feat.name!r} is "
                    f"{feat.type.WhichOneof('Type')!r}, expected doubleType")
            feat.type.isOptional = True
            marked.append(feat.name)
    if sorted(marked) != sorted(want):
        raise SystemExit(
            f"::error::{pkg}: threshold inputs found {sorted(marked)}, "
            f"expected {sorted(want)}")
    tmp = mlmodel.with_suffix(".mlmodel.part")
    tmp.write_bytes(spec.SerializeToString())
    tmp.replace(mlmodel)
    print(f"[ok] {pkg}: iouThreshold/confidenceThreshold marked "
          f"optional (NMS defaults {nms_defaults})")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="Models")
    ap.add_argument("--detect-weights", default="yolo26n.pt")
    ap.add_argument("--depth-weights", default="yolo26n-depth.pt")
    ap.add_argument("--detect-imgsz", type=int, default=640)
    ap.add_argument("--depth-imgsz", type=int, default=768)
    args = ap.parse_args()
    # imgsz 是 Swift 端契約（Detector 640 / DepthEstimator 768），
    # 不是可調參數：改了產出的模型會被 I/O 驗證擋下、或更糟在
    # 真機上以錯尺寸推論。要改尺寸須先改 Swift 端與驗證器契約。
    if args.detect_imgsz != 640 or args.depth_imgsz != 768:
        raise SystemExit(
            f"::error::imgsz locked to detect=640 depth=768 "
            f"(got {args.detect_imgsz}/{args.depth_imgsz}); change the "
            "Swift-side contract and ci/verify_models.py first")

    check_versions()
    lock = load_lock()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    # 先把兩顆權重都下載+驗雜湊，才開始轉換（任一不符整批失敗，
    # 不產出半套模型）。下載目錄與 out 同層，避免污染 Models/。
    download_dir = out.resolve().parent / ".weights-download"
    detect = resolve_weights(args.detect_weights, lock, download_dir)
    depth = resolve_weights(args.depth_weights, lock, download_dir)
    # 先轉到暫存目錄、I/O 驗證通過後才整批換入 out：中途失敗不留
    # 半套/損壞模型在 Models/（否則下次 CI 分流會把 partial bundle
    # 當損壞事件 fail，且本機 bundled 模型已被蓋掉救不回）。
    with tempfile.TemporaryDirectory(
            prefix=".convert-staging-", dir=out.resolve().parent) as td:
        staging = Path(td)
        export(str(detect), args.detect_imgsz, staging,
               "YOLO26n.mlpackage", nms=True)
        mark_nms_thresholds_optional(staging / "YOLO26n.mlpackage")
        export(str(depth), args.depth_imgsz, staging,
               "YOLO26nDepth.mlpackage")
        # I/O 介面斷言驗實際產出目錄（--out 非預設也驗，不跳過）。
        sys.path.insert(0, str(CI_DIR))
        import verify_models
        errors = verify_models.verify_io(staging, only={"YOLO26n.mlpackage", "YOLO26nDepth.mlpackage"})
        if errors:
            for err in errors:
                print(f"::error::model I/O: {err}")
            return 1
        print("[io] converted models pass I/O verification")
        # 整批換入須可回滾：先把舊模型移到備份、兩顆都到位才刪備份；
        # 第二顆 move 失敗時還原舊模型，不留半套（半套會觸發 CI
        # partial-bundle fail 且本機 bundled 模型已遺失）。
        names = ("YOLO26n.mlpackage", "YOLO26nDepth.mlpackage")
        backups = {}
        try:
            for name in names:
                dest = out / name
                if dest.exists() or dest.is_symlink():
                    backup = staging / (name + ".old")
                    shutil.move(str(dest), str(backup))
                    backups[name] = backup
            for name in names:
                shutil.move(str(staging / name), str(out / name))
                print(f"[ok] installed {out / name} "
                      f"({dir_size(out / name)} bytes)")
        except BaseException:
            for name in names:
                dest = out / name
                if dest.exists() or dest.is_symlink():
                    shutil.rmtree(dest) if dest.is_dir() \
                        and not dest.is_symlink() else dest.unlink()
                if name in backups:
                    shutil.move(str(backups[name]), str(dest))
            raise
    return 0


if __name__ == "__main__":
    sys.exit(main())
