#!/usr/bin/env python3
"""模型驗證（fail-closed，不只看大小）。

預設（bundled 模型）：逐檔 SHA-256 須與 ci/model_hashes.json 完全相符，
不符直接失敗——不自動重轉、不跳過、不降級成 warning。模型損壞/被換掉
是必須人看的事件；CI 重轉只允許在兩顆 YOLO .mlpackage 完全缺席時
發生（workflow 分流），且重轉路徑另有權重雜湊與 I/O 驗證把關。
DepthAnything V2/V3 為 bundled-only，不重轉：缺席/損壞直接 fail。

--skip-hash：僅供 CI 重轉產物（雜湊必然與 bundled 不同）。跳過雜湊
比對，但仍做結構檢查；搭配 --require-io 時強制 I/O 驗證，coremltools
缺席也直接失敗（不假裝驗過）。實際 I/O 不符（coremltools 在場驗出）
不論有無 --require-io 一律 exit 1；只有 coremltools 缺席且雜湊已驗
才是 warning（--skip-hash 又未驗 I/O = 什麼都沒驗，同樣 exit 1）。
--require-io：以 coremltools 讀 model spec，斷言介面符合 Swift 端契約
（Detector 640 + coordinates/confidence 兩路 multiArray；YOLO 深度
768 + 恰一路 multiArray 輸出，名稱不限——bundled 深度模型實際輸出名為
var_1249，ultralytics 匯出不保證叫 depth，寫死名稱會誤殺正常模型；
Swift 端亦以「恰一路 multiArray」辨識、不認名稱；DA2 518x392 image
輸出 depth；DA3-Small 504x504 輸入、恰一路具名 multiArray 輸出
depth_inv 且形狀恰 [1,504,504]，inverse depth 越大越近——名稱/形狀/
方向皆為契約，方向語意另由 ci/test_depth_direction.py 鏡像錨定
擬合 a>0 把關，寫反成 metric depth 會讓近遠顛倒）。同時斷言恰一路
image 輸入、無必填非 image 輸入、輸出集合不多不少、浮點型別與形狀，
以及偵測模型 classLabels 恰為 COCO 80 類且順序相符（Detector 載入
契約，不符真機拒載失明；此處讀 spec 內的字串向量等效檢查，權威
驗證仍是 ci/verify_model_io.swift 以 CoreML 本體讀 classLabels）。
防 imgsz 轉錯、兩顆模型互換、nms 沒烘進去這類「大小正常但介面錯」的壞模型。
--write：故意換模型後重寫 model_hashes.json（須與模型同 commit）。
雜湊照寫，但寫後 I/O 未驗（coremltools 缺席）或驗不過一律
exit 1（fail-closed，不假綠）：雜湊已落地不代表模型可提交，
須在有 coremltools 的環境跑 --require-io 通過（CI 另以
ci/verify_model_io.swift 以 CoreML 本體驗）才算完成換模型。
"""
import hashlib, json, re, sys, unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HASH_FILE = ROOT / "ci" / "model_hashes.json"
MODELS = ["Models/YOLO26n.mlpackage", "Models/YOLO26nDepth.mlpackage",
          "Models/DepthAnythingV2SmallF16.mlpackage",
          "Models/DepthAnythingV3Small.mlpackage",
          "Models/DepthPro2B.mlpackage",
          "Models/DepthPro2S.mlpackage"]

# Swift 端介面契約（Detector.swift / DepthEstimator.swift validateInterface）：
# detect 經 Vision 吃 image、回 coordinates+confidence（nms 已烘入）；
# depth 吃 image、回恰一路 multiArray 公尺深度圖，輸出名不限
# （bundled 實檔輸出名 var_1249、形狀應為 [1,1,768,768]；
# 舊 416 偵測/深度模型在此與 Swift 端皆 fail-closed 拒載）。
# 形狀：-1 為彈性維度（Swift 端允許），已知維度須相符；其餘維度
# 須為正。depth 已知末兩維須為 768x768、領先維須為 1。
# COCO 80 類順序契約，須與 Sources/Detector.swift 的
# expectedClassLabels、ci/verify_model_io.swift 的
# expectedClassLabels 逐字一致（三處同步，改一邊改全部）。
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

