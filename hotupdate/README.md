# 熱更新：打包工具、發版流程與金鑰保管

狀態：**已部署至公開 dist repo**（2026-12-21 查證：本機與公開
`Howard4995/pedestrian-alert-dist` 皆目前 dist `2026.12.21-65`，
主 repo `pedestrian-alert-ios` 本機工作樹同版、遠端待推送；
bundle 標記 `WebUI/version.json` 為 `2026.12.21-64`，dist -65
（minShell 0.1.5，FPS 參數 depthTargetFps=20/detectionTargetFps=15）與標記同步相等，bundled 三檔即 dist 三檔，新殼不被同內容包接管）。客戶端（`../Sources/HotUpdate.swift`、
`../Sources/WebUILoader.swift`）已實作啟動檢查、Ed25519 驗簽、逐檔雜湊、
A/B 槽切換、試啟動確認、discard 分級與 rollback 只認 lastKnownGood
（§5.9）；打包工具 `hotupdate.py` 有 `keygen` / `pack` / `verify` /
`verify-dist` 四個指令，CI static gate 驗 dist 根佈局、同步常數與
seed 形狀（§6）。目前 dist `2026.12.21-65`：`hotupdate-dist/`
根目錄放 manifest + 三檔，`hotupdate-dist/packs/2026.12.21-65/`
為同版存檔（packs 恰一版）；三檔與現行 WebUI 一致、
`parameters` 為 `{}`。首包 `2026.12.20-1` 為歷史。公開 dist repo
已推送同版（裝置實際抓的那份）；本機 workflow 尚未部署至
主 repo 遠端（§7，P0-6 待 Howard 補 workflow scope），真機
是否已成功套用仍以裝置回報為準，不可僅憑
推送宣稱免重簽更新已在真機驗證。

> App 呼叫端已接線（`../App/ContentView.swift`）：啟動儘早
> `beginLaunchTrialCheck`、偵測/前景狀態同步 `setDetectingActive`、
> 停止偵測後 `applyPendingInstallIfSafe`、UI ready + 參數同版後
> `confirmHealthy`，outcome 文案含試啟動/暫存/冷卻專屬句（§5.9）。
> 尚未真機/編譯驗證（見根 README 待驗證清單），不可宣稱已驗證。

目標：Howard 裝一次 IPA 之後，介面（WebUI 三檔）與受上下限驗證的參數走
熱更新包，App 啟動時自己檢查更新，不重簽、不重裝；原生殼只在改功能時
更新。**UI 熱更新包不含模型**：manifest 含模型檔（`.zip/.mlmodel/
.onnx/.bin` 或 `model/` 路徑）整包拒絕，不忽略、不半套用。模型走
獨立下載通道 `Sources/ModelStore.swift` + `model_pack.py`：同一
manifest 格式/同一 Ed25519 公鑰，內容恰雙 `.mlpackage` 6 檔
（恰 YOLO26n + YOLO26nDepth；契約尚未擴充到四模型，
DepthAnythingV2SmallF16 與 DA3-Small（`DepthAnythingV3Small`，
官方 `depth-anything/DA3-SMALL` revision
`e08cab65ca0ec38e7826075418411ab90cab4da3`、Apache-2.0、
504×504 FP16 自轉、輸出 `depth_inv` 相對 inverse depth，
provenance 見 `../THIRD_PARTY_NOTICES.md`）為 bundled-only
隨 IPA 內建，IPA 約 107MB，不走此通道、不可塞進雙模型 manifest）、
parameters 空；首次下載存 Application Support、離線用下載版、
bundle 內建備援；託管預設公開 dist repo 的 GitHub Release 資產
（原 repo private 資產未登入抓不到），URL 可設定。詳見
`model_pack.py` docstring 與根 README 架構節。

釘版事實（升版須同步程式/文件）：殼版本以 `../project.yml`
`MARKETING_VERSION` 為準（現行 0.1.5）（工具每次交叉比對、讀不到直接失敗）；
bundle 標記以 `WebUI/version.json` 為準（工具每次讀取該檔，
**不硬編碼** bundled 版號，讀不到/解析失敗直接失敗，見 §3）；
殼內重播下限
`minimumPackVersion = "2026.12.20-1"`（低於此版的已簽包一律拒絕）；
首包 `2026.12.20-1`（歷史）；目前 dist `2026.12.21-65`；新 WebUI/FPS 參數依賴殼 0.1.5 的 depthTargetFps/detectionTargetFps 消費，故 UI dist 的 minShell 隨殼升 0.1.5；bundle 標記 `2026.12.21-64`，dist -65 帶 FPS parameters 必須 > 標記才勝出（等於標記帶參數為同版不同內容），三檔與現行 WebUI 一致；未來發新包須同批升標記，新包版號 > 標記才勝出舊殼。舊殼 0.1.4 收到 -65 會以 minShell 不相容拒絕並繼續使用內建 UI，文案提示更新 App；降版/重裝舊殼路徑未驗。model pack 的 IO 契約未變，minShell 獨立維持 0.1.3，不隨 UI 升版。manifest URL（寫死在殼內）=
`https://raw.githubusercontent.com/Howard4995/pedestrian-alert-dist/main/hotupdate-dist/manifest.json`；
公鑰已寫入殼；seed 在 repo 外
`~/workspace/pedestrian-hotupdate-keys/seed.b64`（權限 0600、**無離線
備份**，遺失後果見 §4）。

## 1. 架構與託管決策（已採 (b) 公開 dist repo）

```
打包端（本機，seed 在 repo 外）
  pack src（index.html / style.css / bridge.js；params.json 放 src 外）
    └─ hotupdate.py pack → packs/<版號>/（manifest.json 已簽名 + 三檔）
發布（根目錄 = 通道指標，三檔先、manifest 最後更新）
  hotupdate-dist/
    ├── manifest.json     ← 通道指標，最後才更新
    ├── index.html
    ├── style.css
    ├── bridge.js
    └── packs/<版號>/     ← 恰目前版存檔（manifest + 三檔）；舊版移出 dist
App（原生殼）
  啟動/停止偵測時抓 manifest → 驗簽 → 逐檔 hash → 寫入閒置
  A/B 槽 → 切換指標並進入試啟動（pending-trial，健康確認後才記
  lastKnownGood；未確認啟動上限 3 次自動回退，§5.9）。偵測進行中
  只下載/驗證/暫存、不切槽，停止偵測後 applyPendingInstallIfSafe
  才切。整體下載 deadline 240 秒、可取消
```

