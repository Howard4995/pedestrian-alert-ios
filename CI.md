# 行人障礙物警告 — GitHub Actions iOS CI（現況：unsigned 自簽；簽名管線為未實作設計）

版本：v1（2026-12-19）；現況段落更新 2026-12-20。
狀態：**實際已實作的只有 unsigned 路徑（見下「現況」）**。§0 以下的 CI 簽名 /
Ad Hoc / TestFlight 管線是**未實作的未來設計**：沒有對應 workflow job、沒有放
任何 secret、Howard 也尚未決定是否接受 p12 進 GitHub。不要把 §0 以下寫的流程
當成現行發布方式。
前置文件：`pedestrian-native-spec.md` §5（簽名與分發）、§6（熱更新）；本目錄 `README.md`、`Sources/HotUpdate.swift`。

## 現況（實際已實作，2026-12-20）

```
push main / 手動觸發（PR 只檢查、不 upload artifact）
  ├─ .github/workflows/ios.yml static-checks（ubuntu test gate，
  │    永遠跑、trigger 無 paths filter：靜態契約含 dist 根佈局 +
  │    殼內公鑰驗簽 + 版號關係、同步常數交叉比對、seed 形狀內容
  │    掃描、UIBackgroundModes 恰 [audio, voip]、Sources/App
  │    無 PiP 條件編譯閘門殘留、pipEnabled 預設/載入恰 false、
  │    多工相機僅 PiP 開啟且裝置支援時啟用（舊「明示 false
  │    無 =true」斷言須同步改契約，未同步前 gate 會紅）、
  │    AVKit 列入 critical 必連結清單斷言 + 驗證器單元測試
  │    （含背景模式漂移/閘門回歸/預設翻開/多工相機無條件
  │    開啟/AVKit 移除 mutation）+ hotupdate
  │    測試/python canonical
  │    向量 + WebUI/version.json 標記斷言）
  └─ unsigned-ipa（macos-15，needs static-checks；dist-only 變更
       （只動 hotupdate-dist/文件/工具）跳過本 job，static 不跳，
       required status check 應設 static-checks；
       Xcode 16.4 + XcodeGen 2.49.1 釘版、actions 釘 commit SHA；
       另以釘版 swiftc 實跑 Swift canonical 向量）
       ├─ 模型分流（fail-closed）：兩顆 YOLO .mlpackage 完全缺席才用鎖定
       │   權重（ci/weights.lock.json 先驗雜湊）+ 鎖定版本重轉；
       │   只缺一顆/不完整直接 fail；bundled 逐檔 SHA-256 對
       │   ci/model_hashes.json，兩條路徑都驗 CoreML I/O 契約
       │   （YOLO 深度輸出名稱不限、恰一路 multiArray，實檔 var_1249；
       │   DA2 518×392 image 輸出、DA3 504×504→depth_inv [1,504,504]
       │   inverse 方向契約，五顆皆驗）
       ├─ xcodegen generate → xcodebuild archive（CODE_SIGNING_ALLOWED=NO，
       │   build number = run_number*100 + run_attempt；
       │   'nearly matches' 警告出現即 fail）
       ├─ 靜態預檢（App/Info.plist 片段與 project.yml 一致、
       │   UIBackgroundModes 兩處恰 [audio, voip]；
       │   ExportOptions 維持空佔位、workflow 不得啟用簽名 export）
       ├─ 產物斷言（執行檔 arm64/minOS/連結 framework、.mlmodelc 必要檔
       │   與權重大小 + 編譯後 I/O 再驗、WebUI 恰四檔（含 version.json
       │   標記）逐檔雜湊、Assets.car、
       │   PrivacyInfo 內容、Info.plist 契約（背景模式恰
       │   [audio, voip]）、unsigned 純度：無簽名痕跡/
       │   簽名資產/原始權重）+ IPA 結構斷言（路徑穿越/重複 entry、
       │   Info.plist 契約、Mach-O 執行檔）
       └─ artifact：pedestrian-alert-unsigned-ipa-build-<n>-<短SHA>
            （內含 pedestrian-alert-unsigned-build-<n>-<短SHA>.ipa + .sha256）
  └─ Howard 下載 artifact，用自己的 p12/profile 自簽後安裝
```

