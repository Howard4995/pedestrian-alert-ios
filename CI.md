# 行人障礙物警告 — GitHub Actions iOS CI 簽名管線設計

版本：v1（2026-12-19）
狀態：設計文件，未建立 repo、未放任何 secret、未實跑。施工前需完成 §2 資產確認。
前置文件：`pedestrian-native-spec.md` §5（簽名與分發）、§6（熱更新）；本目錄 `README.md`、`Sources/HotUpdate.swift`。

目標：Howard 只需**最初裝一次**，之後原生殼更新由 CI 自動簽名發布（他點更新即可，不重簽），
日常介面／模型／參數走熱更新包（連重裝都不用）。他明確說過不可能每次改版都自己重簽——
本管線就是把「簽名」這件事從他手上拿掉，同時把私鑰風險講清楚、壓到最小。

---

## 0. 一句話架構

```
push / 手動觸發
  └─ GitHub Actions macOS runner（用完即銷毀的臨時 VM）
       ├─ 臨時 keychain 匯入 p12（secret）＋安裝 provisioning profile（secret）
       ├─ xcodebuild archive（手動簽名，參數全寫死在 repo 設定）
       ├─ export IPA（Ad Hoc 或 App Store/TestFlight 兩種 exportOptions）
       ├─ Ad Hoc：IPA 上傳 GitHub Release（私有 repo）→ Howard 下載安裝
       └─ TestFlight：App Store Connect API key 上傳 → TestFlight App 點更新
熱更新包（獨立 workflow，Linux runner 即可）
  └─ 打包模型/參數/文案 → Ed25519 簽 manifest → 發布到靜態 HTTPS → App 背景下載驗簽套用
```

三把鑰匙、三個信任域，**絕不混用**：

| 鑰匙 | 用途 | 放哪 | 外洩後果 |
|---|---|---|---|
| Apple Distribution p12＋密碼 | 簽原生殼 IPA | GitHub environment secret（Howard 自己貼） | 等於整個 Team 簽名身分，可簽任意 App |
| App Store Connect API key（.p8） | 上傳 TestFlight | GitHub environment secret | 可上傳/管理該帳號 App（依角色） |
| Ed25519 熱更新私鑰 | 簽熱更新 manifest | GitHub environment secret（與上面分開的 environment） | 可推送假模型/參數到已安裝 App |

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
兩通道共用同一個 archive job，只差 export 與上傳步驟。注意 voip 背景模式配方
（非通話 App 保活相機）在 TestFlight 內部無審核問題，但**外部測試與上架高風險**
（Guideline 2.5.4），上架版需 build flag 切分、移除 voip 宣告（見原生規格 §3.3）。

---

## 2. 使用者需提供清單（Howard 本人操作，Muse 不經手私鑰）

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

在 repo → Settings → Environments 建兩個受保護 environment（`ios-release`、`hotupdate`），
各自設 required reviewer = Howard 本人（發布前人工核准）。Secrets 清單：

`ios-release` environment：
- `IOS_DIST_CERT_P12_BASE64` — p12 檔 base64（本機 `base64 -i cert.p12 | pbcopy`）
- `IOS_DIST_CERT_PASSWORD` — p12 密碼
- `IOS_PROFILE_ADHOC_BASE64` — Ad Hoc `.mobileprovision` base64
- `IOS_PROFILE_APPSTORE_BASE64` — App Store `.mobileprovision` base64（走 TestFlight 才需要）
- `ASC_API_KEY_P8_BASE64` / `ASC_API_KEY_ID` / `ASC_API_ISSUER_ID` — TestFlight 上傳用（最小角色，
  不要給 Admin；自動 provisioning 才需要更高權限，本管線用手動 profile，不需要）
- `KEYCHAIN_PASSWORD` — CI 臨時 keychain 密碼（隨機產生即可，與其他密碼無關）

`hotupdate` environment：
- `HOTUPDATE_ED25519_PRIVATE_KEY` — 熱更新簽章私鑰（新產生的獨立金鑰對，公鑰寫進 App）

非 secret、直接寫進 repo 設定檔（`ci/config.env` 或 workflow env）：
Team ID、Bundle ID、scheme 名、Xcode 版本、export method。這些不是秘密，寫死反而可稽核。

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
        run: sudo xcode-select -s /Applications/Xcode_16.x.app && xcodebuild -version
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

版本號：`MARKETING_VERSION` 由 tag 注入，`CURRENT_PROJECT_VERSION`（build number）
用 `github.run_number` 或時間戳，確保 TestFlight 每版遞增、不可重複。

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

## 4. 熱更新包發布 workflow（獨立、Linux runner）

與殼完全分開：不同 environment、不同金鑰、不同觸發。殼一年更新幾次，
熱更新包可能每週發，權限面必須隔離——熱更新 workflow 被攻破不能拿到 p12，
殼 workflow 不需要熱更新私鑰。