IO_EXPECT = {
    "Models/YOLO26n.mlpackage": {
        "image_input": ("image", 640, 640),
        "named_outputs": ["coordinates", "confidence"],
        "single_array_output": False,
        "depth_shape": False,
        "class_labels": COCO_CLASS_LABELS,
        # NMS 契約固定 iou=0.5/conf=0.25：pipeline
        # nonMaximumSuppression 預設值與 feature 名稱
        # 精確斷言（_nms_errors），兩路輸入須存在、
        # optional、doubleType。
        "nms_thresholds": {"iouThreshold": 0.5,
                           "confidenceThreshold": 0.25},
    },
    "Models/YOLO26nDepth.mlpackage": {
        "image_input": ("image", 768, 768),
        "named_outputs": [],
        "single_array_output": True,
        "depth_shape": True,
        "class_labels": None,
    },
    "Models/DepthAnythingV2SmallF16.mlpackage": {
        "image_input": ("image", 518, 392),
        "named_outputs": ["depth"],
        "single_array_output": False,
        "depth_shape": False,
        "class_labels": None,
        "image_output": True,
        # V2 介面收緊對齊 Swift：輸入恰一路名 image、
        # 必填、恰 518x392、colorSpace 0（未指定）/
        # RGB(20)/BGR(30)（Swift pixel format 0 或
        # 32-bit 四通道）；輸出恰一路名 depth、image、
        # 恰 518x392、colorSpace GRAYSCALE(10)/
        # GRAYSCALE_FLOAT16(40)/GRAYSCALE_FLOAT32(50)
        # （OneComponent8/16Half/32Float）。Bundled
        # 實檔：in RGB(20)、out GRAYSCALE_FLOAT16(40)。
        "exact_inputs": ["image"],
        "input_color_spaces": {0, 20, 30},
        "image_output_size": (518, 392),
        "output_color_spaces": {10, 40, 50},
    },
    # DA3-Small 契約：image 504x504 -> depth_inv multiArray
    # 恰 [1,504,504]（exact_shape，不接受 [504,504]/
    # [1,1,504,504]/彈性維），inverse depth 越大越近
    # （inverse_depth=True；錨定 1/z=a*d+b 須 a>0，見
    # ci/test_depth_direction.py）。輸出集合恰 {depth_inv}，
    # 多一路/改名即拒。
    "Models/DepthAnythingV3Small.mlpackage": {
        "image_input": ("image", 504, 504),
        "named_outputs": ["depth_inv"],
        "single_array_output": False,
        "depth_shape": False,
        "class_labels": None,
        "exact_shape": [1, 504, 504],
        "inverse_depth": True,
    },
    # DepthPro2-B 契約：image 512x384 -> inverse_depth
    # multiArray 恰 [1,384,512] Float32，focal-normalized
    # inverse depth C=f_fed/(512*Z)（越大越近，公尺由
    # 原生端焦距換算）。模型不隨 repo 提交（109MB 超
    # GitHub 上限），build 時 ci/fetch_depthpro2b.sh
    # 釘版下載+逐檔雜湊驗證就位後本驗證才有檔可驗。
    "Models/DepthPro2B.mlpackage": {
        "image_input": ("image", 512, 384),
        "named_outputs": ["inverse_depth"],
        "single_array_output": False,
        "depth_shape": False,
        "class_labels": None,
        "exact_shape": [1, 384, 512],
        "inverse_depth": True,
    },
    # DepthPro2-S 官方 w4 多函數包：coremltools spec
    # 描述預設 function（854x480），640x360 契約由
    # Swift 端 validateInterface + verify_model_io.swift
    # 以 functionName=res_640x360 驗；此處只驗雜湊
    # （model/weight LFS SHA-256 釘版，Manifest 僅
    # UUID 指標以大小把關，見 collect 例外）。
    "Models/DepthPro2S.mlpackage": {
        "multi_function": True,
        "named_outputs": ["inverse_depth"],
        "single_array_output": False,
        "depth_shape": False,
        "class_labels": None,
        "exact_shape": [1, 360, 640],
        "inverse_depth": True,
    },
}