- CI **不持有任何簽名 secret**（含熱更新 seed，seed 只在 repo 外本機
  保管、CI 不發熱更新包），沒有 signed / Ad Hoc / TestFlight job，
  也沒有自動發布或「點更新」；殼每次更新都要 Howard 重新自簽。
  介面/參數熱更新**已部署至公開 dist repo**（目前 dist `2026.12.21-48`、bundle 標記 `2026.12.21-48`（與 dist 同步相等）、殼 0.1.4；真機套用待裝置回報）：App 啟動檢查
  `https://raw.githubusercontent.com/Howard4995/pedestrian-alert-dist/main/hotupdate-dist/manifest.json`
  （Ed25519 驗簽、A/B 槽、失敗退回內建版；內建標記
  `WebUI/version.json` = `2026.12.21-48`、首包 `2026.12.20-1` 為歷史、
  dist -48 與標記同步相等，bundled 三檔即 dist 三檔），
  但 `hotupdate-dist/` 尚未推送且 raw 未登入存取要求 repo 公開
  （目前 private）——託管三選項待 Howard 拍板：(a) 公開整個 repo
  （整個 git 歷史含已刪檔案公開、fork/clone 後轉 private 收不回、
  模型權重授權散布、公開前歷史 secret 掃描、與本文件 §0 以下
  「p12 進 CI 需 private」直接衝突）、(b) 另開只放 manifest + 三檔
  的公開 repo/Pages/R2 靜態託管、原始碼維持 private（推薦；殼未
  正式安裝前改 URL 幾乎零成本，現在是免費窗口）、(c) VPS 靜態託管
  （網域/TLS 到期、主機被入侵可扣留更新或重播舊包、需可用性監控）。
  未拍板前不部署；部署前 App 每次啟動檢查失敗退 bundled 屬預期，
  不可宣稱已部署。殼內重播下限 `minimumPackVersion = "2026.12.20-1"`，
  目前 dist `2026.12.21-48` 三檔與現行 WebUI 一致、
  `parameters {}`（首包 `2026.12.20-1` 為歷史、已存檔至 repo 外）；seed 在 repo 外
  `~/workspace/pedestrian-hotupdate-keys/seed.b64`（0600、無離線備份，
  遺失只能新鑰 + 重簽殼），公鑰已寫入殼。模型熱更新未啟用
  （含模型檔整包拒絕）。客戶端切槽後試啟動（未確認上限 3 次自動
  回退 lastKnownGood/bundled、第一次耗盡 7 天冷卻第二次永久
  封殺）、discard 分級（packFault 才記失敗）、rollback 只認
  lastKnownGood、偵測中只暫存停止後切槽、下載 deadline 240 秒
  可取消、參數包絡 vehicle 0.45–0.70/person 0.35–0.60/
  dangerTtc 1.5–2.2/cautionTtc 2.4–3.8（caution−danger ≥ 0.8 且
  caution ≥ danger×1.4）皆已實作，App 呼叫端已接線（啟動試啟動
  檢查、偵測閘門、停止後切槽、健康確認與專屬文案），但未編譯/
  真機驗證。發版流程與金鑰保管見 `hotupdate/README.md`
  （根佈局驗證指令
  `python3 hotupdate/hotupdate.py verify-dist --dist hotupdate-dist`，
  預設殼內信任錨）；CI 對熱更新只做把關（static gate 的 dist
  根佈局/驗簽/版號關係、同步常數交叉比對、seed 形狀掃描、
  hotupdate 測試/canonical 向量/標記斷言 + macOS Swift canonical
  實跑 + bundle/IPA WebUI 四檔 allowlist）。
- **workflow 推送殘留（保護為零揭露）**：本地
  `.github/workflows/ios.yml` 已修到可推狀態（numpy
  釘版在 discovery 前、setup-node 釘版 +
  `REQUIRE_NODE=1` 全域、錨點/順序 static 檢查），
  但本機 `gh` 登入無 workflow scope，**遠端仍跑舊
  workflow、上述保護在遠端為零**，直到 Howard 補
  scope 推送為止；不得宣稱 remote CI 已驗證。CI
  needle 只保留安全/隱私不變式，不全面擴張。
- 釘版（與 `project.yml` / workflow env 同步，升版三處一起改）：
  App 版本 `MARKETING_VERSION 0.1.4`（`project.yml` 單一來源，CI 斷言
  與 Info.plist `CFBundleShortVersionString` 一致；**不是**由 tag 注入）、
  build number = `run_number*100 + run_attempt`（本機預設 2）、
  Bundle ID `com.howard.pedestrian`、iOS 18.0（deployment target 與
  MinimumOSVersion）、iPhone only、Swift 5.0 語言模式、
  Xcode 16.4、XcodeGen 2.49.1（固定 zip + SHA-256）、macos-15 runner、
  actions 釘 commit SHA、artifact 保留 30 天（PR 不 upload）。
- PiP：視訊預覽浮窗（視訊通話型）已編入正式 build、運行時
  開關預設關（使用者可開，開啟時誠實提示背景續跑代價）；
  開啟後偵測中切背景嘗試浮起視訊預覽窗，浮起時相機與偵測
  在背景繼續、浮窗顯示警告橫幅；收起浮窗即暫停偵測，裝置
  不支援多工相機存取/浮起失敗即降級暫停，背景已暫停者回
  前景不自動恢復。`UIBackgroundModes=[audio, voip]`，voip
  供視訊預覽浮窗與背景相機/偵測續跑保活、非通話；非通話
  宣告 voip 上架審核高風險（Guideline 2.5.4），自用側載
  前提，上架版須移除 voip 並停用浮窗；**目前無 build-flag
  切分，產不出無 voip 的上架版（殘留）**，CI 斷言的是自用
  側載版契約。背景相機+推論續跑長時間浮窗明顯增加耗電/
  發熱，未真機量測，開關文案須揭露此代價。
  CI 在 static gate、macOS Preflight、產物/IPA 斷言三層把關
  背景模式恰 [audio, voip]（App/Info.plist 與 project.yml
  逐值一致），static gate 另斷言 Sources/App 無 PiP 條件
  編譯閘門殘留（閘門已移除，PiP 由上方 archive 一併編譯，
  不再另跑閘門開啟的 type-check）、pipEnabled 型別/預設值/
  載入預設恰 false（翻預設即紅）；多工相機契約已改為僅
  PiP 開啟且裝置支援（isMultitaskingCameraAccessSupported）
  時啟用續跑、否則降級暫停，CI 舊「isMultitaskingCamera
  AccessEnabled 明示 false 且無 =true」斷言須同步改契約
  （未同步前 static gate 會紅，屬整合待辦，不可為了過 gate
  把行為改回不續跑），產物斷言 critical framework 必連結
  清單含 AVKit（只在 allowlist 允許不算，static gate 同步
  把關清單本身）。PiP 浮起三情境/預覽與警告橫幅呈現/還原/
  收起即暫停/鎖屏/耗電保活尚未真機驗證（清單見 README），
  驗證前不可宣稱背景偵測可靠持續。
