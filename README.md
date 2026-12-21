# 行人障礙物警告 — 原生核心 + 網頁介面層

> 狀態（2026-12-20）：**已有 CI unsigned IPA 經 Howard 自簽安裝真機的紀錄，
> PiP 基本浮起經 Howard 真機回報正常**（見下）；但其後模型介面驗證
> （`Int.min` 哨兵）、Native 介面改版與模型下載等變更**尚未經新版 IPA
> 真機確認**，熱更新已部署至公開 dist repo（目前 dist `2026.12.21-48`、bundle 標記 `2026.12.21-48`（與 dist 同步相等）、殼 0.1.4），真機套用仍待裝置回報，不可宣稱整體已完成或可上架。
> 定位：自用優先。**實際分發路徑只有一條：CI 產 unsigned IPA，Howard 下載後
> 用自己的 p12/profile 自簽安裝**（CI 不持有任何簽名 secret；沒有 signed /
> Ad Hoc / TestFlight job，那些只是 `CI.md` 裡未實作的未來設計）。殼每次更新
> 都要重新自簽；熱更新已部署至公開 dist repo（見下），但真機套用未驗證前
> 不能宣稱已可免重簽更新；殼本身（原生/模型）變更仍要重建殼並重新自簽。**PiP 視訊預覽浮窗（視訊通話型）、
> 運行時開關預設關**（使用者可開，開啟時誠實提示背景續跑代價；
> 程式碼編入正式 build、無 build-flag 閘門）：開啟後偵測中切背景
> 嘗試浮起視訊預覽窗（不保證浮起），浮起時相機與偵測在背景繼續、
> 浮窗內顯示相機預覽與警告橫幅；**收起浮窗即暫停偵測**，裝置不
> 支援多工相機存取/浮起失敗/被系統收起即降級暫停並誠實提示、
> 回前景不自動恢復、須手動重新啟動鏡頭。PiP 關閉時切出 App
> 偵測照樣暫停。`UIBackgroundModes=[audio, voip]`，`voip` 供
> 視訊預覽浮窗與背景相機/偵測續跑保活（非通話，靠多工相機
> 存取；Howard 當時裝置/profile 已真機浮起成功，其他裝置/profile
> 不保證，不支援即降級暫停）；視訊預覽窗已**取代舊「偵測已暫停」
> 靜態卡片**（舊卡片無相機畫面，僅為歷史紀錄）；
> 非通話 App 宣告 `voip` 上架審核高風險（Guideline 2.5.4），前提是
> 自用側載，上架版須移除 `voip` 並停用浮窗；**目前無 build-flag
> 切分，產不出無 `voip` 的上架版，這是已知殘留**，上架前須先做殼
> 切分並同步 CI 契約，不可宣稱現行版可直接上架。背景相機+推論
> 續跑長時間浮窗明顯增加耗電/發熱（未真機量測，見待驗證清單）。
> PiP 基本浮起 Howard 已真機回報「Pip是正常的」（2026-12-20 凌晨
> 安裝的那版）；長時間背景續跑、鎖屏/來電、耗電發熱仍未量測
> （見待驗證清單），不可擴大宣稱背景偵測已可靠持續。
> **未完成捲尺校準前永不給綠色 clear**（幾何與深度尺度任一未校準即恆降級；
> 且校準宣稱入口尚無 UI/捲尺流程接線，見「已知限制」）。
>
> 釘版一覽（升版須同步程式/CI/文件）：App 版本 `MARKETING_VERSION 0.1.7`
> （`project.yml` 單一來源，CI 斷言與 Info.plist 一致；本機 build 預設 1，
> CI build number = `run_number*100 + run_attempt`）、Bundle ID
> `com.howard.pedestrian`、Deployment Target / MinimumOSVersion iOS 18.0、
> iPhone only、Swift 5.0 語言模式、Xcode 16.4、XcodeGen 2.49.1。
> 模型為五顆 bundled CoreML（**非 OpenCore**）：YOLO26n（640 偵測）+
> YOLO26n-depth（768 metric 深度）+ DepthAnythingV2SmallF16（518×392
> 相對 inverse depth）+ DA3-Small（`DepthAnythingV3Small`，官方 `depth-anything/DA3-SMALL` revision `e08cab65ca0ec38e7826075418411ab90cab4da3`、`model.safetensors` 137248940 bytes、SHA-256 `364492e38a3a06d221ac75da7f6621ada3f2361cd24fde11ba79091e9f40efcf`、Apache-2.0，`ci/convert_da3.py` 自轉 504×504 FP16，輸出 `depth_inv` [1,504,504] 相對 inverse depth、越大越近、非公尺）。
> DepthPro2-B（512×384 公制 inverse depth，焦距換算公尺；weight 109MB build 時釘版抓取、Apple ML Research License 非商業研究，見 THIRD_PARTY_NOTICES.md）。深度後端四選一並存切換（預設 YOLO26n-depth；V2/DA3 相對深度經地面
> 錨定、永遠降級、不可宣稱捲尺校準）。授權/provenance 見
> `THIRD_PARTY_NOTICES.md`（YOLO AGPL 自用、DA3 Apache-2.0、DA2
> 來源/授權未查證為殘留）；轉換釘選組合見施工步驟 4。DA2/DA3 為
> bundled-only：模型下載通道契約恰雙模型（YOLO 兩顆）尚未擴充，
> 故四模型隨 IPA 內建，IPA 約 107MB。