# multiArray dataType 以 proto enum 名稱判斷（_is_float_array_type），
# 不寫死數字，避免 coremltools 版本間 enum 值漂移。


def _is_float_array_type(feat) -> bool:
    """multiArray 型別須為浮點（FLOAT16/FLOAT32/DOUBLE）。

    以 proto enum 名稱判斷；取不到名稱時 fail-closed 回 False。
    """
    try:
        from coremltools.proto import FeatureTypes_pb2
        name = FeatureTypes_pb2.ArrayFeatureType.ArrayDataType.Name(
            feat.type.multiArrayType.dataType)
    except Exception:
        return False
    return name in ("FLOAT16", "FLOAT32", "DOUBLE")


def _shape_errors(model: str, out_name: str, shape: list,
                  depth_shape: bool, exact_shape=None) -> list:
    errors = []
    if exact_shape is not None:
        # DA3 depth_inv 恰 [1,504,504]：rank/領先維/彈性維
        # 一律不放寬（Swift 端讀取以此形狀為契約）。
        if list(shape) != list(exact_shape):
            return [f"{model}: output '{out_name}' shape {shape}, "
                    f"expected exactly {list(exact_shape)}"]
        return []
    if not shape:
        return [f"{model}: output '{out_name}' has empty shape"]
    for dim in shape:
        # 偵測彈性維可呈現 0（shapeRange 下界）/-1，與
        # Detector 同規則；深度固定形狀 0 不合法。
        if dim < -1 or (dim == 0 and depth_shape):
            errors.append(
                f"{model}: output '{out_name}' has invalid shape {shape}")
            return errors
    if depth_shape:
        if not (2 <= len(shape) <= 4):
            errors.append(
                f"{model}: depth output '{out_name}' rank {len(shape)} "
                f"shape {shape}, expected [H,W]/[1,H,W]/[1,1,H,W]")
        else:
            for dim in shape[:-2]:
                if dim not in (1, -1):
                    errors.append(
                        f"{model}: depth output '{out_name}' leading dims "
                        f"must be 1, shape {shape}")
            for dim in shape[-2:]:
                if dim not in (768, -1):
                    errors.append(
                        f"{model}: depth output '{out_name}' spatial dims "
                        f"must be 768, shape {shape} (wrong imgsz?)")
    elif out_name == "coordinates":
        if len(shape) != 2 or shape[-1] not in (4, -1, 0):
            errors.append(
                f"{model}: 'coordinates' shape {shape}, "
                "expected [N,4] (x,y,w,h)")
    elif out_name == "confidence":
        if len(shape) != 2 or shape[-1] not in (80, -1, 0):
            errors.append(
                f"{model}: 'confidence' shape {shape}, "
                "expected [N,80] (COCO 80 classes)")
    return errors


def _spec_string_vectors(spec) -> list:
    """遞迴收集 spec proto 內所有 repeated string 欄位值。

    classLabels 在 spec 中的位置隨匯出方式而異（NMS layer 的
    classLabels、classifier 的 stringClassLabels 等），寫死 proto
    路徑會隨 coremltools/ultralytics 版本漂移；改為收集全部
    字串向量再找恰為 COCO-80 順序者。權威驗證仍是
    ci/verify_model_io.swift 以 CoreML 本體讀
    MLModelDescription.classLabels（與 Detector 同一讀法），
    此處是 coremltools 路徑的等效早期檢查：找不到即 fail-closed，
    不假裝驗過。只遞迴 message 欄位、不碰 bytes（權重不在 spec
    內聯的大欄位亦不逐字節走）。
    """
    vectors = []
    stack = [spec]
    seen = 0
    while stack:
        msg = stack.pop()
        seen += 1
        if seen > 200000:  # spec 異常巨大時停損，呼叫端 fail-closed
            break
        try:
            fields = msg.ListFields()
        except Exception:
            continue
        for field, value in fields:
            # proto descriptor 常數：TYPE_STRING=9, TYPE_MESSAGE=11。
            # repeated 判斷：protobuf 7.x 已移除 field.label，
            # 改用 field.is_repeated（2026-12-20 本機實測 label
            # 屬性不存在，舊寫法讓所有 repeated 欄位都被當單值、
            # classLabels 向量永遠找不到）；舊版才退回 label==3。
            ftype = getattr(field, "type", None)
            repeated = getattr(field, "is_repeated", None)
            if repeated is None:
                repeated = getattr(field, "label", None) == 3
            if repeated and ftype == 9:
                vectors.append([str(v) for v in value])
            elif ftype == 11:
                if repeated:
                    stack.extend(value)
                else:
                    stack.append(value)
    return vectors