- 模型：五顆 bundled CoreML（**非 OpenCore**）——YOLO26n（imgsz 640、
  nms 烘入）+ YOLO26n-depth（imgsz 768 metric，舊 640 深度模型
  CI/Swift 契約 fail-closed 拒載）+ DepthAnythingV2SmallF16
  （518×392 相對 inverse depth）+ DepthAnythingV3Small（DA3-Small，
  504×504 FP16、輸出 `depth_inv` [1,504,504] 相對 inverse depth、
  越大越近、非公尺）。深度後端三選一（預設 YOLO26n-depth；V2/DA3
  地面錨定、永遠降級）。DA3 provenance：官方
  `depth-anything/DA3-SMALL` revision
  `e08cab65ca0ec38e7826075418411ab90cab4da3`、`model.safetensors`
  137248940 bytes、SHA-256
  `364492e38a3a06d221ac75da7f6621ada3f2361cd24fde11ba79091e9f40efcf`、
  Apache-2.0，`ci/convert_da3.py` 本機自轉（參數化路徑、權重雜湊
  先驗、missing 恰 aux 6 鍵、seed、版本記錄）；授權/provenance 見
  `THIRD_PARTY_NOTICES.md`。DA2/DA3 bundled-only：下載通道契約恰
  雙模型（YOLO 兩顆）尚未擴充，故隨 IPA 內建、IPA 約 107MB。
  bundled 四模型隨 repo 提交、CI 逐檔驗 SHA-256；僅兩顆 YOLO
  完全缺席時才重轉（DA2/DA3 缺席/損壞直接 fail），重轉釘選組合為 Python 3.12.3 /
  numpy 2.3.5 / torch 2.7.0 / torchvision 0.22.0 / coremltools 9.0 /
  ultralytics 8.4.249（`ci/requirements-coreml.txt`），權重以
  `ci/weights.lock.json` 固定 URL + SHA-256 鎖定；transitive 依賴
  未逐一釘版/雜湊，不可宣稱完全可重現。depth 輸出名 bundled 實檔為
  `var_1249`，CI/程式契約只要求恰一路 multiArray、名稱不限。
- 未驗證（CI 尚未實際跑過，不可宣稱通過）：整體 Swift 編譯、
  `WKNavigationDelegate` 兩 `decidePolicyFor` 的
  `@MainActor @Sendable` decisionHandler 簽名與導航鎖實際被呼叫
  （workflow 已把 `nearly matches` 警告致命化，首次 archive log
  須人工確認無此警告）、MainActor isolation 無警告/錯誤。
  真機待驗證清單（fps、柱子綠→黃→紅時機、暫停/恢復訊號可分辨、
  roll 符號、Vision letterbox 框底映射、depth z 定義、硬體
  FOV/stabilization、背景 haptics 完成、PiP 視訊預覽背景續跑等）見
  README，該清單全數
  未驗證；未捲尺校準前 App 永不給綠，CI 綠燈不代表可給綠。
- `ci/ExportOptions-adhoc.plist` / `ExportOptions-testflight.plist` 是未被
  workflow 使用的空佔位（teamID/profile 皆空），留待日後若決定做簽名管線再填。
- `.gitignore` 已擋 `*.p12` / `*.mobileprovision` / `*.xcodeproj/` 等，
  防簽名資產與 XcodeGen 生成物誤提交。

---

## 未來設計（未實作）：CI 簽名管線

以下 §0–§6 是當初為「殼更新免 Howard 重簽」做的設計，**尚未施工**。
目標（未達成）：Howard 只需**最初裝一次**，之後原生殼更新由 CI 自動簽名發布
（他點更新即可，不重簽），日常介面／模型／參數走熱更新包（連重裝都不用）。
他明確說過不可能每次改版都自己重簽——本設計就是把「簽名」這件事從他手上
拿掉，同時把私鑰風險講清楚、壓到最小；是否採用、是否接受 p12 進 GitHub，
仍待他決定（見 §5 風險 1、§6 步驟 1）。在此之前，現況就是上面的 unsigned 自簽。

## 0. 一句話架構（未來設計）

```
push / 手動觸發
  └─ GitHub Actions macOS runner（用完即銷毀的臨時 VM）
       ├─ 臨時 keychain 匯入 p12（secret）＋安裝 provisioning profile（secret）
       ├─ xcodebuild archive（手動簽名，參數全寫死在 repo 設定）
       ├─ export IPA（Ad Hoc 或 App Store/TestFlight 兩種 exportOptions）
       ├─ Ad Hoc：IPA 上傳 GitHub Release（私有 repo）→ Howard 下載安裝
       └─ TestFlight：App Store Connect API key 上傳 → TestFlight App 點更新
熱更新包（已部署公開 dist repo；本機 pack，不走 CI workflow）
  └─ 打包 WebUI 三檔/參數 → Ed25519 簽 manifest → 推送 hotupdate-dist/
     → App 啟動檢查下載驗簽套用（模型走獨立下載通道 ModelStore、已實作未部署；見 hotupdate/README.md）
```