## 目錄

```
pedestrian-native/
├── README.md                  本文件
├── project.yml                XcodeGen 專案定義（CI/本機 generate 來源）
├── .github/workflows/ios.yml  唯一 CI job：unsigned IPA（見 CI.md 現況）
├── CI.md                      CI 現況 + 未實作的簽名管線未來設計
├── THIRD_PARTY_NOTICES.md     四模型授權/provenance（DA3 Apache-2.0 釘版、YOLO AGPL、DA2 缺口）
├── PARITY.md                  網頁 v24 vs 原生對照（含深度後端補記）
├── REPAIR_LOG.md              各輪修復紀錄（協調者彙整）
├── DESIGN.md                  Native 設計規格（stringers.io Native 風格）
├── tokens.css                 Native 設計 token 唯一來源（值同步 inline 進 WebUI/style.css）
├── Models/                    內建 CoreML 模型（隨 repo 提交、CI 逐檔驗雜湊）
├── ci/                        模型轉換/驗證腳本、icon、privacy manifest、佔位 ExportOptions
├── hotupdate/                 熱更新打包工具 + 發版/金鑰文件（已部署公開 dist repo，見下）
├── hotupdate-dist/            熱更新通道（已部署公開 dist repo）：根 manifest.json + 三檔，packs/2026.12.21-48/ 為目前 dist 存檔；三檔與現行 WebUI 一致（minShell 0.1.4）
├── App/
│   ├── PedestrianApp.swift    @main 入口
│   ├── ContentView.swift      WKWebView 宿主 + 載入失敗原生備援
│   ├── PreviewOverlay.swift   原生預覽小窗（AVCaptureVideoPreviewLayer 疊層）
│   └── Info.plist             NSCameraUsageDescription、UIBackgroundModes([audio, voip]；voip 供 PiP 視訊預覽背景續跑)
├── WebUI/                     網頁介面層（原型功能保留、Native 風格改版中；隨殼內建，熱更新可換三檔）
│   ├── index.html             狀態帶 / BEV / 巨字 / 三按鈕 / 設定 sheet（CSP 鎖遠端）
│   ├── style.css              原型 CSS 原樣
│   ├── bridge.js              只顯示 WarningState 快照、回傳按鈕/設定事件，無警告邏輯
│   └── version.json           bundle 版號標記 2026.12.21-48（dash 格式、seq≥1；首包 2026.12.20-1 為歷史、dist -48（minShell 0.1.4）與標記同步相等，bundled 三檔即 dist 三檔，新殼直接用 bundled 不被同內容包接管）
└── Sources/
    ├── CameraSession.swift    AVCaptureSession（1280×720）+ 影格輸出；PiP 開啟且支援多工相機時背景續跑，否則切背景停相機降級暫停
    ├── PiPController.swift    PiP 視訊預覽浮窗+警告橫幅（編入正式 build，運行時開關預設關；收起即暫停偵測）
    ├── Detector.swift         YOLO26n CoreML 偵測（nms 烘入、Vision 介面）
    ├── DepthEstimator.swift   深度後端三選一（YOLO26n-depth metric／DA2／DA3-Small 相對 inverse）+ 未知障礙層（柱子）
    ├── Geometry.swift         地面幾何距離（焦距單一來源、bias、盲區）
    ├── WarningEngine.swift    單一 warningState 狀態機（遲滯、方向鎖定、fail-closed）
    ├── Haptics.swift          CoreHaptics 方向震動（左/右/正前節奏編碼）
    ├── WarningSound.swift     警告音 + 暫停/恢復非視覺訊號
    ├── WebBridge.swift        WKWebView 宿主 + WarningState 快照推送（10Hz、danger 立即）
    ├── WebMessageHandler.swift JS 按鈕/設定事件 -> 原生（白名單 + 夾制）
    ├── WebUILoader.swift      介面檔案載入（已驗證熱更新版優先，失敗退內建版）
    ├── HotUpdate.swift        熱更新 manifest 驗證（簽章、雜湊、A/B 槽、回退）
    └── ModelStore.swift       模型下載式（首次下載存 Application Support、驗簽/雜湊、離線用下載版、bundled 備援）
```

## 架構（2026-12-19 改版）

原生核心 + 網頁介面層（Capacitor 式，不引第三方框架）：
- **原生 Swift**：相機 / CoreML 四模型（偵測 1 + 深度後端 3） / 陀螺儀 / 警告決策（safetyGate）/
  聲音 / CoreHaptics 方向震動 / 原生預覽小窗。警告邏輯永遠在原生。
