# Third-Party Notices — 模型授權與 provenance

本 App 隨 IPA 內建（bundled）六顆 CoreML 模型，逐檔 SHA-256 以
`ci/model_hashes.json` 為準、CI 逐檔驗證。本檔記錄每顆模型的來源、
授權與本專案所做的修改；換模型/換版須同步本檔、`ci/model_hashes.json`
與相關文件（README.md / CI.md / PARITY.md / hotupdate/README.md），
同一 commit 說明。模型下載通道目前契約恰雙模型（YOLO26n +
YOLO26nDepth，見 hotupdate/README.md），DepthAnything V2/V3 與 DepthPro2-B/S 為
bundled-only、不走下載通道，理由見下方 DA3 段與 README 架構節。

| 內建檔 | 來源 | 授權 | 輸入 → 輸出 |
|---|---|---|---|
| `Models/YOLO26n.mlpackage` | Ultralytics YOLO26n（權重鎖 `ci/weights.lock.json`：v8.4.0 assets，`yolo26n.pt`） | AGPL（自用；上架須換模型或取得商業授權） | image 640×640 → coordinates + confidence（NMS 烘入） |
| `Models/YOLO26nDepth.mlpackage` | Ultralytics YOLO26n-depth（權重鎖同上：`yolo26n-depth.pt`） | AGPL（自用；同上） | image 768×768 → 恰一路 multiArray metric 深度（bundled 輸出名 `var_1249`，契約名稱不限） |
| `Models/DepthAnythingV2SmallF16.mlpackage` | Apple DepthAnythingV2SmallF16（見下方 provenance 缺口） | **未在 repo 內查證（殘留）** | image 518×392 → depth 灰階 image，相對 inverse depth（越大越近、非公尺） |
| `Models/DepthAnythingV3Small.mlpackage` | depth-anything/DA3-SMALL 官方權重，本專案自轉（`ci/convert_da3.py`） | Apache-2.0 | image 504×504 → `depth_inv` multiArray [1,504,504]，相對 inverse depth（越大越近、非公尺） |
| `Models/DepthPro2B.mlpackage`（build 時抓取，不隨 repo 提交） | Hugging Face `BitesBytesLab/DepthPro2-B-CoreML` 的 `depthpro2_b_v3_384x512_lut8_g64.mlpackage`（base model `apple/DepthPro2-B`） | Apple Machine Learning Research Model License（非商業研究/學術；見下方） | image 512×384 → `inverse_depth` Float32 [1,384,512]，focal-normalized inverse depth，公尺由焦距換算 |
| `Models/DepthPro2S.mlpackage`（build 時抓取，不隨 repo 提交） | Hugging Face `apple/DepthPro2-coreml` 官方 `depthpro2-s_w4.mlpackage`（w4 時間窗） | Apple Machine Learning Research Model License（非商業研究/學術；同 B） | frame fp16 [1,3,360,640]（function `res_640x360`）→ `inverse_depth` [1,360,640]，focal-normalized inverse depth，公尺由焦距換算；MLState 跨幀、GPU 推論 |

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

## DepthPro2-B — Apple Machine Learning Research Model License

Apple Machine Learning Research Model is licensed under the Apple Machine Learning Research Model License Agreement.

- 來源：Hugging Face `BitesBytesLab/DepthPro2-B-CoreML`，
  釘版 revision `5b0ae69b182a51212404c96c1a9a5b7e627874c4`，
  檔案 `depthpro2_b_v3_384x512_lut8_g64.mlpackage`；
  base model 為 `apple/DepthPro2-B`。
- 逐檔 SHA-256（`ci/model_hashes.json` 同步）：
  `weight.bin` 109,173,888 bytes
  `f67737da99ee0da339baf7282340b6ed571950ac87a3776cbdbbeab841a4c977`；
  `model.mlmodel` 231,998 bytes
  `59acae94bbd75824443d7762a6a6659605729f0333deb518c7664dca4a013848`；
  `Manifest.json` 617 bytes
  `af46919c5eb3e47590fa0d83ce85d78476d813959d904d9ea853b52835919e18`。
- 授權限制：Apple Machine Learning Research Model License
  僅供非商業研究/學術用途，不含產品開發/商業使用；
  本 App 以自用側載研究為前提，上架/公開散布/商業使用
  前須取得 Apple 許可或移除本模型。授權全文見上游
  repo 的 LICENSE。
- 本專案修改/衍生揭露：未改模型權重；以
  `ci/fetch_depthpro2b.sh` 於 build 時下載釘版檔案、
  逐檔雜湊驗證後更名就位為 `Models/DepthPro2B.mlpackage`
  （weight.bin 109MB 超 GitHub 單檔上限，故不隨 repo
  提交、亦不進公開 hot-update dist）；原生端以
  `.cpuAndNeuralEngine`（v1.54 深度回 ANE、禁 `.cpuOnly`；DepthPro2-S 例外走 GPU）推論並以相機
  焦距把 focal-normalized inverse depth 換算公尺。
- DepthPro2-S（並存）：來源 Hugging Face
  `apple/DepthPro2-coreml` 官方包，釘版 revision
  `4e607a682f993bbf95035054fc78ba9ffc81faf2`，檔案
  `depthpro2-s_w4.mlpackage`；`weight.bin` 51,437,056
  bytes SHA-256
  `24b741e5608cbdd99bc2b26d4925c410b2d415637c36b1c0b51050af9c9be1db`；
  `model.mlmodel` 1,515,717 bytes SHA-256
  `ebd01de2bc689c93fd51c6d7f3495eb65f1d31e2de8a6c0435eedc5ceee1ea8f`；
  `Manifest.json` 617 bytes（無 LFS 雜湊，以大小
  把關）。授權同 B（apple-amlr 非商業研究）；未改
  權重，build 時抓取就位、不進公開 dist；原生端
  `.cpuAndGPU` + MLState 推論。