三把鑰匙、三個信任域，**絕不混用**：

| 鑰匙 | 用途 | 放哪 | 外洩後果 |
|---|---|---|---|
| Apple Distribution p12＋密碼 | 簽原生殼 IPA | GitHub environment secret（Howard 自己貼） | 等於整個 Team 簽名身分，可簽任意 App |
| App Store Connect API key（.p8） | 上傳 TestFlight | GitHub environment secret | 可上傳/管理該帳號 App（依角色） |
| Ed25519 熱更新 seed | 簽熱更新 manifest | repo 外本機離線保管（不進 GitHub） | 可推送假介面/參數到已安裝 App |

---

## 1. 管道選擇：Ad Hoc vs TestFlight（先定這個，workflow 才寫得下去）

| | Ad Hoc | TestFlight 內部 |
|---|---|---|
| 需要 | Distribution 憑證＋Ad Hoc profile（含裝置 UDID） | Distribution 憑證＋App Store profile＋ASC App record＋API key |
| 有效期 | profile/憑證約 1 年 | **每 build 90 天到期**，至少每季發一次殼 |
| 安裝方式 | 下載 IPA 自行安裝（需電腦工具或企業式 OTA 連結） | TestFlight App 內點更新，最省事 |
| 審核 | 無 | 內部測試免 Beta Review；外部測試需審 |
| 到期/撤銷後果 | 憑證撤銷或 profile 到期，已安裝 App 可能無法啟動 | build 到期不能開，但更新新 build 即恢復 |
| 適合 | 只裝本人一台、干擾最少 | 更新體驗最好、之後加測試者方便 |

建議：**先 Ad Hoc 跑通**（資產最少、不用 ASC record），殼穩定後再加 TestFlight 通道；
兩通道共用同一個 archive job，只差 export 與上傳步驟。注意現行版
已宣告 `UIBackgroundModes=[audio, voip]`：PiP 編入正式 build、
運行時開關預設關，開啟切背景浮起視訊預覽窗、相機與偵測繼續、
浮窗顯示警告橫幅，收起浮窗即暫停偵測、不支援多工相機降級
暫停；voip 供浮窗與背景續跑保活、非通話。自用 Ad Hoc/
TestFlight 內部無審核問題，但**外部測試
與上架高風險**（Guideline 2.5.4），上架版須移除 voip 宣告並
停用浮窗（殼切分/改版），不可宣稱現行版可直接上架；目前無
build-flag 切分，產不出無 voip 的上架版（殘留）。開啟 PiP 後
voip 程序保活的耗電/發熱未真機量測。

---

## 2. 使用者需提供清單（僅未來簽名設計需要；現行 unsigned 路徑不需提供任何 secret）

> 現況提醒：本節清單是日後若決定施工簽名管線才需要的資產確認。
> 現在的 unsigned + 自簽流程不需要 Howard 把 p12/profile/任何 secret 交給 CI。

（Howard 本人操作，Muse 不經手私鑰）

### 2.1 先確認（不用給任何檔案，先回答問題）

- [ ] p12 是 **Apple Distribution** 還是 Apple Development？（Ad Hoc/TestFlight 都要 Distribution；
      Development 只能裝已註冊裝置的除錯版，不能走這條管線分發）
- [ ] p12 到期日、對應 Team ID
- [ ] Bundle ID（選定不隨意換，換了等於另一個 App，資料/權限不繼承）
- [ ] 是否已有對應 provisioning profile（Ad Hoc / App Store 各一）；沒有的話要能登入
      Apple Developer 網站產生（需帳號權限）
- [ ] 走 Ad Hoc：iPhone UDID 是否已加入 profile
- [ ] 走 TestFlight：App Store Connect 是否已有 App record、帳號角色能否上傳
- [ ] 開發者會員續費狀態與到期日
- [ ] GitHub 帳號與 repo（**必須 private**）；是否願意付 macOS runner 分鐘數
      （private repo 的 macOS runner 計費約為 Linux 的 10 倍，一次 build 約 10–20 分鐘）

### 2.2 之後由 Howard 自己貼入 GitHub secrets（不經聊天、不經 Muse）

在 repo → Settings → Environments 建受保護 environment（`ios-release`），
各自設 required reviewer = Howard 本人（發布前人工核准）。Secrets 清單：

`ios-release` environment：
- `IOS_DIST_CERT_P12_BASE64` — p12 檔 base64（本機 `base64 -i cert.p12 | pbcopy`）
- `IOS_DIST_CERT_PASSWORD` — p12 密碼
- `IOS_PROFILE_ADHOC_BASE64` — Ad Hoc `.mobileprovision` base64
- `IOS_PROFILE_APPSTORE_BASE64` — App Store `.mobileprovision` base64（走 TestFlight 才需要）
- `ASC_API_KEY_P8_BASE64` / `ASC_API_KEY_ID` / `ASC_API_ISSUER_ID` — TestFlight 上傳用（最小角色，
  不要給 Admin；自動 provisioning 才需要更高權限，本管線用手動 profile，不需要）
- `KEYCHAIN_PASSWORD` — CI 臨時 keychain 密碼（隨機產生即可，與其他密碼無關）