def canonical_label(label: str) -> str:
    """標籤 canonicalization（鏡像 Detector.canonicalLabel）：
    trim whitespacesAndNewlines + Unicode NFC + lowercase。"""
    return unicodedata.normalize(
        "NFC", label.strip().lower()).strip()


def _class_label_errors(model: str, spec, expected: list) -> list:
    """classLabels 須恰為 expected 順序（比對鏡像 Detector：
    lower + strip 後逐一相等，CI 不比真機嚴也不鬆）。
    classLabels 缺失（無同長字串向量）時才退 metadata
    names（索引恰 0..79 依序）；已有同長向量但錯序是
    矛盾即拒，不退 metadata。"""
    vectors = _spec_string_vectors(spec)
    for vec in vectors:
        if [canonical_label(v) for v in vec] == expected:
            return []
    if not any(len(v) == len(expected) for v in vectors):
        try:
            names = spec.description.metadata.userDefined["names"]
        except Exception:
            names = None
        if names:
            pairs = re.findall(r"(\d+)\s*:\s*'([^']*)'", names)
            if [int(k) for k, _ in pairs] == list(range(len(expected))) \
                    and [canonical_label(v) for _, v in pairs] == expected:
                return []
    # 診斷：有同長向量時指出第一個不符位置，否則列出找到的長度。
    for vec in vectors:
        if len(vec) == len(expected):
            norm = [canonical_label(v) for v in vec]
            if len(set(norm)) != len(norm):
                return [f"{model}: classLabels duplicate after "
                        "canonicalization; Detector would reject"]
            idx = next(i for i, (a, b) in enumerate(zip(norm, expected))
                       if a != b)
            return [f"{model}: classLabels not COCO-80 in order "
                    f"(first mismatch at index {idx}: got "
                    f"{norm[idx]!r}, expected {expected[idx]!r}); "
                    "Detector would reject this model on device"]
    lengths = sorted({len(v) for v in vectors})
    return [f"{model}: no COCO-80 classLabels vector in spec "
            f"(string vector lengths found: {lengths}); Detector "
            "would reject this model on device"]