- 三檔與 manifest 同目錄，客戶端以 manifest 所在目錄解析相對路徑。
  換託管位置 = 改 URL = 發新殼重新自簽。
- **部署現況**：已採 (b)：公開 repo
  `Howard4995/pedestrian-alert-dist` 託管 `hotupdate-dist/`，
  主 repo 維持 private。2026-12-20 查證本機、公開 dist repo
  皆目前 dist `2026.12.21-65`（主 repo 本機工作樹同版）。
- **託管三選項（歷史決策記錄，現行採 (b)）：**

  **(a) 公開整個 repo**（現行 URL 不變，殼不用改）。後果必須先講清：
  公開的是**整個 git 歷史，含已刪除的檔案**，不是只有目前的檔案；
  任何人 fork/clone 之後，之後再轉回 private 也**收不回**已散布的
  副本；repo 內四顆 bundled 模型權重（YOLO 兩顆 AGPL、DA3
  Apache-2.0、DA2 授權未查證，見 `../THIRD_PARTY_NOTICES.md`）
  隨之公開散布，須先確認授權（AGPL 等）允許這樣散布；公開前必須做
  **歷史 secret 掃描**（全歷史、含已刪檔案，不只是工作樹），掃到
  secret 視同已外洩、要輪替，不能只刪檔；且與 `../CI.md` 未來設計
  「p12 進 CI 需 repo private」**直接衝突**——選 (a) 等於放棄或重做
  那條簽名管線設計。

  **(b) 另開只放 manifest + 三檔的公開託管，原始碼維持 private
  （推薦）**：例如另開一個只含 `hotupdate-dist/` 內容（根 manifest +
  三檔，視需要加 `packs/` 存檔）的公開 repo（raw 或 GitHub Pages），
  或 Cloudflare R2 等靜態託管。原始碼、模型、歷史都不公開，公開面
  只有本來就要送到裝置上的介面三檔與 manifest。代價：manifest URL
  與現行殼內寫死的不同，須發新殼改 URL 並重新自簽——但**殼尚未正式
  安裝前改 URL 幾乎零成本，現在正是免費窗口**；等殼裝上裝置、開始
  靠熱更新之後再換託管，就要全裝置換殼。

  **(c) VPS 靜態 HTTPS 託管**：同一組檔案放 VPS，殼內 URL 改指 VPS
  網域（同樣要發新殼）。代價與風險：網域與 TLS 憑證有到期日，過期
  即全裝置抓不到更新（且 URL 寫死、無法遠端改）；主機被入侵時攻擊者
  雖簽不出新包（seed 不在 VPS 上），但可**扣留更新**（永遠回舊版或
  不回應）或**重播舊包**（重播下限 `minimumPackVersion` 與已安裝
  版號比較會擋掉低於下限/已安裝的包，但「扣留新版」擋不住）；需要
  可用性監控（定期未登入抓 URL 檢查），否則掛了沒人知道。

- **識別字脆弱性**：現行 URL 把 GitHub 帳號名、repo 名、`main` 分支名
  都寫死在殼內；任一改名/轉移/刪分支，URL 即死、所有已安裝殼永遠
  抓不到更新，只能發新殼救。選 (b)/(c) 時同理：託管的帳號/repo/
  網域/路徑一經寫入殼就不可輕改。目前**無可用性監控**，託管掛掉
  只會表現為 App 檢查失敗，要靠人工 curl 才發現（§5.4）。
- **快取**：raw/Pages/R2 等託管有 CDN 快取，推完後 App 不一定立刻
  看到新版（通常數分鐘內）；URL 寫死在殼內，**無法 cache-bust**
  （不能加 query string 強制刷新）。不要用「推完馬上重開 App 沒
  更新」判定失敗，先用未登入 curl 抓 URL 確認內容（§5.3）。
- **發布順序**：先更新三檔、最後才更新 `manifest.json`。App 抓到
  manifest 時三檔必須已經是同版，否則雜湊失敗、整包丟棄維持現行版
  （同一次 commit 同推時的短暫不一致見 §5.3）。

## 2. 包內容邊界

本期只放介面三檔與參數，工具與客戶端雙邊強制：

| 允許 | 拒絕 |
|---|---|
| `index.html` / `style.css` / `bridge.js`（恰此三名、根目錄、三檔全有或全無） | 三檔不齊（缺一 pack/verify 硬擋、客戶端整包拒）、其他 html/css/js、可執行碼（`.swift/.dylib/.framework/.sh/.wasm` 等） |
| 白名單參數（見下，整組取代） | 模型檔（未啟用，見上）、symlink、隱藏檔、空檔、路徑穿越 |
|  | 白名單外參數、超上下限參數、單檔/整包超上限 |

參數白名單與上下限（簽發端 `PARAMETER_BOUNDS` 與客戶端
`parameterBounds` 已同步收緊，CI 交叉比對漂移即紅）：

| 參數 | 允許範圍 | 殼預設（缺席時有效值） |
|---|---|---|
| `vehicleNightThreshold` | 0.45–0.70 | 0.55 |
| `personThreshold` | 0.35–0.60 | 0.45 |
| `dangerTtcSeconds` | 1.5–2.2 | 1.8 |
| `cautionTtcSeconds` | 2.4–3.8 | 3.0 |
| `predictMissFrames` | 1–10（整數） | 5 |
| `depthTargetFps` | 1–20（整數） | 20 |
| `detectionTargetFps` | 1–20（整數） | 15 |
| `warningTriggerFrames` | 1–5（整數） | 3 |
| `warningCancelFrames` | 1–10（整數） | 5 |
| `roadQueryRadiusM` | 24–36 | 30 |
| `roadEnterM` | 8–10 | 9.5 |
| `roadExitM` | 9–11.5 | 10.5 |
| `roadHoldS` | 0–5 | 3 |
| `roadQueryMinIntervalS` | 8–30 | 12 |