熱更新 seed **不進 GitHub**：本期發版在本機 pack，seed 只放在 repo 外
（離線目錄 + 加密備份，見 `hotupdate/README.md` §4），不建 `hotupdate`
environment、不放 secret。公鑰填入 `HotUpdate.swift` 隨殼發布。

非 secret、直接寫進 repo 設定檔（workflow env / `project.yml`；現行無 `ci/config.env`，不要引用不存在的檔案）：
Team ID、Bundle ID（現行 `com.howard.pedestrian`）、scheme 名（`Pedestrian`）、Xcode 版本（現行釘 16.4）、export method。這些不是秘密，寫死反而可稽核。

**紅線**：p12 與密碼不進聊天、不進一般檔案、不進 repo、不進 build artifact/log。
Base64 只是編碼不是加密，貼進 secret 前在本機處理，貼完刪掉剪貼簿與暫存檔。

---

## 3. Workflow 設計（原生殼）

### 3.1 觸發與防護

- 觸發：`workflow_dispatch`（手動選通道 adhoc/testflight）＋ `v*` tag push。
  **不**在一般 push/PR 自動簽名——簽名 job 只在受保護 environment 跑，
  fork PR 永遠拿不到 secrets（GitHub 預設行為，不要改）。
- `permissions: contents: read` 起步；Ad Hoc 發 Release 才在該 job 給 `contents: write`。
- 第三方 Actions 一律固定 commit SHA（不用 `@v4` 浮動 tag），升級走 PR 審查。
- main branch protection：workflow 檔案變更需 PR＋審查（能改 workflow = 能偷 secrets）。
- runner：`macos-15`（或當時含目標 Xcode 的最新版），Xcode 版本用
  `xcode-select` 明確指定並印出 `xcodebuild -version` 進 log，避免 runner 升級悄悄換工具鏈。

### 3.2 簽名步驟（手動簽名，不用 automatic signing）

理由：automatic signing 需要 ASC API key 有 provisioning 權限、會在 CI 上產生/下載
憑證與 profile，行為不透明且權限較大。手動簽名把「用哪張憑證、哪個 profile」
寫死在 repo，可稽核、可重現。

```yaml
# .github/workflows/ios-release.yml（骨架，施工時依實際專案填）
name: iOS Release
on:
  workflow_dispatch:
    inputs:
      channel: { type: choice, options: [adhoc, testflight], required: true }
  push:
    tags: ['v*']
permissions:
  contents: read
jobs:
  build:
    runs-on: macos-15
    environment: ios-release        # 受保護：需 Howard 核准才跑、secrets 只在此可見
    steps:
      - uses: actions/checkout@<固定SHA>
      - name: 選 Xcode 版本
        run: sudo xcode-select -s /Applications/Xcode_16.4.app && xcodebuild -version  # 與現行釘版一致，升版同步 project.yml
      - name: 匯入憑證到臨時 keychain
        env:
          P12_B64: ${{ secrets.IOS_DIST_CERT_P12_BASE64 }}
          P12_PW: ${{ secrets.IOS_DIST_CERT_PASSWORD }}
          KC_PW: ${{ secrets.KEYCHAIN_PASSWORD }}
        run: |
          KC=$RUNNER_TEMP/ci.keychain-db
          security create-keychain -p "$KC_PW" "$KC"
          security set-keychain-settings -lut 21600 "$KC"
          security unlock-keychain -p "$KC_PW" "$KC"
          echo "$P12_B64" | base64 --decode > $RUNNER_TEMP/cert.p12
          security import $RUNNER_TEMP/cert.p12 -k "$KC" -P "$P12_PW" \
            -T /usr/bin/codesign -T /usr/bin/security
          security set-key-partition-list -S apple-tool:,apple: -s -k "$KC_PW" "$KC"
          security list-keychains -d user -s "$KC"
          rm $RUNNER_TEMP/cert.p12
      - name: 安裝 provisioning profile
        env:
          PROFILE_B64: ${{ secrets.IOS_PROFILE_ADHOC_BASE64 }}  # testflight 通道換 APPSTORE
        run: |
          mkdir -p ~/Library/MobileDevice/Provisioning\ Profiles
          echo "$PROFILE_B64" | base64 --decode > \
            ~/Library/MobileDevice/Provisioning\ Profiles/ci.mobileprovision
      - name: Archive（手動簽名）
        run: |
          xcodebuild archive \
            -project Pedestrian.xcodeproj -scheme Pedestrian \
            -configuration Release -destination 'generic/platform=iOS' \
            -archivePath $RUNNER_TEMP/Pedestrian.xcarchive \
            CODE_SIGN_STYLE=Manual \
            DEVELOPMENT_TEAM=<TEAM_ID> \
            CODE_SIGN_IDENTITY="Apple Distribution" \
            PROVISIONING_PROFILE_SPECIFIER="<profile 名稱>"
      - name: Export IPA
        run: |
          xcodebuild -exportArchive \
            -archivePath $RUNNER_TEMP/Pedestrian.xcarchive \
            -exportOptionsPlist ci/ExportOptions-${{ inputs.channel }}.plist \
            -exportPath $RUNNER_TEMP/export
      - name: 清理 keychain（成功失敗都跑）
        if: always()
        run: security delete-keychain $RUNNER_TEMP/ci.keychain-db || true
```

`ExportOptions-adhoc.plist`：`method=ad-hoc`、`teamID`、`signingStyle=manual`、
`provisioningProfiles` 對應 Bundle ID → profile 名稱。
`ExportOptions-testflight.plist`：`method=app-store-connect`（新版 Xcode 名稱，
舊版 `app-store`），其餘相同。