- **網頁層**（`WebUI/` 三檔）：功能承接網頁版原型，視覺已依
  `DESIGN.md`（stringers.io「Native」風格）+ `tokens.css` 改版
  （token 值同步 inline 進 `style.css`，因熱更新/CSP 只認三檔；
  改 token 兩檔一起改）；既有功能須全數保留，改版尚待檢查迴圈
  與真機確認，不可宣稱已定版。`bridge.js` 只把原生推送的
  WarningState 畫出來（狀態帶/BEV/巨字/設定），
  按鈕與設定事件經 `webkit.messageHandlers.pedestrian` 回傳原生。
  熱更新部署後改介面 = 發熱更新包（下節），不用重簽；部署前仍是
  改三檔後重建殼 + Howard 重新自簽。
- **熱更新（已部署公開 dist repo、真機套用待驗證）**：App 啟動/停止偵測時抓 manifest
  （`https://raw.githubusercontent.com/Howard4995/pedestrian-alert-dist/main/hotupdate-dist/manifest.json`，
  三檔與 manifest 同目錄）→ Ed25519 驗簽 → 逐檔雜湊 → A/B 槽切換
  並進入試啟動（pending-trial；`confirmHealthy` 後才記
  lastKnownGood，未確認啟動上限 3 次自動回退 lastKnownGood/
  bundled，第一次耗盡 7 天冷卻、第二次永久封殺）；偵測進行中只
  下載暫存不切槽，停止後 `applyPendingInstallIfSafe` 才切；整體
  下載 deadline 240 秒、可取消；任一步失敗整包丟棄維持現行版。
  discard 分級：`packFault` 才記失敗版號，`transient`/`shellSide`
  只本次抑制、下次啟動重試；rollback 只認 lastKnownGood，否則
  退 bundled。App 呼叫端已接線（啟動試啟動檢查、偵測閘門、
  停止後切槽、UI ready 後健康確認與專屬文案，見
  `hotupdate/README.md` §5.9），但試啟動接線未真機驗證。
  內建版標記 `WebUI/version.json` = `2026.12.21-48`
  （dash 格式、seq≥1），首包 `2026.12.20-1` 為歷史，目前 dist
  `2026.12.21-48`（`parameters {}`、minShell 0.1.4）與
  bundle 標記同步相等、三檔與現行 WebUI 一致（v1.42：標記落後 dist 會讓新殼被同內容包接管試啟動，static 把關相等；未來新包須 > 標記才勝出舊殼，發包同批升標記）。新 WebUI 依賴殼 0.1.4 才有的 `openNativeControl` 橋接，故 UI dist 的 minShell 必須隨殼升 0.1.4。舊殼 0.1.3 收到 -48 會以 minShell 不相容拒絕並繼續使用內建 UI，文案提示更新 App；降版/重裝舊殼路徑未驗。model pack 的 IO 契約未變，minShell 獨立維持 0.1.3，不隨 UI 升版。殼內重播下限
  `minimumPackVersion = "2026.12.20-1"`。包內容恰 WebUI 三檔
  （不齊 pack/verify 硬擋）+ 白名單參數（整組取代；包絡
  vehicle 0.45–0.70 / person 0.35–0.60 / dangerTtc 1.5–2.2 /
  cautionTtc 2.4–3.8，有效值另須 caution−danger ≥ 0.8 且
  caution ≥ danger×1.4）；UI 熱更新包不含模型（含模型檔整包
  拒絕），模型走獨立下載通道（下段）。
- **模型下載式（已實作、恰雙 YOLO 模型）**：首次連網（閒置檢查時）下載
  雙模型（恰 YOLO26n + YOLO26nDepth；下載通道契約尚未擴充到
  四模型，DepthAnything V2/DA3-Small 為 bundled-only 隨 IPA 內建、
  IPA 約 107MB，不走此通道）到 `Application Support/Models/<version>/`，manifest 與
  熱更新同格式、同一 Ed25519 公鑰驗簽 + 逐檔 SHA-256，內容恰
  雙 `.mlpackage` 6 檔；之後離線用下載版（每次載入重驗），
  下載版缺失/損壞/smoke 失敗退上一版下載版、再退 bundle 內建
  備援（內建不移除）。換模型發新版 model manifest 即可、不重簽
  殼；防降版/重播同熱更新（最高已見版號）。託管預設指向公開
  dist repo 的 GitHub Release 資產
  `https://github.com/Howard4995/pedestrian-alert-dist/releases/latest/download/model-manifest.json`
  （原 repo private，其 release 資產未登入抓不到；資產名扁平化
  `/`→`__`，重導向資產 host 已白名單）；URL 可由 UserDefaults
  `modelStore.manifestURL` 或 Info.plist `ModelManifestURL` 覆寫。
  打包：`hotupdate/model_pack.py pack/verify`（見其 docstring，
  draft release 先傳資產、最後 publish；`verify` 要求
  `--manifest` 與 assets 目錄內 `model-manifest.json`
  **逐 byte 相同**，驗的必須是將發布的那份）。託管已採 (b) 公開
  dist repo、主 repo 維持 private（歷史三選項與風險見
  `hotupdate/README.md` §1）；真機下載/載入仍待裝置驗證，失敗時
  誠實維持內建版。金鑰保管（seed 在 repo 外
  `~/workspace/pedestrian-hotupdate-keys/seed.b64`、0600、無離線備份，
  遺失只能新鑰 + 重簽殼；公鑰已寫入殼）與完整發版流程（pack →
  verify packs → 複製三檔+manifest 到根 →
  `python3 hotupdate/hotupdate.py verify-dist --dist hotupdate-dist`
  （預設殼內信任錨驗簽）→ push →
  未登入 curl 驗 raw URL → App 確認）見 `hotupdate/README.md`。