road 五鍵為前方車路 display-only 關鍵參數（查詢半徑進
Overpass QL `around:`、進入/退出遲滯、hold、最小查詢
間隔；空間有效/移動觸發/幾何保留半徑由查詢半徑推導，
見 `RoadAhead.HotParameters`），不進警告決策；其餘 road
參數集中 `RoadAhead.Parameters`、不可熱更新。road 跨參數
規則：有效值 `roadExitM − roadEnterM ≥ 0.5` 公尺（遲滯帶
不塌陷）。
跨參數規則以**有效值**（包內值，缺席用上表預設）判定，兩條都要過：
`cautionTtcSeconds − dangerTtcSeconds ≥ 0.8` 秒，且
`cautionTtcSeconds ≥ dangerTtcSeconds × 1.4`。例如只給
`dangerTtcSeconds: 2.2` 時有效 caution 為預設 3.0，間隔 0.8 過、
倍率 3.0 < 2.2×1.4=3.08 不過，pack/verify/客戶端都會拒。語意是
**PiP/voip 屬原生殼、熱更新碰不到**：PiP 暫停提示浮窗編入殼、
運行時開關預設關（App 內設定，非熱更新參數），窗只有「偵測已
暫停」靜態卡片、無相機畫面，偵測切背景照樣暫停；殼宣告
`UIBackgroundModes=[audio, voip]`，voip 只供暫停卡片浮窗在背景
存活、非通話不保相機。熱更新包不能改背景模式、不能開關或改
原生浮窗行為；改 PiP/voip、上架版移除 voip 並停用浮窗（非通話
宣告 voip 上架審核高風險，自用側載前提）都須發新殼重新自簽。
PiP 尚未真機驗證（見根 README 待驗證清單）。

**整組取代**：包內缺席的參數 = 殼預設值，不沿用上一包。工具允許零 UI 檔的參數/資源包（`check_ui_trio` 只擋不齊），但
**可發布的 dist 必須三檔齊全**：CI static gate 要求 dist 根恰為
manifest + 三檔 + `packs/`、manifest files 恰為三檔，loader 也只
採用恰含三檔的槽。**新增參數 = 改殼 = 重新自簽**，這是刻意的：
警告決策（safetyGate/等級/方向）永遠在原生殼，熱更新只能調殼預先允許
的參數與顯示層；`bridge.js` 只顯示原生推送的狀態快照，不含警告邏輯。
（自用 p12 分發的邊界定案；若日後上架，Guideline 2.5.2 需重新評估
下載 JS 的合規性。）

## 3. manifest、版號與 canonical 簽名位元組

```json
{
  "version": "2026.12.20-1",
  "minShellVersion": "0.1.0",
  "files": [{"path": "index.html", "sha256": "<hex>", "size": 123}],
  "parameters": {},
  "signature": "<base64 Ed25519>"
}
```

- **版號格式統一**：`YYYY.MM.DD-<seq>`，dash 分隔、**seq ≥ 1**，
  真實日期、數值比較防降版（`-10` > `-2`，不可字串比較，與客戶端
  `packVersionKey` / 工具 `VERSION_RE` 一致）。bundle 標記
  `WebUI/version.json`（現行值以該檔為準，工具
  `bundled_pack_version()` 每次相對工具目錄讀
  `../WebUI/version.json`，讀不到/解析失敗/形狀不對直接
  die，不退回任何硬編碼值），格式與包版號相同、seq
  同樣 ≥ 1（**沒有 seq 0**，舊文件寫 seq 0 是錯的，已統一）。
  目前 dist `2026.12.21-65`（首包 `2026.12.20-1` 為歷史）數值比較
  勝出 bundle 標記才會被採用；殼升級
  內建了更新的 UI 時，舊熱更新包不得遮蔽新內建版。低於殼內重播下限
  `minimumPackVersion = "2026.12.20-1"` 的已簽包一律拒絕。
  版號不可重用：改內容就升 seq（或用新日期），同版號不同內容會被
  已安裝裝置視為同版而忽略/拒絕。
- **canonical 位元組**由本文件定義，不依賴任何 JSON 函式庫輸出：
  sorted keys、無空白、`signature` 欄位存在但為空字串、`/` 不跳脫、
  參數數字最多 4 位小數去尾零（整數值不帶小數點）、UTF-8。簽發端
  `hotupdate.py canonical_bytes()` 與客戶端 `canonicalData()` 必須逐
  位元組一致；CI 兩端都跑釘版向量（python `canonical_test_vectors()`、
  Swift `canonicalVectorCheck()`），任一漂移 gate 直接紅，不等發版才
  發現裝置端驗簽必敗。

## 4. 金鑰保管、備份、輪替與 seed 遺失復原

現況：seed 在 repo 外 `~/workspace/pedestrian-hotupdate-keys/seed.b64`
（0600），公鑰已寫入殼；**目前無離線備份**——這是已知缺口，備份做完
前 seed 遺失 = 走下方復原流程（新鑰 + 重簽殼），沒有捷徑。

- **seed（私鑰種子）只准放在 repo 外**，工具硬擋（不是建議）：
  `keygen --out` 指向 repo / `hotupdate-dist` 樹內直接拒絕，產出
  `seed.b64`（0600）與 `public.b64`，目錄須 0700（group/other 有
  任何權限即拒）；pack 讀 seed 時同樣硬擋檔權限非 0600、目錄非
  0700、seed 或其目錄為 symlink。pack 強制 seed 與 `--pubkey`
  （或 seed 同目錄 `public.b64`）對應，且衍生公鑰必須等於殼內信任
  錨 `HotUpdate.swift` 的 `publicKeyBase64`，不符直接拒簽；
  `--skip-shell-anchor-check` 只供離線測試鑰、印警告，正式發版
  不可用。pack 還會把每個包內檔案與 `--params` 檔內容對照實際
  seed 值掃描（canonical/urlsafe base64、hex、raw bytes），改名成
  `notes.txt` 把 seed 簽進包也會被擋。**不進 repo、不進
  `hotupdate-dist/`、不進聊天、不進 log、不進 CI secret**——口徑
  統一：seed 不進 CI，本期發版在本機 pack，不需要把 seed 交給
  GitHub。`keygen` 結尾訊息與本節同一口徑：先由 Howard 本人
  做加密離線備份（見下，agent 無法代做），之後優先刪掉明文
  `seed.b64`、簽發時 pipe 餵入；永不進 CI secret。
