#!/usr/bin/env python3
"""YOLO26n 偵測 + YOLO26n-depth → CoreML（.mlpackage），CI macOS runner 上跑。

自用情境（AGPL 不散布不觸發；上架須換 Apache-2.0 模型，見授權文件）。
- 偵測：yolo26n.pt，imgsz 416，nms=True 烘進模型 → Vision
  VNRecognizedObjectObservation 直接可用（Detector.swift）。
- 深度：yolo26n-depth.pt，imgsz 640，輸出公尺深度圖（DepthEstimator.swift）。
權重由 ultralytics 自動下載官方 release；施工時建議釘 ultralytics 版本
並驗證權重 SHA-256（本機已驗：見 workspace/pedestrian-model/yolo26/README.md）。
"""
import argparse
import shutil
import sys
from pathlib import Path


def export(weights: str, imgsz: int, out_dir: Path, dest_name: str, nms: bool = False) -> Path:
    from ultralytics import YOLO

    model = YOLO(weights)
    kwargs = dict(format="coreml", imgsz=imgsz, half=True)  # FP16，ANE 友善
    if nms:
        kwargs["nms"] = True
    exported = Path(model.export(**kwargs))
    dest = out_dir / dest_name
    if dest.exists():
        shutil.rmtree(dest) if dest.is_dir() else dest.unlink()
    shutil.move(str(exported), dest)
    print(f"[ok] {weights} imgsz={imgsz} -> {dest}")
    return dest


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="Models")
    ap.add_argument("--detect-imgsz", type=int, default=416)
    ap.add_argument("--depth-imgsz", type=int, default=640)
    args = ap.parse_args()

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    export("yolo26n.pt", args.detect_imgsz, out, "YOLO26n.mlpackage", nms=True)
    export("yolo26n-depth.pt", args.depth_imgsz, out, "YOLO26nDepth.mlpackage")
    return 0


if __name__ == "__main__":
    sys.exit(main())
