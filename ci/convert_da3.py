#!/usr/bin/env python3
"""Depth Anything 3 Small (DA3-SMALL) -> CoreML 自轉腳本（bundled-only）。

Provenance（釘版，換版須同步本檔常數、THIRD_PARTY_NOTICES.md 與
ci/model_hashes.json，並在同一 commit 說明）：
  - 官方模型：depth-anything/DA3-SMALL（Hugging Face）
  - revision：e08cab65ca0ec38e7826075418411ab90cab4da3
  - model.safetensors：137248940 bytes，
    SHA-256 364492e38a3a06d221ac75da7f6621ada3f2361cd24fde11ba79091e9f40efcf
  - 授權：Apache-2.0（模型卡 license: apache-2.0；見
    THIRD_PARTY_NOTICES.md）。本腳本不下載權重、不接受未驗雜湊的
    權重：--weights 檔案大小/SHA-256 與上列釘版不符即 fail-closed，
    不載入（safetensors 非 pickle，但換版/損壞必須人看，不可悄悄
    轉出另一顆模型冒充釘版）。
  - DA3 程式碼（--da3-src 指向 depth-anything-3 repo 的 src/）不在
    本 repo 內、不由 CI 下載；轉換是本機手動一次性作業，產物
    Models/DepthAnythingV3Small.mlpackage 隨 repo 提交，CI 只逐檔
    驗雜湊 + I/O 契約（ci/verify_models.py），缺席/損壞直接 fail，
    不自動重轉（與 DepthAnythingV2 同為 bundled-only）。

轉換契約（與 Sources/DepthEstimator.swift、ci/verify_models.py
IO_EXPECT 一致，任一面改了三處一起改）：
  - 輸入：image 504x504 RGB，[0,255] 以 scale=1/255 進圖，圖內再做
    ImageNet mean/std 正規化（烘入 Wrapper buffer）。
  - 輸出：恰一路 multiArray `depth_inv`，形狀恰 [1,504,504]，
    值為相對 inverse depth（1/depth，越大越近），**非公尺**；
    進公尺管線前由原生端以地面幾何仿射錨定，永遠降級、不可宣稱
    捲尺校準。寫反方向（直接輸出 depth）會讓近遠顛倒，屬 P0。
  - 精度：FP16（compute_precision=FLOAT16）、mlprogram、
    minimum_deployment_target iOS 18。
  - 固定 504 的兩個折疊（值不變、只為可 trace）：backbone
    bicubic pos-embed 預先內插為 36x36 patches 常數；head UV
    pos-embed（meshgrid）折為 per-shape 常數。RoPE PositionGetter
    的 cartesian_prod 改寫為等值 traceable ops。改輸入尺寸必須
    重跑本腳本，不可只改 Swift 端 letterbox。

權重載入斷言（fail-closed）：
  - safetensors 全部鍵須帶 `model.` 前綴（剝除後載入）。
  - load_state_dict(strict=False) 的 missing 恰為下方
    ALLOWED_MISSING_KEYS 的 aux 6 鍵（head.scratch.output_conv2_aux
    的 1/2/3 分支 weight+bias；官方 checkpoint 未含、推論路徑不
    用，隨機初始化值不進 depth 輸出），多一鍵/少一鍵即 fail；
    unexpected 必須為空。禁止放寬成「missing 任意」——那會把
    架構/權重版本不符悄悄轉成隨機權重模型。

為何 bundled 而非走模型下載通道：下載通道契約恰雙模型
（YOLO26n + YOLO26nDepth，ModelStore/model_pack.py 恰 6 檔），
尚未擴充到四模型；DA3（與 DA2）因此隨 IPA 內建，IPA 約 107MB。
擴充下載通道屬殼+打包工具契約變更，須另案施工，不可只把 DA3
塞進現行雙模型 manifest。

用法（路徑全參數化；預設值僅為 2026-12-20 本機轉換的 /tmp 佈局，
正式重轉請明給四個路徑）：

    python3 ci/convert_da3.py \\
        --da3-src /path/to/depth-anything-3/src \\
        --config /path/to/DA3-SMALL/config.json \\
        --weights /path/to/DA3-SMALL/model.safetensors \\
        --out /tmp/DepthAnythingV3Small.mlpackage

    # 只驗證 PyTorch 端方向/量級、不轉 CoreML（印 inverse 統計）：
    python3 ci/convert_da3.py --da3-src ... --config ... \\
        --weights ... --test img1.jpg img2.jpg

產出後不可直接覆蓋 Models/：先以 ci/verify_models.py 的 I/O 契約
與方向測試（ci/test_depth_direction.py）驗新產物，確認後才換入
Models/ 並重寫 ci/model_hashes.json（verify_models.py --write），
與文件/授權同步同一 commit。本腳本固定 seed（--seed，預設 0）
並印出 Python/torch/coremltools 等實際版本 JSON 供追溯；transitive
依賴未逐一釘版，不可宣稱逐位元組可重現（同 ci/requirements-coreml.txt
口徑）。版本資訊同時寫入產物 user_defined_metadata。
"""