- **簽發讀鑰（加密靜置、pipe 餵入，優先）**：seed 靜置時只
  存密文（age/GPG 對稱加密的 `seed.b64`），簽發時把解密輸出
  直接 pipe 進 pack，明文不落檔、不進 env/argv：

  ```bash
  age -d "$KEYDIR/seed.b64.age" | \
  python3 hotupdate/hotupdate.py pack --src /tmp/hotupdate-staging/ \
      --version "$VER" --min-shell 0.1.4 \
      --seed-stdin --pubkey "$KEYDIR/public.b64" \
      --out hotupdate-dist/packs/
  # 或 --seed-fd N：從繼承的 fd N 讀同一份 seed.b64 base64 文字
  ```

  pipe 內容就是 `seed.b64` 的 base64 文字（不是 raw bytes）；
  有界讀取（>4096 bytes 拒）、tty 輸入拒（打字會 echo/進
  scrollback）、錯誤訊息永不回顯內容。pipe 模式沒有同目錄
  `public.b64` 可綁定，**必須給 `--pubkey`**（或 env 公鑰），
  且衍生公鑰仍須等於殼內信任錨。`--key <seed.b64>`（0600/
  0700）保留給 Howard 選擇保留的明文檔；`--seed-stdin` /
  `--seed-fd` / `--key` / env seed 任兩者同時給直接拒，不猜
  用哪把鑰簽。
  env seed 預設拒絕：`HOTUPDATE_ED25519_SEED_B64` 有值且沒加
  `--allow-env-seed` 時 pack 直接失敗（env 會經 /proc、CI log、
  子程序外洩），`--allow-env-seed` 只供短命測試環境、印警告，
  正式 seed 不可用。CI static gate 掃
  repo 與 `hotupdate-dist/` 的 seed/私鑰檔名、44 字元 base64
  seed 形狀內容（白名單僅殼內公鑰與已知測試公鑰）與 dist 私鑰
  標記，掃到直接紅——但掃描是防呆，seed 一旦提交進 git 歷史就
  視同外洩，刪檔救不回來。形狀掃描的已知殘留：去掉 `=` padding、
  urlsafe alphabet、hex 編碼、拆行/拆字串的 seed 認不出，擋的是
  「整份 seed.b64 被誤複製進 repo」這一類。
- **公鑰**已填入 `HotUpdate.swift` 的 `publicKeyBase64` 隨殼發布；
  公鑰不是秘密，可進 repo。
- **備份（尚未做，必須由 Howard 本人做）**：加密後離線備份
  一份——例如用 `age` 或 GPG 對稱加密 `seed.b64`，密文存離線
  媒體（USB/另一台機器），**通行碼由 Howard 自己設定、自己
  保管，與密文分開**（不要同放一個地方）。**agent 無法代做
  這份備份**：agent 不得知道或替 Howard 選擇通行碼，凡是
  agent 能解密的備份就不是離線備份；agent 最多給指令與
  檢查清單，加密與通行碼輸入由 Howard 本人完成，通行碼
  不進聊天、不進 repo、不進 log。備份做完要做**還原演練**：
  確認 (1) 由還原 seed 衍生的公鑰與殼內 `publicKeyBase64`
  逐字相同，(2) 用解密 pipe（`--seed-stdin`，不落明文檔）
  能 pack 一個測試包並 verify 通過。沒演練過的備份不算
  備份。演練通過後優先刪掉明文 `seed.b64`，只留密文 +
  `public.b64`，之後簽發一律 pipe 餵入（見上）。對照驗證
  只比公鑰，不需要把 seed 貼出來或進聊天。
- **seed 遺失的後果**：再也簽不出新包，包括 kill switch（§5.5）；
  已發布的包仍可被已安裝 App 驗證，不受影響。復原 = 產生新金鑰對
  → 新公鑰填入殼 → 建新 unsigned IPA → Howard 重新自簽安裝 →
  之後用新 seed 發包。舊殼只信任舊公鑰，沒有遠端換鑰的路，所以
  seed 備份與殼更新管線必須永遠可用。
- **seed 外洩的後果**：持有者可簽任意包推送到已安裝 App（參數上下限
  與 UI 邊界是最後防線，警告邏輯碰不到）。輪替同復原流程；輪替完成
  前已安裝的舊殼仍信任舊鑰，這段窗口只能靠盡快換殼縮短。
- **輪替/復原完整程序（單公鑰 = flag day）**：
  1. 新鑰產在**新目錄**（例如 `pedestrian-hotupdate-keys-<日期>/`），
     **不要**用 `keygen --force` 覆寫舊目錄——`--force` 會蓋掉舊
     seed，之後連舊殼的 kill switch 都簽不出來，舊殼直接擱淺。
     工具已加雙旗標防呆：既有金鑰目錄上 `--force` 必須同時加
     `--i-understand-rotation` 才會執行，否則印警告後拒絕；這只是
     防誤觸，不改變上述程序（輪替仍產新目錄、保留舊 seed）。
  2. **舊 seed 保留**到所有裝置都換上新殼為止，確認無舊殼在用才
     銷毀；外洩情境下舊 seed 保留期間仍可被濫用，要權衡，但先銷毀
     等於放棄對舊殼的任何遠端處置能力。
  3. 新殼同時做三件事：換新公鑰、**提高 `minimumPackVersion`** 到
     首個新鑰包版號（封殺舊鑰簽出的包在新殼上重播）、更新
     `WebUI/version.json` bundle 標記；且**首個新鑰包版號必須 >
     裝置已安裝版號**，否則裝置視為無更新。
  4. **決策後果明講**：殼內只有單一公鑰、沒有雙鑰重疊期，換鑰就是
     flag day——沒換殼的舊裝置永久擱淺在舊鑰上（抓不到、也不會
     信任任何新包），只能逐台重新自簽安裝新殼。接受這個後果才
     輪替；若日後要雙鑰重疊，須先改殼支援雙公鑰再談。

## 5. 發版流程（pack → verify → 複製到根 → verify-dist → push → curl 驗 → App 確認）

前提：託管已採 (b) 公開 dist repo（§1），發版須同步推送本機、
公開 dist repo、主 repo 三邊，版號一致。範例版號用變數表示：
`2026.12.20-1` 至目前 dist `2026.12.21-65` 皆已用掉，範例不可
原樣重跑——每次發版先選一個**未用過、且大於裝置已安裝版號**的新版號（真實日期 + seq ≥ 1）。

### 5.1 打包與驗證 packs 存檔

