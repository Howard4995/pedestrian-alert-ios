# 熱更新伺服器端設計 + manifest 工具

狀態：工具已寫並自測通過（`test_hotupdate.py`，Ed25519 與 OpenSSL 交叉驗證一致）；
伺服器未部署、真實金鑰未產生。客戶端契約：`../Sources/HotUpdate.swift`；
CI 整合：`../CI.md` §4。目標：Howard 裝一次 IPA 之後，介面文案／模型／參數
走熱更新包，App 內自己更新，不重簽、不重裝；原生殼只在改功能時更新。

## 1. 架構：靜態 HTTPS 就夠，不用寫伺服器程式

```
打包端（本機或 GitHub Actions Linux runner）
  pack/（模型 .zip、ui/strings.json、參數）
    └─ hotupdate.py pack → dist/<version>/（檔案 + manifest.json，已簽名）
發布（靜態託管：Cloudflare R2/Pages、S3+CloudFront、GitHub Pages 擇一）
  https://<host>/hotupdate/
    ├── stable/manifest.json        ← 通道指標（最後才更新）
    ├── internal/manifest.json
    └── packs/2026.12.20-1/         ← 版本目錄，永不修改、永不刪除
        ├── manifest.json
        ├── model/detector.zip
        └── ui/strings.json
App（原生殼）
  啟動/停止偵測時抓 <channel>/manifest.json → 驗簽 → 逐檔 hash
  → 寫入閒置 A/B 槽 → 切換指標 → 健康檢查失敗自動回退上一槽
```

設計原則：

- **版本目錄不可變**：`packs/<version>/` 發布後永不改、永不刪。回退、舊殼、
  快取都靠它；工具也拒絕覆寫既有版本目錄。
- **通道只是指標**：`stable/manifest.json` 是「目前 stable 指向哪一版」的
  manifest 副本。App 內的 manifest URL 寫死通道路徑，換託管網域 = 發新殼，
  所以網域一開始就選能長期維持的。
- **檔案路徑相對 manifest**：客戶端以 manifest 所在目錄解析 `files[].path`。
  因此通道 manifest 必須與該版檔案同目錄，或把通道 manifest 做成
  「指向版本目錄的轉址」。最簡單且與現行 `HotUpdate.swift` 相容的做法：
  通道目錄放 manifest 副本，檔案路徑寫 `../packs/<version>/model/...`
  ——但客戶端有 `..` 路徑穿越防護，會拒絕。**定案：App 直接抓
  `packs/<channel>/manifest.json`，發布時把該版檔案同步一份到通道目錄**
  （或託管層做 rewrite）。自用流量小，複製成本可忽略；不要為省空間
  改客戶端安全檢查。
- **快取標頭**：`packs/<version>/*` → `Cache-Control: public, max-age=31536000, immutable`；
  `<channel>/manifest.json` → `Cache-Control: no-cache`（或 max-age=60）。
  manifest 被 CDN 快取住 = 更新推不出去、kill switch 失效。

## 2. 包內容邊界（Guideline 2.5.2）

只放資源與資料，工具在打包時強制：

| 允許 | 拒絕 |
|---|---|
| 模型檔（`.zip` 包的 mlpackage、`.mlmodel`、`.onnx`、`.bin`） | 可執行碼（`.js/.swift/.dylib/.framework/.sh` 等） |
| 介面文案/版面設定（`.json/.plist/.strings/.txt`） | symlink、隱藏檔、空檔、路徑穿越 |
| 圖片（`.png/.jpg/.webp`） | 白名單外參數、超上下限參數 |
| 白名單參數（見下） | 單檔 >200MB、整包 >400MB |

參數白名單與上下限與 `HotUpdate.swift` 的 `parameterBounds` 同步
（`vehicleNightThreshold` 0.40–0.80、`personThreshold` 0.30–0.70、
`dangerTtcSeconds` 1.2–2.5、`cautionTtcSeconds` 2.0–4.5）。
**新增參數 = 改殼 = 重新簽名**，這是刻意的：警告決策永遠在殼內，
熱更新只能在殼預先允許的範圍內調參。

## 3. manifest 與 canonical 簽名位元組（兩端必須一致）

manifest 欄位與 `HotUpdateManifest` 完全相同，不多不少
（多出來的欄位不在簽名涵蓋內，工具的 verify 會拒絕）：

```json
{
  "version": "2026.12.20-1",
  "minShellVersion": "1.0",
  "files": [{"path": "model/detector.zip", "sha256": "<hex>", "size": 123}],
  "parameters": {"dangerTtcSeconds": 1.8, "vehicleNightThreshold": 0.6},
  "signature": "<base64 Ed25519>"
}
```

版本格式 `YYYY.MM.DD-<seq>`：字串排序即新舊排序，客戶端防降版靠字串比較。