- **模型介面驗證 `Int.min` 哨兵（已修、待真機確認）**：真機曾因
  偵測輸出 shape/range 呈現與 macOS CI 不同（shape `[0,80]`、
  row range `{0, Int.min}`）被介面驗證誤拒、模型載入失敗。
  `Detector.swift` 已認 `length<0`（含 `Int.min`）/`Int.max` 為
  無界上界哨兵、負 `location` 為下界未定哨兵（有限 length 時
  上界仍以原始 `location+length` 計，不憑空放大）；smoke 實際
  形狀把關（`[N,4]`/`[N,80]`、N≤4096、有限值）不放寬。此修復
  尚待新版 IPA 真機確認模型確實載入，不可先宣稱已修好。

## 施工步驟（在 Mac + Xcode 上，本機備援；日常走下方 CI unsigned + 自簽）

1. **建專案（XcodeGen，不要手建）**：本機用與 CI 釘版相同的 Xcode 16.4 + XcodeGen 2.49.1，
   在本目錄跑 `xcodegen generate` 產生 `Pedestrian.xcodeproj`（已 gitignore）。
   Bundle ID `com.howard.pedestrian`、Deployment Target iOS 18.0 皆由
   `project.yml` 定義並由 CI 斷言；自簽 profile 須對應此 Bundle ID，
   改 ID 等於另一個 App。（PiP 視訊預覽背景續跑靠多工相機存取
   （`isMultitaskingCameraAccessSupported`）；entitlement/profile
   是否需含多工相機權限：Howard 當時裝置/profile 已真機浮起
   成功，其他裝置/profile 不保證，不支援即降級暫停偵測。）
2. **原始碼**：`App/`、`Sources/`、`WebUI/`、`Models/` 已由 `project.yml`
   明列進 target，不需拖檔；`App/Info.plist` 只是與 `project.yml`
   info.properties 同步的片段（CI 預檢斷言兩者一致），實際 Info.plist
   由 XcodeGen 生成，勿手改生成檔。
3. **Signing & Capabilities**（僅本機 Mac 直裝時；CI 路徑是 unsigned 產物再自簽）：
   - Signing：選你的 p12 對應 Team / provisioning profile（profile 需含裝置 UDID）。
   - **Background Modes** 勾 **Audio**（警告音）+ **Voice over IP**
     （與 `project.yml` 的 `UIBackgroundModes=[audio, voip]` 一致；
     voip 供 PiP 視訊預覽浮窗與背景相機/偵測續跑保活、非通話，
     PiP 開關預設關；開啟切背景浮起預覽窗續跑、收起浮窗即暫停
     偵測、不支援多工相機降級暫停。非通話宣告 voip 上架審核
     高風險，自用側載前提，上架版須移除 voip 並停用浮窗；
     不要在本機專案單邊增刪背景模式，CI 會斷言恰 [audio, voip]）。
4. **模型檔（五顆 bundled）**：`ci/convert_models.py` 把 YOLO26n（imgsz 640、nms 烘入）與
   YOLO26n-depth（imgsz 768 官方建議）轉 CoreML（偵測 640／深度 768，
   舊 416 模型被 Swift/CI 契約 fail-closed 拒載；720×1280
   深度 letterbox 內容 432×768、左右各 pad 168） 放進 `Models/`（自用 AGPL；上架須換模型；
   非 OpenCore）。轉換釘選組合（`ci/requirements-coreml.txt` +
   `ci/convert_models.py` 版本檢查，勿浮動升版）：Python 3.12.3、
   numpy 2.3.5、torch 2.7.0、torchvision 0.22.0、coremltools 9.0、
   ultralytics 8.4.249；原始 .pt 權重以 `ci/weights.lock.json` 固定
   URL + SHA-256 鎖定，先驗雜湊才載入。transitive 依賴未逐一釘版/雜湊，
   不可宣稱完全可重現。
   模型已隨 repo 提交，CI 直接用並做完整性斷言（必要檔 + 最低大小 +
   逐檔 SHA-256 對 `ci/model_hashes.json` + CoreML I/O 契約；深度輸出
   名稱不限、恰一路 multiArray，bundled 實檔為 `var_1249`）。
   只有兩顆 YOLO 模型**完全缺席**時 CI 才用鎖定權重/版本重轉
   （DA2/DA3 bundled-only 不重轉，缺席/損壞直接 fail）；只缺一顆或
   不完整/雜湊不符直接 fail（損壞事件要人看，不重轉蓋過去）。
   本機也可手動跑同一支腳本（先轉暫存、驗證通過才整批換入）。
   DepthAnythingV2SmallF16（518×392、相對 inverse depth）與
   DepthAnythingV3Small（DA3-Small）為 bundled-only，CI 不重轉、
   缺席/損壞直接 fail。DA3 provenance：官方 `depth-anything/DA3-SMALL`
   revision `e08cab65ca0ec38e7826075418411ab90cab4da3`、
   `model.safetensors` 137248940 bytes、SHA-256
   `364492e38a3a06d221ac75da7f6621ada3f2361cd24fde11ba79091e9f40efcf`、
   Apache-2.0；`ci/convert_da3.py` 自轉（路徑參數化、先驗權重雜湊、
   missing 恰 aux 6 鍵斷言、seed、版本記錄）504×504 FP16，輸出
   `depth_inv` [1,504,504] 相對 inverse depth（越大越近、非公尺，
   地面錨定後才進公尺管線、永遠降級）。bundled 理由：模型下載通道
   契約恰雙模型（YOLO 兩顆）尚未擴充，IPA 約 107MB。授權全文口徑
   與 DA2 provenance 缺口見 `THIRD_PARTY_NOTICES.md`。