```bash
VER=<新版號，例：2026.12.21-1；必須未用過且 > 已安裝版號>
KEYDIR=~/workspace/pedestrian-hotupdate-keys   # repo 外，seed 在此

# 0. 準備 staging：只放 WebUI 三檔（不要直接指 WebUI/，
#    裡面有保留名 version.json 會被拒）
mkdir -p /tmp/hotupdate-staging
cp WebUI/index.html WebUI/style.css WebUI/bridge.js /tmp/hotupdate-staging/
#    參數包才需要 params.json（白名單參數，整組取代；無參數包省略
#    --params，parameters 為 {}）。例：
cat > /tmp/hotupdate-params.json <<'EOF'  # params 放 src 外，進 src 會被簽進包（工具硬拒）
{"dangerTtcSeconds": 1.8}
EOF

# 1. 打包+簽名到 packs/<版號>/ 存檔（優先 pipe 餵鑰：
#    seed 加密靜置、解密直接 pipe 進 pack，不落明文檔；
#    min-shell 超過現行殼（project.yml MARKETING_VERSION）
#    未加 --allow-future-min-shell 硬失敗）
age -d "$KEYDIR/seed.b64.age" | \
python3 hotupdate/hotupdate.py pack --src /tmp/hotupdate-staging/ \
    --version "$VER" --min-shell 0.1.4 \
    --params /tmp/hotupdate-params.json \
    --seed-stdin --pubkey "$KEYDIR/public.b64" \
    --out hotupdate-dist/packs/
#    明文檔替代（Howard 選擇保留 seed.b64 時）：
#    把 --seed-stdin 換成 --key "$KEYDIR/seed.b64"（0600/0700）

# 2. 驗證 packs 存檔（簽名 + 逐檔 hash + 版本目錄無多餘檔案，
#    防 seed 誤上傳），不過不推
python3 hotupdate/hotupdate.py verify \
    --manifest "hotupdate-dist/packs/$VER/manifest.json" \
    --pubkey "$KEYDIR/public.b64" \
    --files-root "hotupdate-dist/packs/$VER"
```

pack/verify/verify-dist 的硬擋（任一命中直接失敗、不是
警告）：UI 三檔不齊；版號 `< 2026.12.20-1`（殼內重播下限
`minimumPackVersion`）；pack/verify 版號 `≤` bundle 標記
（每次讀 `WebUI/version.json`，新包永遠贏不了內建版；
標記讀不到/解析失敗同樣直接失敗）。verify-dist 版號關係
不同（Howard 2026-12-21 定案，解 static 要求 marker ==
dist、舊 verify-dist 要求 dist > marker 的矛盾）：dist
必須 `>=` bundle 標記；有上次真正發布來源
（`hotupdate/last-published.json` 發布紀錄，或明示
`--release-record` / `--git-tags-from` 的
`hotupdate-<版號>` tag）時，candidate 必須嚴格大於該
發布版號；無來源退回 `>=` 標記並印警告。dist == 標記時
另加內容雜湊檢查：manifest 恰 WebUI 三檔、`parameters {}`、
`minShellVersion` 等於現行殼，且逐檔 `(path, sha256, size)`
聚合雜湊等於現行 `WebUI/` 三檔才放行，同版號不同內容
直接紅。來源取所有可用來源的最大值，明示較弱來源不能
繞過預設紀錄；紀錄已建立後 static gate 要求它存在，
刪除紀錄即紅。`--post-publish` 是已服務
dist 稽核模式：有紀錄時版號與 manifest 位元組雜湊必須
等於紀錄，紀錄落後即紅。`minShellVersion` 超過現行殼
（`project.yml` `MARKETING_VERSION`）——pack、verify、
verify-dist 三邊都硬失敗，明加 `--allow-future-min-shell`
才放行並印警告（只供預簽未來殼，正式發版不加）；同步來源
讀不到直接失敗（`HotUpdate.swift` 的 `minimumPackVersion`/
`publicKeyBase64`、`project.yml`、`WebUI/version.json`，
`--skip-shell-anchor-check` 只跳公鑰比對、不跳這些）；
seed 檔非 0600 或目錄非 0700、pipe 餵鑰缺 `--pubkey`
綁定、多個 seed 來源同時給；改名 seed 簽入包內檔案/
`--params`（§4）；`--pubkey` 或 seed 衍生公鑰不符殼內
信任錨；參數超出 §2 包絡或跨參數規則；版號日期超過
未來 31 天（防 9999 年版號鎖死更新）。
verify 不給 `--files-root` 會直接拒絕——只驗簽名證明不了要託管
的位元組；真的只要驗簽名須明加 `--signature-only`（印警告、
檔案 hash 與多餘檔案都不查，發版流程不可用它代替步驟 2/4）。
危險旗標一律雙旗標、只供離線測試，正式發版一個都不加：
模型檔 `--allow-model` + `--i-understand-model-not-enabled`
（現行殼整包拒模型包）、測試鑰 `--allow-test-key` +
`--i-understand-test-key`（殼信任錨拒測試鑰）；另
`--allow-placeholder-zip` 放行非 PK 佔位 zip，同樣只供離線測試、
永不發布。

### 5.2 複製到根目錄並驗證根佈局

根目錄才是 App 實際抓的通道；只複製 manifest、三檔留在舊版，是
舊流程的漏項（裝置會雜湊失敗整包丟棄）。三檔先、manifest 最後：

```bash
# 3. 複製三檔 + manifest 到根（三檔先、manifest 最後）
cp "hotupdate-dist/packs/$VER/index.html" hotupdate-dist/index.html
cp "hotupdate-dist/packs/$VER/style.css"  hotupdate-dist/style.css
cp "hotupdate-dist/packs/$VER/bridge.js"  hotupdate-dist/bridge.js
cp "hotupdate-dist/packs/$VER/manifest.json" hotupdate-dist/manifest.json

# 4. 驗證根佈局（App 實際抓的那份）：預設用殼內信任錨公鑰驗簽
#    （不給 --pubkey 時讀 Sources/HotUpdate.swift 的
#    publicKeyBase64；給了 --pubkey 也必須與信任錨相同）。
#    一次驗完：根 manifest 簽名、根三檔 hash/size、根 manifest 與
#    packs/$VER/manifest.json 逐位元組相同、根與存檔兩棵樹無多餘
#    檔案（seed 掉進 dist 或 dist 旁邊都擋）、packs/ 恰只有
#    $VER 一個版本目錄、版號 > hotupdate/last-published.json
#    記錄的上次真正發布版號（無紀錄才退 >= bundle 標記 +
#    相等內容雜湊）。同批把 WebUI/version.json 標記升到 $VER
#    後再跑（marker == dist、內容雜湊相等才過）。不過不推。
python3 hotupdate/hotupdate.py verify-dist --dist hotupdate-dist
```