版本號：現行 `MARKETING_VERSION 0.1.4` 為 `project.yml` 單一來源
（CI 斷言與 Info.plist 一致），**未**由 tag 注入；未來簽名管線若改由
tag 注入，須同步改 `project.yml` 與 CI 版本斷言，不可只改 workflow。
`CURRENT_PROJECT_VERSION`（build number）沿用現行
`run_number*100 + run_attempt`（rerun 不撞號），確保 TestFlight
每版遞增、不可重複。

### 3.3 發布步驟

- **Ad Hoc**：IPA＋dSYM 上傳到 private repo 的 GitHub Release（tag 對應版本）。
  Howard 下載後用電腦工具安裝；覆蓋安裝（同 Team、同 Bundle ID）保留資料與權限。
  IPA 本身含簽名但不含私鑰，可放 Release；**xcarchive 不要上傳**（含更多中間產物）。
- **TestFlight**：用 ASC API key 上傳，`xcrun altool --upload-app` 或
  `xcrun notarytool` 不適用 iOS；實務用 fastlane `pilot` 或 Apple 官方
  `xcrun altool --upload-package`（依 Xcode 版本）。API key 檔案只寫入
  `$RUNNER_TEMP`、用後刪除；上傳後到 ASC 確認 processing 完成、內部測試群組可見。
- 兩通道都把 build 資訊（版本、commit SHA、通道、Xcode 版本）寫進 Release notes / log，
  出問題可追溯「這台手機裝的是哪個 commit」。

### 3.4 替代方案（不採用但記錄）

- **fastlane match**：憑證/profile 存加密 git repo 共享。適合多人團隊；
  單人自用多一層金鑰與 repo 要管，且 match 本身要 ASC 權限，本專案不用。
- **Xcode Cloud**：Apple 官方 CI、簽名整合最好，但需 ASC 設定與付費額度，
  且熱更新 workflow 仍要另外處理；若之後上架可再評估。
- **本機 Mac 手動簽**：Howard 的 laptop 是否 Mac 未確認，且回到「每次都要他操作」
  的老問題，只作 CI 故障時的備援。

---

## 4. 熱更新發布（已部署公開 dist repo；本機 pack，不走 CI）

與殼完全分開：不同金鑰、不同觸發。殼一年更新幾次，熱更新包可能每週
發，權限面必須隔離——CI 不持有熱更新 seed、不發包，發版在本機完成；
CI 對熱更新只做把關（見現況段）。完整流程、金鑰保管與輪替見
`hotupdate/README.md`，本節只記 CI 相關契約：

- **託管 URL**（寫死在殼內）：
  `https://raw.githubusercontent.com/Howard4995/pedestrian-alert-dist/main/hotupdate-dist/manifest.json`，
  WebUI 三檔與 manifest 同目錄。**部署前提**：raw 未登入存取要求 repo
  公開；repo 目前 private 且 `hotupdate-dist/` 尚未推送，App 抓不到
  manifest、顯示檢查失敗並誠實退 bundled，屬預期。託管三選項待
  Howard 拍板（未拍板前不部署）：(a) 公開整個 repo——整個 git 歷史
  含已刪檔案公開、fork/clone 後轉 private 收不回、模型權重授權
  散布、公開前歷史 secret 掃描，且與 §0 以下 p12 進 CI 需 private
  直接衝突；(b) 另開只放 manifest + 三檔的公開 repo/Pages/R2 靜態
  託管、原始碼維持 private（推薦；殼未正式安裝前改 URL 幾乎零成本，
  現在是免費窗口，改 URL 需發新殼）；(c) VPS 靜態託管——網域/TLS
  到期、主機被入侵可扣留更新或重播舊包、需可用性監控（改 URL 同樣
  需新殼）。帳號/repo/`main` 任一改名 URL 即死、需新殼，目前無
  可用性監控。未完成前不可宣稱已部署。
- **發版流程**（完整版見 `hotupdate/README.md` §5）：本機
  `hotupdate.py pack`（seed 在 repo 外 0600/目錄 0700；工具硬擋
  三檔不齊、版號 <2026.12.20-1 或 <bundle 標記 2026.12.21-48（標記與 dist 同步相等）、改名 seed
  簽入、pubkey 不符殼內錨；env seed 預設拒 `--allow-env-seed`
  才放行；`keygen --force` 須加 `--i-understand-rotation`；危險
  旗標雙旗標：`--allow-model`+`--i-understand-model-not-enabled`、
  測試鑰雙旗標、`--allow-placeholder-zip`，皆只供離線測試）→
  `verify` packs 存檔（無 `--files-root` 須明加
  `--signature-only`，發版不可用）→ 複製三檔 + manifest 到
  `hotupdate-dist/` 根（三檔先、manifest 最後，舊版 packs 存檔
  先移出 dist，`packs/` 恰留本次版）→
  `python3 hotupdate/hotupdate.py verify-dist --dist hotupdate-dist`
  （預設殼內信任錨驗簽）→ 確認 main/工作樹乾淨後 git add/commit/
  push → 部署後未登入 curl 驗 raw URL（不用登入瀏覽器，避免
  private 誤判）→ App 啟動/停止偵測時檢查確認（偵測中只下載
  暫存、停止後 `applyPendingInstallIfSafe` 切槽；下載 deadline
  240 秒可取消）。同一次 commit 同推時 CDN 逐檔快取可短暫新
  manifest + 舊三檔，裝置雜湊失敗屬預期、等待數分鐘重試。任一
  步失敗整包丟棄維持現行版；切槽後試啟動未確認上限 3 次自動
  回退 lastKnownGood/bundled（第一次耗盡 7 天冷卻、第二次永久
  封殺），discard 只有 `packFault` 記失敗版號、
  `transient`/`shellSide` 本次抑制下次重試，rollback 只認
  lastKnownGood 否則退 bundled（操作者須知見
  `hotupdate/README.md` §5.9）。
  Kill switch
  = 發版號更高、內容為 last-known-good 的包（完整程序與限制見
  `hotupdate/README.md` §5.5；刪 manifest/轉 private 不會讓已套壞包
  裝置退回）。