5. **真機跑**：相機、CoreHaptics 必須真機（模擬器無相機/震動）。
   前景定位：PiP 關閉時切出 App 偵測暫停，橫幅誠實顯示未就緒；
   PiP 開啟時切背景浮起視訊預覽窗續跑（不支援多工相機降級暫停）。
6. **熱更新（已部署公開 dist repo）**：完整發版流程 = 本機
   `hotupdate.py pack`（seed 在 repo 外 0600/目錄 0700，工具硬擋
   三檔不齊、版號 <2026.12.20-1 或 <bundle 標記 2026.12.21-48（標記與 dist 同步相等）、改名 seed 簽入、
   pubkey 不符殼內錨；env seed 預設拒）→ `verify` packs 存檔
   （無 `--files-root` 須明加 `--signature-only`，發版不可用）→
   複製三檔 + manifest 到 `hotupdate-dist/` 根（三檔先、manifest
   最後，舊版 packs 存檔先移出 dist）→
   `python3 hotupdate/hotupdate.py verify-dist --dist hotupdate-dist`
   → 確認 main/工作樹乾淨後 git add/commit/push → 部署後未登入
   curl 驗 raw URL（不用登入瀏覽器，避免 private 誤判）→ App
   啟動檢查確認；失敗整包丟棄，切槽後試啟動未確認上限 3 次自動
   回退 lastKnownGood/bundled（§架構、hotupdate/README §5.9）。同一次 commit 同推時 CDN 逐檔快取可能短暫
   出現新 manifest + 舊三檔，裝置雜湊失敗屬預期、等待數分鐘重試。
   部署前提：託管三選項（公開整個 repo / 另開公開靜態託管（推薦）/
   VPS 託管）待 Howard 拍板，未拍板前不部署、抓不到 manifest、
   維持內建版。完整流程、kill switch、金鑰保管與輪替見
   `hotupdate/README.md`。**熱更新包只放 WebUI 三檔與受上下限驗證的
   參數，不放警告決策邏輯；模型走獨立下載通道（架構節）**。

## 已知限制（不可宣稱已解決/已驗證）

- **未校準永不給綠**：地面幾何（捲尺 1/3/5m 擬合 + 2m holdout）與深度尺度
  任一未校準，狀態恆為 degraded、永不顯示綠色 clear；警告（黃/紅）照常。
  校準宣稱只能經 `markGeometryCalibrated()` / `markDepthScaleCalibrated()`
  （後者綁定校準當下深度模型內容 identity），手動改高度/FOV/深度倍率會自動撤銷宣稱。
  深度改 768 後須對 768 深度重做捲尺校準：正規化座標/FOV
  換算式不因 imgsz 改變，但框底量化與深度取樣解析度改變、尺度可能位移；
  768 重轉後深度模型 identity 變更，舊深度校準自動失效（幾何校準紀錄
  不綁模型 identity、不自動失效，須人工重校後才可宣稱）；
  但**尚無 UI/捲尺流程呼叫這兩個入口**，所以目前實際上無法完成校準宣稱，
  永不給綠是現行誠實狀態，不是 bug。未校準誤差約 ±15%（2–3m）、5m 外
  >25%（`Geometry.swift` 檔頭估計，未真機捲尺驗證）；距離一律顯示區間，
  >6m 只顯示「6公尺以上」，不可宣稱精確距離。深度尺度未校準時公尺數
  另可能偏 4–46%（官方自測數字，見 `DepthEstimator.swift` 檔頭）。