注意 `packs/` 恰一版：pack 新版後舊版存檔還在 `packs/` 裡，
verify-dist 會直接失敗。發版時先把舊版存檔**移出 dist** 到本機
存檔區（LKG 來源，見 §5.7），dist 內只留本次版號再跑步驟 4。

### 5.3 推送與部署後驗證

```bash
# 5. 推送前確認：分支是 main、工作樹乾淨、只含本次 dist 變更
git branch --show-current        # 必須是 main（託管 (b)/(c) 則為對應託管位置）
git status --porcelain           # 逐項確認，無 seed/私鑰、無無關變更
git add hotupdate-dist/
git commit -m "hotupdate: $VER"
git push origin main
```

- **同一次 commit 同推的快取窗口**：三檔與 manifest 在同一個 commit
  推送時，CDN 是逐檔快取/更新的，裝置可能短暫抓到**新 manifest +
  舊三檔**（或反之），雜湊對不上 → 整包丟棄、維持現行版，App 顯示
  雜湊/驗證失敗類文案。這個文案在推送後數分鐘內出現屬預期，**等待
  數分鐘後重試**（重開 App 或停止偵測觸發檢查）即可，不要因此重發
  新版號。若要完全避開窗口，須分兩次推送：先推三檔、等 CDN 更新，
  再推 manifest——代價是兩次 commit 與中間狀態（舊 manifest + 新
  三檔同樣雜湊失敗，但那時裝置還在舊版、無感）。
- **部署後驗證（未登入 curl，不要用登入的瀏覽器）**：用未登入狀態
  抓 raw URL，確認託管前提真的滿足——登入瀏覽器看得到 private repo
  會誤判已部署：

  ```bash
  curl -fsS https://raw.githubusercontent.com/Howard4995/pedestrian-alert-dist/main/hotupdate-dist/manifest.json
  # 確認回傳 version == $VER；再逐檔抓三檔核對雜湊與 manifest 一致
  ```

  curl 回 404/401 = 託管前提未滿足（repo private、未推送、或路徑/
  分支不對），App 端必然檢查失敗，先修託管不要查 App。託管選
  (b)/(c) 時改抓新殼寫入的 URL，方法相同。
- **App 確認**：Howard 重開 App（或停止偵測後）觸發啟動檢查，確認
  套用新版（版號/outcome 可觀測）；偵測進行中只下載暫存、不切槽，
  停止偵測後 `applyPendingInstallIfSafe` 才切。
  整體下載 deadline 240 秒、可取消（取消/逾時維持現行版，
  outcome 分別為 `cancelled` / `deadlineExceeded`）。任一步失敗
  整包丟棄、維持現行版，絕不半套用。切槽後進入試啟動：健康確認
  前不算 lastKnownGood，未確認啟動上限 3 次自動回退；discard 分級
  與 rollback 只認 lastKnownGood，操作者須知見 §5.9。
- **更新發布紀錄**：公開推送 + 未登入 curl 確認 `$VER` 真正
  被服務之後，才把 `hotupdate/last-published.json` 更新為
  `{"version": "$VER", "manifestSha256": "<根 manifest.json
  位元組 sha256>"}` 並 commit。紀錄是下一個 candidate 的
  「上次真正發布」基準（verify-dist 要求嚴格大於它）與
  `--post-publish` 稽核基準（版號 + manifest 雜湊相等）。
  不要在真正服務前先寫紀錄；推送與紀錄 commit 之間
  verify-dist-repo 紅燈是未完成發布步驟，修法是補紀錄，
  不是加旗標繞過。

### 5.4 部署前 App 顯示檢查失敗屬預期（如何判斷託管前提）

託管不可達時（公開 dist repo 抓不到/版號漂移），App **每次啟動**
顯示檢查失敗並退 bundled 是預期行為，不要當 bug 查。判斷託管前提
滿足沒，用兩個證據：(1) 未登入 curl 抓 manifest URL（§5.3）——
抓不到就是前提未滿足；(2) App 狀態文案已細分（`ContentView` 的
outcome switch）：「熱更新檢查失敗（下載失敗）」= 抓不到
manifest/三檔（部署前就是這句）、「（簽章驗證失敗）」、
「（manifest 不合法）」、「（下載逾時）」、「（更新包重驗失敗）」
各有專屬文案，另有不相容殼版、先前失敗已略過、低於重播下限、
含模型檔整包拒絕等專屬文案；試啟動/暫存/冷卻另有專屬文案
（§5.9）。下載失敗 + curl 抓不到 = 託管問題；curl 抓得到但 App
顯示簽章/manifest/重驗失敗 = 查簽名/雜湊/版號。

### 5.5 Kill switch / 緊急回退（完整程序）

防降版規則不允許直接指回舊版號；kill switch = 發一個**版號更高**、
內容 = last-known-good（LKG）的包：

```bash
LKG=<最後已知良好版號，例：2026.12.20-1>
VER=<新版號，必須 > 裝置已安裝的壞版號>
KEYDIR=~/workspace/pedestrian-hotupdate-keys

# 1. 從 LKG 的舊 manifest 抽出參數（整組取代語意：漏帶 --params
#    會變成全預設值，那不是 LKG，參數型壞包救不回來）
python3 -c "import json,sys; m=json.load(open(sys.argv[1])); json.dump(m['parameters'], open('/tmp/lkg-params.json','w'))" \
    "hotupdate-dist/packs/$LKG/manifest.json"

# 2. staging 只放 LKG 三檔，排除舊 manifest.json（pack 會重簽新 manifest）
mkdir -p /tmp/killswitch-staging
cp "hotupdate-dist/packs/$LKG/index.html" \
   "hotupdate-dist/packs/$LKG/style.css" \
   "hotupdate-dist/packs/$LKG/bridge.js" /tmp/killswitch-staging/

# 3. 以新版號重簽（必帶 --params，哪怕內容是 {}；pipe 餵鑰，
#    明文檔替代見 §5.1）
age -d "$KEYDIR/seed.b64.age" | \
python3 hotupdate/hotupdate.py pack --src /tmp/killswitch-staging/ \
    --version "$VER" --min-shell 0.1.4 \
    --params /tmp/lkg-params.json \
    --seed-stdin --pubkey "$KEYDIR/public.b64" \
    --out hotupdate-dist/packs/

# 4. 之後同 §5.1 步驟 2 verify、§5.2 複製到根 +
#    verify-dist --dist hotupdate-dist（舊版存檔先移出 dist）、
#    §5.3 推送 + 未登入 curl 驗 + App 確認
```