- **版號**：格式統一 `YYYY.MM.DD-<seq>`、dash 分隔、seq ≥ 1（無
  seq 0）；內建標記 `WebUI/version.json` = `2026.12.21-48`（與 dist 同步相等），首包
  `2026.12.20-1` 為歷史，目前 dist `2026.12.21-48`（
  三檔與現行 WebUI 一致、minShell 0.1.4、`parameters {}`），殼內重播下限
  `minimumPackVersion = "2026.12.20-1"`，數值比較、防降版與重播
  下限由客戶端強制。
- **包邊界**：恰 WebUI 三檔 + 白名單參數（整組取代、上下限夾制）；
  **模型熱更新未啟用**，含模型檔整包拒絕。警告決策永遠在原生殼，
  新增參數白名單項目 = 改殼 = 走殼更新管線。
- **CI 把關**：static gate（`static-checks`，永遠跑）跑
  `ci/static_checks.py`——dist 根佈局驗證（根恰 manifest + 三檔 +
  `packs/`、根 manifest 以殼內公鑰驗簽、根三檔 hash、根與
  `packs/<根版號>/` 逐位元組相同、版號 > bundle 標記且
  ≥ `minimumPackVersion`、minShell ≤ 現行殼、參數包絡與跨參數
  規則）、同步常數交叉比對（hotupdate.py / HotUpdate.swift /
  project.yml / README 的參數上下限/預設/gap 0.8/ratio 1.4、
  UI 三檔/副檔名白名單、殼版號、manifest URL）、seed 掃描
  （檔名 + 44 字元 base64 seed 形狀內容，白名單僅殼內公鑰與
  已知測試公鑰；殘留：去 padding/urlsafe/hex/拆行認不出）、
  `hotupdate/test_hotupdate.py`、python canonical 向量
  （`canonical_test_vectors()`）、`WebUI/version.json` 標記斷言；
  macOS job 以釘版 swiftc 編 `Sources/HotUpdate.swift` +
  `ci/canonical_vector_check.swift` 實跑 Swift canonical 向量；
  bundle/IPA 斷言 WebUI 恰四檔（含 `version.json`）allowlist 與
  逐檔雜湊。canonical 或同步常數任一漂移，簽出的包在裝置端
  必敗，必須在 gate 就紅。dist-only 變更跳過 macOS build，
  static gate 不跳。
- **push 即部署的防護**：dist push 到 `main` 即等於部署，CI 事後
  跑、紅燈擋不住已推送內容。建議：`main` branch protection（禁
  force-push/刪分支）、`hotupdate-dist/` 變更走 PR、required
  status check 設 **`static-checks`**（`unsigned-ipa` 在
  dist-only 變更被跳過、回報 skipped 不擋 merge，當唯一
  required check 等於無把關）、workflow 變更需審查（清單見
  `hotupdate/README.md` §5.8；目前是否已設定以 GitHub 設定為準）。

---

## 5. 風險清單（先講清楚再施工）

1. **p12＋密碼進 GitHub = 信任 GitHub 與 repo 管理者。** 任何能改 workflow 檔案、
   或有 repo admin 權限的人，理論上都能讓 CI 把私鑰外洩（secret 在 log 中會被遮罩，
   但惡意 workflow 可以編碼後外傳）。緩解：private repo、branch protection、
   environment 人工核准、第三方 Actions 固定 SHA、最小 token 權限。
   **若 Howard 不接受這個信任等級，替代是他本機 Mac 手動簽**——CI 自動化與
   私鑰不出本機不可兼得，這是他要做的取捨，不是技術問題。
2. **爆炸半徑**：p12 是整個 Team 的簽名身分，不是只限這個 App；外洩可簽其他 App，
   撤銷又可能讓已安裝 Ad Hoc 版無法啟動。發現外洩的處置：立即撤銷憑證、換新憑證＋
   重發 profile＋重發殼，預先寫好步驟不要臨場想。
3. **到期是常態故障**：憑證/profile 約 1 年、TestFlight build 90 天、會員年費。
   設 60/30/7 天提醒（行事曆或排程 workflow 開 issue）；新舊憑證重疊期先發新殼再換。
   到期當天才發現 = App 打不開且 CI 簽不出來。
4. **macOS runner 成本與版本漂移**：private repo macOS 分鐘數貴；runner 映像更新
   可能移除舊 Xcode。固定 Xcode 版本、build 失敗先看 runner 變更公告。