- **COCO 無柱子，靠深度未知層**：YOLO26n 的 COCO 80 類認不出柱子/電線桿/
  樓梯/坑洞/三角錐/玻璃門；柱子等靠 YOLO26n-depth 未知障礙層（走廊內
  比預期地面明顯更近的連通區塊）補，深度關閉/未載入/過期時該層停用並
  誠實標示。樓梯/坑洞/三角錐/玻璃門目前仍認不出，介面已明示，
  不可宣稱保護完整。
- **薄柱/細桿可靠距離有限**：未知層有最小區塊門檻（面積/寬/高，依
  valid 內容尺寸縮放）；程式註解估計 0.1m 柱子在 6m 約寬 9px 可過門檻，
  但這是像素估算、**未真機驗證**，細桿遠距可能漏檢（介面文案已明示）。
  不可宣稱薄柱在任何距離都可靠偵測；可靠距離須真機實測（見下清單）。
- **PiP 視訊預覽背景續跑（預設關）**：PiP 運行時開關預設關；
  關閉時切出 App/鎖屏/來電即暫停偵測，先發暫停訊號再停、橫幅
  誠實顯示未就緒，不假裝保護。開啟後偵測中切背景嘗試浮起視訊
  預覽窗，浮起時相機與偵測繼續、浮窗顯示警告橫幅；收起浮窗
  即暫停偵測，不支援多工相機/浮起失敗/被系統收起降級暫停，
  背景已暫停者回前景不自動恢復、須手動重新啟動鏡頭。背景
  基本浮起 Howard 已真機回報正常（2026-12-20 凌晨那版）；
  長時間推論/震動是否被系統節流或回收、耗電發熱未量測，
  不可擴大宣稱背景偵測可靠持續。
- **PiP/voip 邊界**：PiP controller 強引用存 property、實作
  `AVPictureInPictureControllerDelegate`、編入正式 build 由運行時
  開關控制（無 build-flag 閘門、預設關）；`UIBackgroundModes=
  [audio, voip]` 的 voip 供視訊預覽浮窗與背景相機/偵測續跑
  保活，非通話（靠多工相機存取；Howard 當時裝置/profile
  已真機浮起成功，其他不保證）。視訊預覽窗取代舊「偵測已
  暫停」靜態卡片。收起 PiP 窗即暫停偵測；浮起失敗/不支援多工
  相機/其他 App 搶鏡頭/來電都必須誠實降級暫停。非通話宣告
  voip 上架審核高風險（Guideline 2.5.4），自用側載前提；
  上架版須移除 voip 並停用浮窗，**但目前無 build-flag 切分，
  產不出無 voip 的上架版（殘留）**。開啟 PiP 的代價須揭露：
  背景相機+推論續跑長時間浮窗明顯增加耗電/發熱（未真機
  量測）；開關文案與本文件都應明示此代價，不可只講好處。
  PiP 基本浮起已真機回報正常；預覽/橫幅細節、還原、收起即
  暫停、鎖屏與耗電保活仍待逐項真機確認（見下清單）。

- **效能降載（load-shed）順序與殘留**：熱/電量壓力下先 shed
  非安全項，camera/inference 最後，順序固定為
  PiP 預覽 → JS redraw → 診斷 log 寫入 → road query →
  relative depth（DA2/DA3）→ GPS accuracy 要求；
  相機幀率**不砍**（無 profiling 證據不猜，砍幀會直接
  影響警告時機；hysteresis 幀數時間化由其他批次評估，
  本批只記錄殘留）。診斷 persist 維持 5 秒節流 + 目錄/
  備份旗標只設一次、同步寫（改非同步有清除後復活的
  隱私競態，不做）。
- **下載通道隱私**：熱更新下載 ephemeral session、無
  cookie、Accept-Language 固定 `en`、User-Agent 最小化
  （`PedestrianAlert`）、無 Referer/裝置識別參數、
  cache-bust 為分鐘 bucket 非唯一 ID；託管伺服器
  （GitHub raw / Overpass）仍會看到 IP 位址與請求
  時間並可能依其政策記錄，App 無法控制。429 backoff
  deadline/host 持久化（重啟不繞過限流），只存
  deadline 與 host，不存座標。診斷 7 天 TTL 在啟動
  還原、log 寫入、面板開啟、匯出前一致 prune；
  verifyDiag 四鍵同 TTL/上限，「清除 log」一併清；
  OSLog 只記失敗代碼（private）且無法由 App 刪除，
  清除承諾範圍以此為界。匯出預設最小（不含 map 行/
  roadSummary/document URL UUID 路徑），擴充欄位須
  經預覽確認。

## 真機待驗證清單（除 PiP 基本浮起外，驗完才可改口）

- [x] PiP 基本浮起：Howard 安裝 2026-12-20 凌晨那版後真機回報
      「Pip是正常的」。僅證明該版該裝置基本浮起；下方 PiP
      細項（鎖屏/來電/長時間耗電等）仍未驗。
以下其餘每一項目前都**沒有**足夠真機/CI 證據，不可寫成已驗證：

- [ ] 實際 fps：推論上限節流 12fps、fps<3 降級；真機 sustained fps、
      過熱降載後的 fps、深度圖節奏（nominal 約每 0.7s 一張、
      圖齡上限 1.2s；768 推論耗時與發熱須真機量測）。