簽名涵蓋的 canonical 位元組**由本文件定義，不依賴任何 JSON 函式庫的輸出**：
sorted keys、無空白、`signature` 欄位存在但為空字串、`/` 不跳脫、
參數數字最多 4 位小數去尾零（整數值不帶小數點）、UTF-8。範例（測試向量，
`test_hotupdate.py` 釘住）：

```
{"files":[{"path":"model/detector.zip","sha256":"abab…","size":123}],"minShellVersion":"1.0","parameters":{"dangerTtcSeconds":1.8,"vehicleNightThreshold":0.6},"signature":"","version":"2026.12.20-1"}
```

⚠️ **客戶端待修**：現行 `HotUpdate.swift` 的 `canonicalData()` 用
`JSONEncoder` + `.sortedKeys` 重新序列化——Foundation 預設跳脫 `/`
（`model\/detector.zip`），Double 格式也不保證與上表一致，**驗簽會失敗**。
施工時把 `canonicalData()` 改成依本節規格手寫組字串（或至少加
`.withoutEscapingSlashes` 並在 Xcode 單元測試以本節向量驗證位元組一致），
通過前不要發第一個包。

## 4. 金鑰管理

```bash
python3 hotupdate.py keygen --out keys/   # 只做一次
```

- `keys/hotupdate.seed.b64` = 私鑰種子（32 bytes base64，檔案權限 600）。
  放處二選一：離線保存本機打包；或 GitHub `hotupdate` environment secret
  `HOTUPDATE_ED25519_SEED_B64`（工具自動讀環境變數），與 p12 分開 environment、
  分開核准（見 `../CI.md` §2/§5）。**不進 repo、不進聊天、不進 log。**
- 公鑰印在終端，填入 `HotUpdate.swift` 的 `publicKeyBase64` 後隨殼發布。
- 外洩後果：可推送假模型/參數到已安裝 App。撤銷 = 發新殼換公鑰，
  所以殼更新管線必須永遠可用。參數上下限與模型健康檢查是最後防線。

## 5. 發布流程（順序不可換）

```bash
# 1. 打包+簽名（版本不可變，改內容就升版號）
python3 hotupdate.py pack --src pack/ --version 2026.12.20-1 \
    --min-shell 1.0 --params params.json \
    --key keys/hotupdate.seed.b64 --out dist/

# 2. 本地驗證（簽名+逐檔 hash）
python3 hotupdate.py verify \
    --manifest dist/2026.12.20-1/manifest.json \
    --pubkey keys/hotupdate.pub.b64 \
    --files-root dist/2026.12.20-1

# 3. 上傳：先全部檔案，最後才更新通道 manifest 指標
#    （App 抓到 manifest 時，檔案必須已經都在）
# 4. 先推 internal 通道，Howard 一台 canary 驗證（下載→套用→偵測正常）
#    再把同一份 manifest 推到 stable
```

**Kill switch / 緊急回退**：發一個版號更高、內容 = last-known-good 的包
（防降版規則不允許直接指回舊版號）。壞包已進 A/B 槽的裝置，
健康檢查失敗會自動回退上一槽；kill switch 處理的是「健康檢查過了但行為壞」。

**A/B 槽（客戶端已實作）**：新包寫閒置槽、全部驗證通過才切換 active 指標、
偵測進行中不啟用、啟用後模型載入失敗回退。伺服器端不需要配合任何狀態，
這正是靜態託管夠用的原因。

## 6. 工具

| 檔案 | 用途 |
|---|---|
| `hotupdate.py` | `keygen` / `pack` / `verify`，純標準函式庫 |
| `ed25519.py` | 純 Python Ed25519（離線簽名用，已與 OpenSSL 交叉驗證） |
| `test_hotupdate.py` | 自測：簽名向量、canonical 位元組、打包/竄改/超限/執行檔拒絕 |
| `examples/` | 範例包結構（`pack/model/`、`pack/ui/`、`params.json`） |

CI 整合（`../CI.md` §4 的 hotupdate workflow）：Linux runner 上
`HOTUPDATE_ED25519_SEED_B64` 由 environment secret 注入 →
`hotupdate.py pack` → `verify` → 上傳檔案 → 最後更新通道 manifest。
私鑰只在記憶體/環境變數，不落檔。

## 7. 未定 / 待施工

- 託管選型與網域（manifest URL 寫死進殼，選了就難換）——Howard 決定。
- 客戶端 `canonicalData()` 依 §3 修正 + Xcode 向量測試。
- 第一包只改文案，驗證全鏈（下載→驗簽→套用→回退）後再放模型。
- 模型包格式定案：mlpackage 是目錄，打包成 `.zip` 後客戶端解壓邏輯待寫
  （骨架目前只下載檔案進槽，未含解壓與模型載入切換）。
