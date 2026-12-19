#!/usr/bin/env python3
"""YOLO26n 偵測 + YOLO26n-depth → CoreML（.mlpackage）。

自用情境（AGPL 不散布不觸發；上架須換 Apache-2.0 模型，見授權文件）。
- 偵測：yolo26n.pt，imgsz 416，nms=True 烘進模型 → Vision
  VNRecognizedObjectObservation 直接可用（Detector.swift）。
- 深度：yolo26n-depth.pt，imgsz 640，輸出公尺深度圖（DepthEstimator.swift）。

版本必須鎖定（見 ci/requirements-coreml.txt）：未鎖版時 pip 裝最新
torch（2.16）超出 coremltools 9.0 支援範圍，轉換在 coremltools _cast
丟 TypeError: only 0-dimensional arrays can be converted to Python scalars。
2026-12-19 本機實測成功組合：Python 3.12.3 / ultralytics 8.4.249 /
coremltools 9.0 / numpy 2.3.5 / torch 2.7.0（coremltools 官方測試最新版）/
torchvision 0.22.0。torch 2.9.1 亦可轉但 coremltools 明示未測試，不採用。

權重：--detect-weights / --depth-weights 可給本機路徑；預設檔名交由
ultralytics 自動下載官方 release（本機已驗 SHA-256：
見 workspace/pedestrian-model/yolo26/README.md）。
"""
import argparse
import shutil
import sys
from pathlib import Path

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


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="Models")
    ap.add_argument("--detect-weights", default="yolo26n.pt")
    ap.add_argument("--depth-weights", default="yolo26n-depth.pt")
    ap.add_argument("--detect-imgsz", type=int, default=416)
    ap.add_argument("--depth-imgsz", type=int, default=640)
    args = ap.parse_args()

    check_versions()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    export(args.detect_weights, args.detect_imgsz, out, "YOLO26n.mlpackage", nms=True)
    export(args.depth_weights, args.depth_imgsz, out, "YOLO26nDepth.mlpackage")
    return 0


if __name__ == "__main__":
    sys.exit(main())