- [ ] 柱子（未知層）綠→黃→紅時機：走近柱子時 caution（2.5m 內）/
      danger（1.2m 內）觸發距離與遲滯（danger 出 1.5m、caution 出
      2.9m）是否符合捲尺實距；薄柱各距離（1/2/3/5m）的可靠偵測距離。
      （未校準永不給綠，綠色段須校準完成後才能驗。）
- [ ] 暫停/恢復訊號可分辨：切背景/鎖屏/來電的暫停聲震與回前景
      gateReady 穩定 0.8s 後的恢復聲震，人耳/手感能否明確分辨；
      靜音/雙通道關閉時未送達訊號的補發行為。
- [ ] roll 符號：`roll>0 = 順時針側傾（右側下沉）` 與
      `atan2(gravity.x, -gravity.y)` 的符號約定、roll ≤25° 補償方向
      是否正確（符號反了會把距離/橫向補反）。
- [ ] Vision letterbox 框底映射：`imageCropAndScaleOption=.scaleFit`
      回傳 bbox 映射回原圖後，框底邊有無系統性偏移（直接影響幾何距離）。
- [ ] depth z 定義：模型輸出假設為光軸 z（影像平面垂距），非徑向距離；
      須捲尺確認 z vs 徑向，確認前 scale 校準與距離宣稱都只是暫定。
      （depth 輸出名 bundled 實檔為 `var_1249`，程式/CI 只要求恰一路
      multiArray、名稱不限，不要寫死名稱。）
- [ ] 硬體 FOV / stabilization：`activeFormat.videoFieldOfView` 回報值
      是否可信（與設定差 >5° 會擋閃避方向，若回報本身錯誤將恆 stop）；
      相機 stabilization 是否被啟用/影響 FOV 與框位置（程式未明設
      stabilization，須真機確認實際行為）。
- [ ] 背景 haptics 完成：切背景時暫停震動能否完整播完不被系統截斷
      （延遲 teardown 設計未真機驗證）；背景中 engine 被停後的送達判定。
- [ ] PiP 視訊預覽浮窗/背景續跑細項（基本浮起已真機正常，下列未驗）：
      預設關（全新安裝/清設定後）偵測中切背景不浮窗、偵測暫停；
      開啟當下誠實提示切背景浮起預覽窗續跑＋收起即暫停＋不支援
      多工相機降級暫停＋耗電/發熱與 voip 自用側載審核風險。
      浮起三情境：(1) 偵測中上滑回主畫面、(2) 偵測中切換到其他
      App、(3) 偵測中鎖屏後解鎖（或來電中斷）——支援多工相機時
      應浮起視訊預覽窗、窗內相機畫面即時更新且警告橫幅隨狀態
      顯示、相機/偵測確實續跑（障礙靠近時聲震警告照常）；
      不支援多工相機/entitlement 不符時降級暫停且文案誠實。
      預覽呈現：畫面不凍結冒充即時、橫幅文字完整可讀不裁切、
      深淺背景下可辨識。還原：點窗回 App 後浮窗收起、偵測狀態
      文案誠實（背景已暫停者不自動恢復、須手動重新啟動鏡頭）。
      收起：使用者滑掉/關閉浮窗即暫停偵測、關閉開關立即收窗
      （背景中關閉即暫停）、浮起失敗/不支援裝置降級暫停文案。
      鎖屏：鎖屏期間浮窗/相機行為、解鎖後預覽/暫停狀態不誤導。
      耗電保活：開啟 PiP 背景續跑長時間浮窗（如 30–60 分鐘）的
      電量下降/發熱/過熱降載、程序是否被系統回收、與關閉 PiP
      的耗電對照；量測前不可宣稱續跑耗電可忽略。
- [ ] navigation delegate 簽名 CI log：首次 CI archive log 須確認無
      `nearly matches` 警告（workflow 已把該警告致命化，但尚未跑過）、
      導航鎖 `decidePolicyFor` 兩方法真的被呼叫。
- [ ] MainActor isolation：`@MainActor` WarningEngine/WebBridge
      Coordinator、`decisionHandler: @MainActor @Sendable` 簽名在
      Xcode 16.4 / iOS 18 SDK 下編譯通過且無 isolation 警告/錯誤
      （Swift 5.0 語言模式；整體 Swift 編譯尚未驗證）。
- [ ] 捲尺校準全流程：1/3/5m 擬合 + 2m holdout、深度 scale 校準、
      校準後才准給綠的端到端行為（且校準 UI 尚待接線）。
- [ ] 長時間實測：耗電、發熱、背景/中斷恢復、其他 App 搶鏡頭。

## 與網頁原型的關係

原生殼承接：相機、CoreMotion 傾角、CoreML 推論、地面幾何、safetyGate、警告決策、
CoreHaptics、語音、熱更新器。網頁原型已驗證的規則（寬幅焦距幾何、單一 warningState、
等級遲滯禁紅直跳綠、方向鎖定、fail-closed）直接移植，不移植網頁的影格恢復疤痕邏輯。

