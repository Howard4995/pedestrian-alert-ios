# 行人障礙物警告 — 原生 iOS 骨架

> 狀態：**只寫碼、未編譯、未真機驗證**。本目錄是施工骨架，不是可直接上架的完整 App。
> 定位：自用優先（p12 / Ad Hoc / TestFlight 內部）。**PiP 先不做**（2026-12-19 決定）：
> 不宣告 `voip` 背景模式、前景定位，切出 App 偵測暫停並誠實降級；PiP 程式碼保留，
> 以 `FEATURE_PIP` build flag 關閉，日後啟用再加回 voip。**優先級：更新功能**
> （熱更新介面/模型/參數 + 殼 CI 簽名更新，Howard 不重簽）。

## 目錄

```
pedestrian-native/
├── README.md                  本文件
├── App/
│   ├── PedestrianApp.swift    @main 入口
│   ├── ContentView.swift      SwiftUI 主畫面（狀態帶 / BEV 佔位 / 巨字 / 一顆按鈕）
│   └── Info.plist             NSCameraUsageDescription、UIBackgroundModes(audio；無 voip)
└── Sources/
    ├── CameraSession.swift    AVCaptureSession + 多工相機 + 影格輸出
    ├── PiPController.swift    PiP 配方（保留，FEATURE_PIP 預設關）
    ├── Detector.swift         YOLO26n CoreML 偵測（nms 烘入、Vision 介面）
    ├── DepthEstimator.swift   YOLO26n-depth 公尺深度 + 未知障礙層（柱子）
    ├── Geometry.swift         地面幾何距離（焦距單一來源、bias、盲區）
    ├── WarningEngine.swift    單一 warningState 狀態機（遲滯、方向鎖定、fail-closed）
    ├── Haptics.swift          CoreHaptics 方向震動（左/右/正前節奏編碼）
    └── HotUpdate.swift        熱更新 manifest 驗證（簽章、雜湊、A/B 槽、回退）
```

## 施工步驟（在 Mac + Xcode 上）

1. **建專案**：Xcode → New Project → iOS App，Interface = SwiftUI，Language = Swift。
   Bundle ID 用你 p12 profile 對應的那個；Deployment Target iOS 18.0。
   （PiP 先不做，不需多工相機 entitlement。）
2. **放入原始碼**：把 `App/` 與 `Sources/` 的 `.swift` 拖進專案（勾 Copy items if needed），
   用本目錄 `App/Info.plist` 的鍵值合併進專案 Info.plist（不要整檔覆蓋 Xcode 生成的）。
3. **Signing & Capabilities**：
   - Signing：選你的 p12 對應 Team / provisioning profile（自用 Ad Hoc 需含裝置 UDID）。
   - **Background Modes** 只勾 **Audio**（警告音）。**不要勾 Voice over IP**
     （PiP 先不做；日後啟用 PiP 才加 voip + 開 `FEATURE_PIP`）。
4. **模型檔**：`ci/convert_models.py` 把 YOLO26n（416、nms 烘入）與
   YOLO26n-depth（640）轉 CoreML 放進 `Models/`（自用 AGPL；上架須換模型）。
   CI 的 unsigned/signed job 都會自動轉換，本機 Mac 也可手動跑同一支腳本。
5. **真機跑**：相機、CoreHaptics 必須真機（模擬器無相機/震動）。
   前景定位：切出 App 偵測暫停，橫幅誠實顯示未就緒，不假裝保護。
6. **熱更新（優先）**：靜態 HTTPS 託管 `manifest.json` + 模型/參數包即可，
   manifest 格式與驗證規則見 `Sources/HotUpdate.swift` 檔頭。簽章私鑰離線保存，
   App 內只放公鑰；**熱更新包只放介面文案、模型檔、受上下限驗證的參數，
   不放可執行程式碼、不放警告決策邏輯**（Guideline 2.5.2 邊界）。

## 已知施工點（配方沒提、必須處理）

- PiP controller 必須**強引用**存 property，local 變數出 scope 直接停（骨架已照做）。
- PiP 窗不接收觸控；要實作 `AVPictureInPictureControllerDelegate` 處理還原/失敗。
- 收起 PiP 窗、其他 App 搶鏡頭、來電仍會中斷 session → `WarningEngine` 必須誠實降級
  （degraded / not-ready），不可假設永不斷線、不可顯示綠色 clear。
- 背景推論/震動是否被系統節流、耗電發熱：未驗證，需真機長時間實測。
- 距離未校準前（捲尺 1/2/3/5m + bias/vfov 擬合，見校準協定文件）只能顯示區間，
  不可宣稱精確距離。
- COCO 類別模型認不出樓梯/坑洞/三角錐/玻璃門：啟動畫面必須明示，ROD 微調前不可宣稱保護完整。

## 與網頁原型的關係

原生殼承接：相機、CoreMotion 傾角、CoreML 推論、地面幾何、safetyGate、警告決策、
CoreHaptics、語音、熱更新器。網頁原型已驗證的規則（寬幅焦距幾何、單一 warningState、
等級遲滯禁紅直跳綠、方向鎖定、fail-closed）直接移植，不移植網頁的影格恢復疤痕邏輯。

## IPA / CI 施工（2026-12-19 補）

- `project.yml`：XcodeGen 定義（iOS 18、audio 背景模式、無 voip、FEATURE_PIP 預設關）。
  本機或 CI 跑 `xcodegen generate` 產生 `Pedestrian.xcodeproj`，不需手建專案。
  Bundle ID / Team ID 為佔位，換 Howard 的值（見 `CI.md` §2）。
- `.github/workflows/ios.yml`：
  - `unsigned-build`：push/PR 自動跑，轉模型 + `CODE_SIGNING_ALLOWED=NO` 驗編譯，不碰 secrets。
  - `signed-release`：手動/tag 觸發、受保護 `ios-release` environment 核准後，
    臨時 keychain 匯入 p12 + profile → archive → export IPA（Ad Hoc/TestFlight 骨架，
    TestFlight 上傳步驟已寫好註解待啟用）。secrets 由 Howard 本人貼入，不經聊天。
- `ci/ExportOptions-adhoc.plist` / `ExportOptions-testflight.plist`：teamID/profile 待填。
- **更新路徑（優先）**：殼更新走 CI 簽名發布（Howard 點更新、不重簽）；
  介面/模型/參數走熱更新包（`HotUpdate.swift` Ed25519 驗簽、A/B 槽、回退），
  熱更新不碰警告邏輯。PiP 日後以 FEATURE_PIP + voip 啟用，屬殼更新。