import argparse
import hashlib
import json
import platform
import random
import sys
from pathlib import Path

# --- 釘版 provenance（見檔頭 docstring；換版同步三處） ---
MODEL_ID = "depth-anything/DA3-SMALL"
MODEL_REVISION = "e08cab65ca0ec38e7826075418411ab90cab4da3"
WEIGHTS_SIZE = 137248940
WEIGHTS_SHA256 = (
    "364492e38a3a06d221ac75da7f6621ada3f2361cd24fde11ba79091e9f40efcf"
)
LICENSE_ID = "Apache-2.0"
INPUT_SIZE = 504
PATCH_GRID = INPUT_SIZE // 14  # 36x36 patches（patch 14）

# missing 恰此 aux 6 鍵（官方 checkpoint 未含、推論不用）；多/少皆 fail。
ALLOWED_MISSING_KEYS = frozenset({
    "head.scratch.output_conv2_aux.1.2.weight",
    "head.scratch.output_conv2_aux.1.2.bias",
    "head.scratch.output_conv2_aux.2.2.weight",
    "head.scratch.output_conv2_aux.2.2.bias",
    "head.scratch.output_conv2_aux.3.2.weight",
    "head.scratch.output_conv2_aux.3.2.bias",
})


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        description="DA3-SMALL (504x504, FP16) -> CoreML depth_inv; "
                    "see module docstring for provenance/contract.")
    p.add_argument("--da3-src", type=Path, default=Path("/tmp/da3/code/src"),
                   help="depth-anything-3 repo 的 src/ 目錄"
                        "（預設 /tmp/da3/code/src，僅本機舊佈局）")
    p.add_argument("--config", type=Path, default=Path("/tmp/da3/config.json"),
                   help="官方 config.json（預設 /tmp/da3/config.json）")
    p.add_argument("--weights", type=Path,
                   default=Path("/tmp/da3/model.safetensors"),
                   help="官方 model.safetensors，大小/SHA-256 須符釘版"
                        "（預設 /tmp/da3/model.safetensors）")
    p.add_argument("--out", type=Path,
                   default=Path("/tmp/da3/DepthAnythingV3Small.mlpackage"),
                   help="輸出 .mlpackage 路徑（預設 /tmp，勿直接覆蓋 "
                        "Models/，驗證後才換入）")
    p.add_argument("--seed", type=int, default=0,
                   help="隨機種子（aux 隨機初始化與 trace 範例輸入；"
                        "預設 0）")
    p.add_argument("--test", nargs="+", metavar="IMAGE", default=None,
                   help="只跑 PyTorch 端 inverse 統計、不轉 CoreML")
    return p.parse_args(argv)


def verify_weights(path: Path) -> None:
    """先驗大小 + SHA-256 才准載入；不符 fail-closed（換版/損壞人看）。"""
    if not path.is_file():
        raise SystemExit(f"weights not found: {path}")
    size = path.stat().st_size
    if size != WEIGHTS_SIZE:
        raise SystemExit(
            f"weights size {size} != pinned {WEIGHTS_SIZE} ({path}); "
            "refusing to load unpinned weights")
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    digest = h.hexdigest()
    if digest != WEIGHTS_SHA256:
        raise SystemExit(
            f"weights sha256 {digest} != pinned {WEIGHTS_SHA256} "
            f"({path}); refusing to load unpinned weights")
    print(f"weights verified: {path} size={size} sha256={digest}")