## IPA / CI（實際路徑：unsigned + Howard 自簽）

- `project.yml`：XcodeGen 定義（iOS 18、`UIBackgroundModes` 恰
  `[audio, voip]`——audio 警告音、voip 供 PiP 視訊預覽浮窗與
  背景相機/偵測續跑保活；PiP 編入正式 build、運行時開關預設
  關、無 build-flag 閘門。
  CI static gate 斷言 Info.plist 與 project.yml 背景模式恰
  [audio, voip]（兩檔逐值一致）、Sources/App 無 PiP 條件編譯
  閘門殘留、pipEnabled 型別/預設值/載入預設恰 false；多工相機
  契約已改為僅 PiP 開啟且裝置支援時啟用續跑、否則降級暫停，
  CI 斷言須同步此契約（舊「明示 false 無 =true」斷言與新行為
  衝突，未同步前 static gate 會紅，屬整合待辦）；
  workflow 產物斷言 critical framework 必連結清單含 AVKit
  （只在 allowlist 允許不算）。目前無 build-flag 切分，CI
  斷言的是自用側載版契約，產不出無 voip 的上架版（殘留）。
  本機或 CI 跑 `xcodegen generate` 產生 `Pedestrian.xcodeproj`（已列入
  `.gitignore`，不版控），不需手建專案。Bundle ID 寫死 `com.howard.pedestrian`
  並由 CI 斷言；Team ID 為空——CI 不簽名，用不到。
- `.github/workflows/ios.yml` 兩個 job：`static-checks`（ubuntu test
  gate，永遠跑、trigger 無 paths filter：靜態契約含 dist 根佈局 +
  殼內公鑰驗簽 + 版號關係、同步常數交叉比對、seed 形狀內容掃描
  （殘留：去 padding/urlsafe/hex/拆行認不出）、驗證器單元測試、
  hotupdate 測試 + python canonical 向量、`WebUI/version.json`
  標記斷言）先擋，紅了不進 macOS job；dist-only 變更（只動
  `hotupdate-dist/`/文件/工具）跳過 macOS build 但 static gate
  不跳，required status check 應設 `static-checks`；
  `unsigned-ipa`（macOS，另跑 Swift canonical 向量實跑）：
  push 到 `main`、手動觸發（PR 只做檢查、不 upload artifact）→
  模型分流斷言（兩顆 YOLO 完全缺席才鎖版重轉、DA2/DA3 缺席直接 fail；
  五顆 bundled 逐檔雜湊 + I/O 契約，
  編譯後 `.mlmodelc` 再驗一次）→ `CODE_SIGNING_ALLOWED=NO` archive
  （`nearly matches` 警告致命化）→ 產物斷言（執行檔 arm64/minOS/連結
  framework、`.mlmodelc` 必要檔與權重大小、WebUI 四檔（含
  `version.json` 標記）逐檔雜湊、
  Assets.car、PrivacyInfo 內容、Info.plist 的相機授權說明/背景模式/
  MinimumOSVersion/Bundle ID/版本）→ 打包 unsigned IPA 並做 IPA 結構
  斷言。不碰任何 secret。Build number =
  `run_number*100 + run_attempt`（rerun 不撞號）；artifact 名與 IPA
  檔名都帶 build number 與短 commit SHA
  （`pedestrian-alert-unsigned-ipa-build-<n>-<sha>` /
  `pedestrian-alert-unsigned-build-<n>-<sha>.ipa`，附 `.sha256`）。
- **安裝**：下載 artifact → Howard 用自己的 p12/profile 自簽 → 安裝。
  CI 沒有 signed / Ad Hoc / TestFlight 路徑，不要等它自動發布或點更新；
  `ci/ExportOptions-adhoc.plist` / `ExportOptions-testflight.plist` 是未被
  workflow 使用的空佔位（teamID/profile 皆空），`CI.md` §0 以下的簽名管線
  是未實作的未來設計，不是現行流程。
- **更新路徑**：殼更新 = 新 unsigned IPA + Howard 重新自簽安裝（無法免除）；
  介面/參數熱更新已接通本機（Ed25519 驗簽、A/B 槽、失敗退回），但尚未
  公開 dist repo（目前 dist `2026.12.21-48`，真機套用待驗證），
  介面/參數免重簽且不碰警告邏輯；模型下載通道恰雙 YOLO 模型
  （DA2/DA3 bundled-only），換 YOLO 模型發 model manifest、不重簽殼，
  內建模型保留備援。
  部署前另須 CI/真機驗證試啟動接線（未驗證，見架構節）。
  PiP 已編入殼（運行時開關預設關、視訊預覽浮窗、開啟切背景
  續跑偵測、收起即暫停、不支援多工相機降級暫停）；
  改 PiP 行為/voip 宣告、上架版移除 voip 並停用浮窗，都屬殼更新，
  熱更新不能改背景模式或原生浮窗。
  artifact 保留 30 天；PR 只跑檢查、不 upload artifact。