必須明講的限制：

- **刪掉 manifest、把 repo 轉 private、或關掉託管，不會讓已套壞包的
  裝置退回**——壞包已寫入槽並持久化，裝置抓不到新 manifest 只會
  繼續用槽裡的壞版。唯一遠端處置是發更高版號的 kill switch 包；
  刪 manifest 只能阻止**尚未套用**的裝置再抓到壞包。
- **seed 遺失/外洩或託管被入侵時，kill switch 發不出或沒人信**：
  seed 遺失 = 簽不出任何包（含 kill switch），只能換鑰 + 換殼（§4）；
  seed 外洩 = 攻擊者也能簽更高版號，競速無保證；託管被入侵 =
  kill switch 包推不上去或被扣留。這些情境的復原都是 §4 輪替 +
  逐台換殼，不是 kill switch 能解的。
- **CDN 快取延遲分鐘級**：kill switch 推完後裝置不一定立刻抓到，
  URL 寫死無法 cache-bust；緊急時先 curl 確認 CDN 已更新到新版，
  再請使用者重開 App 觸發檢查，並預期數分鐘窗口。

### 5.6 首包 smoke 強度與第二包建議

首包 `2026.12.20-1`（歷史）三檔與當時內建逐位元組相同、
`parameters {depthTargetFps:20, detectionTargetFps:15}`；目前 dist `2026.12.21-65` 三檔與現行 WebUI
逐位元組相同、`parameters {}`，
smoke 強度同理。部署
驗證**只能證明「抓得到、驗得過、切得過去」**，證明不了換 UI 或換
參數真的生效（畫面與內建版無差異、參數無變化，看不出切換）。
建議第二包做一個**可見的小改動**（例如狀態帶文字或顏色的小調整，
或一個可觀測的參數變化）專門驗證切換真的發生，再開始正常發版。

### 5.7 packs 存檔保留/清理政策

`packs/<版號>/` 在 dist 內**恰留目前根目錄版一版**
（`verify-dist` 硬性要求，§5.2）；LKG 與稽核存檔保留在 dist
**之外**：發新版時把舊版 `packs/<舊版>/` 整目錄移到本機存檔區
（建議至少最近 3 版、永遠保留最後已知良好版），kill switch
（§5.5）從該存檔或 git 歷史取 LKG 三檔與參數，不要指望 dist
裡還留著舊版。CI static gate 與 `verify-dist` 現同規則：
packs 恰根版一版，多版兩邊都紅（舊矛盾已消除）。注意：託管公開後，舊包在公開期間任何人可下載；之後從
repo 刪掉也收不回已下載副本與 git 歷史中的內容——發出去的包
視同永久公開，不要把不該公開的東西放進包裡。

### 5.8 Branch protection / required check（push 即部署的防護）

現行流程 push 到 `main` 即等於部署（App 直接抓 main 的檔案），CI 是
事後跑的，**CI 紅燈擋不住已推送的 dist**。建議設定清單（託管選
(a)/(b) 時在對應 repo 設定；目前是否已設定以 GitHub 設定為準）：

- [ ] `main` branch protection：禁止 force-push、禁止刪除分支。
- [ ] `hotupdate-dist/` 變更走 PR，不直接 push main。
- [ ] required status check 設 **`static-checks`**（不是
      `unsigned-ipa`）：static gate 永遠跑（trigger 無 paths
      filter），驗 dist 根佈局 + 殼內公鑰驗簽 + 版號關係、seed
      形狀掃描、同步常數交叉比對、hotupdate 測試與 canonical
      向量；只動 `hotupdate-dist/`/文件/工具的 dist-only 變更會
      跳過 macOS build（`unsigned-ipa` 被 if 跳過、GitHub 回報
      skipped 不擋 merge），把 `unsigned-ipa` 當唯一 required
      check 等於 dist-only 變更無把關。
- [ ] workflow 檔案變更需審查（能改 workflow = 能改 gate）。
- [ ] 即使如此，merge 後仍要做 §5.3 未登入 curl 部署後驗證——
      required check 驗的是 repo 內容，不是 CDN 上實際送出的內容。

### 5.9 操作者須知：試啟動、discard 分級、rollback（壞包時使用者看到什麼）

切槽 ≠ 生效確認。新包切進作用槽後進入**試啟動**
（pending-trial）：呼叫端在 UI ready、橋接正常、引擎可運作後呼叫
`confirmHealthy`，該版才記為 **lastKnownGood**（曾健康確認的最後
好包）並清除試啟動。未確認前：

- **未確認啟動上限 3 次**（含切槽後第一次）。每次啟動計數 +1；
  第 4 次啟動仍未確認 → 自動回退到 lastKnownGood（精確
  slot+version、曾確認、重驗通過才算），沒有合格的
  lastKnownGood 就退 bundled 內建版。試啟動期間拒絕疊加新包
  （outcome `pendingConfirmation`）。
- **第一次試啟動耗盡只冷卻、不永久封殺**：該版進入 7 天冷卻期，
  冷卻內同版不重裝（outcome `trialExhausted`），避免冷啟逾時等
  暫時原因殺掉好包；冷卻期滿後同版可再試一次。**第二次耗盡才
  記為 packFault 永久封殺**（進失敗集合 + 安裝高水位，之後只能
  發更高版號的修復包）。冷卻期含義：這 7 天裝置停在回退後的
  lastKnownGood/bundled，伺服器上還是那個版號也抓不回來，不要
  以為是託管壞了；急著修就發更高版號，不要等冷卻。