```yaml
# .github/workflows/hotupdate.yml（骨架）
name: Hot Update Pack
on:
  workflow_dispatch:
    inputs:
      channel: { type: choice, options: [dev, internal, stable], required: true }
permissions:
  contents: read
jobs:
  pack:
    runs-on: ubuntu-latest
    environment: hotupdate
    steps:
      - uses: actions/checkout@<固定SHA>
      - name: 打包（模型/參數/文案）並算 hash
        run: ./ci/pack-hotupdate.sh   # 產出 pack/ 與 manifest 草稿
      - name: Ed25519 簽 manifest
        env:
          SIGN_KEY: ${{ secrets.HOTUPDATE_ED25519_PRIVATE_KEY }}
        run: ./ci/sign-manifest.py   # 簽 canonical JSON，私鑰只在記憶體/暫存、用後刪
      - name: 發布到靜態 HTTPS
        run: ./ci/publish.sh          # 上傳 pack 檔 + manifest.json（manifest 最後上傳）
```

要點（對齊原生規格 §6 與 `HotUpdate.swift` 驗證鏈）：

- manifest 含：包版本、通道、`minShellVersion`/`maxShellVersion`、bridge API 版本、
  模型 schema 版本、逐檔 SHA-256＋size、參數、Ed25519 簽章。App 端驗簽→相容→
  逐檔 hash→參數白名單上下限→A/B 槽→非偵測中啟用→健康檢查失敗回退。
- **發布順序**：先上傳 pack 檔案、最後才更新 manifest 指標，避免 App 抓到
  指向未上傳檔案的 manifest。舊版 pack 保留不刪（回退與舊殼需要）。
- 託管：靜態 HTTPS 即可（GitHub Pages 需注意 repo 可見性與流量；
  或 Cloudflare R2/Pages、S3+CloudFront）。manifest URL 寫死在殼內，
  換託管 = 發新殼，所以一開始選可長期維持的網域/路徑。
- 通道：`stable` 先推 Howard 一台 canary，通過再擴大；kill switch =
  發一個停用壞版本的 manifest（版本號更高、內容回退 last-known-good），
  防降級規則只允許回到已驗證版本。
- 熱更新內容邊界（Guideline 2.5.2）：只放模型檔、參數、文案、版面設定；
  不放可執行程式碼、任意 JS 警告邏輯。新增參數白名單項目 = 改殼 = 走 §3 管線。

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
5. **voip 配方審核風險**：自用 Ad Hoc/TestFlight 內部無審核；外部測試/上架
   高機率被 Guideline 2.5.4 拒。CI 應支援 build flag 切分（自用版含 voip、
   上架版移除），不要等送審被拒才改架構。
6. **熱更新私鑰外洩 = 可推送假模型**：等於能改安全判斷輸入。與 p12 分開
   environment、分開核准；App 端參數上下限與模型健康檢查是最後防線；
   撤銷方式 = 發新殼換公鑰（所以殼更新管線必須永遠可用）。
7. **供應鏈**：`actions/checkout` 等第三方 action 被攻破可竊 secrets。
   固定 SHA、少用第三方 action（能用 shell 寫的不要裝 action）、
   上傳 TestFlight 優先用 Xcode 內建工具而非社群 action。
8. **secret 進 log/artifact**：禁止 `echo` secret、禁止上傳 xcarchive 與
   keychain、debug 時不要開 `set -x` 印環境變數。GitHub 遮罩不是保證（編碼後不遮）。

---

## 6. 施工順序（資產確認後）

1. Howard 回答 §2.1、決定 Ad Hoc 先行或直接 TestFlight、決定是否接受 p12 進 GitHub。
2. 建 private repo、放原生專案（需先有 `.xcodeproj`——目前只有骨架原始碼，
   專案檔要在 Mac/Xcode 產生或用 XcodeGen/Tuist 以設定檔生成，後者較適合 CI 並可版控）。
3. Howard 自己建 environments、貼 secrets、設 required reviewer 與 branch protection。
4. 先跑 **unsigned build**（`CODE_SIGNING_ALLOWED=NO`）驗證專案能在 CI 編譯，
   再開簽名 job——把「編不過」與「簽不過」分開除錯。
5. Ad Hoc 首發：CI 簽出 IPA → Howard 安裝 → 真機驗震動/相機/熱更新（PiP 先不做）（模擬器驗不了）。
6. 熱更新 workflow 與託管上線，發第一個只改文案的包驗證全鏈（下載→驗簽→套用→回退）。
7. 需要時加 TestFlight 通道；設到期提醒（憑證/profile/會員/TestFlight 90 天）。

未驗證事項：Howard 的 p12 類型與到期、profile 是否存在、Bundle ID、ASC record、
GitHub repo 與付費意願、laptop 是否 Mac（影響本機備援與專案檔產生方式）。
以上任一未定，workflow 只能停在骨架，不能宣稱管線可用。
