# Third-Party Notices — 模型授權與 provenance

本 App 隨 IPA 內建（bundled）四顆 CoreML 模型，逐檔 SHA-256 以
`ci/model_hashes.json` 為準、CI 逐檔驗證。本檔記錄每顆模型的來源、
授權與本專案所做的修改；換模型/換版須同步本檔、`ci/model_hashes.json`
與相關文件（README.md / CI.md / PARITY.md / hotupdate/README.md），
同一 commit 說明。模型下載通道目前契約恰雙模型（YOLO26n +
YOLO26nDepth，見 hotupdate/README.md），DepthAnything V2/V3 為
bundled-only、不走下載通道，理由見下方 DA3 段與 README 架構節。

| 內建檔 | 來源 | 授權 | 輸入 → 輸出 |
|---|---|---|---|
| `Models/YOLO26n.mlpackage` | Ultralytics YOLO26n（權重鎖 `ci/weights.lock.json`：v8.4.0 assets，`yolo26n.pt`） | AGPL（自用；上架須換模型或取得商業授權） | image 640×640 → coordinates + confidence（NMS 烘入） |
| `Models/YOLO26nDepth.mlpackage` | Ultralytics YOLO26n-depth（權重鎖同上：`yolo26n-depth.pt`） | AGPL（自用；同上） | image 768×768 → 恰一路 multiArray metric 深度（bundled 輸出名 `var_1249`，契約名稱不限） |
| `Models/DepthAnythingV2SmallF16.mlpackage` | Apple DepthAnythingV2SmallF16（見下方 provenance 缺口） | **未在 repo 內查證（殘留）** | image 518×392 → depth 灰階 image，相對 inverse depth（越大越近、非公尺） |
| `Models/DepthAnythingV3Small.mlpackage` | depth-anything/DA3-SMALL 官方權重，本專案自轉（`ci/convert_da3.py`） | Apache-2.0 | image 504×504 → `depth_inv` multiArray [1,504,504]，相對 inverse depth（越大越近、非公尺） |

## Depth Anything 3 Small（DA3-SMALL）— Apache-2.0

- 官方模型：`depth-anything/DA3-SMALL`（Hugging Face，
  ByteDance-Seed Depth-Anything-3）。
- 釘版 revision：`e08cab65ca0ec38e7826075418411ab90cab4da3`。
- 原始權重：`model.safetensors`，137248940 bytes，
  SHA-256 `364492e38a3a06d221ac75da7f6621ada3f2361cd24fde11ba79091e9f40efcf`。
  `ci/convert_da3.py` 載入前強制驗大小 + SHA-256，不符 fail-closed。
- 授權：Apache License 2.0（模型卡 `license: apache-2.0`）。
  依 Apache-2.0 §4 散布要求：本檔即為 attribution/notice；
  授權全文見 <https://www.apache.org/licenses/LICENSE-2.0>，
  上游 repo 亦附 LICENSE。DA3 程式碼與權重著作權屬其原作者，
  本專案不主張其權利，亦不暗示上游背書本 App。
- 本專案修改（Apache-2.0 §4(b) 變更聲明）：以 `ci/convert_da3.py`
  自轉 CoreML——固定輸入 504×504、FP16（mlprogram、iOS 18）、
  ImageNet mean/std 正規化烘入圖內、backbone pos-embed 與 head
  UV pos-embed 折為 504 常數、RoPE 位置產生改等值 traceable ops、
  輸出取倒數為相對 inverse depth `depth_inv`（越大越近、非公尺，
  進公尺管線前由原生端地面幾何錨定）。官方 checkpoint 未含的
  aux 6 鍵（`head.scratch.output_conv2_aux.{1,2,3}.2.{weight,bias}`）
  推論路徑不用，轉換腳本斷言 missing 恰此 6 鍵、unexpected 為空。
  轉換環境版本（Python/torch/coremltools 等）由腳本印出並寫入
  產物 `user_defined_metadata`。
- 為何 bundled：模型下載通道契約恰雙模型（YOLO26n +
  YOLO26nDepth 恰 6 檔，`Sources/ModelStore.swift` /
  `hotupdate/model_pack.py`），尚未擴充到四模型；DA3 因此隨 IPA
  內建（IPA 約 107MB）。擴充下載通道是殼 + 打包工具契約變更，
  須另案施工，不可只把 DA3 塞進現行雙模型 manifest。

## YOLO26n / YOLO26n-depth — AGPL（自用）

- 權重來源與雜湊鎖：`ci/weights.lock.json`（固定 release URL +
  SHA-256 + size，先驗雜湊才載入）；轉換：`ci/convert_models.py`
  （偵測 imgsz 640、NMS 烘入；深度 imgsz 768），釘選組合見
  `ci/requirements-coreml.txt`。
- 授權口徑（與程式註解一致）：AGPL，自用側載前提；上架/對外
  散布前須換 Apache-2.0 等相容模型或取得 Ultralytics 商業授權，
  不可宣稱現行組合可直接上架。公開散布模型權重（含公開 repo /
  公開下載通道）前須先確認 AGPL 義務，本檔不構成法律意見。

## DepthAnythingV2SmallF16 — provenance 缺口（殘留）

- repo 內僅知其為 Apple DepthAnythingV2SmallF16（518×392、相對
  inverse depth、bundled-only、CI 逐檔驗雜湊不重轉）；原始下載
  來源、revision、授權條款**未記錄在 repo 內，未查證**。
- 在補齊來源/授權查證並寫回本檔前，不可宣稱其授權已確認，亦不
  可據本檔對外散布；上架/公開散布前必須先補此查證（與 YOLO
  AGPL、voip 宣告同列上架前置）。

## 其他

- 熱更新 UI 三檔與原生殼為本專案自有程式碼，不在本檔範圍。
- 本檔只記錄模型 provenance/授權口徑；實際散布合規（AGPL 義務、
  App Store 審核、DA2 條款）須在散布前另行確認。