- 使用者看到什麼：試啟動期間狀態列顯示「熱更新 <版號> 試啟動
  第 N/3 次，待介面與引擎健康確認；未確認前不算更新完成，次數
  耗盡後下次啟動將自動回退」；確認成功顯示「熱更新 <版號> 已
  套用，介面已確認就緒（健康確認已寫入）」；自動回退那次啟動
  顯示「熱更新 <版號> 試啟動未確認，已自動回退至內建版/<好版>，
  本次不採用 <版號>」，介面與參數回到上一好版或內建版；冷卻期
  內檢查顯示「熱更新 <版號> 試啟動次數耗盡、冷卻中暫不重裝」。
  偵測中暫存顯示「熱更新 <版號> 已下載驗證並暫存（尚未切換
  作用槽）；偵測中或背景不切換，停止偵測且回前景後套用」。

**discard 分級**（健康檢查失敗丟棄現行版時）：

- `packFault`（包本身壞：橋接死亡、UI 錯誤、雜湊/簽章不符）：
  記精確失敗版號（永不重套、安裝高水位擋 ≤ 該版重裝），切回
  bundled。使用者看到介面退回內建版、參數回殼預設。
- `transient`（記憶體壓力、冷啟逾時、暫時 IO）/ `shellSide`
  （minShell 不符、重播下限提高、殼版號讀不到）：只**本次啟動
  抑制**該版（本次用 bundled），不記失敗、不改作用槽狀態，
  **下次啟動自動重試**同一版。使用者這次看到內建版，下次重開
  可能又回到熱更新版，這是設計、不是不穩定。

**rollback**（主動回退）只認 lastKnownGood：目標必須是曾健康
確認、比現行舊、比 bundle 新、重驗通過的那一版；沒有合格目標
就退 bundled。從未確認過的新包永遠不會被 rollback 復活，失敗
最大值只作安裝高水位、不封殺較舊的已確認好包。rollback 同樣
分級：`packFault` 才記失敗版號，`transient`/`shellSide` 只本次
抑制下次重試。偵測進行中不切槽也不回退切換介面：新包只下載
暫存（outcome `stagedAwaitingSafePoint`），停止偵測後
`applyPendingInstallIfSafe` 才切；下載整體 deadline 240 秒、
可取消，慢速伺服器不會把檢查拖成常駐任務。

## 6. 工具與 CI

| 檔案 | 用途 |
|---|---|
| `hotupdate.py` | `keygen` / `pack` / `verify` / `verify-dist`，純標準函式庫 |
| `last-published.json` | 上次真正發布紀錄（版號 + 根 manifest 位元組 sha256），verify-dist candidate 嚴格大於它、post-publish 等於它 |
| `ed25519.py` | 純 Python Ed25519（離線簽名用，已與 OpenSSL 交叉驗證） |
| `test_hotupdate.py` | 自測：簽名向量、canonical 位元組、打包/竄改/超限/執行檔拒絕 |

CI（`../.github/workflows/ios.yml`）：static gate（ubuntu，
`static-checks` job，永遠跑、trigger 無 paths filter）跑
`ci/static_checks.py`（dist 根佈局驗證：根恰 manifest + 三檔 +
`packs/`、根 manifest 以殼內公鑰驗簽、根三檔 hash、根與
`packs/<根版號>/` 逐位元組相同、版號 == bundle 標記（同步）
且 ≥ `minimumPackVersion`、發布紀錄不超前 dist（相等時
manifest 雜湊符）、minShell ≤ 現行殼、參數白名單/包絡/
跨參數規則；同步常數交叉比對：參數上下限/預設/gap 0.8/ratio
1.4、UI 三檔與副檔名白名單、殼版號、manifest URL 三處一致；
seed 檔名 + 44 字元 base64 形狀內容掃描，殘留見 §4）+
`test_hotupdate.py` + python canonical 向量 + `WebUI/version.json`
標記斷言。dist-only 變更（只動 `hotupdate-dist/`/文件/工具）跳過
macOS build，但 static gate 不跳；required status check 應設
`static-checks`（§5.8）。macOS job 以釘版 Xcode swiftc 編
`Sources/HotUpdate.swift` + `ci/canonical_vector_check.swift` 實跑
Swift canonical 向量；bundle/IPA 斷言 WebUI 恰四檔（含
`version.json`）逐檔雜湊。CI 不持有 seed、不發熱更新包，發版是
本機 pack 後推送。

## 7. 同步狀態 / 待處理（2026-12-20 查證）

- **三邊 dist 版號**：本機目前 dist `2026.12.21-65`、公開
  `Howard4995/pedestrian-alert-dist` 已推送同版（2026-12-21
  curl 查證 manifest -58），主 repo `pedestrian-alert-ios`
  本機工作樹同版、遠端待推送；bundle
  標記為 `2026.12.21-61`（與 dist 同步相等）。公開 dist 的 packs/ 恰留 -58
  一版（歷史版已移出 dist 至本機存檔區）。
  `ci/verify_dist_repo.py` 明示公開 vs 本機版號漂移；
  `ci/static_checks.py` 另驗本文件「目前 dist」標記與
  manifest 一致，文件漂移即紅。發布紀錄
  `hotupdate/last-published.json` 已依公開 manifest 查證
  建立為 -58（manifestSha256 為根 manifest 位元組雜湊）；
  下一個 candidate 必須 > -58。
- **workflow 未部署**：本機 `.github/workflows/ios.yml`
  （含 static-checks / verify-dist-repo job）尚未推上主 repo
  遠端——遠端仍是舊版 workflow（約 2KB、無 static gate），
  本機約 58KB。原因：本機 `gh` token scopes 只有
  `gist, read:org, repo`，**無 `workflow` scope**，推送
  workflow 檔會被 GitHub 拒。解法需 Howard 本人
  `gh auth refresh -s workflow` 後再推，或在 GitHub 網頁
  手動貼上。未部署前 CI static gate / verify-dist-repo
  不會在遠端自動跑，不可宣稱遠端 CI 已把關。
- 託管已採 (b) 公開 dist repo（§1），主 repo 維持 private。
- seed 在 repo 外 `~/workspace/pedestrian-hotupdate-keys/seed.b64`
  （0600），**無離線備份**（P0-7）；加密離線備份 + 還原演練（§4）
  待 Howard 本人以自己的通行碼做，agent 無法代做。
- 模型下載通道：公開 dist repo 已有 release
  `models-2026.12.20-1`（2026-12-20 查證存在）；資產內容與
  真機載入仍以裝置驗證為準。
- App 呼叫端已接線試啟動確認/偵測閘門/暫存切槽與專屬文案，
  但尚未編譯/真機驗證；先過 CI 與真機 smoke（§5.6）。