def version_record(torch_module) -> dict:
    """記錄實際轉換環境版本（印出 + 寫入產物 metadata 供追溯）。"""
    import importlib.metadata as md

    def ver(name):
        try:
            return md.version(name)
        except Exception:
            return "unknown"

    return {
        "python": platform.python_version(),
        "platform": platform.platform(),
        "torch": torch_module.__version__,
        "coremltools": ver("coremltools"),
        "safetensors": ver("safetensors"),
        "omegaconf": ver("omegaconf"),
        "numpy": ver("numpy"),
        "model": MODEL_ID,
        "revision": MODEL_REVISION,
        "weights_sha256": WEIGHTS_SHA256,
        "license": LICENSE_ID,
        "input": f"image {INPUT_SIZE}x{INPUT_SIZE}",
        "output": "depth_inv [1,504,504] relative inverse depth "
                  "(larger=nearer, non-metric)",
        "precision": "FLOAT16",
    }


def main(argv=None) -> int:
    args = parse_args(argv)

    # seed 先行：aux 6 鍵隨機初始化與 trace 範例輸入都受其控制。
    random.seed(args.seed)

    verify_weights(args.weights)
    if not args.config.is_file():
        raise SystemExit(f"config not found: {args.config}")
    if not (args.da3_src / "depth_anything_3").is_dir():
        raise SystemExit(
            f"--da3-src {args.da3_src} does not contain depth_anything_3/")

    # 重依賴在參數/雜湊驗證後才 import（--help 與釘版失敗不需 torch）。
    sys.path.insert(0, str(args.da3_src))
    import torch
    from omegaconf import OmegaConf
    from safetensors.torch import load_file

    torch.manual_seed(args.seed)
    try:
        import numpy as np
        np.random.seed(args.seed)
    except ImportError:
        np = None

    versions = version_record(torch)
    versions["seed"] = args.seed
    print("conversion environment: " + json.dumps(versions, sort_keys=True))

    from depth_anything_3.cfg import create_object

    cfg = json.loads(args.config.read_text(encoding="utf-8"))["config"]
    net = create_object(OmegaConf.create(cfg))
    sd = load_file(str(args.weights))
    bad = [k for k in sd if not k.startswith("model.")]
    assert not bad, f"weights keys without 'model.' prefix: {bad}"
    sd = {k[len("model."):]: v for k, v in sd.items()}
    missing, unexpected = net.load_state_dict(sd, strict=False)
    print("missing", missing)
    print("unexpected", unexpected)
    assert set(missing) == ALLOWED_MISSING_KEYS, (
        "missing keys must be exactly the allowed aux 6 keys; "
        f"extra={sorted(set(missing) - ALLOWED_MISSING_KEYS)} "
        f"absent={sorted(ALLOWED_MISSING_KEYS - set(missing))}")
    assert not unexpected, f"unexpected weights keys: {unexpected}"
    net.eval()

    # fold bicubic pos-embed for fixed 504 (36x36 patches) into constant
    with torch.no_grad():
        vt = net.backbone.pretrained
        dummy = torch.zeros(1, PATCH_GRID * PATCH_GRID + 1,
                            vt.pos_embed.shape[-1])
        folded = vt.interpolate_pos_encoding(dummy, INPUT_SIZE, INPUT_SIZE)
        print("pos_embed", tuple(vt.pos_embed.shape),
              "->", tuple(folded.shape))
        assert folded.shape[1] == PATCH_GRID * PATCH_GRID + 1
        vt.pos_embed = torch.nn.Parameter(folded, requires_grad=False)

    class Wrapper(torch.nn.Module):
        def __init__(self, net):
            super().__init__()
            self.backbone = net.backbone
            self.head = net.head
            self.register_buffer(
                "mean", torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1))
            self.register_buffer(
                "std", torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1))

        def forward(self, x):
            # x: [1,3,504,504] raw [0,1]
            x = (x - self.mean) / self.std
            feats, _ = self.backbone(x[:, None])
            out = self.head(feats, INPUT_SIZE, INPUT_SIZE, patch_start_idx=0)
            depth = out["depth"]  # [1,1,504,504] relative depth,
            # larger = farther (non-metric)
            depth = depth.reshape(1, INPUT_SIZE, INPUT_SIZE)
            # inverse depth, larger = nearer（契約方向，不可寫反）
            return 1.0 / depth.clamp(min=1e-4)

    # replace cartesian_prod with traceable ops (same values)
    from depth_anything_3.model.dinov2.layers.rope import PositionGetter

    def _pg_call(self, batch_size, height, width, device):
        y = torch.arange(height, device=device).view(-1, 1) \
            .expand(height, width).reshape(-1)
        x = torch.arange(width, device=device).view(1, -1) \
            .expand(height, width).reshape(-1)
        pos = torch.stack([y, x], dim=1)
        return pos.view(1, height * width, 2) \
            .expand(batch_size, -1, -1).clone()

    PositionGetter.__call__ = _pg_call

    # fold head UV pos-embed (meshgrid) into per-shape constants
    from depth_anything_3.model.dualdpt import DualDPT
    _orig_add = DualDPT._add_pos_embed
    _pe_cache = {}

    def _add_const(self, x, W, H, ratio=0.1):
        key = (tuple(int(d) for d in x.shape), W, H, ratio)
        if key not in _pe_cache:
            with torch.no_grad():
                _pe_cache[key] = _orig_add(self, torch.zeros_like(x),
                                           W, H, ratio)
        return x + _pe_cache[key]

    DualDPT._add_pos_embed = _add_const

    w = Wrapper(net).eval()

    if args.test:
        if np is None:
            raise SystemExit("--test requires numpy")
        from PIL import Image
        for path in args.test:
            im = Image.open(path).convert("RGB").resize(
                (INPUT_SIZE, INPUT_SIZE))
            x = torch.from_numpy(
                np.asarray(im).astype("float32") / 255.).permute(2, 0, 1)[None]
            with torch.no_grad():
                inv = w(x)[0].numpy()
            print(path, "inv min/med/max", float(inv.min()),
                  float(np.median(inv)), float(inv.max()))
            # quadrants + center
            print(" center", float(inv[200:300, 200:300].mean()),
                  "top", float(inv[:100].mean()),
                  "bottom", float(inv[-100:].mean()),
                  "left", float(inv[:, :100].mean()),
                  "right", float(inv[:, -100:].mean()))
        return 0

    # trace + convert FP16（範例輸入受 --seed 控制）
    torch.manual_seed(args.seed)
    example = torch.rand(1, 3, INPUT_SIZE, INPUT_SIZE)
    with torch.no_grad():
        _ = w(example)  # warm RoPE position cache so trace has constants
        traced = torch.jit.trace(w, example, check_trace=False)
    import coremltools as ct
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="image",
                             shape=(1, 3, INPUT_SIZE, INPUT_SIZE),
                             scale=1 / 255.0,
                             color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="depth_inv")],
        minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16,
        convert_to="mlprogram",
    )
    mlmodel.short_description = (
        "DA3-Small relative inverse depth (larger=nearer, non-metric), "
        f"{LICENSE_ID}, {MODEL_ID}@{MODEL_REVISION}")
    mlmodel.author = "ByteDance-Seed Depth-Anything-3 (converted)"
    # provenance/版本寫入產物 metadata（值須為字串）。
    mlmodel.user_defined_metadata = {
        k: str(v) for k, v in versions.items()}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(args.out))
    if not args.out.exists():
        raise SystemExit(f"conversion did not produce {args.out}")
    print(f"saved {args.out}")
    print("next: verify I/O + direction before replacing Models/ "
          "(ci/verify_models.py, ci/test_depth_direction.py), then "
          "rewrite ci/model_hashes.json in the same commit")
    return 0


if __name__ == "__main__":
    sys.exit(main())