5. **voip 審核風險（現行已宣告、自用側載前提）**：現行版
   `UIBackgroundModes=[audio, voip]`，voip 供 PiP 視訊預覽
   浮窗與背景相機/偵測續跑保活（開關預設關、開啟切背景浮起
   預覽窗續跑、收起即暫停、不支援多工相機降級暫停、非通話）。
   自用 Ad Hoc/TestFlight 內部無審核；外部
   測試/上架高機率被 Guideline 2.5.4 拒。**目前無 build-flag
   切分，產不出無 voip 的上架版（殘留）**：上架前須先做殼切分
   （自用版含 voip、上架版移除 voip 並停用浮窗），不要等送審
   被拒才改架構；CI 現行斷言恰 [audio, voip] 防宣告漂移，
   上架切分時須同步改 CI 契約（背景模式、pipEnabled 預設、
   多工相機契約、AVKit critical 清單）。開啟 PiP 後背景相機+
   推論續跑，長時間浮窗耗電/發熱未真機量測，須在開關文案
   揭露並列入真機驗證。
6. **熱更新 seed 外洩 = 可推送假介面/參數**：seed 只在 repo 外本機
   保管、不進 GitHub/CI，CI gate 掃 repo 與 `hotupdate-dist/` 的
   seed/私鑰檔名與格式防誤提交（進 git 歷史即視同外洩，刪檔救不回）。
   App 端參數上下限與 UI 邊界是最後防線，警告邏輯碰不到；seed 遺失
   則簽不出新包（含 kill switch）。現況 seed 在 repo 外
   `~/workspace/pedestrian-hotupdate-keys/seed.b64`（0600、無離線
   備份）。復原/輪替都是新金鑰對（產在新目錄、不用 `--force` 覆寫
   舊 seed）+ 新公鑰進新殼 + 提高 `minimumPackVersion` + 重新自簽
   安裝；單公鑰無雙鑰重疊期，換鑰即 flag day，舊殼永久擱淺只能
   逐台換殼。所以 seed 加密離線備份 + 還原演練與殼更新管線必須
   永遠可用。細節見 `hotupdate/README.md` §4。
7. **供應鏈**：`actions/checkout` 等第三方 action 被攻破可竊 secrets。
   固定 SHA、少用第三方 action（能用 shell 寫的不要裝 action）、
   上傳 TestFlight 優先用 Xcode 內建工具而非社群 action。
8. **secret 進 log/artifact**：禁止 `echo` secret、禁止上傳 xcarchive 與
   keychain、debug 時不要開 `set -x` 印環境變數。GitHub 遮罩不是保證（編碼後不遮）。

---

## 6. 施工順序（未來簽名設計；資產確認後）

> 現況對照：步驟 4 的 unsigned build 已是現行路徑（`ios.yml` 的 `unsigned-ipa`
> job，產物由 Howard 自簽）；步驟 1–3、5、7 的簽名/Ad Hoc/TestFlight 部分
> 均未施工。熱更新已接通本機但未部署（託管三選項未拍板、`hotupdate-dist/` 未推送，見 §4）。

1. Howard 回答 §2.1、決定 Ad Hoc 先行或直接 TestFlight、決定是否接受 p12 進 GitHub。
2. 建 private repo、放原生專案（`.xcodeproj` 由 XcodeGen 依 `project.yml` 生成、
   不版控，見 `.gitignore`）。
3. Howard 自己建 environments、貼 secrets、設 required reviewer 與 branch protection。
4. 先跑 **unsigned build**（`CODE_SIGNING_ALLOWED=NO`）驗證專案能在 CI 編譯，
   再開簽名 job——把「編不過」與「簽不過」分開除錯。（已完成：即現行路徑）
5. Ad Hoc 首發：CI 簽出 IPA → Howard 安裝 → 真機驗震動/相機/熱更新/
   PiP 視訊預覽（預設關不浮窗且切背景暫停；開啟後浮起三
   情境——回主畫面/切其他 App/鎖屏解鎖——浮起預覽窗、相機
   與偵測續跑、警告橫幅顯示；預覽呈現、點窗還原、收起浮窗
   即暫停/關開關立即收窗、不支援多工相機降級暫停、鎖屏
   行為、長時間背景續跑耗電保活對照；完整清單見 README）
   （模擬器驗不了）。
6. 熱更新已接通本機（canonical 雙端 CI 驗證、UI 三檔白名單、安裝/
   消費端、試啟動/discard 分級/rollback LKG、verify-dist、CI dist
   驗證與 App 呼叫端接線皆已施工，模型下載通道已實作未部署，未編譯/真機驗證）；
   剩下的是部署：Howard
   拍板託管三選項（公開整個 repo / 另開公開靜態託管（推薦）/ VPS
   託管，見 §4），推送 `hotupdate-dist/` 目前 dist `2026.12.21-48` 後
   未登入 curl 驗 URL + 真機驗啟動檢查全鏈。未拍板前不部署，在此
   之前不可宣稱已部署。
7. 需要時加 TestFlight 通道；設到期提醒（憑證/profile/會員/TestFlight 90 天）。

未驗證事項（未來簽名設計）：Howard 的 p12 類型與到期、profile 是否存在、
ASC record、付費意願、laptop 是否 Mac（影響本機備援）。
（Bundle ID 已定為 `com.howard.pedestrian` 並由 CI 斷言，不在此列。）
以上任一未定，簽名管線只能停在設計，不能宣稱可用；現行 unsigned 自簽路徑
不受這些事項影響。