def sha(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def collect() -> dict:
    out = {}
    for model in MODELS:
        pkg = ROOT / model
        manifest = pkg / "Manifest.json"
        if not manifest.is_file():
            raise SystemExit(f"::error::missing {manifest}")
        try:
            manifest_data = json.loads(manifest.read_text())
        except (OSError, ValueError) as exc:
            raise SystemExit(f"::error::unparseable {manifest}: {exc}")
        if not isinstance(manifest_data, dict) or not manifest_data:
            raise SystemExit(f"::error::manifest is not a non-empty "
                             f"object: {manifest}")
        if pkg.is_symlink():
            raise SystemExit(f"::error::model package is a symlink: {pkg}")
        for f in sorted(pkg.rglob("*")):
            if f.is_symlink():
                raise SystemExit(f"::error::symlink inside model "
                                 f"package: {f}")
            if f.is_file():
                # DepthPro2S Manifest 無 LFS 雜湊可釘，
                # 以大小 617 把關、不入雜湊表（model/
                # weight 已逐檔 SHA-256 釘死）。
                if str(f.relative_to(ROOT)) == \
                        "Models/DepthPro2S.mlpackage/Manifest.json":
                    if f.stat().st_size != 617:
                        raise SystemExit(
                            f"::error::DepthPro2S Manifest.json "
                            f"size {f.stat().st_size}, expected 617")
                    continue
                if f.stat().st_size == 0:
                    raise SystemExit(f"::error::empty file in model "
                                     f"package: {f}")
                out[str(f.relative_to(ROOT))] = {
                    "sha256": sha(f), "size": f.stat().st_size}
    return out


def _effective_shape(feat) -> list:
    """multiArray 有效形狀：shape 優先，空時讀 shapeRange。

    ultralytics NMS pipeline 匯出把 coordinates/confidence 的
    shape 清空、改寫 shapeRange（實測 [(0,-1),(4,4)] /
    [(0,-1),(80,80)]）；Swift 端 multiArrayConstraint.shape
    可能讀到 [-1,4]、[0,4]（range 下界）或空，Detector
    三者皆視為彈性。此處等效換算：lower==upper
    為固定維，否則彈性維 -1；range 不合法（lower<0、upper
    既非 -1 又 <lower）回傳含 -2 哨兵的形狀讓
    _shape_errors fail-closed（0 已是合法彈性呈現，
    不可再當錯誤哨兵），不猜。shape 含 0 時亦以
    shapeRange 證明：該維 range 上界須 >0，固定 0
    維回傳 -2。
    """
    ma = feat.type.multiArrayType
    shape = list(ma.shape)
    ranges = [(r.lowerBound, r.upperBound)
              for r in ma.shapeRange.sizeRanges]
    if shape:
        if 0 in shape:
            if len(ranges) != len(shape):
                return [-2] * len(shape)
            for dim, (lo, hi) in zip(shape, ranges):
                if dim == 0 and not (hi == -1 or hi > 0):
                    return [-2] * len(shape)
        return shape
    out = []
    for lo, hi in ranges:
        if lo < 0 or (hi != -1 and hi < lo):
            out.append(-2)
        elif lo == hi:
            out.append(lo)
        else:
            out.append(-1)
    return out


def _nms_errors(model: str, spec, want_defaults: dict) -> list:
    """NMS 契約精確斷言：spec 須為 pipeline、恰一個
    nonMaximumSuppression、iou/confidence feature 名稱
    恰 iouThreshold/confidenceThreshold、烘入預設值恰
    iou=0.5/conf=0.25、輸出名稱恰 coordinates/
    confidence。任一不符回錯誤（拒絕驗證，不放寬）；
    proto 欄位讀不到同樣 fail-closed。"""
    try:
        if spec.WhichOneof("Type") != "pipeline":
            return [f"{model}: spec type "
                    f"{spec.WhichOneof('Type')!r}, expected "
                    "pipeline with baked-in NMS"]
        layers = [sub.nonMaximumSuppression
                  for sub in spec.pipeline.models
                  if sub.WhichOneof("Type")
                  == "nonMaximumSuppression"]
        if len(layers) != 1:
            return [f"{model}: expected exactly 1 "
                    f"nonMaximumSuppression layer, found "
                    f"{len(layers)}"]
        nms = layers[0]
        defaults = {
            nms.iouThresholdInputFeatureName: nms.iouThreshold,
            nms.confidenceThresholdInputFeatureName:
                nms.confidenceThreshold,
        }
        outputs = {nms.coordinatesOutputFeatureName,
                   nms.confidenceOutputFeatureName}
    except Exception as exc:
        return [f"{model}: cannot parse NMS pipeline: {exc}"]
    errors = []
    if defaults != want_defaults:
        errors.append(
            f"{model}: NMS threshold defaults {defaults}, "
            f"expected exactly {want_defaults} "
            "(iou=0.5/conf=0.25 contract)")
    if outputs != {"coordinates", "confidence"}:
        errors.append(
            f"{model}: NMS output feature names "
            f"{sorted(outputs)}, expected exactly "
            "['confidence', 'coordinates']")
    return errors


def verify_io(models_dir: Path = ROOT / "Models", only=None) -> list:
    """回傳錯誤清單；coremltools 缺席時回傳一筆錯誤（呼叫端決定是否致命）。

    models_dir 供 convert_models.py --out 非預設佈局時驗實際產出目錄，
    不再因路徑對不上就跳過 I/O 驗證。
    """
    try:
        import coremltools as ct
    except ImportError:
        return ["coremltools not installed; model I/O not verified"]
    errors = []
    for model, expect in IO_EXPECT.items():
        if only is not None and Path(model).name not in only:
            continue
        pkg = models_dir / Path(model).name
        if not pkg.is_dir():
            errors.append(f"{model}: package not found at {pkg}")
            continue
        if expect.get("multi_function"):
            # 多函數/MLState 包 coremltools 可能載不了 spec；
            # 契約改由 Swift verify_model_io 以 functionName
            # 驗，此處只驗雜湊（collect），不賭版本能載。
            print(f"[io] {model}: multi-function package, "
                  "640x360 contract verified by Swift "
                  "verify_model_io (functionName)")
            continue
        try:
            spec = ct.models.MLModel(str(pkg)).get_spec()
        except Exception as exc:  # spec 讀不了 = 壞模型，直接報
            errors.append(f"{model}: cannot load spec: {exc}")
            continue
        inputs = {i.name: i for i in spec.description.input}
        outputs = {o.name: o for o in spec.description.output}
        # 恰一路 image 輸入、無必填非 image 輸入（與 Swift 端一致：
        # Vision/DepthEstimator 不會代填必填輸入，存在即推論必失敗）。
        image_inputs = [n for n, f in inputs.items()
                        if f.type.WhichOneof("Type") == "imageType"]
        if len(image_inputs) != 1:
            errors.append(
                f"{model}: expected exactly 1 image input, "
                f"found {sorted(image_inputs)} (inputs: {sorted(inputs)})")
        for in_name, feat in inputs.items():
            # isOptional 在 proto 的 FeatureType 上（feat.type.isOptional），
            # 不在 FeatureDescription 上；寫 feat.isOptional 會 AttributeError
            # 崩潰而非回報錯誤（2026-12-20 本機 coremltools 9.0 實測）。
            if feat.type.WhichOneof("Type") != "imageType" \
                    and not feat.type.isOptional:
                errors.append(
                    f"{model}: required non-image input '{in_name}' "
                    "would never be filled by the app")
        name, width, height = expect["image_input"]
        feat = inputs.get(name)
        if feat is None or feat.type.WhichOneof("Type") != "imageType":
            errors.append(
                f"{model}: image input '{name}' missing "
                f"(inputs: {sorted(inputs)})")
        else:
            got = (feat.type.imageType.width, feat.type.imageType.height)
            if got != (width, height):
                errors.append(
                    f"{model}: image input is {got[0]}x{got[1]}, "
                    f"expected {width}x{height} (wrong imgsz?)")
            if feat.type.isOptional:
                errors.append(
                    f"{model}: image input '{name}' must be "
                    "required, not optional")
            if expect.get("input_color_spaces") is not None \
                    and feat.type.imageType.colorSpace \
                    not in expect["input_color_spaces"]:
                errors.append(
                    f"{model}: image input colorSpace "
                    f"{feat.type.imageType.colorSpace}, expected "
                    f"one of {sorted(expect['input_color_spaces'])} "
                    "(0/RGB/BGR; Swift pixel format 0 or "
                    "32-bit four-channel)")
        if expect.get("exact_inputs") is not None \
                and sorted(inputs) != sorted(expect["exact_inputs"]):
            errors.append(
                f"{model}: inputs {sorted(inputs)}, expected "
                f"exactly {sorted(expect['exact_inputs'])}")
        if expect.get("nms_thresholds"):
            # 兩路 NMS 輸入須存在、optional、doubleType，
            # 輸入集合恰 image+兩門檻（與 Detector 一致）；
            # pipeline 預設值/名稱精確斷言見 _nms_errors。
            want_inputs = {"image"} | set(expect["nms_thresholds"])
            if set(inputs) != want_inputs:
                errors.append(
                    f"{model}: inputs {sorted(inputs)}, expected "
                    f"exactly {sorted(want_inputs)}")
            for thr_name in expect["nms_thresholds"]:
                thr = inputs.get(thr_name)
                if thr is None:
                    errors.append(
                        f"{model}: NMS input '{thr_name}' missing")
                elif thr.type.WhichOneof("Type") != "doubleType" \
                        or not thr.type.isOptional:
                    errors.append(
                        f"{model}: NMS input '{thr_name}' must "
                        "be optional doubleType, found "
                        f"{thr.type.WhichOneof('Type')!r} "
                        f"optional={thr.type.isOptional}")
            errors += _nms_errors(
                model, spec, expect["nms_thresholds"])
        array_outputs = {n: f for n, f in outputs.items()
                         if f.type.WhichOneof("Type") == "multiArrayType"}
        if expect["single_array_output"]:
            # 深度：恰一路 multiArray、名稱不限（bundled 為 var_1249），
            # 且不得有其他輸出（Swift 端以唯一 multiArray 辨識，
            # 多一路即拒載，CI 必須先擋）。
            if len(outputs) != 1 or len(array_outputs) != 1:
                errors.append(
                    f"{model}: expected exactly 1 multiArray output "
                    f"(any name, e.g. var_1249), found outputs "
                    f"{sorted(outputs)}")
            check = list(array_outputs.items())
        else:
            if set(outputs) != set(expect["named_outputs"]):
                errors.append(
                    f"{model}: outputs {sorted(outputs)}, expected "
                    f"exactly {sorted(expect['named_outputs'])}")
            check = [(n, outputs[n]) for n in expect["named_outputs"]
                     if n in outputs]
        if expect.get("image_output"):
            check = []
            for out_name in expect["named_outputs"]:
                feat = outputs.get(out_name)
                if feat is None or feat.type.WhichOneof("Type") != "imageType":
                    errors.append(
                        f"{model}: output '{out_name}' is not image")
                    continue
                if expect.get("image_output_size") is not None:
                    got = (feat.type.imageType.width,
                           feat.type.imageType.height)
                    if got != expect["image_output_size"]:
                        errors.append(
                            f"{model}: output '{out_name}' is "
                            f"{got[0]}x{got[1]}, expected exactly "
                            f"{expect['image_output_size'][0]}x"
                            f"{expect['image_output_size'][1]}")
                if expect.get("output_color_spaces") is not None \
                        and feat.type.imageType.colorSpace \
                        not in expect["output_color_spaces"]:
                    errors.append(
                        f"{model}: output '{out_name}' colorSpace "
                        f"{feat.type.imageType.colorSpace}, "
                        "expected one of "
                        f"{sorted(expect['output_color_spaces'])} "
                        "(GRAYSCALE/GRAYSCALE_FLOAT16/"
                        "GRAYSCALE_FLOAT32 = OneComponent8/"
                        "16Half/32Float)")
        for out_name, feat in check:
            if feat.type.WhichOneof("Type") != "multiArrayType":
                errors.append(
                    f"{model}: output '{out_name}' is not multiArray")
                continue
            if not _is_float_array_type(feat):
                errors.append(
                    f"{model}: output '{out_name}' dataType is not "
                    "FLOAT16/FLOAT32/DOUBLE")
            shape = _effective_shape(feat)
            errors += _shape_errors(
                model, out_name, shape, expect["depth_shape"],
                exact_shape=expect.get("exact_shape"))
        if not expect["single_array_output"] \
                and not expect.get("exact_shape"):
            shapes = {n: _effective_shape(outputs[n])
                      for n in expect["named_outputs"]
                      if n in outputs
                      and outputs[n].type.WhichOneof("Type") == "multiArrayType"}
            ns = {s[0] for s in shapes.values() if s and s[0] != -1}
            if len(ns) > 1:
                errors.append(
                    f"{model}: coordinates/confidence row counts differ "
                    f"{shapes} (nms output contract broken)")
        if expect.get("class_labels"):
            errors += _class_label_errors(
                model, spec, expect["class_labels"])
        print(f"[io] {model}: inputs={sorted(inputs)} "
              f"outputs={sorted(outputs)}")
    return errors


def io_errors_are_fatal(args, io_errors) -> bool:
    """I/O 錯誤是否致命（不得 warning + exit 0 假綠）。

    - --require-io：任何 I/O 問題（含 coremltools 缺席）致命。
    - 實際 I/O 不符（coremltools 在場驗出介面錯誤）：永遠
      致命——驗出了壞模型還 exit 0 是假綠。
    - 唯一 warning 情境：coremltools 缺席、I/O 未驗，且
      雜湊已驗（bundled 路徑另由 verify_model_io.swift 以
      CoreML 本體驗）；--skip-hash 又未驗 I/O = 什麼都沒驗，
      致命。
    """
    if not io_errors:
        return False
    if "--require-io" in args:
        return True
    only_missing = all("not installed" in e for e in io_errors)
    if not only_missing:
        return True
    return "--skip-hash" in args


def main() -> int:
    args = set(sys.argv[1:])
    unknown = args - {"--write", "--skip-hash", "--require-io"}
    if unknown:
        print(f"::error::unknown arguments: {sorted(unknown)}")
        return 2
    if "--write" in args and args & {"--skip-hash", "--require-io"}:
        print("::error::--write cannot be combined with "
              "--skip-hash/--require-io")
        return 2
    actual = collect()
    if "--write" in args:
        HASH_FILE.write_text(
            json.dumps(actual, indent=2, sort_keys=True) + "\n")
        print(f"wrote {HASH_FILE} ({len(actual)} files)")
        io_errors = verify_io()
        if io_errors:
            # fail-closed：雜湊照寫（既有換模型流程不變），但
            # I/O 未驗（coremltools 缺席）與驗不過同樣 exit 1，
            # 不得只印 warning 假綠——否則未驗/壞模型會被當
            # 正常更新提交。補驗路徑：有 coremltools 的環境
            # 跑 --require-io 通過，或 CI 的 verify_model_io.swift。
            for err in io_errors:
                print(f"::error::model I/O after --write: {err}")
            only_missing = all("not installed" in e for e in io_errors)
            if only_missing:
                print("::error::hashes written but model I/O NOT "
                      "VERIFIED (coremltools not installed); do not "
                      "commit these models/hashes until "
                      "verify_models.py --require-io passes in an "
                      "environment with coremltools (CI also runs "
                      "ci/verify_model_io.swift)")
            else:
                print("::error::hashes written but model I/O FAILED; "
                      "do not commit these models/hashes")
            return 1
        print("Model I/O verified after --write "
              "(names/types/input sizes match Swift side)")
        return 0
    fail = False
    if "--skip-hash" in args:
        # 只給 CI 重轉路徑；bundled 路徑永遠不准帶這個旗標（workflow 控管）。
        print("::warning::hash check skipped (reconverted models); "
              "weights hash + I/O verification must have passed instead")
    else:
        if not HASH_FILE.is_file():
            print("::error::ci/model_hashes.json missing; run "
                  "verify_models.py --write after intentional model change")
            return 1
        try:
            expected = json.loads(HASH_FILE.read_text())
        except (OSError, ValueError) as exc:
            print(f"::error::ci/model_hashes.json unparseable: {exc}")
            return 1
        if not isinstance(expected, dict) or not expected:
            print("::error::ci/model_hashes.json is not a non-empty object")
            return 1
        if actual != expected:
            for k in sorted(set(actual) | set(expected)):
                if actual.get(k) != expected.get(k):
                    print(f"::error::model file mismatch {k}: "
                          f"actual={actual.get(k)} expected={expected.get(k)}")
            print("::error::bundled model hash mismatch; failing instead "
                  "of reconverting over a corrupt/swapped model. If the "
                  "change is intentional, update ci/model_hashes.json "
                  "(verify_models.py --write) in the same commit.")
            fail = True
        else:
            print(f"Models verified: {len(actual)} files, hashes match "
                  "ci/model_hashes.json")
    io_errors = verify_io()
    if io_errors:
        # 致命判定見 io_errors_are_fatal：實際 I/O 不符永遠
        # exit 1；只有 coremltools 缺席 + 雜湊已驗才是
        # warning（bundled 路徑另由 verify_model_io.swift 驗）。
        fatal = io_errors_are_fatal(args, io_errors)
        level = "error" if fatal else "warning"
        for err in io_errors:
            print(f"::{level}::model I/O: {err}")
        if fatal:
            fail = True
    elif "--require-io" in args:
        print("Model I/O verified (names/types/input sizes match Swift side)")
    return 1 if fail else 0


if __name__ == "__main__":
    sys.exit(main())
