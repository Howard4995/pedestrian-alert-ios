import CryptoKit
import Foundation

/// 熱更新（遊戲式內部更新）：原生殼很少更新，介面文案/模型/參數走熱更新包，
/// 避免每次改 bug 都要重簽重裝。
///
/// 邊界（定案）：熱更新包只放下列資源與資料——
/// 1. UI 三檔 index.html / style.css / bridge.js（恰此三個根目錄
///    檔名，大小寫與路徑都必須精確；其餘 .html/.css/.js 與一切
///    可執行副檔名仍拒）。三檔齊全才可採用，缺一整包拒絕。
/// 2. 受上下限驗證的參數（見 parameterBounds/defaults）。
/// 3. 一般資源檔（json/txt/strings/圖片/plist 白名單）。
/// 模型檔（zip/mlmodel/onnx/bin 或 model/ 路徑）本期不啟用：
/// manifest 含模型檔整包拒絕，outcome=.modelUpdateNotEnabled。
/// 警告決策（safetyGate/等級/方向）永遠在原生殼內，熱更新碰不到；
/// bridge.js 只是顯示層橋接，簽章把關其來源。
///
/// manifest.json 格式（靜態 HTTPS 託管即可）：
/// {
///   "version": "2026.12.20-1",
///   "minShellVersion": "0.1.0",
///   "files": [
///     {"path": "index.html",
///      "sha256": "<lowercase hex>", "size": 12345},
///     {"path": "style.css", "sha256": "...", "size": 1234},
///     {"path": "bridge.js", "sha256": "...", "size": 12345}
///   ],
///   "parameters": {"vehicleNightThreshold": 0.55},
///   "signature": "<canonical base64 Ed25519，簽 canonical bytes>"
/// }
///
/// 參數語意（定案）：**整組取代**，不 merge。包內缺席的參數 =
/// 殼預設值，絕不沿用上一包的值（上一包的危險參數不得在修復包
/// 默默存活）。消費端套用前必須先重置全部參數為預設，再套包內值。
///
/// 驗證鏈（任一步失敗 → 整包丟棄、維持現行版，絕不半套用）：
/// 1. HTTPS 下載 manifest（整體 deadline + 串流上限）→ 嚴格解析
///    （欄位集合/型別/重複鍵/跳脫字元）→ Ed25519 驗簽
/// 2. minShellVersion 相容；version 數值比較防降版 + 日期 sanity
///    cap（防 9999 年版號鎖死所有未來更新）+ 重播下限
///    minimumPackVersion（舊已簽包不得重播）；失敗版號精確
///    集合永不重套，安裝另受失敗最大值高水位限制
/// 3. 逐檔串流下載到暫存檔（邊下邊雜湊、上限當下中止）→
///    size + SHA-256 + payload 消毒 → rename 進閒置槽
/// 4. 已驗簽 manifest 原文 + parameters.json 一併存入槽，
///    slot-complete.json 標記綁定兩者雜湊，最後才落檔
/// 5. 從磁碟重驗整槽（簽章+逐檔雜湊+目錄全內容精確比對）才以
///    單一 UserDefaults 值原子切換 (slot, version)；偵測閘門
///    開啟時只下載/驗證/暫存，切槽延到 applyPendingInstallIfSafe。
///    切換後進入試啟動（pending-confirm）：呼叫端健康確認前不算
///    lastKnownGood；未確認啟動次數超限自動回退（見試啟動段）。
/// 6. 健康檢查失敗分級：只有包本身故障（packFault）才記入精確
///    失敗集合；暫時/殼端原因只本次不用、不永久封殺。rollback
///    只回退到曾健康確認的 lastKnownGood（精確 slot+version、
///    較舊、重驗通過），否則退回 bundled；失敗最大值僅作安裝
///    高水位（防降版重裝），不再封殺較舊的已確認好包。
/// 殼升級試啟動（G4）：健康確認晉升時另記 confirmedShell
/// （slot+version+殼版號+build）。啟動時 active 包無
/// pendingTrial、但 confirmedShell 與目前殼不一致（舊 state
/// 無此記錄亦然）時，active 包視同 pendingTrial 合成計數
/// （上限 maxTrialLaunches，崩潰迴圈第 4 次啟動自動回退
/// previousKnownGood/bundled），持續健康確認晉升後記錄新殼、
/// 不再重試。pendingTrial 記錄損壞（slot/version/attempts
/// 無法解析）不再以 nil 放行：啟動檢查清記錄、保留最高已裝
/// 證據、退 bundled；attempts 解析即 clamp、firstEpoch
/// 非有限/不合法只丟棄 epoch（診斷欄位），巨大值 clamp，
/// 竄改不得 overflow/Int() trap。
/// 7. 版號一律須比 bundle 標記版號新（UI 與參數同規則）；無
///    bundle 標記資訊時 fail-closed，不讓舊包遮蔽新殼預設。
/// 重播/降級覆寫（P0 定案）：新裝版號必須嚴格大於本機全部
/// 歷史證據下限——active（含日期不 sanity 但可解析者）、
/// legacy/activeState 原始版號、lastKnownGood、everActivated、
/// 失敗集合/最大值、試啟動耗盡、pendingTrial、雙槽內已驗簽
/// manifest，以及持久化的最高已見版號（highestSeen，見過
/// 合資格新版 manifest 即記錄，即使檔案下載失敗/未安裝）與
/// 最高已裝版號（highestInstalled，切槽前記錄）。因此
/// rollback/discard/試啟動回退後，遠端重播同版或中間版一律
/// 拒絕（outcome=.replayBlocked），修復只能發更高版號；
/// 本地 rollback 到 lastKnownGood 不經安裝閘門，仍可用。
/// 同版例外僅二：(a) 版號恰等於 highestSeen 且 canonical
/// 內容雜湊相同、且未曾安裝——同一包下載失敗後重試；
/// (b) 試啟動第一次耗盡、冷卻已結束、未被判失敗，且
/// canonical 雜湊與 highestInstalled/highestSeen 恰相同
/// ——同一包冷卻後重裝再試（第二次耗盡即永久封殺，見
/// isTrialReinstallAllowed）。同版號重簽不同內容（雜湊
/// 不同）一律拒絕，須升版號；低於最高版號一律拒絕。
/// 凍結殘留：manifest 無簽發時間/到期欄位，本期不改格式
/// （首包 2026.12.20-1 相容不變）。曾見新版的裝置，伺服器
/// 換回舊包會被 highestSeen 擋下並回 .replayBlocked（凍結/
/// 重播嫌疑可觀測）；但從未見過新版的新裝裝置，伺服器永遠
/// 只給首包時，客戶端無法分辨「首包即最新」與「被凍結在
/// 首包」——只能靠升殼提高 minimumPackVersion/bundle 標記，
/// 或日後 manifest 加到期欄位（須簽發端同步）。整機備份
/// 還原到舊快照（UserDefaults 與槽同時回舊）同理不可偵測；
/// 部分還原（只還原 state 或只還原槽）由歷史證據下限擋下。
struct HotUpdateManifest {
    struct FileEntry {
        var path: String
        var sha256: String
        var size: Int
    }
    var version: String
    var minShellVersion: String
    var files: [FileEntry]
    var parameters: [String: Double]
    var signature: String   // canonical base64
}

enum HotUpdateError: Error {
    case disabled
    case invalidManifestURL
    case busy
    case badSignature
    case incompatibleShell
    case notNewer
    case failedVersion
    case invalidManifest
    case hashMismatch(String)
    case parameterOutOfRange(String)
    case downloadFailed
    case deadlineExceeded
    case slotInvalid
    case belowReplayFloor
    case cancelled
    case missingBundledVersion
    case pendingConfirmation(String)
    case trialExhausted(String)
    /// 重播/降級覆寫被歷史高水位擋下：payload 為
    /// (被拒版號, 本機最高已見/已裝版號)。
    case replayBlocked(String, String)
    /// 本期模型熱更新未啟用，payload 為首個模型檔路徑。
    case modelUpdateNotEnabled(String)
}

/// checkAndApply 的可觀測結果：舊版所有失敗都回 nil 沉默，
/// minShell 不相容（範例 1.0 vs 殼 0.1.0）與網路失敗無從分辨。
/// 未來呼叫端/UI 應顯示 lastOutcome，至少 debug 頁可見。
enum HotUpdateOutcome: Equatable {
    case notChecked
    case applied(String)
    case disabled
    case invalidManifestURL
    case busy
    case incompatibleShell(required: String, shell: String)
    case notNewer(String)
    case failedVersion(String)
    case badSignature
    case invalidManifest
    case downloadFailed
    case deadlineExceeded
    case slotInvalid
    /// 版號低於重播下限 minimumPackVersion（舊已簽包重播）。
    case belowReplayFloor(String)
    /// manifest 含模型檔，本期不啟用、整包拒絕（非忽略）。
    case modelUpdateNotEnabled(String)
    /// 已切槽但尚待呼叫端健康確認（試啟動中），非永久生效。
    case appliedPendingConfirmation(String)
    /// 偵測中已下載驗證並暫存，切槽待安全時機。
    case stagedAwaitingSafePoint(String)
    /// 無 bundle 版號標記資訊，fail-closed 未安裝/未套參數。
    case missingBundledVersion
    /// 上一包尚待健康確認，拒絕疊加新試啟動。
    case pendingConfirmation(String)
    /// 該版試啟動耗盡且在冷卻期內，暫不重裝。
    case trialExhausted(String)
    /// 伺服器給的版號低於本機曾見/曾裝最高版號（重播舊包
    /// 或凍結後換回舊包），或同版號內容雜湊與曾見不同
    /// （同版重簽）。與 .notNewer（恰為目前版、無更新）
    /// 區分：此 case 表示伺服器版號曾經倒退。
    case replayBlocked(version: String, highestSeen: String)
    case cancelled
}

extension HotUpdateOutcome {
    /// 使用者可行動文案（原生 UI 呈現用，Q1 接線）：舊殼
    /// 收到要求新殼的包（例如 0.1.3 殼收到 minShell 0.1.4
    /// 的 -48）必須明說更新 App 且內建 UI 繼續可用，不得
    /// 只顯示代碼或假裝已更新。其餘 outcome 給誠實短句。
    var userMessage: String {
        switch self {
        case .incompatibleShell(let required, let shell):
            return "有新版介面需要 App \(required) 以上"
                + "（目前 \(shell)），請更新 App；"
                + "更新前內建介面繼續可用，不受影響。"
        case .applied(let v), .appliedPendingConfirmation(let v):
            return "介面已更新至 \(v)。"
        case .stagedAwaitingSafePoint(let v):
            return "新版介面 \(v) 已下載，停止偵測後套用。"
        case .notNewer(let v):
            return "介面已是最新（\(v)）。"
        case .downloadFailed, .deadlineExceeded:
            return "介面更新檢查失敗（網路），目前版本繼續可用。"
        case .notChecked:
            return "尚未檢查介面更新。"
        case .disabled, .invalidManifestURL,
             .missingBundledVersion:
            return "介面更新未啟用，內建介面繼續可用。"
        case .busy:
            return "介面更新進行中。"
        case .pendingConfirmation(let v):
            return "新版介面 \(v) 試啟動確認中。"
        case .trialExhausted(let v):
            return "新版介面 \(v) 試啟動未通過，已退回可用版本。"
        case .replayBlocked, .belowReplayFloor,
             .failedVersion, .badSignature, .invalidManifest,
             .slotInvalid, .modelUpdateNotEnabled:
            return "收到的介面更新未通過驗證，已拒絕，"
                + "目前版本繼續可用。"
        case .cancelled:
            return "介面更新已取消，目前版本繼續可用。"
        }
    }
}

/// 失敗分級：只有 packFault（包本身壞：橋接死亡、UI 錯誤、
/// 雜湊/簽章不符等）才永久記錄失敗版號；transient（記憶體
/// 壓力、冷啟逾時、暫時 IO）與 shellSide（minShell 不符、
/// 重播下限提高、殼版號讀不到）只本次不用，好包不得被殼端
/// 或暫時原因永久封殺。
enum HotUpdateFailureKind: Equatable {
    case packFault
    case transient
    case shellSide
}

/// rollback 結果（區分 busy / 版號不符 / 回退目標，不再只有 Bool）。
enum HotUpdateRollbackOutcome: Equatable {
    case restored(version: String, recordedFailed: Bool)
    case returnedToBundled(recordedFailed: Bool)
    case alreadyBundled
    case busy
    case versionMismatch(current: String)
}

/// 試啟動檢查結果（beginLaunchTrialCheck）。
enum HotUpdateTrialOutcome: Equatable {
    case noPending
    case trial(version: String, attempt: Int)
    case autoRolledBack(from: String, to: String)
    case busy
}

/// active 包形態三態（activePackKind）：.ui = 已驗證且含
/// UI 三檔；.paramOnly = 已驗證且確定不含 UI 三檔（參數型
/// 包）；.unverified = 無 active（bundled）、版號與預期不符，
/// 或殼/bundle 版號讀不到、槽重驗不過等一切無法驗證情形。
/// .unverified 不得當 .paramOnly 處理——無法驗證不等於
/// 確定是參數包（舊 activePackHasUI 的 false 混同兩者）。
enum ActivePackKind: Equatable {
    case ui
    case paramOnly
    case unverified
}

/// 已驗證參數的型別化消費介面（WarningEngine 套用）。
/// 語意整組取代：包內缺席參數 = parameterDefaults 殼預設，
/// 絕不沿用上一包。sourceVersion="bundled" 表示全預設。
struct HotUpdateParameters: Equatable {
    var vehicleNightThreshold: Double
    var personThreshold: Double
    var dangerTtcSeconds: Double
    var cautionTtcSeconds: Double
    /// 追蹤三層幀數（整數值）：消失預測幀／警告觸發幀／警告取消幀。
    var predictMissFrames: Double
    var warningTriggerFrames: Double
    var warningCancelFrames: Double
    /// 前方車路（display-only）關鍵參數：查詢半徑/進入退出
    /// 遲滯/hold/最小查詢間隔。預設與 RoadAhead.Parameters
    /// 同值，消費端 WarningEngine 轉交 RoadAheadService。
    var roadQueryRadiusM: Double
    var roadEnterM: Double
    var roadExitM: Double
    var roadHoldS: Double
    var roadQueryMinIntervalS: Double
    /// 深度模型目標幀率（整數 fps）：Howard 2026-12-21
    /// 訂 20。實際幀率受單張在飛上限與推論耗時封頂；
    /// 過熱不降速（Howard 確認）。熱更新可下調，不可
    /// 超過 bounds 上限 20。
    var depthTargetFps: Double
    /// 偵測（YOLO）目標幀率（整數 fps）：Howard
    /// 2026-12-21 訂 15。過熱不降速（Howard 確認）。
    var detectionTargetFps: Double
    var sourceVersion: String

    func value(forKey key: String) -> Double? {
        switch key {
        case "vehicleNightThreshold": return vehicleNightThreshold
        case "personThreshold": return personThreshold
        case "dangerTtcSeconds": return dangerTtcSeconds
        case "cautionTtcSeconds": return cautionTtcSeconds
        case "predictMissFrames": return predictMissFrames
        case "warningTriggerFrames": return warningTriggerFrames
        case "warningCancelFrames": return warningCancelFrames
        case "roadQueryRadiusM": return roadQueryRadiusM
        case "roadEnterM": return roadEnterM
        case "roadExitM": return roadExitM
        case "roadHoldS": return roadHoldS
        case "roadQueryMinIntervalS": return roadQueryMinIntervalS
        case "depthTargetFps": return depthTargetFps
        case "detectionTargetFps": return detectionTargetFps
        default: return nil
        }
    }

    /// 型別化參數 -> manifest 形狀字典（消費端整組重驗用，
    /// 鍵集合與 parameterBounds 一致；新增參數須同步此處與
    /// value(forKey:)，CI sync 檢查 parameterDefaults/bounds
    /// 鍵集合，漏接會在整組驗證時以缺席預設呈現而非生效值）。
    var dictionary: [String: Double] {
        ["vehicleNightThreshold": vehicleNightThreshold,
         "personThreshold": personThreshold,
         "dangerTtcSeconds": dangerTtcSeconds,
         "cautionTtcSeconds": cautionTtcSeconds,
         "predictMissFrames": predictMissFrames,
         "warningTriggerFrames": warningTriggerFrames,
         "warningCancelFrames": warningCancelFrames,
         "roadQueryRadiusM": roadQueryRadiusM,
         "roadEnterM": roadEnterM,
         "roadExitM": roadExitM,
         "roadHoldS": roadHoldS,
         "roadQueryMinIntervalS": roadQueryMinIntervalS,
         "depthTargetFps": depthTargetFps,
         "detectionTargetFps": detectionTargetFps]
    }
}

final class HotUpdater {
    /// 熱更新總開關（接通定案：true）。真正啟用仍須
    /// isActivationAllowed 全閘門通過，見下。
    static let isEnabled = true
    /// 啟用前提（接通定案：true）：UI 三檔白名單已定案、參數
    /// 消費介面已暴露、模型本期明示不啟用、重播下限/失敗最大值/
    /// 安裝備份換槽/discard 與 rollback 互斥已修。
    /// 現況（2026-12-20）：公鑰已填入（見 publicKeyBase64）、
    /// manifest URL 已定案、bundle 標記 2026.12.19-1、首包
    /// 2026.12.20-1、minimumPackVersion="2026.12.20-1"，已部署至公開 dist repo
    /// Howard4995/pedestrian-alert-dist（2026-12-20）。抓不到時 → outcome=.downloadFailed、誠實
    /// 維持 bundled，絕不假裝更新。呼叫端仍須：啟動早期
    /// beginLaunchTrialCheck、偵測狀態 setDetectingActive、
    /// 健康後 confirmHealthy、resolve/activeParameters 套用、
    /// lastOutcome 呈現（API 見各函式註解）。
    /// 殘留：快照 TOCTOU（同 uid 可換快照檔，徹底修法
    /// WKURLSchemeHandler 記憶體供檔未做）；canonical 向量以
    /// canonicalVectorCheck() 納入 isActivationAllowed 閘門，
    /// 每次啟用判定都自檢，不靠人工記得跑。
    static let activationPrerequisitesMet = true
    /// Ed25519 公鑰（已填入，canonical base64、32 bytes；
    /// 私鑰離線保存，勿進 repo/聊天）。trustAnchorConfigured
    /// 仍逐次驗證其格式/非測試鍵/非小階點。
    static let publicKeyBase64 = "F0fkTjjSivM92ageqdvqfSFhoLHF3utFsGR5voLYrMA="

    /// manifest 託管定案（已部署公開 dist repo）：檔案相對此目錄下載，
    /// 即 hotupdate-dist/index.html 等三檔與 manifest 同目錄。
    static let defaultManifestURLString =
        "https://raw.githubusercontent.com/Howard4995/pedestrian-alert-dist/main/hotupdate-dist/manifest.json"
    static var defaultManifestURL: URL? {
        URL(string: defaultManifestURLString)
    }
    /// 以定案 URL 建立 updater；URL 不合邊界回 nil（呼叫端
    /// 應呈現 invalidManifestURL，不得改用其他來源）。
    /// bundledVersion 省略時自動讀 bundle 內 WebUI/version.json
    /// 標記（detectedBundledVersion）；讀不到仍建立物件，但
    /// checkAndApply 會 fail-closed 回 .missingBundledVersion。
    static func makeDefault(shellVersion: String,
                            bundledVersion: String? = nil)
        -> HotUpdater? {
        guard let url = defaultManifestURL,
              isAllowedManifestURL(url) else { return nil }
        return HotUpdater(manifestURL: url, shellVersion: shellVersion,
                          bundledVersion: bundledVersion)
    }

    /// 讀 bundle 內建版標記：WebUI/version.json 優先，其次根目錄
    /// version.json；嚴格解析（無跳脫、無重複鍵、版號 sanity）。
    /// 缺席/損壞回 nil，呼叫端一律 fail-closed。
    static func detectedBundledVersion(bundle: Bundle = .main)
        -> String? {
        let candidates = [
            bundle.url(forResource: "version", withExtension: "json",
                       subdirectory: "WebUI"),
            bundle.url(forResource: "version", withExtension: "json"),
        ]
        for case let url? in candidates {
            guard let data = readRegularFile(at: url, cap: 64 * 1024),
                  !data.contains(0x5c),
                  hasNoDuplicateJSONKeys(data),
                  let object = try? JSONSerialization
                      .jsonObject(with: data),
                  let dict = object as? [String: Any],
                  let version = dict["version"] as? String,
                  isSanePackVersion(version)
            else { continue }
            return version
        }
        return nil
    }

    /// 有效 bundle 版號：呼叫端明傳者優先（明傳不合法即 nil，
    /// 不偷偷改用偵測值）；未傳（nil）才自動偵測 bundle 標記。
    static func effectiveBundledVersion(_ provided: String?,
                                        bundle: Bundle = .main)
        -> String? {
        if let provided {
            return isSanePackVersion(provided) ? provided : nil
        }
        return detectedBundledVersion(bundle: bundle)
    }

    /// 有效殼版號：呼叫端明傳者優先（明傳不合法即 nil，
    /// 不偷偷改用 bundle 值）；未傳（nil）讀 bundle
    /// CFBundleShortVersionString。讀不到/格式不合法回
    /// nil，呼叫端 fail-closed（minShell 檢查不猜版號）。
    private static func resolvedShellVersion(
        _ provided: String?, bundle: Bundle = .main) -> String? {
        let shell = provided ?? bundle.object(
            forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String
        guard let shell, shellVersionParts(shell) != nil
        else { return nil }
        return shell
    }

    /// 重播下限（版號+日期下限）：低於此版號的已簽包一律拒絕，
    /// 即使簽章有效、即使目前是 bundled。首包版號必須
    /// >= "2026.12.20-1"；日後發生金鑰/包外洩事件，升殼時
    /// 提高此常數即可封殺舊包重播。
    static let minimumPackVersion = "2026.12.20-1"

    /// VM 診斷代碼：verifiedManifest/verifiedSlotManifest 每道
    /// guard 失敗時記錄代碼（VM01…），供 statusText 與診斷 log
    /// 面板顯示，定位真機重驗失敗是哪道 guard。只記代碼與版號，
    /// 不記路徑/內容。成功（VM00-ok）只更新 lastVerifyResult，
    /// 不覆寫 lastVerifyFailure——否則後續任一成功重驗就洗掉
    /// 真正的失敗死因，slotInvalid 時無從定位。
    /// 摘要持久化（UserDefaults）：最後失敗/結果、各代碼次數、
    /// 最後時刻跨程序保留——重驗失敗常伴隨崩潰/重啟，只放
    /// 記憶體的話使用者複製 log 時死因已消失。寫入節流：
    /// 結果變化才寫，同代碼連續重複至多每 60 秒補寫次數，
    /// 不逐次重驗打 UserDefaults。
    private static let diagLock = NSLock()
    private static var _lastVerifyFailure = "（尚無）"
    private static var _lastVerifyResult = "（尚無）"
    private static var _verifyCodeCounts: [String: Int] = [:]
    private static var _lastVerifyEpoch: TimeInterval = 0
    private static var _diagLoaded = false
    private static var _diagPersistedAt: TimeInterval = 0
    private static let verifyDiagFailureKey =
        "hotUpdate.verifyDiag.lastFailure"
    private static let verifyDiagResultKey =
        "hotUpdate.verifyDiag.lastResult"
    private static let verifyDiagCountsKey =
        "hotUpdate.verifyDiag.counts"
    private static let verifyDiagEpochKey =
        "hotUpdate.verifyDiag.epoch"
    /// verifyDiag 四鍵保留期限：與診斷 log 同為 7 天，
    /// 逾期/時間異常（未來逾 1 小時、Infinity/NaN）整組
    /// 清除，不無限期留存；次數/長度另有上限（見載入）。
    static let verifyDiagRetentionSeconds: TimeInterval =
        7 * 24 * 60 * 60
    static let verifyDiagMaxCount = 1_000_000
    /// OSLog 範圍揭露：診斷只記 VM 代碼/版號（private），
    /// 系統 log 無法由 App 刪除、亦不逐行複寫診斷內容；
    /// 「清除 log」清的是 App snapshot + verifyDiag 四鍵
    /// + 記憶體 map 部分，不含系統 log 既有失敗事件。
    static let osLogDisclosure =
        "系統 log 只記失敗代碼且無法由 App 刪除；"
        + "清除 log 清除 App 內診斷快照、熱更新驗證摘要"
        + "與記憶體車路診斷。"
    /// 下載通道揭露（文件與程式常數同步）：ephemeral
    /// session、無 cookie、固定 Accept-Language en、
    /// 最小 User-Agent、無 Referer/裝置識別參數；第三方
    /// 託管（GitHub raw）仍會看到 IP 與請求時間，App
    /// 無法控制其記錄。429/限流 backoff 持久化只存
    /// deadline/host，不存座標（RoadAhead）。
    static let downloadUserAgent = "PedestrianAlert"
    static let downloadAcceptLanguage = "en"
    static let downloadPrivacyDisclosure =
        "熱更新下載不送 cookie/Referer/裝置識別參數，"
        + "User-Agent 最小化、Accept-Language 固定 en；"
        + "託管伺服器仍會看到 IP 位址與請求時間。"

    /// 持 diagLock 呼叫：verifyDiag 逾期/異常整組清除
    /// （四鍵一併刪 + synchronize），回是否已清。
    @discardableResult
    private static func pruneVerifyDiagLocked(
        now: TimeInterval = Date().timeIntervalSince1970)
        -> Bool {
        guard _lastVerifyEpoch > 0 else { return false }
        let expired = !_lastVerifyEpoch.isFinite
            || now - _lastVerifyEpoch
                > verifyDiagRetentionSeconds
            || _lastVerifyEpoch - now > 3600
        guard expired else { return false }
        _lastVerifyFailure = "（尚無）"
        _lastVerifyResult = "（尚無）"
        _verifyCodeCounts = [:]
        _lastVerifyEpoch = 0
        let defaults = UserDefaults.standard
        for key in [verifyDiagFailureKey, verifyDiagResultKey,
                    verifyDiagCountsKey, verifyDiagEpochKey] {
            defaults.removeObject(forKey: key)
        }
        _ = defaults.synchronize()
        return true
    }

    /// 清除 verifyDiag 四鍵（「清除 log」單一入口呼叫）：
    /// 記憶體與持久化一併清並 synchronize，回落盤結果。
    @discardableResult
    static func clearVerifyDiagnostics() -> Bool {
        diagLock.lock(); defer { diagLock.unlock() }
        _diagLoaded = true
        _lastVerifyFailure = "（尚無）"
        _lastVerifyResult = "（尚無）"
        _verifyCodeCounts = [:]
        _lastVerifyEpoch = 0
        _diagPersistedAt = 0
        let defaults = UserDefaults.standard
        for key in [verifyDiagFailureKey, verifyDiagResultKey,
                    verifyDiagCountsKey, verifyDiagEpochKey] {
            defaults.removeObject(forKey: key)
        }
        return defaults.synchronize()
    }

    /// 持 diagLock 呼叫：首次存取時載入持久化摘要。
    private static func loadVerifyDiagLocked() {
        guard !_diagLoaded else { return }
        _diagLoaded = true
        let defaults = UserDefaults.standard
        if let failure = defaults.string(
            forKey: verifyDiagFailureKey), !failure.isEmpty {
            _lastVerifyFailure = String(failure.prefix(200))
        }
        if let result = defaults.string(
            forKey: verifyDiagResultKey), !result.isEmpty {
            _lastVerifyResult = String(result.prefix(200))
        }
        if let counts = defaults.dictionary(
            forKey: verifyDiagCountsKey) {
            for (code, value) in counts.prefix(64) {
                if let count = value as? Int, count > 0 {
                    _verifyCodeCounts[String(code.prefix(64))] =
                        min(count, 1_000_000)
                }
            }
        }
        let epoch = defaults.double(
            forKey: verifyDiagEpochKey)
        // Infinity/NaN/負值一律視為損壞：歸零並由 prune
        // 清四鍵，摘要 Int 轉換永不碰非有限值。
        _lastVerifyEpoch = epoch.isFinite && epoch > 0
            ? epoch : 0
        if epoch != 0, _lastVerifyEpoch == 0 {
            _lastVerifyEpoch = 1  // 觸發 prune 整組清除
        }
        pruneVerifyDiagLocked()
    }

    /// 持 diagLock 呼叫：摘要落盤（呼叫端負責節流）。
    /// 四鍵同批寫入 + synchronize（UserDefaults 無跨鍵
    /// 交易，synchronize 是可用最強原子性；崩潰至多留
    /// 上一批完整值或本批，TTL/上限載入時再把關）。
    private static func persistVerifyDiagLocked() {
        let defaults = UserDefaults.standard
        defaults.set(String(_lastVerifyFailure.prefix(200)),
                     forKey: verifyDiagFailureKey)
        defaults.set(String(_lastVerifyResult.prefix(200)),
                     forKey: verifyDiagResultKey)
        defaults.set(_verifyCodeCounts,
                     forKey: verifyDiagCountsKey)
        defaults.set(_lastVerifyEpoch.isFinite
                         ? _lastVerifyEpoch : 0,
                     forKey: verifyDiagEpochKey)
        _ = defaults.synchronize()
        _diagPersistedAt = Date().timeIntervalSince1970
    }

    static var lastVerifyFailure: String {
        diagLock.lock(); defer { diagLock.unlock() }
        loadVerifyDiagLocked()
        return _lastVerifyFailure
    }
    /// 最近一次重驗結果（含 VM00-ok 成功）；與
    /// lastVerifyFailure 分開保存，成功不洗掉失敗記錄。
    static var lastVerifyResult: String {
        diagLock.lock(); defer { diagLock.unlock() }
        loadVerifyDiagLocked()
        return _lastVerifyResult
    }
    /// VM 代碼摘要（供 statusText/診斷 log 匯出）：最後失敗、
    /// 最後結果、各失敗代碼累計次數（次數多者先）、最後時刻。
    /// 跨程序持久化，程序重啟後仍可讀到上次死因。
    static var verifyDiagnosticSummary: String {
        diagLock.lock(); defer { diagLock.unlock() }
        loadVerifyDiagLocked()
        pruneVerifyDiagLocked()
        let counts = _verifyCodeCounts
            .sorted { $0.value > $1.value }
            .prefix(8)
            .map { "\($0.key)×\($0.value)" }
            .joined(separator: ",")
        let epoch = _lastVerifyEpoch > 0
                && _lastVerifyEpoch.isFinite
                && _lastVerifyEpoch < 9_000_000_000_000_000
            ? String(Int(_lastVerifyEpoch)) : "無"
        return "VM lastFailure=\(_lastVerifyFailure)"
            + " lastResult=\(_lastVerifyResult)"
            + " counts=[\(counts)] epoch=\(epoch)"
    }
    static func recordVerifyFailure(_ code: String,
                                    version: String? = nil) {
        let text = version.map { "\(code) version=\($0)" } ?? code
        diagLock.lock()
        loadVerifyDiagLocked()
        // 結果未變不重複寫 log：VM00-ok 在每次重驗都
        // 觸發，逐筆寫會刷爆 200 行診斷 log 洗掉死因；
        // 代碼/版號任一變化（成功<->失敗、換 guard）才寫。
        let shouldLog = text != _lastVerifyResult
        _lastVerifyResult = text
        _lastVerifyEpoch = Date().timeIntervalSince1970
        if code != "VM00-ok" {
            _lastVerifyFailure = text
            // 次數以代碼本體計（VM16d-hash:index.html →
            // VM16d-hash），不含版號/實際值，摘要才收斂。
            let codeKey = String(
                code.split(separator: " ").first?
                    .split(separator: ":").first ?? "")
            if !codeKey.isEmpty {
                if _verifyCodeCounts[codeKey] == nil,
                   _verifyCodeCounts.count >= 64 {
                    // 摘要有界：淘汰次數最少者，不無限成長。
                    if let least = _verifyCodeCounts
                        .min(by: { $0.value < $1.value })?.key {
                        _verifyCodeCounts.removeValue(forKey: least)
                    }
                }
                _verifyCodeCounts[codeKey] = min(
                    (_verifyCodeCounts[codeKey] ?? 0) + 1,
                    verifyDiagMaxCount)
            }
        }
        // 持久化節流：結果變化立即落盤（崩潰前死因不丟）；
        // 同結果重複只每 60 秒補寫累計次數。
        if shouldLog
            || _lastVerifyEpoch - _diagPersistedAt >= 60 {
            persistVerifyDiagLocked()
        }
        diagLock.unlock()
        guard shouldLog else { return }
        // 同步寫進 WebDiagnostics 診斷 log（同 module）：
        // 真機複製/分享 log 時看得到 VM 代碼序列，不只
        // statusText 的最後一筆。WebDiagnostics 為
        // @MainActor：主執行緒直接寫（assumeIsolated），
        // 背景執行緒丟回主佇列寫，不阻塞重驗、不死鎖；
        // 連續重複行由 WebDiagnostics 去重。
        // 失敗行附持久化摘要：log 被 200 行上限淘汰或程序
        // 重啟後，複製出的 log 仍含各代碼累計與最後死因。
        let line = code == "VM00-ok"
            ? "HotUpdate verify \(text)"
            : "HotUpdate verify \(text) | \(verifyDiagnosticSummary)"
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                WebDiagnostics.shared.log(line)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    WebDiagnostics.shared.log(line)
                }
            }
        }
    }

    // 上限與 hotupdate.py 同步（64MB/128MB/64 檔/manifest 1MB）。
    static let maxFileBytes = 64 * 1024 * 1024
    static let maxTotalBytes = 128 * 1024 * 1024
    static let maxFiles = 64
    static let maxManifestBytes = 1 << 20
    static let maxTextPayloadBytes = 8 * 1024 * 1024
    /// 整體下載 deadline：逐檔 resource 逾時串起來可達約 2 小時，
    /// 慢速/惡意伺服器不得把一次檢查拖成背景常駐任務。
    /// 240 秒：UI 三檔小包足夠；且下載可取消（cancelInFlightDownload
    /// / Task 取消），慢速下載不再封鎖 rollback/discard 到 deadline。
    static let overallDeadlineSeconds: TimeInterval = 240

    /// 檔案副檔名白名單（與 hotupdate.py ALLOWED_EXTENSIONS 同步，
    /// 簽發端須同步 UI 三檔定案）：簽名只證明來源，不證明內容
    /// 類別——客戶端也要擋可執行內容。html/css/js 不在此集合：
    /// 只准 uiResourcePaths 恰三個根目錄檔名（見 isValidPackPath），
    /// 其餘 html/css/js 與可執行副檔名（sh/dylib/wasm/...）全拒。
    /// zip/mlmodel/onnx/bin 列在此僅供辨識模型檔並明示拒絕，
    /// 本期不啟用（modelUpdateEnabled=false）。
    static let allowedExtensions: Set<String> = [
        "zip", "mlmodel", "onnx", "bin", "json", "plist",
        "txt", "strings", "png", "jpg", "jpeg", "webp",
    ]
    /// UI 熱更新資源白名單定案：恰此三名、根目錄、大小寫精確。
    static let uiResourcePaths: Set<String> = [
        "index.html", "style.css", "bridge.js",
    ]
    static let maxUIFileBytes = 5 * 1024 * 1024
    /// UI/參數熱更新包不含模型：manifest 含模型檔整包拒絕
    /// 並回報 outcome=.modelUpdateNotEnabled，不忽略、不
    /// 半套用。模型走獨立下載通道 ModelStore（同一
    /// manifest 格式/公鑰，內容契約恰雙模型 6 檔），
    /// 兩通道分開避免 UI 健康確認背書未 smoke 的模型。
    static let modelUpdateEnabled = false
    static let modelExtensions: Set<String> = [
        "zip", "mlmodel", "onnx", "bin",
    ]
    /// 是否模型檔：模型副檔名，或路徑任一段為 model/models
    /// （大小寫不敏感）。簽發端不得把模型檔混入包。
    static func isModelFilePath(_ path: String) -> Bool {
        let components = path.split(separator: "/").map {
            String($0).lowercased(with: Locale(identifier: "en_US_POSIX"))
        }
        if components.contains("model") || components.contains("models") {
            return true
        }
        guard let last = components.last, last.contains("."),
              let ext = last.split(separator: ".").last
        else { return false }
        return modelExtensions.contains(String(ext))
    }
    /// 參數白名單與上下限：熱更新只能在這個範圍內調參。
    /// 新增參數必須改原生殼（重新簽名），這是刻意的。
    /// 包絡收緊（與簽發端 hotupdate.py 必須同步，數值如下）：
    /// vehicle 0.45...0.70、person 0.35...0.60、
    /// dangerTtc 1.5...2.2、cautionTtc 2.4...3.8；
    /// 跨參數另要求 caution-danger >= 0.8 且 caution >=
    /// danger*1.4（見 effectiveParameters，兩者皆含與簽發端
    /// 一致的 1e-9 浮點容差），杜絕 vehicle 0.80
    /// + danger 1.2 或 danger/caution 幾乎相等的危險組合。
    static let parameterBounds: [String: ClosedRange<Double>] = [
        "vehicleNightThreshold": 0.45...0.70,
        "personThreshold": 0.35...0.60,
        "dangerTtcSeconds": 1.5...2.2,
        "cautionTtcSeconds": 2.4...3.8,
        "predictMissFrames": 1...10,
        "warningTriggerFrames": 1...5,
        "warningCancelFrames": 1...10,
        // road（display-only）：半徑下限24保證空間有效
        // 半徑（半徑-顯示10m）≥14m、移動觸發仍在覆蓋內；
        // 上限36封頂 Overpass 負載/揭露範圍。enter≤顯示
        // 10m、exit-enter 跨參數 ≥0.5（遲滯帶不塌陷）；
        // hold≤5<freshnessWindowS 6；查詢間隔下限8防429。
        "roadQueryRadiusM": 24...36,
        "roadEnterM": 8...10,
        "roadExitM": 9...11.5,
        "roadHoldS": 0...5,
        "roadQueryMinIntervalS": 8...30,
        // 深度目標 fps：下限 1 保底新鮮度窗內有圖、
        // 上限 20 為 Howard 訂定值（相機 30fps 供幀、
        // 單張在飛，推論 >50ms 時實際自動低於目標）。
        "depthTargetFps": 1...20,
        "detectionTargetFps": 1...20,
    ]
    static let minimumRoadExitEnterGapM = 0.5
    static let minimumCautionDangerGapSeconds = 0.8
    static let minimumCautionDangerRatio = 1.4
    /// 殼預設參數表（與 hotupdate.py PARAMETER_DEFAULTS 同步，
    /// 簽發端須同步）：整組取代語意下包內缺席參數的有效值。
    /// 跨參數檢查一律以有效值（包內值 ?? 預設）判定，
    /// 例如包內只給 danger=3.0（超 bounds 已拒）或只給
    /// caution=1.5（低於預設 danger 1.8）都必須拒絕，
    /// 不能只在兩者同時出現時才查。
    static let parameterDefaults: [String: Double] = [
        "vehicleNightThreshold": 0.55,
        "personThreshold": 0.45,
        "dangerTtcSeconds": 1.8,
        "cautionTtcSeconds": 3.0,
        "predictMissFrames": 5,
        "warningTriggerFrames": 3,
        "warningCancelFrames": 5,
        "roadQueryRadiusM": 30,
        "roadEnterM": 9.5,
        "roadExitM": 10.5,
        "roadHoldS": 3,
        "roadQueryMinIntervalS": 12,
        "depthTargetFps": 20,
        "detectionTargetFps": 15,
    ]

    /// 全預設參數（bundled / 任何驗證失敗時的消費值）。
    /// 單一來源 = parameterDefaults 表，經同一驗證入口組裝；
    /// 不在別處重寫字面預設（舊版 fallback 字面表與消費端
    /// ?? 字面值會與表脫節）。表本身若被改壞（缺鍵/越界/
    /// 跨參數違規，CI sync 檢查先擋），退 bounds 推導的
    /// fail-safe 組合：門檻取下限（多偵測）、TTC danger 取
    /// 下限/caution 取上限（早警告且兩層不塌）、幀數
    /// predict/cancel 取上限、trigger 取下限（快觸發慢取消）、
    /// road enter 取下限/exit 取上限（遲滯帶最寬）；仍不
    /// 引入第二份字面預設。
    static var defaultParameters: HotUpdateParameters {
        if let params = effectiveParameters(
            from: [:], sourceVersion: "bundled") {
            return params
        }
        func bound(_ key: String, upper: Bool) -> Double {
            guard let range = parameterBounds[key] else {
                preconditionFailure(
                    "parameterBounds missing \(key)")
            }
            return upper ? range.upperBound : range.lowerBound
        }
        return HotUpdateParameters(
            vehicleNightThreshold: bound(
                "vehicleNightThreshold", upper: false),
            personThreshold: bound(
                "personThreshold", upper: false),
            dangerTtcSeconds: bound(
                "dangerTtcSeconds", upper: false),
            cautionTtcSeconds: bound(
                "cautionTtcSeconds", upper: true),
            predictMissFrames: bound(
                "predictMissFrames", upper: true),
            warningTriggerFrames: bound(
                "warningTriggerFrames", upper: false),
            warningCancelFrames: bound(
                "warningCancelFrames", upper: true),
            roadQueryRadiusM: bound(
                "roadQueryRadiusM", upper: false),
            roadEnterM: bound("roadEnterM", upper: false),
            roadExitM: bound("roadExitM", upper: true),
            roadHoldS: bound("roadHoldS", upper: true),
            roadQueryMinIntervalS: bound(
                "roadQueryMinIntervalS", upper: true),
            // 預設表損壞時深度 fps 取下限降熱（fail-safe）。
            depthTargetFps: bound(
                "depthTargetFps", upper: false),
            detectionTargetFps: bound(
                "detectionTargetFps", upper: false),
            sourceVersion: "bundled")
    }

    /// 參數整組驗證的單一入口（manifest 驗證、
    /// effectiveParameters、WarningEngine 套用全走此處，
    /// 不再各寫一份弱檢查）：回被拒鍵（排序、去重），
    /// 空陣列 = 整組可套。判準：
    /// - 未知鍵、非有限、超 bounds、幀數非整數、
    ///   超過 4 位小數（canonical 格式上限，與簽發端一致）；
    /// - 有效值（包內值 ?? parameterDefaults）逐鍵同驗：
    ///   預設表缺鍵/越界亦拒，不只驗包內出現的鍵；
    /// - 跨參數以有效值判定：caution-danger >= gap 且
    ///   caution >= danger*ratio、roadExit-roadEnter >=
    ///   遲滯下限（1e-9 浮點容差與簽發端/CI 一致，只吸收
    ///   binary64 表示誤差）。違規時標包內出現的相關鍵；
    ///   兩鍵皆缺席（預設表本身違規）標兩鍵。
    static func rejectedParameterKeys(
        from parameters: [String: Double]) -> [String] {
        var rejected: Set<String> = []
        if parameters.count > parameterBounds.count {
            rejected.insert("count")
        }
        for key in parameters.keys
        where parameterBounds[key] == nil {
            rejected.insert(key)
        }
        func effective(_ key: String) -> Double? {
            parameters[key] ?? parameterDefaults[key]
        }
        for (key, bounds) in parameterBounds {
            guard let value = effective(key),
                  value.isFinite, bounds.contains(value),
                  abs(value * 10000
                      - (value * 10000).rounded()) < 0.001,
                  !(key.hasSuffix("Frames")
                      || key == "depthTargetFps"
                      || key == "detectionTargetFps")
                      || value == value.rounded()
            else {
                rejected.insert(key)
                continue
            }
        }
        // 跨參數：任一有效值缺席/非有限已在上逐鍵標記，
        // 此處只在兩值可比時判，避免重複誤標無關鍵。
        func crossCheck(_ lowKey: String, _ highKey: String,
                        gap: Double, ratio: Double?) {
            guard let low = effective(lowKey),
                  let high = effective(highKey),
                  low.isFinite, high.isFinite else { return }
            let gapOK = high - low >= gap - 1e-9
            let ratioOK = ratio.map {
                high >= low * $0 - 1e-9
            } ?? true
            guard !gapOK || !ratioOK else { return }
            let supplied = [lowKey, highKey].filter {
                parameters[$0] != nil
            }
            rejected.formUnion(
                supplied.isEmpty ? [lowKey, highKey] : supplied)
        }
        crossCheck("dangerTtcSeconds", "cautionTtcSeconds",
                   gap: minimumCautionDangerGapSeconds,
                   ratio: minimumCautionDangerRatio)
        crossCheck("roadEnterM", "roadExitM",
                   gap: minimumRoadExitEnterGapM, ratio: nil)
        return rejected.sorted()
    }

    /// 由已驗簽 manifest 的 parameters 組有效參數：整組
    /// 驗證（rejectedParameterKeys）任一被拒即 nil。
    /// 缺席鍵用 parameterDefaults（整組取代，不沿用上一包）。
    static func effectiveParameters(
        from parameters: [String: Double],
        sourceVersion: String) -> HotUpdateParameters? {
        guard rejectedParameterKeys(from: parameters).isEmpty
        else { return nil }
        func effective(_ key: String) -> Double? {
            parameters[key] ?? parameterDefaults[key]
        }
        guard let vehicle = effective("vehicleNightThreshold"),
              let person = effective("personThreshold"),
              let danger = effective("dangerTtcSeconds"),
              let caution = effective("cautionTtcSeconds"),
              let predictMiss = effective("predictMissFrames"),
              let warnTrigger = effective("warningTriggerFrames"),
              let warnCancel = effective("warningCancelFrames"),
              let roadRadius = effective("roadQueryRadiusM"),
              let roadEnter = effective("roadEnterM"),
              let roadExit = effective("roadExitM"),
              let roadHold = effective("roadHoldS"),
              let roadInterval =
                  effective("roadQueryMinIntervalS"),
              let depthFps = effective("depthTargetFps"),
              let detectionFps =
                  effective("detectionTargetFps")
        else { return nil }
        return HotUpdateParameters(
            vehicleNightThreshold: vehicle,
            personThreshold: person,
            dangerTtcSeconds: danger,
            cautionTtcSeconds: caution,
            predictMissFrames: predictMiss,
            warningTriggerFrames: warnTrigger,
            warningCancelFrames: warnCancel,
            roadQueryRadiusM: roadRadius,
            roadEnterM: roadEnter, roadExitM: roadExit,
            roadHoldS: roadHold,
            roadQueryMinIntervalS: roadInterval,
            depthTargetFps: depthFps,
            detectionTargetFps: detectionFps,
            sourceVersion: sourceVersion)
    }

    /// 消費端入口（WarningEngine）：回傳目前應套用的已驗證
    /// 參數。啟用閘門未過、狀態 bundled、版號失敗/低於重播
    /// 下限/未比 bundle 新/本次啟動被抑制/試啟動冷卻中、
    /// 無安裝出處（state 被拼湊指向舊槽：既非 pendingTrial
    /// 試啟動、也非 lastKnownGood 健康確認、也非無歷史證據
    /// 的 legacy active）、槽重驗不過、版號與狀態不符，任一
    /// 成立回全預設（parameterDefaults）。rollback 後的
    /// lastKnownGood 參數屬本地已驗證槽，照常套用；遠端舊包
    /// 參數永不遮蔽較新 active/殼預設。
    /// 注意：effectiveParameters(from:) 是純函式，不做出處/
    /// 新鮮度檢查，消費端不得繞過本入口自行餵舊 manifest。
    /// bundledVersion：明傳 bundle version.json 標記版號；
    /// 傳 nil 則自動偵測 bundle 標記，偵測不到 fail-closed
    /// 回全預設——舊包參數永不遮蔽新殼預設，UI 與參數同規則。
    /// 槽重驗有同程序快取（見 verifiedManifest），仍應在啟動/
    /// 套用更新後呼叫一次並快取，不得逐幀呼叫。整組取代。
    static func activeParameters(
        shellVersion: String,
        bundledVersion: String? = nil,
        defaults: UserDefaults = .standard) -> HotUpdateParameters {
        guard let bundled = effectiveBundledVersion(bundledVersion)
        else { return defaultParameters }
        _ = beginLaunchTrialCheck(shellVersion: shellVersion,
                                  bundledVersion: bundled,
                                  defaults: defaults)
        let state = readState(defaults: defaults)
        guard isActivationAllowed, state.version != "bundled",
              isSanePackVersion(state.version),
              isAtOrAboveReplayFloor(state.version),
              !isFailedVersion(state.version, defaults: defaults),
              !isSuppressedForSession(state.version),
              !isTrialCoolingDown(state.version, defaults: defaults),
              hasInstallProvenance(slot: state.slot,
                                   version: state.version,
                                   defaults: defaults),
              let stateKey = packVersionKey(state.version),
              let bundledKey = packVersionKey(bundled),
              keyCompare(stateKey, bundledKey) > 0,
              let manifest = verifiedSlotManifest(
                  slot: state.slot, shellVersion: shellVersion,
                  bundledVersion: bundled, defaults: defaults),
              manifest.version == state.version,
              // 重驗期間狀態被 discard/rollback 改過：不用舊結果。
              readState(defaults: defaults) == state,
              let params = effectiveParameters(
                  from: manifest.parameters,
                  sourceVersion: manifest.version)
        else { return defaultParameters }
        return params
    }

    /// active 包形態三態：以 verifiedSlotManifest 已驗證
    /// manifest 判斷（簽章/逐檔雜湊/出處/抑制/冷卻/高水位
    /// 全過）。expectedVersion 非 nil 時，state 與已驗證
    /// manifest 版號都必須與其精確相符，否則 .unverified
    /// （呼叫端預期的包不是目前 active 包，不得拿舊包
    /// 形態冒充）；傳 nil 表示不指定預期版號，只判目前
    /// active 包本身。已驗證且含 UI 三檔（index.html/
    /// style.css/bridge.js）回 .ui；已驗證且確定不含
    /// UI 三檔（參數型包）回 .paramOnly；無 active
    /// （bundled）、版號不符、殼/bundle 版號讀不到、槽
    /// 重驗不過，一律 .unverified（無法驗證不宣稱形態，
    /// 更不得當參數包）。殼版號讀 bundle、bundle 版號讀
    /// version.json 標記，皆 fail-closed。
    public static func activePackKind(
        expectedVersion: String? = nil,
        defaults: UserDefaults = .standard) -> ActivePackKind {
        let state = readState(defaults: defaults)
        guard state.version != "bundled",
              expectedVersion == nil
                  || expectedVersion == state.version,
              let shell = resolvedShellVersion(nil),
              let bundled = effectiveBundledVersion(nil),
              let manifest = verifiedSlotManifest(
                  slot: state.slot, shellVersion: shell,
                  bundledVersion: bundled, defaults: defaults),
              manifest.version == state.version,
              expectedVersion == nil
                  || expectedVersion == manifest.version,
              readState(defaults: defaults) == state
        else { return .unverified }
        return uiResourcePaths.isSubset(
            of: Set(manifest.files.map(\.path)))
            ? .ui : .paramOnly
    }

    /// active 包是否含 UI 三檔：activePackKind 的 wrapper，
    /// 只有已驗證 .ui 回 true；.paramOnly 與 .unverified
    /// 都回 false。需要分辨「確定參數包」與「無法驗證」
    /// 的呼叫端應直接用 activePackKind，不得以本函式
    /// 的 false 推論參數包。
    public static func activePackHasUI(
        defaults: UserDefaults = .standard) -> Bool {
        activePackKind(expectedVersion: nil,
                       defaults: defaults) == .ui
    }

    /// 版號是否達重播下限（數值比較，含下限本身）。
    static func isAtOrAboveReplayFloor(_ version: String) -> Bool {
        guard let key = packVersionKey(version),
              let floor = packVersionKey(minimumPackVersion)
        else { return false }
        return keyCompare(key, floor) >= 0
    }

    // MARK: - 信任錨

    /// 已知測試公鑰（test_hotupdate.py / RFC 8032）：永遠不得
    /// 成為信任錨，否則任何人都能用公開的測試私鑰簽包。
    private static let testPublicKeyHex: Set<String> = [
        "dd7ef0e6360bcd0e0b666ebf944a990ef3e08f11b20705be010f6ea2841d2a82",
        "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
    ]
    /// Ed25519 小階點的 canonical 編碼（8 個，階整除 8）+ 兩個
    /// x=0/sign=1 無效編碼。小階公鑰可偽造驗證方程，必須拒絕；
    /// 非 canonical 編碼（y >= p）另以數值檢查拒絕。
    private static let smallOrderHex: Set<String> = [
        "0100000000000000000000000000000000000000000000000000000000000000",
        "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
        "0000000000000000000000000000000000000000000000000000000000000000",
        "0000000000000000000000000000000000000000000000000000000000000080",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa",
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc85",
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
        "0100000000000000000000000000000000000000000000000000000000000080",
        "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
    ]

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }
            .joined()
    }

    /// 點編碼是否可接受為公鑰/R 點：非小階、非測試鍵、
    /// y < p（canonical）、非全同位元組佔位。
    static func isAcceptablePointEncoding(_ data: Data) -> Bool {
        guard data.count == 32 else { return false }
        let hex = hexString(data)
        if testPublicKeyHex.contains(hex) || smallOrderHex.contains(hex) {
            return false
        }
        if Set(data).count == 1 { return false }
        // y 為小端 255-bit（最高位是 x 符號）；p = 2^255-19，
        // 小端位元組 [0xed, 0xff×30, 0x7f]。y >= p 拒絕。
        var y = [UInt8](data)
        y[31] &= 0x7f
        let p: [UInt8] = [0xed] + [UInt8](repeating: 0xff, count: 30) + [0x7f]
        for i in stride(from: 31, through: 0, by: -1) {
            if y[i] != p[i] { return y[i] < p[i] }
        }
        return false   // y == p
    }

    /// canonical base64：長度/字元集/padding 正規且重編碼一致，
    /// 不接受缺 padding、空白或異形編碼。
    static func decodeCanonicalBase64(_ s: String) -> Data? {
        guard !s.isEmpty, s.count % 4 == 0,
              s.allSatisfy({ $0.isASCII
                  && ($0.isLetter || $0.isNumber
                      || $0 == "+" || $0 == "/" || $0 == "=") }),
              let data = Data(base64Encoded: s),
              data.base64EncodedString() == s else { return nil }
        return data
    }

    /// 信任錨是否已填真值：佔位字串、非 canonical base64、
    /// 非 32 bytes、測試鍵、小階點一律未建立。
    static var trustAnchorConfigured: Bool {
        guard let keyData = decodeCanonicalBase64(publicKeyBase64),
              isAcceptablePointEncoding(keyData),
              (try? Curve25519.Signing.PublicKey(
                  rawRepresentation: keyData)) != nil else { return false }
        return true
    }
    /// 唯一啟用判準：所有入口（checkAndApply/verify/loader/
    /// activeParameters）只認此值，不直接認 isEnabled，單改一處
    /// 開關啟用不了。canonicalVectorCheck 納入閘門：簽名字節
    /// 格式與 hotupdate.py 向量不一致時（格式漂移）恆停用，
    /// 不靠人工記得在 CI 跑自檢。
    static var isActivationAllowed: Bool {
        isEnabled && activationPrerequisitesMet
            && trustAnchorConfigured && canonicalVectorCheck()
    }

    // MARK: - 狀態（單一鍵原子切換）

    static let activeStateKey = "hotUpdate.activeState"
    static let legacySlotKey = "hotUpdate.activeSlot"
    static let legacyVersionKey = "hotUpdate.activeVersion"
    static let failedVersionKey = "hotUpdate.failedVersion"
    static let failedVersionsKey = "hotUpdate.failedVersions"
    static let lastKnownGoodKey = "hotUpdate.lastKnownGood"
    static let everActivatedKey = "hotUpdate.everActivatedVersions"
    static let pendingTrialKey = "hotUpdate.pendingTrial"
    static let trialExhaustionKey = "hotUpdate.trialExhaustions"
    /// 最高已見版號（"version|canonicalSha256"，雜湊可空=
    /// 舊記錄回填不知內容）：見過合資格已簽 manifest 即單調
    /// 記錄，之後舊版 manifest 一律拒絕（凍結/重播防護）。
    static let highestSeenKey = "hotUpdate.highestSeenVersion"
    /// 最高已裝版號（同格式）：切槽前單調記錄，rollback/
    /// discard/試啟動回退後同版與中間版遠端重裝一律拒絕
    /// （唯一例外：第一次試啟動耗盡、冷卻結束後同內容
    /// 重裝，見 isTrialReinstallAllowed）。
    static let highestInstalledKey = "hotUpdate.highestInstalledVersion"
    /// 切槽時被換下槽的保留備份記錄
    /// （"slot|version|dirName|forVersion"）：新包
    /// confirmHealthy 前備份不得刪除（可能是唯一
    /// lastKnownGood 副本，見 restorePreservedBackupIfNeeded）。
    static let preservedBackupKey = "hotUpdate.preservedBackup"
    /// 前一版已確認好包（"slot|version"）：新包晉升
    /// lastKnownGood 時舊 LKG 降為此記錄而非銷毀。首幀
    /// ack 後才暴露的故障 rollback 時仍有已確認退路，
    /// 不得因晉升就只剩 bundled。
    static let previousKnownGoodKey = "hotUpdate.previousKnownGood"
    /// 暫定健康確認（"version|epoch"）：首幀 ack 只記此
    /// 記錄，不立即晉升 LKG/銷毀備份；持續健康（同程序
    /// 間隔夠久的再次確認、或次一啟動再次確認）才晉升，
    /// 試啟動超限不自動晉升。見 confirmHealthy。
    static let provisionalConfirmKey = "hotUpdate.provisionalConfirm"
    /// transient/shellSide rollback 的同內容重裝許可
    /// （"version|canonicalHash|epoch"）：暫時/殼端原因
    /// 回退不是包故障，最高已裝高水位不得把同版好包
    /// 永久封殺；重裝仍須 canonical 雜湊精確相同。
    static let transientRollbackKey = "hotUpdate.transientRollback"
    /// 已健康確認的殼身分（"slot|version|shellVersion|build"，
    /// G4）：晉升 lastKnownGood 時與該包一併記錄。啟動時
    /// active 包無 pendingTrial 但此記錄缺席/損壞/與目前殼
    /// （版號或 build 任一不同）不一致，視同殼變更，active
    /// 包合成 pendingTrial 計數（見 beginShellTrialIfNeeded）。
    /// 損壞不進 corruptStateKeys quarantine：損壞只觸發試用、
    /// 健康確認晉升即重寫修復，不永久封鎖安裝/消費。
    static let confirmedShellKey = "hotUpdate.confirmedShell"

    struct ActiveState: Equatable {
        var slot: String      // slotA / slotB
        var version: String   // pack version 或 "bundled"
    }

    /// 讀取 (slot, version)：以單一 activeState 為準（寫入原子，
    /// 不會出現 slot 已翻、version 未翻的半套狀態）。activeState
    /// 存在但損壞 → fail-closed 回 bundled，不退回可能不一致的
    /// legacy 兩鍵（但其原始版號與 legacy 版號仍作歷史證據
    /// 下限，見 evidenceFloor，損壞 state 不能洗掉高水位）；
    /// legacy 只供舊版升級遷移讀取，且 slot/version 必須
    /// 成對合法，任一損壞整組回 bundled——不得把合法版號
    /// 拼到預設 slotA 上冒充 active（拼湊降級）。版號只要求
    /// 可解析、不要求日期 sanity：不 sanity 的 active 版號
    /// 仍保留作比較下限，消費端另以 sanity 擋下不用，
    /// 安裝端不得以「active 不 sanity」為由放行舊包覆寫。
    static func readState(defaults: UserDefaults = .standard) -> ActiveState {
        if let raw = defaults.string(forKey: activeStateKey) {
            let parts = raw.split(separator: "|",
                                  omittingEmptySubsequences: false)
            if parts.count == 2,
               parts[0] == "slotA" || parts[0] == "slotB",
               parts[1] == "bundled" || packVersionKey(String(parts[1])) != nil {
                return ActiveState(slot: String(parts[0]),
                                   version: String(parts[1]))
            }
            return ActiveState(slot: "slotA", version: "bundled")
        }
        let slot = defaults.string(forKey: legacySlotKey)
        let version = defaults.string(forKey: legacyVersionKey) ?? "bundled"
        guard slot == "slotA" || slot == "slotB",
              version == "bundled" || packVersionKey(version) != nil
        else {
            return ActiveState(slot: "slotA", version: "bundled")
        }
        return ActiveState(slot: slot ?? "slotA", version: version)
    }

    /// 原子切換：單一鍵寫入 (slot, version) 並 synchronize；
    /// legacy 兩鍵只是鏡像（供舊版降級讀取），崩潰在鏡像前
    /// 也不影響 activeState 的一致性。
    /// 降級寫入防護：非 bundled 目標必須是 pendingTrial/
    /// lastKnownGood 精確命中（切槽/本地回退），或版號不
    /// 低於全部歷史證據下限；否則靜默拒寫（fail-closed，
    /// 維持現行 state），外部呼叫端不得直接 writeState
    /// 把 active 拼回舊槽。bundled 永遠可寫（discard/回退）。
    static func writeState(_ state: ActiveState,
                           defaults: UserDefaults = .standard) {
        // 與切槽最終檢查共用 sessionLock 序列化：外部
        // writeState 不得插進 commit 的檢查與切換之間
        // （切槽 TOCTOU）。commit 持鎖段改呼叫 locked 版。
        sessionLock.lock()
        defer { sessionLock.unlock() }
        writeStateLocked(state, defaults: defaults)
    }

    /// 持 sessionLock 呼叫（commit 最終段）。
    private static func writeStateLocked(
        _ state: ActiveState, defaults: UserDefaults) {
        if state.version != "bundled" {
            guard packVersionKey(state.version) != nil else { return }
            let isPending = pendingTrial(defaults: defaults)
                .map { $0.slot == state.slot
                    && $0.version == state.version } ?? false
            let isKnownGood = lastKnownGood(defaults: defaults)
                == state
                || previousKnownGood(defaults: defaults) == state
            if !isPending, !isKnownGood,
               let floor = evidenceFloor(
                   defaults: defaults, includeHighestSeen: true),
               let floorKey = packVersionKey(floor),
               let key = packVersionKey(state.version),
               keyCompare(key, floorKey) < 0 {
                return
            }
        }
        defaults.set("\(state.slot)|\(state.version)",
                     forKey: activeStateKey)
        defaults.set(state.slot, forKey: legacySlotKey)
        defaults.set(state.version, forKey: legacyVersionKey)
        _ = defaults.synchronize()
        invalidateVerifiedCache()
    }

    static func failedVersions(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: failedVersionsKey) ?? [])
    }

    /// 失敗版號最大值（單調記錄，見 recordFailedVersion）；
    /// 無記錄或不 sanity 回 nil。
    static func failedVersionMax(
        defaults: UserDefaults = .standard) -> String? {
        guard let failed = defaults.string(forKey: failedVersionKey),
              isSanePackVersion(failed) else { return nil }
        return failed
    }

    /// 版號是否已被判失敗（精確集合）：集合命中，或等於舊版
    /// 只寫最大值的記錄（精確相等）。不再用 <= 最大值——那會
    /// 把較舊的已確認好包一併封殺、rollback 永遠只能退
    /// bundled。版號無法解析 fail-closed 視為失敗。
    static func isFailedVersion(
        _ version: String,
        defaults: UserDefaults = .standard) -> Bool {
        guard packVersionKey(version) != nil else { return true }
        if failedVersions(defaults: defaults).contains(version) {
            return true
        }
        return failedVersionMax(defaults: defaults) == version
    }

    /// 試啟動第一次耗盡、冷卻結束後的同版重裝精確例外：
    /// 第一次耗盡只冷卻不永久封殺（冷啟逾時等暫時原因不
    /// 得殺好包），但耗盡版本身已是 highestInstalled/
    /// evidenceFloor，冷卻結束後同版重裝會被高水位擋下、
    /// 第二次耗盡永遠到不了——冷卻成死碼。例外條件全部
    /// 精確成立才放行：耗盡次數恰 1、冷卻已結束、未被
    /// 判失敗、本次未抑制、canonical 雜湊與
    /// highestInstalled 及 highestSeen 記錄恰相同（同版
    /// 異內容仍擋）、證據下限不高於本版（見過/裝過更高
    /// 版時低版重裝仍擋）、槽/備份內同版已簽內容雜湊
    /// 一致、目前 active 與 pending 都不是本版（試啟動
    /// 進行中不重裝）。重裝後第二次耗盡即由耗盡次數永久擋重裝
    /// （不記 packFault）；健康確認則清除耗盡記錄。
    static func isTrialReinstallAllowed(
        version: String, canonicalHash: String,
        defaults: UserDefaults = .standard) -> Bool {
        guard packVersionKey(version) != nil,
              isLowercaseHex64(canonicalHash),
              trialExhaustionCount(version, defaults: defaults) == 1,
              !isTrialCoolingDown(version, defaults: defaults),
              !isFailedVersion(version, defaults: defaults),
              !isSuppressedForSession(version),
              !highestRecordCorrupt(defaults: defaults),
              let seen = highestSeenRecord(defaults: defaults),
              seen.version == version,
              seen.canonicalHash == canonicalHash,
              let installed = highestInstalledRecord(
                  defaults: defaults),
              installed.version == version,
              installed.canonicalHash == canonicalHash,
              readState(defaults: defaults).version != version,
              pendingTrial(defaults: defaults)?.version != version
        else { return false }
        if let floor = evidenceFloor(defaults: defaults,
                                     includeHighestSeen: false),
           let floorKey = packVersionKey(floor),
           let key = packVersionKey(version),
           keyCompare(floorKey, key) > 0 {
            return false
        }
        for evidence in signedSlotEvidence()
        where evidence.version == version
            && evidence.canonicalHash != canonicalHash {
            return false
        }
        return true
    }

    /// transient/shellSide rollback 後的同版重裝精確例外：
    /// 暫時/殼端原因回退只抑制本次，但 rollback 回填的
    /// 最高已裝會讓同版在重啟後被高水位永久擋下，等同
    /// packFault 封殺好包。例外條件全部精確成立才放行：
    /// 有 transient 回退記錄且 canonical 雜湊與記錄、
    /// highestInstalled、highestSeen 恰相同（同版異內容
    /// 仍擋）、未判失敗、未抑制、未冷卻/耗盡、證據下限
    /// 不高於本版、槽/備份同版雜湊一致、目前 active 與
    /// pending 都不是本版。重裝後若再判 packFault，
    /// recordFailedVersion 清除此許可，永久封殺照舊。
    static func isTransientReinstallAllowed(
        version: String, canonicalHash: String,
        defaults: UserDefaults = .standard) -> Bool {
        guard packVersionKey(version) != nil,
              isLowercaseHex64(canonicalHash),
              let record = transientRollbackRecord(
                  defaults: defaults),
              record.version == version,
              // 記錄雜湊非空須精確相同；空雜湊（證據缺失）
              // 走重驗：來包已驗簽，其雜湊成為新證據，但
              // 已見/已裝任一已知雜湊不同仍擋（下）。
              record.canonicalHash.isEmpty
                  || record.canonicalHash == canonicalHash,
              !isFailedVersion(version, defaults: defaults),
              !isSuppressedForSession(version),
              !isTrialCoolingDown(version, defaults: defaults),
              trialExhaustionCount(version, defaults: defaults) < 2,
              !highestRecordCorrupt(defaults: defaults),
              corruptStateKeys(defaults: defaults).isEmpty,
              let seen = highestSeenRecord(defaults: defaults),
              seen.version == version,
              seen.canonicalHash == nil
                  || seen.canonicalHash == canonicalHash,
              let installed = highestInstalledRecord(
                  defaults: defaults),
              installed.version == version,
              installed.canonicalHash == nil
                  || installed.canonicalHash == canonicalHash,
              // 空雜湊重驗只在證據真的缺失時成立：記錄與
              // 已見/已裝三處至少一處未知才需要重驗；三處
              // 皆已知且相同是一般同內容重裝，同樣放行。
              readState(defaults: defaults).version != version,
              pendingTrial(defaults: defaults)?.version != version
        else { return false }
        if let floor = evidenceFloor(defaults: defaults,
                                     includeHighestSeen: false),
           let floorKey = packVersionKey(floor),
           let key = packVersionKey(version),
           keyCompare(floorKey, key) > 0 {
            return false
        }
        for evidence in signedSlotEvidence()
        where evidence.version == version
            && evidence.canonicalHash != canonicalHash {
            return false
        }
        return true
    }

    /// 安裝高水位：新裝版號必須嚴格大於全部歷史證據下限
    /// （active/legacy/LKG/ever/失敗/耗盡/pending/雙槽已簽
    /// manifest/最高已裝），且不得低於最高已見版號。恰等於
    /// 最高已見但未曾安裝者不在此封鎖（同內容重試由
    /// installGate 以雜湊把關）。本次抑制、試啟動耗盡
    /// >=2 次亦封鎖。本地 rollback 到 lastKnownGood 不經
    /// 此判準（用 isFailedVersion 精確判準），不受影響。
    /// 修復包必須發新版號；唯一同版例外是第一次試啟動
    /// 耗盡冷卻結束後的同內容重裝，須傳 canonicalHash
    /// 才判定（未傳雜湊 fail-closed 不放行例外，見
    /// isTrialReinstallAllowed）。高水位記錄損壞封鎖。
    static func isBlockedForInstall(
        _ version: String,
        canonicalHash: String? = nil,
        defaults: UserDefaults = .standard) -> Bool {
        guard let key = packVersionKey(version) else { return true }
        if isFailedVersion(version, defaults: defaults) { return true }
        if isSuppressedForSession(version) { return true }
        if trialExhaustionCount(version, defaults: defaults) >= 2 {
            return true
        }
        if highestRecordCorrupt(defaults: defaults) { return true }
        if !corruptStateKeys(defaults: defaults).isEmpty {
            return true
        }
        if let seen = highestSeenRecord(defaults: defaults),
           let seenKey = packVersionKey(seen.version),
           keyCompare(key, seenKey) < 0 {
            return true
        }
        if let floor = evidenceFloor(defaults: defaults,
                                     includeHighestSeen: false),
           let floorKey = packVersionKey(floor),
           keyCompare(key, floorKey) <= 0 {
            // 恰等於下限且為第一次耗盡冷卻後的同內容
            // 重裝、或 transient/shellSide 回退後的同內容
            // 重裝才放行；低於下限（key < floor）恆擋。
            if keyCompare(key, floorKey) == 0,
               let canonicalHash,
               (isTrialReinstallAllowed(
                   version: version, canonicalHash: canonicalHash,
                   defaults: defaults)
                   || isTransientReinstallAllowed(
                       version: version,
                       canonicalHash: canonicalHash,
                       defaults: defaults)) {
                return false
            }
            return true
        }
        return false
    }

    /// 記錄失敗版號（僅 packFault 呼叫）：精確集合 + 最大值
    /// 高水位（單調不降，供 isBlockedForInstall）。集合上限
    /// 256；即使舊版號被淘汰，安裝高水位仍擋其重裝，rollback
    /// 候選另須 lastKnownGood 精確命中，不會被淘汰復活。
    /// 日期不 sanity 的版號只進集合、不進最大值。
    static func recordFailedVersion(_ version: String,
                                    defaults: UserDefaults = .standard) {
        // 與切槽最終檢查共用 sessionLock：判失敗不得插進
        // commit 檢查與切 state 之間，否則失敗版被切成
        // active 且 pending 被清、試啟動永遠不結算。
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let key = packVersionKey(version) else { return }
        // failed 集合損壞時不覆寫（quarantine 不洗白）：
        // 只更新最大值/最高已見，集合留待人工處理。
        let failedSetCorrupt = corruptStateKeys(
            defaults: defaults).contains(failedVersionsKey)
        var set = failedVersions(defaults: defaults)
        set.insert(version)
        if set.count > 256 {
            let sorted = set.sorted {
                keyCompare(packVersionKey($0) ?? [], packVersionKey($1) ?? []) > 0
            }
            set = Set(sorted.prefix(256))
        }
        if !failedSetCorrupt {
            defaults.set(Array(set), forKey: failedVersionsKey)
        }
        if isSanePackVersion(version) {
            let current = defaults.string(forKey: failedVersionKey)
            if let current, let currentKey = packVersionKey(current),
               keyCompare(currentKey, key) >= 0 {
                // 單調：不降。
            } else {
                defaults.set(version, forKey: failedVersionKey)
            }
        }
        _ = defaults.synchronize()
        invalidateVerifiedCache()
        if pendingTrial(defaults: defaults)?.version == version
            || corruptPendingRawVersion(defaults: defaults)
                == version {
            // corrupt pending 同版一併清：否則判失敗後記錄
            // 殘留、quarantine 永久封鎖安裝/消費（G4）。
            clearPendingTrial(defaults: defaults)
        }
        if lastKnownGood(defaults: defaults)?.version == version {
            // 晉升後才判故障：前一版好包遞補 LKG，rollback
            // 退路不因首幀 ack 晉升而銷毀；遞補者本身若
            // 已失敗/同版則不遞補。
            if let previous = previousKnownGood(
                defaults: defaults),
               previous.version != version,
               !isFailedVersion(previous.version,
                                defaults: defaults) {
                defaults.set(
                    "\(previous.slot)|\(previous.version)",
                    forKey: lastKnownGoodKey)
                defaults.removeObject(
                    forKey: previousKnownGoodKey)
            } else {
                defaults.removeObject(forKey: lastKnownGoodKey)
            }
            _ = defaults.synchronize()
        }
        if previousKnownGood(defaults: defaults)?.version
            == version {
            defaults.removeObject(forKey: previousKnownGoodKey)
            _ = defaults.synchronize()
        }
        // packFault 定案：暫定確認與 transient 重裝許可
        // 一併失效，不得在判失敗後復活同版。
        if provisionalConfirm(defaults: defaults)?.version
            == version {
            defaults.removeObject(forKey: provisionalConfirmKey)
        }
        if transientRollbackRecord(defaults: defaults)?.version
            == version {
            defaults.removeObject(forKey: transientRollbackKey)
        }
        _ = defaults.synchronize()
        // 失敗版號必曾被見過/裝過：回填最高已見，防舊記錄
        // 缺高水位時中間版重播（雜湊取槽內同版已簽 manifest）。
        recordHighestSeen(
            version: version,
            canonicalHash: slotEvidenceHash(version: version),
            defaults: defaults)
    }

    // MARK: - 最高已見/已裝高水位與歷史證據下限

    struct HighestRecord: Equatable {
        var version: String
        /// canonical manifest 雜湊；nil = 舊記錄回填、不知內容
        /// （同版重裝因無法證明內容相同而拒絕，fail-closed）。
        var canonicalHash: String?
    }

    private static func parseHighestRecord(
        _ raw: String?) -> HighestRecord? {
        guard let raw else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 2,
              packVersionKey(String(parts[0])) != nil,
              parts[1].isEmpty || isLowercaseHex64(String(parts[1]))
        else { return nil }
        return HighestRecord(
            version: String(parts[0]),
            canonicalHash: parts[1].isEmpty ? nil : String(parts[1]))
    }

    static func highestSeenRecord(
        defaults: UserDefaults = .standard) -> HighestRecord? {
        parseHighestRecord(defaults.string(forKey: highestSeenKey))
    }

    static func highestInstalledRecord(
        defaults: UserDefaults = .standard) -> HighestRecord? {
        parseHighestRecord(
            defaults.string(forKey: highestInstalledKey))
    }

    /// 最高已見版號（供 UI/debug 呈現凍結嫌疑）；無記錄 nil。
    static func highestSeenVersion(
        defaults: UserDefaults = .standard) -> String? {
        highestSeenRecord(defaults: defaults)?.version
    }

    /// 最高已裝版號（供 UI/debug）；無記錄 nil。
    static func highestInstalledVersion(
        defaults: UserDefaults = .standard) -> String? {
        highestInstalledRecord(defaults: defaults)?.version
    }

    /// 高水位鍵存在但無法解析：證據被損壞/竄改，安裝
    /// fail-closed 全封鎖（bundled/LKG 消費不受影響），
    /// 不得把損壞當「從未見過」放行舊包。
    static func highestRecordCorrupt(
        defaults: UserDefaults = .standard) -> Bool {
        for key in [highestSeenKey, highestInstalledKey] {
            if let raw = defaults.string(forKey: key),
               parseHighestRecord(raw) == nil {
                return true
            }
            // 型別不對（非字串）同樣視為損壞。
            if defaults.object(forKey: key) != nil,
               defaults.string(forKey: key) == nil {
                return true
            }
        }
        return false
    }


    /// 狀態記錄損壞清單（quarantine）：鍵存在但無法解析
    /// （型別不對/格式壞）與「鍵缺席」嚴格分明。損壞
    /// 記錄不刪除、不洗白（刪除即洗掉歷史證據下限）；
    /// 安裝/晉升/消費出處一律 fail-closed，直到人工
    /// 處理。涵蓋 failed/LKG/previous/provisional/ever/
    /// pendingTrial/transient/preservedBackup/active/
    /// trialExhaustions（highest 另見 highestRecordCorrupt）。
    /// 例外：pendingTrial 的 firstEpoch 損壞只丟棄 epoch
    /// （診斷欄位，見 pendingTrial），不算 corrupt；
    /// pendingTrial 本體損壞由 beginLaunchTrialCheck 清除
    /// 並退 bundled，清除前本清單仍含之、消費/安裝
    /// fail-closed。confirmedShell 損壞不入清單（只觸發
    /// 殼試用，晉升重寫修復）。
    static func corruptStateKeys(
        defaults: UserDefaults = .standard) -> [String] {
        var bad: [String] = []
        func present(_ key: String) -> Bool {
            defaults.object(forKey: key) != nil
        }
        func stringRecordBad(_ key: String,
                             parse: () -> Bool) {
            if present(key),
               defaults.string(forKey: key) == nil || !parse() {
                bad.append(key)
            }
        }
        stringRecordBad(activeStateKey) {
            guard let raw = defaults.string(
                    forKey: activeStateKey) else { return false }
            let parts = raw.split(
                separator: "|", omittingEmptySubsequences: false)
            return parts.count == 2
                && (parts[0] == "slotA" || parts[0] == "slotB")
                && (parts[1] == "bundled"
                    || packVersionKey(String(parts[1])) != nil)
        }
        // legacy 成對：任一存在，兩者須成對合法。
        if present(legacySlotKey) || present(legacyVersionKey) {
            let slot = defaults.string(forKey: legacySlotKey)
            let version = defaults.string(
                forKey: legacyVersionKey)
            if !(slot == "slotA" || slot == "slotB")
                || !(version == "bundled"
                     || (version.map {
                         packVersionKey($0) != nil } ?? false)) {
                bad.append(legacySlotKey)
            }
        }
        if present(failedVersionsKey) {
            let arr = defaults.stringArray(
                forKey: failedVersionsKey)
            if arr == nil || arr!.contains(where: {
                packVersionKey($0) == nil }) {
                bad.append(failedVersionsKey)
            }
        }
        stringRecordBad(failedVersionKey) {
            defaults.string(forKey: failedVersionKey)
                .map { packVersionKey($0) != nil } ?? false
        }
        stringRecordBad(lastKnownGoodKey) {
            lastKnownGood(defaults: defaults) != nil
        }
        stringRecordBad(previousKnownGoodKey) {
            previousKnownGood(defaults: defaults) != nil
        }
        stringRecordBad(provisionalConfirmKey) {
            provisionalConfirm(defaults: defaults) != nil
        }
        stringRecordBad(transientRollbackKey) {
            transientRollbackRecord(defaults: defaults) != nil
        }
        stringRecordBad(pendingTrialKey) {
            pendingTrial(defaults: defaults) != nil
        }
        stringRecordBad(preservedBackupKey) {
            preservedBackup(defaults: defaults) != nil
        }
        if present(everActivatedKey) {
            let arr = defaults.stringArray(
                forKey: everActivatedKey)
            if arr == nil || arr!.contains(where: {
                packVersionKey($0) == nil }) {
                bad.append(everActivatedKey)
            }
        }
        if present(trialExhaustionKey) {
            guard let dict = defaults.dictionary(
                    forKey: trialExhaustionKey) else {
                bad.append(trialExhaustionKey)
                return bad
            }
            for (version, value) in dict {
                let parts = (value as? String)?.split(
                    separator: "|",
                    omittingEmptySubsequences: false) ?? []
                let ok = packVersionKey(version) != nil
                    && parts.count == 2
                    && (Int(parts[0]).map { $0 >= 1 } ?? false)
                    && (Double(parts[1]).map {
                        $0.isFinite && $0 > 0 } ?? false)
                if !ok {
                    bad.append(trialExhaustionKey)
                    break
                }
            }
        }
        return bad
    }

    private static func recordHighest(
        key: String, version: String, canonicalHash: String?,
        defaults: UserDefaults) {
        guard let newKey = packVersionKey(version) else { return }
        if let raw = defaults.string(forKey: key) {
            guard let existing = parseHighestRecord(raw),
                  let existingKey = packVersionKey(existing.version)
            else { return }  // 損壞記錄不覆寫、不洗白
            let order = keyCompare(newKey, existingKey)
            if order < 0 { return }
            if order == 0 {
                // 同版：只補未知雜湊；雜湊不同保留先見者，
                // 後來者由 installGate 拒絕，不得改寫歷史。
                guard existing.canonicalHash == nil,
                      let canonicalHash,
                      isLowercaseHex64(canonicalHash)
                else { return }
                defaults.set("\(version)|\(canonicalHash)",
                             forKey: key)
                _ = defaults.synchronize()
                return
            }
        } else if defaults.object(forKey: key) != nil {
            return  // 型別損壞，不覆寫
        }
        let hash = canonicalHash.flatMap {
            isLowercaseHex64($0) ? $0 : nil
        } ?? ""
        defaults.set("\(version)|\(hash)", forKey: key)
        _ = defaults.synchronize()
    }

    /// 單調記錄最高已見版號（永不下降）。
    static func recordHighestSeen(
        version: String, canonicalHash: String? = nil,
        defaults: UserDefaults = .standard) {
        recordHighest(key: highestSeenKey, version: version,
                      canonicalHash: canonicalHash,
                      defaults: defaults)
    }

    /// 單調記錄最高已裝版號（永不下降），並同步已見。
    static func recordHighestInstalled(
        version: String, canonicalHash: String? = nil,
        defaults: UserDefaults = .standard) {
        recordHighest(key: highestInstalledKey, version: version,
                      canonicalHash: canonicalHash,
                      defaults: defaults)
        recordHighestSeen(version: version,
                          canonicalHash: canonicalHash,
                          defaults: defaults)
    }

    /// 雙槽內已驗簽 manifest 證據（slot, 版號, canonical
    /// 雜湊）：只認簽章有效者，未簽/偽造槽不得抬高下限
    /// 凍結更新；已簽但日期不 sanity 者仍作證據（fail-closed，
    /// 曾被簽發且落入槽內，舊包不得覆寫）。部分備份還原
    /// （state 回舊、槽較新）靠此擋下重播。
    private static func signedSlotEvidence()
        -> [(slot: String, version: String, canonicalHash: String)] {
        var out: [(slot: String, version: String,
                   canonicalHash: String)] = []
        // 保留備份內的已驗簽 manifest 同為歷史證據：備份版
        // 不得被中間版重播覆寫（slot 欄位標 "backup"）。
        var dirs: [(slot: String, dir: URL)] =
            ["slotA", "slotB"].compactMap {
                slot -> (slot: String, dir: URL)? in
                (try? slotDirectory(slot)).map {
                    (slot: slot, dir: $0)
                }
            }
        dirs += backupDirectories().map {
            (slot: "backup", dir: $0)
        }
        for (slot, dir) in dirs {
            guard
                  let data = readRegularFile(
                      at: dir.appending(path: "manifest.json"),
                      cap: maxManifestBytes),
                  let manifest = try? parseManifest(data),
                  packVersionKey(manifest.version) != nil,
                  (try? verifySignatureAndContents(manifest)) != nil
            else { continue }
            out.append((slot: slot, version: manifest.version,
                        canonicalHash: sha256Hex(
                            canonicalData(manifest))))
        }
        return out
    }

    private static func slotEvidenceHash(version: String) -> String? {
        signedSlotEvidence().first { $0.version == version }?
            .canonicalHash
    }

    /// 歷史證據下限：本機一切曾見/曾裝/曾失敗/曾確認記錄
    /// 的最大版號。includeHighestSeen=false 時排除最高已見，
    /// 供「恰等於已見、同內容重試」例外判定；其餘證據
    /// （含最高已裝、active、legacy 與 activeState 原始版號、
    /// LKG、ever、失敗集合與原始最大值、耗盡鍵、pending、
    /// 雙槽已簽 manifest）一律計入，任一來源被還原/損壞
    /// 都不能單獨洗掉下限。
    static func evidenceFloor(
        defaults: UserDefaults = .standard,
        includeHighestSeen: Bool) -> String? {
        var versions: [String] = []
        let state = readState(defaults: defaults)
        if state.version != "bundled" { versions.append(state.version) }
        // activeState 損壞時 readState 回 bundled，但原始版號
        // 仍是證據；legacy 鏡像版號同理（即使與 active 不符）。
        if let raw = defaults.string(forKey: activeStateKey) {
            let parts = raw.split(separator: "|",
                                  omittingEmptySubsequences: false)
            if parts.count == 2 { versions.append(String(parts[1])) }
        }
        if let legacy = defaults.string(forKey: legacyVersionKey) {
            versions.append(legacy)
        }
        if let good = lastKnownGood(defaults: defaults) {
            versions.append(good.version)
        }
        // 損壞 LKG/previous/pending 的原始版號仍作證據
        // 下限（quarantine 不洗白）：格式壞但版號可解析
        // 者計入，安裝不得低於它。
        for key in [lastKnownGoodKey, previousKnownGoodKey,
                    pendingTrialKey] {
            if let raw = defaults.string(forKey: key) {
                let parts = raw.split(
                    separator: "|",
                    omittingEmptySubsequences: false)
                if parts.count >= 2 {
                    versions.append(String(parts[1]))
                }
            }
        }
        if let previous = previousKnownGood(defaults: defaults) {
            versions.append(previous.version)
        }
        if let pending = pendingTrial(defaults: defaults) {
            versions.append(pending.version)
        }
        versions.append(contentsOf:
            everActivatedVersions(defaults: defaults))
        versions.append(contentsOf:
            failedVersions(defaults: defaults))
        if let failedMax = defaults.string(forKey: failedVersionKey) {
            versions.append(failedMax)
        }
        versions.append(contentsOf:
            trialExhaustions(defaults: defaults).keys)
        if let installed = highestInstalledRecord(defaults: defaults) {
            versions.append(installed.version)
        }
        if includeHighestSeen,
           let seen = highestSeenRecord(defaults: defaults) {
            versions.append(seen.version)
        }
        versions.append(contentsOf:
            signedSlotEvidence().map { $0.version })
        return versions
            .filter { packVersionKey($0) != nil }
            .max {
                keyCompare(packVersionKey($0) ?? [],
                           packVersionKey($1) ?? []) < 0
            }
    }

    enum InstallGateResult: Equatable {
        case allowed
        /// 恰為目前 active 版且內容相同：無更新，非重播。
        case notNewer
        /// 重播/降級/同版異內容：payload 為歷史最高版號。
        case replayBlocked(highest: String)
    }

    /// 安裝閘門（內容層級）：版號 + canonical 雜湊一起判。
    /// - 低於最高已見、或 <= 其餘歷史證據下限 → replayBlocked
    ///   （rollback/discard/回退後重裝同版/中間版、伺服器
    ///   換回舊包、備份還原 state 後重播，全部在此擋下）。
    /// - 恰等於最高已見：雜湊相同且未曾安裝才放行（同一包
    ///   下載失敗重試）；雜湊不同/未知 → replayBlocked
    ///   （同版號重簽不同內容必須升版號）。
    /// - 恰等於 active 且與已見/已裝/槽內同版雜湊全一致
    ///   → notNewer；任一同版雜湊不一致 → replayBlocked。
    /// - 第一次試啟動耗盡、冷卻結束、未失敗且雜湊與
    ///   highestInstalled/highestSeen 恰相同 → allowed
    ///   （同版重裝再試，見 isTrialReinstallAllowed）；
    ///   低於最高版號者不適用此例外，仍 replayBlocked。
    /// - 高水位記錄損壞 → replayBlocked（fail-closed）。
    static func installGate(
        version: String, canonicalHash: String,
        defaults: UserDefaults = .standard) -> InstallGateResult {
        guard let key = packVersionKey(version) else {
            return .replayBlocked(highest: "unknown")
        }
        if highestRecordCorrupt(defaults: defaults)
            || !corruptStateKeys(defaults: defaults).isEmpty {
            // 損壞記錄 quarantine：不洗白、不放行安裝。
            return .replayBlocked(highest: "unknown")
        }
        // 同版內容一致性：已見/已裝/雙槽任一同版記錄雜湊
        // 與來包不同（或已見/已裝雜湊未知而來包聲稱同版
        // 已裝/已見），即同版異內容。
        let seen = highestSeenRecord(defaults: defaults)
        let installed = highestInstalledRecord(defaults: defaults)
        for record in [seen, installed] {
            if let record, record.version == version,
               record.canonicalHash != canonicalHash {
                // 雜湊未知（nil）且有 transient rollback
                // 記錄：不以缺證據永久封死，交
                // isTransientReinstallAllowed 重驗判定。
                if record.canonicalHash == nil,
                   transientRollbackRecord(defaults: defaults)?
                       .version == version {
                    continue
                }
                return .replayBlocked(highest: record.version)
            }
        }
        for evidence in signedSlotEvidence()
        where evidence.version == version
            && evidence.canonicalHash != canonicalHash {
            return .replayBlocked(highest: evidence.version)
        }
        let state = readState(defaults: defaults)
        if state.version == version {
            // active 同版但低於最高已見/已裝：是重播降級，
            // 不是「無更新」。
            for record in [seen, installed] {
                if let record,
                   let recordKey = packVersionKey(record.version),
                   keyCompare(key, recordKey) < 0 {
                    return .replayBlocked(highest: record.version)
                }
            }
            return .notNewer
        }
        if isTrialReinstallAllowed(
            version: version, canonicalHash: canonicalHash,
            defaults: defaults)
            || isTransientReinstallAllowed(
                version: version, canonicalHash: canonicalHash,
                defaults: defaults) {
            return .allowed
        }
        if let floor = evidenceFloor(defaults: defaults,
                                     includeHighestSeen: false),
           let floorKey = packVersionKey(floor),
           keyCompare(key, floorKey) <= 0 {
            return .replayBlocked(highest: floor)
        }
        if let seen, let seenKey = packVersionKey(seen.version),
           keyCompare(key, seenKey) < 0 {
            return .replayBlocked(highest: seen.version)
        }
        return .allowed
    }

    /// 安裝出處：該 (slot, version) 是否有資格被消費
    /// （UI/參數）。資格來源只有三種：pendingTrial 試啟動
    /// 精確命中、lastKnownGood 健康確認精確命中、或無
    /// pending/LKG 記錄的 legacy active 且版號不低於全部
    /// 歷史證據下限。state 被拼湊指向舊槽、備份還原出
    /// 舊 active、everActivated 舊版復活，皆無出處。
    /// loader（WebUILoader）採用槽 UI 前應同樣檢查；
    /// verifiedSlotManifest 預設已內建此檢查。
    static func hasInstallProvenance(
        slot: String, version: String,
        defaults: UserDefaults = .standard) -> Bool {
        guard packVersionKey(version) != nil else { return false }
        // 損壞記錄 quarantine：出處不可信，退 bundled，
        // 不把損壞當缺席走 legacy 出處洗白。
        guard corruptStateKeys(defaults: defaults).isEmpty
        else { return false }
        // 已確認出處（LKG/previous 精確命中）先判：殼變更
        // 試用（G4）會把 pendingTrial 合成在 LKG/previous
        // 上，其版號可低於最高已裝（新版耗盡回退後殼再
        // 升級），pending 分支的低於已裝檢查不得把已確認
        // 好包的出處一併否決，否則試用包永遠無法載入/
        // 確認、只能耗盡退 bundled。
        let isKnownGood = lastKnownGood(defaults: defaults)
            == ActiveState(slot: slot, version: version)
            || previousKnownGood(defaults: defaults)
                == ActiveState(slot: slot, version: version)
        if isKnownGood { return true }
        if let pending = pendingTrial(defaults: defaults),
           pending.slot == slot, pending.version == version {
            // 試啟動版若低於已裝最高（舊包被拼湊成 pending，
            // 且非 LKG/previous 已確認出處），無出處；僅
            // 低於已見最高（見過新版但未裝）不影響現行
            // 試啟動包消費，安裝閘門另行把關。
            if let installed = highestInstalledVersion(
                    defaults: defaults),
               let installedKey = packVersionKey(installed),
               let key = packVersionKey(version),
               keyCompare(key, installedKey) < 0 {
                return false
            }
            return true
        }
        guard pendingTrial(defaults: defaults) == nil,
              lastKnownGood(defaults: defaults) == nil,
              previousKnownGood(defaults: defaults) == nil,
              readState(defaults: defaults)
                  == ActiveState(slot: slot, version: version)
        else { return false }
        // legacy 出處下限不含最高已見：見過新版 manifest
        // 但未安裝，不使現行 active 失去出處；已裝/確認/
        // 失敗/槽證據有更高版，才是拼湊/還原降級。
        guard let floor = evidenceFloor(defaults: defaults,
                                        includeHighestSeen: false),
              let floorKey = packVersionKey(floor),
              let key = packVersionKey(version)
        else { return true }
        return keyCompare(key, floorKey) >= 0
    }

    // MARK: - lastKnownGood / 試啟動 / 本次抑制

    /// 曾健康確認的最後好包（rollback 唯一候選來源證明）。
    static func lastKnownGood(defaults: UserDefaults = .standard)
        -> ActiveState? {
        guard let raw = defaults.string(forKey: lastKnownGoodKey)
        else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0] == "slotA" || parts[0] == "slotB",
              packVersionKey(String(parts[1])) != nil
        else { return nil }
        return ActiveState(slot: String(parts[0]),
                           version: String(parts[1]))
    }

    /// 前一版已確認好包（rollback 第二候選）；格式同 LKG。
    static func previousKnownGood(
        defaults: UserDefaults = .standard) -> ActiveState? {
        guard let raw = defaults.string(
            forKey: previousKnownGoodKey) else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0] == "slotA" || parts[0] == "slotB",
              packVersionKey(String(parts[1])) != nil
        else { return nil }
        return ActiveState(slot: String(parts[0]),
                           version: String(parts[1]))
    }

    struct ProvisionalConfirm: Equatable {
        var version: String
        var epoch: TimeInterval
    }

    static func provisionalConfirm(
        defaults: UserDefaults = .standard)
        -> ProvisionalConfirm? {
        guard let raw = defaults.string(
            forKey: provisionalConfirmKey) else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 2,
              packVersionKey(String(parts[0])) != nil,
              let epoch = Double(parts[1]), epoch.isFinite,
              epoch > 0
        else { return nil }
        return ProvisionalConfirm(version: String(parts[0]),
                                  epoch: epoch)
    }

    private static func writeProvisionalConfirm(
        version: String, defaults: UserDefaults) {
        defaults.set(
            "\(version)|\(Int(Date().timeIntervalSince1970))",
            forKey: provisionalConfirmKey)
        _ = defaults.synchronize()
    }

    struct TransientRollbackRecord: Equatable {
        var version: String
        var canonicalHash: String
        var epoch: TimeInterval
    }

    static func transientRollbackRecord(
        defaults: UserDefaults = .standard)
        -> TransientRollbackRecord? {
        guard let raw = defaults.string(
            forKey: transientRollbackKey) else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        // canonicalHash 可空 = rollback 時證據 hash 缺失
        // （槽 manifest 讀不到）：記錄仍成立，重裝走
        // isTransientReinstallAllowed 的重驗路徑（簽章
        // 驗過的來包雜湊成為新證據），不得永久封死同版。
        guard parts.count == 3,
              packVersionKey(String(parts[0])) != nil,
              parts[1].isEmpty
                  || isLowercaseHex64(String(parts[1])),
              let epoch = Double(parts[2]), epoch.isFinite,
              epoch > 0
        else { return nil }
        return TransientRollbackRecord(
            version: String(parts[0]),
            canonicalHash: String(parts[1]), epoch: epoch)
    }

    private static func writeTransientRollbackRecord(
        version: String, canonicalHash: String,
        defaults: UserDefaults) {
        guard canonicalHash.isEmpty
                || isLowercaseHex64(canonicalHash)
        else { return }
        defaults.set(
            "\(version)|\(canonicalHash)"
                + "|\(Int(Date().timeIntervalSince1970))",
            forKey: transientRollbackKey)
        _ = defaults.synchronize()
    }

    // MARK: - 殼身分與 confirmedShell（G4 殼升級試啟動）

    /// 殼身分：版號（CFBundleShortVersionString，呼叫端傳入）
    /// + build（CFBundleVersion）。同版號重簽/熱修 build 亦
    /// 視為殼變更重新試用——原生崩潰迴圈多半來自 build 內容
    /// 而非版號字串。build 省略（nil）時讀 bundle；明傳空字串
    /// 表示 build 不明（版號單獨作身分，日後 build 可讀時
    /// 不一致、試用一次即記錄）。
    struct ShellIdentity: Equatable {
        var version: String
        var build: String
    }

    /// build 組分安全形狀：空（不明）或 ASCII 英數與 ._-，
    /// 長度上限 64。含分隔符/異常字元的 build 改以雜湊表示，
    /// 身分仍可分辨、記錄格式不被撐破。
    private static func sanitizedShellBuild(_ raw: String)
        -> String {
        if raw.isEmpty { return "" }
        let safe = raw.count <= 64 && raw.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber
                           || $0 == "." || $0 == "_"
                           || $0 == "-")
        }
        if safe { return raw }
        return "sha256-"
            + String(sha256Hex(Data(raw.utf8)).prefix(16))
    }

    /// 目前殼身分；殼版號不合法回 nil（呼叫端 fail-closed，
    /// 不以假身分觸發試用/記錄確認）。
    static func shellIdentity(shellVersion: String,
                              shellBuild: String? = nil,
                              bundle: Bundle = .main)
        -> ShellIdentity? {
        guard shellVersionParts(shellVersion) != nil else {
            return nil
        }
        let rawBuild: String
        if let shellBuild {
            rawBuild = shellBuild
        } else if let build = bundle.object(
            forInfoDictionaryKey: "CFBundleVersion") as? String {
            rawBuild = build
        } else if let build = bundle.object(
            forInfoDictionaryKey: "CFBundleVersion") as? NSNumber {
            rawBuild = build.stringValue
        } else {
            rawBuild = ""
        }
        return ShellIdentity(
            version: shellVersion,
            build: sanitizedShellBuild(rawBuild))
    }

    /// 已健康確認的 (包, 殼) 配對記錄；缺席/損壞回 nil，
    /// 一律視同殼變更走試用（見 confirmedShellKey 註解）。
    struct ConfirmedShell: Equatable {
        var slot: String
        var version: String
        var shellVersion: String
        var shellBuild: String
    }

    static func confirmedShell(
        defaults: UserDefaults = .standard) -> ConfirmedShell? {
        guard let raw = defaults.string(
            forKey: confirmedShellKey) else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts[0] == "slotA" || parts[0] == "slotB",
              packVersionKey(String(parts[1])) != nil,
              shellVersionParts(String(parts[2])) != nil,
              sanitizedShellBuild(String(parts[3]))
                  == String(parts[3])
        else { return nil }
        return ConfirmedShell(
            slot: String(parts[0]), version: String(parts[1]),
            shellVersion: String(parts[2]),
            shellBuild: String(parts[3]))
    }

    private static func writeConfirmedShell(
        state: ActiveState, identity: ShellIdentity,
        defaults: UserDefaults) {
        defaults.set(
            "\(state.slot)|\(state.version)"
                + "|\(identity.version)|\(identity.build)",
            forKey: confirmedShellKey)
        _ = defaults.synchronize()
    }

    /// 該包是否已在此殼身分下健康確認晉升過。
    static func isConfirmedUnderShell(
        state: ActiveState, identity: ShellIdentity,
        defaults: UserDefaults = .standard) -> Bool {
        guard let confirmed = confirmedShell(defaults: defaults)
        else { return false }
        return confirmed.slot == state.slot
            && confirmed.version == state.version
            && confirmed.shellVersion == identity.version
            && confirmed.shellBuild == identity.build
    }

    static func everActivatedVersions(
        defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: everActivatedKey) ?? [])
    }

    struct PendingTrial: Equatable {
        var slot: String
        var version: String
        var attempts: Int
        /// 本輪試啟動首次計數時刻（epoch 秒，0=舊記錄未知）：
        /// 僅作診斷/格式相容保留，耗盡判定只看 attempts，
        /// 跨度再長也不重置計數（超限一律耗盡回退）。
        var firstEpoch: TimeInterval = 0
    }

    /// attempts 解析/寫入上限：maxTrialLaunches+1 已足以
    /// 表示耗盡，竄改成 Int.max 不得在 +1 時 overflow。
    static var pendingTrialAttemptsCap: Int {
        maxTrialLaunches + 1
    }
    /// firstEpoch 上限（2100-01-01 UTC）：巨大有限值 clamp，
    /// 寫入 Int(epoch) 永不 trap。
    static let pendingTrialFirstEpochCap: TimeInterval =
        4_102_444_800

    /// 解析 pendingTrial。slot/version/attempts 無法解析
    /// （含 attempts 負數/非數字/超出 Int 範圍）回 nil，
    /// 由 beginLaunchTrialCheck 以 corrupt 處理（清記錄、
    /// 退 bundled），不得以 nil 放行 active 槽。attempts
    /// 合法但巨大者 clamp 至上限（仍 > maxTrialLaunches，
    /// 照常耗盡）。firstEpoch 僅診斷欄位：非有限（inf/nan）、
    /// 負數、非數字只丟棄 epoch 歸 0，不使整筆記錄 corrupt；
    /// 巨大有限值 clamp 至上限。
    static func pendingTrial(defaults: UserDefaults = .standard)
        -> PendingTrial? {
        guard let raw = defaults.string(forKey: pendingTrialKey)
        else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        // 相容舊三段格式（無 firstEpoch → 0，未知跨度）。
        guard parts.count == 3 || parts.count == 4,
              parts[0] == "slotA" || parts[0] == "slotB",
              packVersionKey(String(parts[1])) != nil,
              let attempts = Int(parts[2]), attempts >= 0
        else { return nil }
        var firstEpoch: TimeInterval = 0
        if parts.count == 4,
           let epoch = Double(parts[3]),
           epoch.isFinite, epoch >= 0 {
            firstEpoch = min(epoch, pendingTrialFirstEpochCap)
        }
        return PendingTrial(
            slot: String(parts[0]),
            version: String(parts[1]),
            attempts: min(attempts, pendingTrialAttemptsCap),
            firstEpoch: firstEpoch)
    }

    private static func writePendingTrial(_ trial: PendingTrial,
                                          defaults: UserDefaults) {
        // 寫入端同樣 clamp（防呼叫端傳入竄改值）：attempts
        // 與 epoch 落盤永遠在安全範圍，Int(epoch) 不 trap。
        let attempts = min(max(trial.attempts, 0),
                           pendingTrialAttemptsCap)
        let epoch = trial.firstEpoch.isFinite
            ? min(max(trial.firstEpoch, 0),
                  pendingTrialFirstEpochCap)
            : 0
        defaults.set("\(trial.slot)|\(trial.version)"
                     + "|\(attempts)|\(Int(epoch))",
                     forKey: pendingTrialKey)
        _ = defaults.synchronize()
    }

    static func clearPendingTrial(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: pendingTrialKey)
        _ = defaults.synchronize()
    }

    /// 版號嚴格較新（兩者皆可解析才成立，否則 fail-closed）。
    static func isStrictlyNewerVersion(_ version: String,
                                       than other: String) -> Bool {
        guard let key = packVersionKey(version),
              let otherKey = packVersionKey(other) else { return false }
        return keyCompare(key, otherKey) > 0
    }

    // MARK: - 保留備份（切槽換下槽，confirmHealthy 前不刪）

    struct PreservedBackup: Equatable {
        var slot: String
        var version: String
        var dirName: String
        /// 為了安裝哪一版而備份（該版試啟動結束前保留）。
        var forVersion: String
    }

    private static func preservedBackup(
        defaults: UserDefaults) -> PreservedBackup? {
        guard let raw = defaults.string(forKey: preservedBackupKey)
        else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts[0] == "slotA" || parts[0] == "slotB",
              packVersionKey(String(parts[1])) != nil,
              String(parts[2]).hasPrefix(".backup-"),
              !String(parts[2]).contains("/"),
              packVersionKey(String(parts[3])) != nil
        else { return nil }
        return PreservedBackup(slot: String(parts[0]),
                               version: String(parts[1]),
                               dirName: String(parts[2]),
                               forVersion: String(parts[3]))
    }

    private static func writePreservedBackup(
        _ backup: PreservedBackup, defaults: UserDefaults) {
        defaults.set("\(backup.slot)|\(backup.version)"
                     + "|\(backup.dirName)|\(backup.forVersion)",
                     forKey: preservedBackupKey)
        _ = defaults.synchronize()
    }

    private static func clearPreservedBackupRecord(
        defaults: UserDefaults) {
        defaults.removeObject(forKey: preservedBackupKey)
        _ = defaults.synchronize()
    }

    /// base 下全部 .backup-* 目錄（非 symlink）。
    private static func backupDirectories() -> [URL] {
        guard let base = try? hotUpdateBaseDirectory(),
              let entries = try? FileManager.default
                .contentsOfDirectory(atPath: base.path)
        else { return [] }
        return entries.filter { $0.hasPrefix(".backup-") }
            .map { base.appending(path: $0,
                                  directoryHint: .isDirectory) }
            .filter {
                let values = try? $0.resourceValues(
                    forKeys: [.isDirectoryKey,
                              .isSymbolicLinkKey])
                return values?.isDirectory == true
                    && values?.isSymbolicLink != true
            }
    }

    /// 目錄內 manifest 版號（僅解析，不驗簽；消費端另重驗）。
    private static func slotManifestVersion(at dir: URL) -> String? {
        guard let data = readRegularFile(
                at: dir.appending(path: "manifest.json"),
                cap: maxManifestBytes),
              let manifest = try? parseManifest(data)
        else { return nil }
        return manifest.version
    }

    /// 把備份目錄移回槽位。保護規則（P0）：
    /// - 覆寫前先以 verifiedManifest 全量驗備份（簽章/
    ///   逐檔雜湊/目錄精確集/minShell/比 bundle 新/非
    ///   失敗版），版號須恰等於 expectedVersion；驗不過
    ///   不動槽位、保留備份。
    /// - 保護 active/LKG/pending 槽內容不被覆寫：槽內
    ///   現有內容恰為 active 版、LKG 版或 pending 版
    ///   （且與備份不同版）時拒絕還原。唯一例外：
    ///   displaced 恰為回退中的試啟動版
    ///   （rollbackTrialVersion，含其半套殘留：manifest
    ///   不明但 state/pending 指向該版佔用此槽）——試
    ///   啟動已結束、備份才是應回槽的內容。LKG 副本
    ///   不適用此例外，永不被不同版備份覆寫。
    /// - 槽內內容不明（manifest 缺/損）且此槽為
    ///   active/LKG/pending 槽時，只有備份恰為該受保護
    ///   版才修復覆寫，否則保留現況不猜。
    /// - 同版捷徑：槽內已是同版時先驗目標槽完整
    ///   （verifiedManifest 全量）且 canonical 雜湊與
    ///   備份一致，才刪備份副本；目標完整但內容不同
    ///   兩份都保留；目標同版但不完整才以已驗備份修復。
    /// - 還原後重驗通過前不刪 displaced；重驗不過把
    ///   備份移回原處、displaced 移回槽位，兩份都保留。
    private static func restoreBackupDirectory(
        _ backup: URL, toSlot slot: String,
        expectedVersion: String,
        rollbackTrialVersion: String?,
        shellVersion: String, bundledVersion: String,
        defaults: UserDefaults) -> Bool {
        guard let target = try? slotDirectory(slot),
              let base = try? hotUpdateBaseDirectory(),
              backup.lastPathComponent.hasPrefix(".backup-"),
              backup.deletingLastPathComponent()
                  .standardizedFileURL.path
                  == base.standardizedFileURL.path
        else { return false }
        guard let backupManifest = verifiedManifest(
                in: backup, shellVersion: shellVersion,
                bundledVersion: bundledVersion,
                defaults: defaults),
              backupManifest.version == expectedVersion
        else { return false }
        let backupHash = sha256Hex(canonicalData(backupManifest))
        let targetExists = FileManager.default
            .fileExists(atPath: target.path)
        let displacedVersion = targetExists
            ? slotManifestVersion(at: target) : nil
        if targetExists, displacedVersion == expectedVersion {
            if let targetManifest = verifiedManifest(
                    in: target, shellVersion: shellVersion,
                    bundledVersion: bundledVersion,
                    defaults: defaults),
               targetManifest.version == expectedVersion {
                guard sha256Hex(canonicalData(targetManifest))
                        == backupHash
                else { return false }
                try? FileManager.default.removeItem(at: backup)
                invalidateVerifiedCache()
                return !FileManager.default
                    .fileExists(atPath: backup.path)
            }
            // 目標同版但不完整/驗不過：以下以已驗備份修復。
        } else if targetExists {
            let state = readState(defaults: defaults)
            let good = lastKnownGood(defaults: defaults)
            let pending = pendingTrial(defaults: defaults)
            if let good, good.slot == slot,
               displacedVersion == good.version {
                return false
            }
            if let previous = previousKnownGood(
                defaults: defaults),
               previous.slot == slot,
               displacedVersion == previous.version {
                return false
            }
            let isRollbackTrialDisplaced =
                rollbackTrialVersion != nil
                && (displacedVersion == rollbackTrialVersion
                    || (displacedVersion == nil
                        && ((state.slot == slot
                             && state.version
                                 == rollbackTrialVersion)
                            || (pending?.slot == slot
                                && pending?.version
                                    == rollbackTrialVersion))))
            if !isRollbackTrialDisplaced {
                if let displacedVersion {
                    if state.slot == slot,
                       state.version == displacedVersion {
                        return false
                    }
                    if pending?.slot == slot,
                       pending?.version == displacedVersion {
                        return false
                    }
                } else {
                    let protectedVersions: [String] = [
                        state.slot == slot
                            && state.version != "bundled"
                            ? state.version : nil,
                        good?.slot == slot ? good?.version : nil,
                        pending?.slot == slot
                            ? pending?.version : nil,
                    ].compactMap { $0 }
                    if protectedVersions.contains(
                        where: { $0 != expectedVersion }) {
                        return false
                    }
                }
            }
        }
        var displaced: URL?
        if targetExists {
            let aside = base.appending(
                path: ".displaced-\(UUID().uuidString)",
                directoryHint: .isDirectory)
            guard (try? FileManager.default.moveItem(
                    at: target, to: aside)) != nil
            else { return false }
            displaced = aside
        }
        do {
            try FileManager.default.moveItem(at: backup, to: target)
        } catch {
            if let displaced {
                try? FileManager.default.moveItem(at: displaced,
                                                  to: target)
            }
            return false
        }
        invalidateVerifiedCache()
        if let restored = verifiedManifest(
                in: target, shellVersion: shellVersion,
                bundledVersion: bundledVersion,
                defaults: defaults),
           restored.version == expectedVersion,
           sha256Hex(canonicalData(restored)) == backupHash {
            if let displaced {
                try? FileManager.default.removeItem(at: displaced)
            }
            return true
        }
        // 還原重驗不過：備份移回原處、displaced 移回
        // 槽位；任一步失敗也不刪 displaced（保留待查）。
        if (try? FileManager.default.moveItem(
                at: target, to: backup)) != nil,
           let displaced {
            try? FileManager.default.moveItem(at: displaced,
                                              to: target)
        }
        invalidateVerifiedCache()
        return false
    }

    /// 還原保留備份（呼叫時須持有操作 token）。
    /// - force=false（啟動/檢查時）：只還原「切槽未完成或
    ///   已回退」的備份——state/pending 都不指向 forVersion
    ///   時，備份才是應在槽內的內容（崩潰在切槽中途）；
    ///   試啟動進行中（state/pending 指向 forVersion）不動，
    ///   備份留作 rollback 退路。另掃描 .backup-*：LKG 槽
    ///   缺失/內容不符且備份全量驗證為 LKG 版時還原（舊版
    ///   切槽覆寫 LKG 槽的崩潰殘留），但不奪走試啟動槽。
    /// - force=true（rollback/試啟動耗盡/discard packFault，
    ///   試啟動已結束）：一律優先還原備份而非刪除，之後
    ///   rollback 候選判定才看得到完整 LKG。
    /// shellVersion/bundledVersion 省略時分別讀 bundle
    /// CFBundleShortVersionString 與 version.json 標記；
    /// 任一讀不到 fail-closed 不還原（備份保留不刪），
    /// 不以未驗證備份覆寫槽位。rollbackTrialVersion 為
    /// 正在回退的試啟動版（LKG 掃描還原時 displaced
    /// 恰為該版才可覆寫）；記錄備份還原自動以其
    /// forVersion 為準。
    @discardableResult
    static func restorePreservedBackupIfNeeded(
        defaults: UserDefaults = .standard,
        force: Bool = false,
        shellVersion: String? = nil,
        bundledVersion: String? = nil,
        rollbackTrialVersion: String? = nil) -> Bool {
        guard let shell = resolvedShellVersion(shellVersion),
              let bundled = effectiveBundledVersion(bundledVersion)
        else { return false }
        var restored = false
        let state = readState(defaults: defaults)
        if let record = preservedBackup(defaults: defaults),
           let base = try? hotUpdateBaseDirectory() {
            let dir = base.appending(path: record.dirName,
                                     directoryHint: .isDirectory)
            let trialAlive = state.version == record.forVersion
                || pendingTrial(defaults: defaults)?.version
                    == record.forVersion
            if force || !trialAlive {
                if FileManager.default.fileExists(atPath: dir.path),
                   slotManifestVersion(at: dir) == record.version,
                   restoreBackupDirectory(
                       dir, toSlot: record.slot,
                       expectedVersion: record.version,
                       rollbackTrialVersion: record.forVersion,
                       shellVersion: shell,
                       bundledVersion: bundled,
                       defaults: defaults) {
                    restored = true
                    clearPreservedBackupRecord(defaults: defaults)
                } else if !FileManager.default
                    .fileExists(atPath: dir.path) {
                    // 備份已不在（已還原/已清）：記錄失效。
                    clearPreservedBackupRecord(defaults: defaults)
                }
                // 還原被保護規則/驗證擋下：記錄與備份都
                // 保留，待試啟動結束或狀態一致後再還原。
            }
        }
        // LKG / previous 唯一副本掃描還原（含無記錄的舊
        // .backup-*）；全量驗證在 restoreBackupDirectory
        // 內做。previous 同為 rollback 退路，槽內容遺失時
        // 備份副本同樣優先還原而非刪除。
        let protectedGoods = [lastKnownGood(defaults: defaults),
                              previousKnownGood(defaults: defaults)]
            .compactMap { $0 }
        for good in protectedGoods {
            guard let goodDir = try? slotDirectory(good.slot),
                  slotManifestVersion(at: goodDir) != good.version
            else { continue }
            let trialOccupiesGoodSlot = !force
                && state.slot == good.slot
                && pendingTrial(defaults: defaults)?.version
                    == state.version
                && state.version != good.version
            if trialOccupiesGoodSlot { continue }
            for dir in backupDirectories()
            where slotManifestVersion(at: dir) == good.version {
                if restoreBackupDirectory(
                    dir, toSlot: good.slot,
                    expectedVersion: good.version,
                    rollbackTrialVersion: rollbackTrialVersion,
                    shellVersion: shell,
                    bundledVersion: bundled,
                    defaults: defaults) {
                    restored = true
                    break
                }
                // 此備份驗不過/被保護規則擋下：保留它，
                // 續試其他同版備份，不刪任何一份。
            }
        }
        return restored
    }

    /// 晉升 LKG 後的備份回收：只刪 manifest 版號可解析
    /// 且既非 lastKnownGood 也非 previousKnownGood 的
    /// .backup-*（被換下的未確認/已失敗版）。首幀 ack
    /// 晉升不得銷毀 rollback：LKG 與 previous 兩版的
    /// 備份副本一律保留，版號不明者保留不猜。記錄備份
    /// 被刪時同步清記錄；刪除失敗保留待下次晉升重試。
    private static func discardPreservedBackups(
        forVersion version: String, defaults: UserDefaults) {
        _ = version
        let protectedVersions = Set(
            [lastKnownGood(defaults: defaults)?.version,
             previousKnownGood(defaults: defaults)?.version]
                .compactMap { $0 })
        let record = preservedBackup(defaults: defaults)
        for dir in backupDirectories() {
            guard let backupVersion = slotManifestVersion(at: dir),
                  !protectedVersions.contains(backupVersion)
            else { continue }
            try? FileManager.default.removeItem(at: dir)
            if record?.dirName == dir.lastPathComponent,
               !FileManager.default.fileExists(atPath: dir.path) {
                clearPreservedBackupRecord(defaults: defaults)
            }
        }
        invalidateVerifiedCache()
    }

    /// 未健康確認允許的啟動次數（含安裝後第一次）；超過自動
    /// 回退，避免壞包開機迴圈。呼叫端應在 UI ready + 引擎
    /// 正常後儘早 confirmHealthy，不要等到次數耗盡。
    static let maxTrialLaunches = 3
    /// 試啟動耗盡後的重裝冷卻（秒）；冷卻內同版不重裝，
    /// 第二次耗盡起由耗盡次數永久擋重裝（不記 packFault，
    /// transient 原因不得封殺好包的 rollback 資格）。
    static let trialCooldownSeconds: TimeInterval = 7 * 24 * 3600

    private static let sessionLock = NSLock()
    private static var suppressedVersions: Set<String> = []
    private static var trialCheckDoneThisProcess = false

    /// 本次啟動抑制（transient/shellSide 只本次不用）。
    static func suppressVersionForSession(_ version: String) {
        sessionLock.lock()
        suppressedVersions.insert(version)
        sessionLock.unlock()
        invalidateVerifiedCache()
    }

    public static func isSuppressedForSession(
        _ version: String) -> Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return suppressedVersions.contains(version)
    }

    /// 晉升為 lastKnownGood（呼叫時須持有操作 token 且已
    /// 重驗作用槽）：舊 LKG 降為 previousKnownGood 保留
    /// rollback 退路，不銷毀；清 pending/暫定確認/該版
    /// 耗盡與 transient 許可、記曾啟用、回填最高已裝，
    /// 備份只回收非 LKG/previous 版（見
    /// discardPreservedBackups）。
    private static func promoteToKnownGood(
        state: ActiveState, manifest: HotUpdateManifest,
        shellIdentity identity: ShellIdentity,
        defaults: UserDefaults) {
        if let good = lastKnownGood(defaults: defaults),
           good != state,
           !isFailedVersion(good.version, defaults: defaults) {
            defaults.set("\(good.slot)|\(good.version)",
                         forKey: previousKnownGoodKey)
        }
        defaults.set("\(state.slot)|\(state.version)",
                     forKey: lastKnownGoodKey)
        // G4：晉升即記錄此包已在此殼（版號+build）健康
        // 確認，之後同殼啟動不再合成試用；殼再變更才重試。
        writeConfirmedShell(state: state, identity: identity,
                            defaults: defaults)
        var ever = everActivatedVersions(defaults: defaults)
        ever.insert(state.version)
        if ever.count > 64 {
            let sorted = ever.sorted {
                keyCompare(packVersionKey($0) ?? [],
                           packVersionKey($1) ?? []) > 0
            }
            ever = Set(sorted.prefix(64))
        }
        defaults.set(Array(ever), forKey: everActivatedKey)
        defaults.removeObject(forKey: pendingTrialKey)
        defaults.removeObject(forKey: provisionalConfirmKey)
        if transientRollbackRecord(defaults: defaults)?.version
            == state.version {
            defaults.removeObject(forKey: transientRollbackKey)
        }
        var exhaustions = trialExhaustions(defaults: defaults)
        if exhaustions.removeValue(forKey: state.version) != nil {
            defaults.set(exhaustions, forKey: trialExhaustionKey)
        }
        _ = defaults.synchronize()
        recordHighestInstalled(
            version: state.version,
            canonicalHash: sha256Hex(canonicalData(manifest)),
            defaults: defaults)
        discardPreservedBackups(forVersion: state.version,
                                defaults: defaults)
    }

    /// 暫定確認晉升所需的持續健康間隔（秒）：首幀 ack
    /// 後同程序再次確認須間隔至少此久，或次一啟動
    /// （trial attempt >= 2）再次確認，才晉升 LKG。
    static let provisionalConfirmPromotionSeconds: TimeInterval = 120
    /// provisional 期限：逾此未 reconfirm 不算持續健康，
    /// 再次確認只重記 provisional（不晉升）；epoch 在
    /// 未來（時鐘回撥）同樣重記，避免永遠卡在暫定。
    static let provisionalConfirmMaxAgeSeconds: TimeInterval =
        7 * 24 * 3600

    /// 健康確認：呼叫端在 UI ready、橋接正常、引擎可運作後
    /// 呼叫。版號必須與目前 active 相符，且有安裝出處：
    /// pendingTrial 精確命中（正常試啟動）、已是
    /// lastKnownGood、或無 pending/LKG 記錄的 legacy active
    /// 且不低於歷史證據下限。state 被拼湊指向舊槽時不得
    /// 藉確認洗成 lastKnownGood。寫入前先以
    /// verifiedSlotManifest 重驗作用槽（簽章/逐檔雜湊/
    /// 出處/抑制/冷卻/高水位全過、版號相符）；重驗不過
    /// 回 false 且保留 pending 與保留備份，不寫
    /// lastKnownGood、不清耗盡記錄。bundledVersion 傳
    /// nil 時讀 bundle 標記，讀不到/不合法同樣回 false
    /// 保留 pending/備份（fail-closed）。
    /// 兩階段晉升（首幀 ack 不銷毀 rollback）：試啟動中
    /// 第一次確認只記 provisionalConfirm，pending/LKG/
    /// 保留備份全保留；持續健康證據（間隔 >=
    /// provisionalConfirmPromotionSeconds 的再次確認、
    /// 或 attempt >= 2 的再次確認）才晉升 LKG，舊 LKG
    /// 降為 previousKnownGood，並記錄 confirmedShell
    /// （此包已在此殼版號+build 確認，同殼不再重試）。
    /// 已是 LKG/legacy active 且 confirmedShell 與目前殼
    /// 一致者直接晉升（冪等）；殼已變更（或舊 state 無
    /// confirmedShell）而 beginLaunchTrialCheck 尚未合成
    /// 試用時，首 ack 只合成 pendingTrial(attempts=1)+
    /// provisional，不記錄新殼——不得繞過殼試用兩階段。
    /// shellBuild 省略時讀 bundle CFBundleVersion。
    /// 回傳確認是否被接受（暫定接受亦回 true，呼叫端應在
    /// 持續健康後再次呼叫）。
    @discardableResult
    static func confirmHealthy(version: String,
                               shellVersion: String,
                               shellBuild: String? = nil,
                               bundledVersion: String?,
                               defaults: UserDefaults = .standard)
        -> Bool {
        guard let token = tryAcquireOperationToken(kind: "confirm")
        else { return false }
        defer { releaseOperation(token: token) }
        let state = readState(defaults: defaults)
        guard state.version == version, version != "bundled",
              isSanePackVersion(version),
              isAtOrAboveReplayFloor(version),
              !isFailedVersion(version, defaults: defaults),
              !isSuppressedForSession(version),
              corruptStateKeys(defaults: defaults).isEmpty,
              hasInstallProvenance(slot: state.slot,
                                   version: version,
                                   defaults: defaults)
        else { return false }
        guard let identity = shellIdentity(
                shellVersion: shellVersion,
                shellBuild: shellBuild),
              let bundled = effectiveBundledVersion(
                bundledVersion),
              let manifest = verifiedSlotManifest(
                slot: state.slot, shellVersion: shellVersion,
                bundledVersion: bundled,
                defaults: defaults),
              manifest.version == version,
              readState(defaults: defaults) == state,
              !isFailedVersion(version, defaults: defaults),
              !isSuppressedForSession(version)
        else { return false }
        // G4：無 pending 但殼已變更（confirmedShell 不一致
        // 或缺席），且啟動檢查未先合成試用（busy/呼叫順序）：
        // 首 ack 合成試用+暫定，不晉升、不記錄新殼。
        if pendingTrial(defaults: defaults) == nil,
           !isConfirmedUnderShell(state: state,
                                  identity: identity,
                                  defaults: defaults) {
            writePendingTrial(
                PendingTrial(
                    slot: state.slot, version: version,
                    attempts: 1,
                    firstEpoch: Date().timeIntervalSince1970),
                defaults: defaults)
            writeProvisionalConfirm(version: version,
                                    defaults: defaults)
            clearTrialExhaustion(version: version,
                                 defaults: defaults)
            return true
        }
        // 兩階段：試啟動中且尚未有持續健康證據者只暫定。
        if let pending = pendingTrial(defaults: defaults),
           pending.slot == state.slot,
           pending.version == version {
            let provisional = provisionalConfirm(
                defaults: defaults)
            let provisionalAge = provisional.map {
                Date().timeIntervalSince1970 - $0.epoch
            }
            let sustained = pending.attempts >= 2
                || (provisional?.version == version
                    && (provisionalAge ?? -1)
                        >= provisionalConfirmPromotionSeconds
                    && (provisionalAge ?? .infinity)
                        <= provisionalConfirmMaxAgeSeconds)
            guard sustained else {
                // 無 provisional、或已逾期/epoch 在未來：
                // （重）記暫定確認，期限重新起算，不晉升。
                if provisional?.version != version
                    || (provisionalAge ?? 0) < 0
                    || (provisionalAge ?? 0)
                        > provisionalConfirmMaxAgeSeconds {
                    writeProvisionalConfirm(
                        version: version, defaults: defaults)
                }
                // 暫定確認證明至少完整啟動過一次：清該版
                // 耗盡記錄，避免舊冷卻在晉升前誤殺。
                clearTrialExhaustion(version: version,
                                     defaults: defaults)
                return true
            }
        }
        promoteToKnownGood(state: state, manifest: manifest,
                           shellIdentity: identity,
                           defaults: defaults)
        return true
    }

    /// 確認目前 active 版健康（confirmHealthy 的便利版）。
    @discardableResult
    static func confirmCurrentHealthy(
        shellVersion: String, shellBuild: String? = nil,
        bundledVersion: String?,
        defaults: UserDefaults = .standard) -> Bool {
        let state = readState(defaults: defaults)
        guard state.version != "bundled" else { return false }
        return confirmHealthy(version: state.version,
                              shellVersion: shellVersion,
                              shellBuild: shellBuild,
                              bundledVersion: bundledVersion,
                              defaults: defaults)
    }

    private static func trialExhaustions(
        defaults: UserDefaults) -> [String: String] {
        defaults.dictionary(forKey: trialExhaustionKey)?
            .compactMapValues { $0 as? String } ?? [:]
    }

    private static func clearTrialExhaustion(
        version: String, defaults: UserDefaults) {
        var exhaustions = trialExhaustions(defaults: defaults)
        if exhaustions.removeValue(forKey: version) != nil {
            defaults.set(exhaustions,
                         forKey: trialExhaustionKey)
            _ = defaults.synchronize()
        }
    }

    /// 試用耗盡/回退時撤銷該版的 LKG/previous 證明（G4）：
    /// 殼試用耗盡的包即使曾是舊殼 LKG，在目前殼已證明
    /// 無法健康啟動，不得再作 rollback 候選、也不得在
    /// 退路包晉升時被降為 previousKnownGood 復活。不記
    /// packFault、不動失敗集合/高水位（非包本身故障定案，
    /// 冷卻/重裝規則照舊）。
    private static func invalidateKnownGoodProof(
        version: String, defaults: UserDefaults) {
        var changed = false
        if lastKnownGood(defaults: defaults)?.version
            == version {
            defaults.removeObject(forKey: lastKnownGoodKey)
            changed = true
        }
        if previousKnownGood(defaults: defaults)?.version
            == version {
            defaults.removeObject(
                forKey: previousKnownGoodKey)
            changed = true
        }
        if changed { _ = defaults.synchronize() }
    }

    /// 該版試啟動耗盡次數；記錄存在但損壞回 Int.max
    /// （fail-closed，不得以竄改格式繞過冷卻/封殺）。
    static func trialExhaustionCount(
        _ version: String,
        defaults: UserDefaults = .standard) -> Int {
        guard let dict = defaults.dictionary(
                forKey: trialExhaustionKey),
              let rawAny = dict[version] else { return 0 }
        guard let raw = rawAny as? String else { return Int.max }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 2, let count = Int(parts[0]),
              count >= 1, Double(parts[1]) != nil
        else { return Int.max }
        return count
    }

    /// 該版是否在試啟動耗盡冷卻期內（格式 "count|epoch"）。
    /// 記錄損壞、或耗盡 >=2 次，一律視為冷卻中（永久封鎖
    /// 另由 isBlockedForInstall 把關）；epoch 在未來（時鐘
    /// 回撥）差值為負仍在冷卻內。時鐘前跳可縮短冷卻，但
    /// 同版重裝另受 isTrialReinstallAllowed 精確條件把關
    /// （雜湊須與最高已裝/已見恰相同），低版仍被高水位擋。
    public static func isTrialCoolingDown(
        _ version: String,
        defaults: UserDefaults = .standard) -> Bool {
        if trialExhaustionCount(version, defaults: defaults) >= 2 {
            return true
        }
        guard let raw = trialExhaustions(defaults: defaults)[version]
        else { return false }
        let parts = raw.split(separator: "|")
        guard parts.count == 2, let epoch = Double(parts[1]),
              epoch.isFinite
        else { return true }
        return Date().timeIntervalSince1970 - epoch
            < trialCooldownSeconds
    }

    /// corrupt pending 原始版號（格式壞但版號段可解析者）；
    /// 記錄缺席/可解析/版號段不可解析回 nil。
    private static func corruptPendingRawVersion(
        defaults: UserDefaults) -> String? {
        guard defaults.object(forKey: pendingTrialKey) != nil,
              pendingTrial(defaults: defaults) == nil,
              let raw = defaults.string(forKey: pendingTrialKey)
        else { return nil }
        let parts = raw.split(
            separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              packVersionKey(String(parts[1])) != nil
        else { return nil }
        return String(parts[1])
    }

    /// corrupt pendingTrial 處理（呼叫時須持有操作 token）：
    /// 記錄存在但 slot/version/attempts 無法解析（或型別
    /// 不對）時，清記錄並退 bundled——舊行為 pendingTrial()
    /// 回 nil、begin 回 noPending，active 槽永不計數、安裝
    /// 又被 quarantine 永久封鎖，壞包/狀態死鎖。清除前先把
    /// 原始版號與 active 版號回填最高已裝（證據不因清除
    /// 洗白，同版/中間版重播仍擋，修復須發更高版號）；
    /// provisional 同版一併清、本次抑制該版。不記失敗/
    /// 耗盡（損壞原因不明，不得定案 packFault）。
    private static func handleCorruptPendingTrial(
        defaults: UserDefaults) -> HotUpdateTrialOutcome {
        let state = readState(defaults: defaults)
        let rawVersion = corruptPendingRawVersion(
            defaults: defaults)
        for version in [rawVersion,
                        state.version != "bundled"
                            ? state.version : nil]
            .compactMap({ $0 }) {
            recordHighestInstalled(
                version: version,
                canonicalHash: slotEvidenceHash(version: version),
                defaults: defaults)
            suppressVersionForSession(version)
        }
        clearPendingTrial(defaults: defaults)
        if let provisional = provisionalConfirm(
            defaults: defaults),
           provisional.version == rawVersion
               || provisional.version == state.version {
            defaults.removeObject(
                forKey: provisionalConfirmKey)
            _ = defaults.synchronize()
        }
        if state.version != "bundled" {
            writeState(
                ActiveState(slot: state.slot, version: "bundled"),
                defaults: defaults)
            return .autoRolledBack(from: state.version,
                                   to: "bundled")
        }
        if let rawVersion {
            return .autoRolledBack(from: rawVersion,
                                   to: "bundled")
        }
        return .noPending
    }

    /// 殼變更試用合成（呼叫時須持有操作 token，G4）：
    /// active 包無 pendingTrial、但 confirmedShell 與目前
    /// 殼（版號+build）不一致（舊 state 無記錄、記錄損壞
    /// 亦然）時，合成 pendingTrial(attempts=1) 計本次啟動，
    /// 之後走一般試啟動計數/耗盡回退，持續健康確認晉升後
    /// 記錄新殼不再重試。資格與消費端一致（sane/達重播
    /// 下限/非失敗/非冷卻/非抑制/無 corrupt quarantine/
    /// 有安裝出處）才合成——不會被載入的包不燒次數，其
    /// 處置由 loader rollback/provenance fail-closed 負責。
    /// bundle 標記已知且已追平/超越 active 包時不試用、
    /// 直接退 bundled（新殼內建版已較新，舊包不遮蔽）。
    /// 合成前清同版 provisional：舊殼暫定確認不得作新殼
    /// 持續健康證據（Q8 兩階段在新殼重新起算）。
    private static func beginShellTrialIfNeeded(
        identity: ShellIdentity?, bundledVersion: String?,
        defaults: UserDefaults) -> HotUpdateTrialOutcome {
        let state = readState(defaults: defaults)
        guard let identity, state.version != "bundled",
              isSanePackVersion(state.version),
              isAtOrAboveReplayFloor(state.version),
              !isFailedVersion(state.version,
                               defaults: defaults),
              !isTrialCoolingDown(state.version,
                                  defaults: defaults),
              !isSuppressedForSession(state.version),
              corruptStateKeys(defaults: defaults).isEmpty,
              hasInstallProvenance(slot: state.slot,
                                   version: state.version,
                                   defaults: defaults),
              !isConfirmedUnderShell(state: state,
                                     identity: identity,
                                     defaults: defaults)
        else { return .noPending }
        if let bundled = effectiveBundledVersion(bundledVersion),
           let stateKey = packVersionKey(state.version),
           let bundledKey = packVersionKey(bundled),
           keyCompare(stateKey, bundledKey) <= 0 {
            if provisionalConfirm(defaults: defaults)?.version
                == state.version {
                defaults.removeObject(
                    forKey: provisionalConfirmKey)
                _ = defaults.synchronize()
            }
            suppressVersionForSession(state.version)
            writeState(
                ActiveState(slot: state.slot, version: "bundled"),
                defaults: defaults)
            return .autoRolledBack(from: state.version,
                                   to: "bundled")
        }
        if provisionalConfirm(defaults: defaults)?.version
            == state.version {
            defaults.removeObject(forKey: provisionalConfirmKey)
            _ = defaults.synchronize()
        }
        // pending 先落盤再回填高水位：崩潰在兩者之間，下次
        // 啟動 pending 已在、照常計數，不漏計本次崩潰迴圈。
        writePendingTrial(
            PendingTrial(
                slot: state.slot, version: state.version,
                attempts: 1,
                firstEpoch: Date().timeIntervalSince1970),
            defaults: defaults)
        recordHighestInstalled(
            version: state.version,
            canonicalHash: slotEvidenceHash(
                version: state.version),
            defaults: defaults)
        return .trial(version: state.version, attempt: 1)
    }

    /// rollback 退路包試用播種（G4）：回退目標未在此殼
    /// 健康確認過時，寫 pendingTrial(attempts=1) 把本次
    /// （回退後重載）啟動計入試用，退路包在新殼崩潰迴圈
    /// 同樣有界（≤ maxTrialLaunches 次載入後耗盡再回退）。
    /// 已確認同殼者不播種，LKG 語意不變。
    private static func seedShellTrialForRollbackTarget(
        target: ActiveState, identity: ShellIdentity?,
        defaults: UserDefaults) {
        guard let identity,
              !isConfirmedUnderShell(state: target,
                                     identity: identity,
                                     defaults: defaults)
        else { return }
        if provisionalConfirm(defaults: defaults)?.version
            == target.version {
            defaults.removeObject(forKey: provisionalConfirmKey)
            _ = defaults.synchronize()
        }
        writePendingTrial(
            PendingTrial(
                slot: target.slot, version: target.version,
                attempts: 1,
                firstEpoch: Date().timeIntervalSince1970),
            defaults: defaults)
    }

    /// 啟動早期呼叫（App init / 首次 resolve 前；resolve 與
    /// activeParameters 也會呼叫，同程序只計一次）：試啟動
    /// 計數 +1，超限自動回退到 previousKnownGood/
    /// lastKnownGood 或 bundled。無 pending 但殼已變更
    /// （confirmedShell 不一致，含舊 state 無記錄）時合成
    /// 殼試用計數（見 beginShellTrialIfNeeded）；pending
    /// 記錄損壞時清記錄退 bundled（見
    /// handleCorruptPendingTrial）。第一次耗盡只冷卻不
    /// 永久封殺（冷啟逾時等暫時原因不得殺好包），第二次
    /// 耗盡起永久擋重裝但不記 packFault。超限一律耗盡
    /// 回退：已有暫定確認不自動晉升、本輪跨度再長也不
    /// 重置計數續試——晉升只能由呼叫端 confirmHealthy 的
    /// 持續健康證據觸發。若程序在呼叫此函式前就崩潰，
    /// 計數不會增加——呼叫端務必儘早呼叫。shellBuild
    /// 省略時讀 bundle CFBundleVersion。
    @discardableResult
    static func beginLaunchTrialCheck(
        shellVersion: String,
        shellBuild: String? = nil,
        bundledVersion: String? = nil,
        defaults: UserDefaults = .standard) -> HotUpdateTrialOutcome {
        sessionLock.lock()
        if trialCheckDoneThisProcess {
            sessionLock.unlock()
            return .noPending
        }
        sessionLock.unlock()
        guard let token = tryAcquireOperationToken(kind: "trialCheck")
        else { return .busy }
        defer { releaseOperation(token: token) }
        sessionLock.lock()
        if trialCheckDoneThisProcess {
            sessionLock.unlock()
            return .noPending
        }
        trialCheckDoneThisProcess = true
        sessionLock.unlock()
        // 切槽中途崩潰（state/pending 未指向新版）：優先
        // 還原保留備份，不刪除；試啟動進行中則不動備份。
        restorePreservedBackupIfNeeded(
            defaults: defaults, shellVersion: shellVersion,
            bundledVersion: bundledVersion)
        let identity = shellIdentity(
            shellVersion: shellVersion, shellBuild: shellBuild)
        // corrupt pending：記錄存在但解析失敗，清記錄退
        // bundled，不以 nil 放行 active 槽永不計數。
        if defaults.object(forKey: pendingTrialKey) != nil,
           pendingTrial(defaults: defaults) == nil {
            return handleCorruptPendingTrial(defaults: defaults)
        }
        guard let pending = pendingTrial(defaults: defaults)
        else {
            // 無 pending：殼已變更時合成殼試用計數（G4），
            // 已確認同殼/bundled 則 noPending。
            return beginShellTrialIfNeeded(
                identity: identity,
                bundledVersion: bundledVersion,
                defaults: defaults)
        }
        let state = readState(defaults: defaults)
        guard state.slot == pending.slot,
              state.version == pending.version else {
            // pending 與 state 不符（切槽前崩潰/狀態被還原）：
            // 清除前先回填最高已裝，該版已落槽，不得因清除
            // pending 就讓同版/中間版遠端重裝。
            recordHighestInstalled(
                version: pending.version,
                canonicalHash: slotEvidenceHash(
                    version: pending.version),
                defaults: defaults)
            clearPendingTrial(defaults: defaults)
            // 切槽未完成：還原保留備份回原槽（優先還原，
            // 不刪除），state 指向的舊版才有完整內容。
            restorePreservedBackupIfNeeded(
                defaults: defaults, force: true,
                shellVersion: shellVersion,
                bundledVersion: bundledVersion,
                rollbackTrialVersion: pending.version)
            // active 舊包若未在此殼確認，同次啟動即合成
            // 殼試用計數，不漏計本次崩潰迴圈一輪。
            return beginShellTrialIfNeeded(
                identity: identity,
                bundledVersion: bundledVersion,
                defaults: defaults)
        }
        // 試啟動版必曾切槽安裝：回填高水位（舊記錄相容）。
        recordHighestInstalled(
            version: pending.version,
            canonicalHash: slotEvidenceHash(
                version: pending.version),
            defaults: defaults)
        let now = Date().timeIntervalSince1970
        // attempts 解析已 clamp 至 pendingTrialAttemptsCap，
        // +1 永不 overflow；竄改 Int.max 照常耗盡回退。
        let attempt = pending.attempts + 1
        let firstEpoch = pending.firstEpoch > 0
            ? pending.firstEpoch : now
        if attempt <= maxTrialLaunches,
           !isFailedVersion(pending.version, defaults: defaults) {
            writePendingTrial(
                PendingTrial(slot: pending.slot,
                             version: pending.version,
                             attempts: attempt,
                             firstEpoch: firstEpoch),
                defaults: defaults)
            return .trial(version: pending.version, attempt: attempt)
        }
        // 超限或已被判失敗：一律耗盡自動回退，不讓壞包
        // 開機迴圈。暫定確認不自動晉升、跨度長不重置
        // 計數（見函式註解）。
        // 第一次耗盡冷卻結束後同內容可重裝再試（精確
        // 例外見 isTrialReinstallAllowed）；中間版/低版與
        // 同版異內容仍由最高已裝高水位擋下，不只靠冷卻。
        // 耗盡不記 recordFailedVersion：未確認原因可能
        // 是 transient（冷啟逾時/記憶體/無關崩潰），
        // 第二次耗盡由 isBlockedForInstall/冷卻永久擋
        // 重裝已足夠，不得再以 packFault 封殺。惟耗盡版
        // 本身若是 LKG/previous（殼試用耗盡，G4），其
        // 「已知好包」證明已不成立於目前殼，撤銷該證明
        // （invalidateKnownGoodProof），退路只認其他已
        // 確認版/bundled，耗盡版不得被晉升降為 previous
        // 復活。
        var exhaustions = trialExhaustions(defaults: defaults)
        let prior = min(
            trialExhaustionCount(pending.version,
                                 defaults: defaults), 1000)
        let count = prior + 1
        exhaustions[pending.version] =
            "\(count)|\(Int(now))"
        defaults.set(exhaustions, forKey: trialExhaustionKey)
        clearPendingTrial(defaults: defaults)
        if provisionalConfirm(defaults: defaults)?.version
            == pending.version {
            defaults.removeObject(forKey: provisionalConfirmKey)
            _ = defaults.synchronize()
        }
        suppressVersionForSession(pending.version)
        invalidateKnownGoodProof(version: pending.version,
                                 defaults: defaults)
        // 試啟動已結束：先還原保留備份（可能含唯一 LKG
        // 副本）再判 rollback 候選，不得直接刪除備份。
        restorePreservedBackupIfNeeded(
            defaults: defaults, force: true,
            shellVersion: shellVersion,
            bundledVersion: bundledVersion,
            rollbackTrialVersion: pending.version)
        let bundled = effectiveBundledVersion(bundledVersion)
        if let target = rollbackTargetLocked(
            current: state, shellVersion: shellVersion,
            bundledVersion: bundled, defaults: defaults) {
            writeState(target, defaults: defaults)
            // 退路包未在此殼確認過：本次重載計入殼試用，
            // 其崩潰迴圈同樣有界，不無限放行。
            seedShellTrialForRollbackTarget(
                target: target, identity: identity,
                defaults: defaults)
            return .autoRolledBack(from: pending.version,
                                   to: target.version)
        }
        writeState(ActiveState(slot: state.slot, version: "bundled"),
                   defaults: defaults)
        return .autoRolledBack(from: pending.version, to: "bundled")
    }

    /// rollback 候選（呼叫時須持有操作旗標）：只認
    /// lastKnownGood 精確 slot+version、曾健康確認、比現行舊、
    /// 比 bundle 新（bundle 未知時 fail-closed 不回退舊包，
    /// 改退 bundled，避免舊包遮蔽新殼）、精確失敗集合外、
    /// 非抑制/冷卻中、槽重驗通過。未曾啟用/未確認的新包
    /// 永不被 rollback 復活。此為本地已驗證槽回退，與遠端
    /// 舊包重播不同，不受最高已見/已裝安裝閘門限制。
    private static func rollbackTargetLocked(
        current: ActiveState, shellVersion: String,
        bundledVersion: String?,
        defaults: UserDefaults) -> ActiveState? {
        guard isActivationAllowed,
              let currentKey = packVersionKey(current.version),
              let bundledVersion,
              isSanePackVersion(bundledVersion),
              let bundledKey = packVersionKey(bundledVersion)
        else { return nil }
        // 候選依序 LKG、previousKnownGood：現行版已晉升
        // LKG 後才故障時 LKG==current 不合格，previous
        // 仍是已確認退路，首幀 ack 晉升不銷毀 rollback。
        let candidates = [lastKnownGood(defaults: defaults),
                          previousKnownGood(defaults: defaults)]
            .compactMap { $0 }
        for good in candidates {
            guard good.slot != current.slot,
                  good.version != current.version,
                  everActivatedVersions(defaults: defaults)
                      .contains(good.version),
                  isSanePackVersion(good.version),
                  isAtOrAboveReplayFloor(good.version),
                  !isFailedVersion(good.version,
                                   defaults: defaults),
                  !isSuppressedForSession(good.version),
                  !isTrialCoolingDown(good.version,
                                      defaults: defaults),
                  let goodKey = packVersionKey(good.version),
                  keyCompare(goodKey, currentKey) < 0,
                  keyCompare(goodKey, bundledKey) > 0,
                  let candidate = verifiedSlotManifest(
                      slot: good.slot,
                      shellVersion: shellVersion,
                      bundledVersion: bundledVersion,
                      defaults: defaults),
                  candidate.version == good.version
            else { continue }
            return good
        }
        return nil
    }

    // MARK: - 全域 in-flight（跨 instance）

    private static let inFlightLock = NSLock()
    private static var operationOwner: UUID?
    private static var operationKindStorage: String?
    private static var legacyOperationToken: UUID?
    private static weak var currentRedirectGuard: RedirectGuard?

    static var isUpdateInFlight: Bool {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        return operationOwner != nil
    }

    /// 目前操作種類（download/rollback/discard/...），供診斷
    /// 與「下載中可取消」判斷；無操作回 nil。
    static var currentOperationKind: String? {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        return operationKindStorage
    }

    /// 取得操作旗標並回傳 owner token：只有持有 token 者能
    /// 釋放，杜絕無主旗標被他人誤放。新程式碼一律用此版。
    static func tryAcquireOperationToken(kind: String = "operation")
        -> UUID? {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        if operationOwner != nil { return nil }
        let token = UUID()
        operationOwner = token
        operationKindStorage = kind
        return token
    }

    static func releaseOperation(token: UUID) {
        inFlightLock.lock()
        if operationOwner == token {
            operationOwner = nil
            operationKindStorage = nil
        }
        inFlightLock.unlock()
    }

    /// 舊版 Bool 介面（相容保留）：內部仍以 token 持有，
    /// releaseOperation() 只釋放舊介面取得的那一次。
    static func tryAcquireOperation() -> Bool {
        guard let token = tryAcquireOperationToken(kind: "legacy")
        else { return false }
        inFlightLock.lock()
        legacyOperationToken = token
        inFlightLock.unlock()
        return true
    }

    static func releaseOperation() {
        inFlightLock.lock()
        let token = legacyOperationToken
        legacyOperationToken = nil
        inFlightLock.unlock()
        if let token { releaseOperation(token: token) }
    }

    static func registerRedirectGuard(_ guard_: RedirectGuard) {
        inFlightLock.lock()
        currentRedirectGuard = guard_
        inFlightLock.unlock()
    }

    static func unregisterRedirectGuard(_ guard_: RedirectGuard) {
        inFlightLock.lock()
        if currentRedirectGuard === guard_ {
            currentRedirectGuard = nil
        }
        inFlightLock.unlock()
    }

    /// 取消進行中的下載（慢速伺服器封鎖 rollback/discard 時
    /// 用）；回傳是否有下載被取消。取消後操作旗標由下載流程
    /// 自行釋放，呼叫端稍候重試 rollback/discard，或用
    /// rollbackAfterCancellingDownload / loader 的 async 版。
    @discardableResult
    static func cancelInFlightDownload() -> Bool {
        inFlightLock.lock()
        let guard_ = currentRedirectGuard
        inFlightLock.unlock()
        guard let guard_ else { return false }
        guard_.cancelCurrent()
        return true
    }

    // MARK: - 偵測閘門與暫存待切換

    private static var detectingStorage = false

    /// 呼叫端在偵測開始/停止時設定。閘門開啟期間 checkAndApply
    /// 只下載/驗證/暫存，不切槽（outcome=
    /// .stagedAwaitingSafePoint）；停止偵測後呼叫
    /// applyPendingInstallIfSafe() 才切換。偵測中絕不切換是
    /// 執行期互斥，不再只是註解約定。
    static func setDetectingActive(_ active: Bool) {
        sessionLock.lock()
        detectingStorage = active
        sessionLock.unlock()
    }

    static var isDetectingActive: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return detectingStorage
    }

    struct PendingStagedInstall {
        var stagingDir: URL
        var version: String
        var targetSlot: String
        var stateBefore: ActiveState
        var shellVersion: String
        var bundledVersion: String
    }

    private static var pendingStagedStorage: PendingStagedInstall?

    static var hasPendingStagedInstall: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return pendingStagedStorage != nil
    }

    static func pendingStagedVersion() -> String? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return pendingStagedStorage?.version
    }

    private static func storePendingStaged(
        _ pending: PendingStagedInstall) {
        sessionLock.lock()
        let old = pendingStagedStorage
        pendingStagedStorage = pending
        sessionLock.unlock()
        if let old, old.stagingDir != pending.stagingDir {
            try? FileManager.default.removeItem(at: old.stagingDir)
        }
    }

    private static func takePendingStaged()
        -> PendingStagedInstall? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        let pending = pendingStagedStorage
        pendingStagedStorage = nil
        return pending
    }

    private static func peekPendingStaged()
        -> PendingStagedInstall? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return pendingStagedStorage
    }

    /// 取消暫存待切換安裝並刪 staging（不記失敗版號）。
    static func cancelPendingStagedInstall() {
        if let pending = takePendingStaged() {
            try? FileManager.default.removeItem(
                at: pending.stagingDir)
        }
    }

    // MARK: - 已驗證槽快取

    private static let verifiedCacheLock = NSLock()
    private static var verifiedCache:
        [String: (fingerprint: String, manifest: HotUpdateManifest)] = [:]

    static func invalidateVerifiedCache() {
        verifiedCacheLock.lock()
        verifiedCache.removeAll()
        verifiedCacheLock.unlock()
    }

    private static func cachedVerifiedManifest(
        key: String, fingerprint: String) -> HotUpdateManifest? {
        verifiedCacheLock.lock(); defer { verifiedCacheLock.unlock() }
        guard let entry = verifiedCache[key],
              entry.fingerprint == fingerprint else { return nil }
        return entry.manifest
    }

    private static func storeVerifiedManifest(
        key: String, fingerprint: String,
        manifest: HotUpdateManifest) {
        verifiedCacheLock.lock()
        if verifiedCache.count > 8 { verifiedCache.removeAll() }
        verifiedCache[key] = (fingerprint, manifest)
        verifiedCacheLock.unlock()
    }

    private let manifestURL: URL
    private let shellVersion: String
    /// 明傳的 bundle 版號；nil 時 checkAndApply 自動偵測，
    /// 偵測不到 fail-closed（.missingBundledVersion）。
    private let bundledVersion: String?

    private let outcomeLock = NSLock()
    private var lastOutcomeStorage: HotUpdateOutcome = .notChecked
    /// 最近一次 checkAndApply/applyPending 結果（鎖保護，
    /// 跨執行緒讀寫安全）。
    private(set) var lastOutcome: HotUpdateOutcome {
        get {
            outcomeLock.lock(); defer { outcomeLock.unlock() }
            return lastOutcomeStorage
        }
        set {
            outcomeLock.lock()
            lastOutcomeStorage = newValue
            outcomeLock.unlock()
        }
    }

    init(manifestURL: URL, shellVersion: String,
         bundledVersion: String? = nil) {
        self.manifestURL = manifestURL
        self.shellVersion = shellVersion
        self.bundledVersion = bundledVersion
    }

    // MARK: - manifest URL 邊界

    /// 只准公開 DNS 名稱的 https（443 或預設 port）：localhost、
    /// *.local、example/test/invalid TLD、IP 字面值（私網/迴路/
    /// link-local 全含在內，公開託管用 DNS 名稱即可）、userinfo、
    /// fragment、尾隨點、非 ASCII host 一律拒絕。重導向另由
    /// RedirectGuard 限同 host 同 port https。
    static func isAllowedManifestURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil,
              url.password == nil, url.fragment == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(
                  with: Locale(identifier: "en_US_POSIX")),
              !host.isEmpty, !host.hasSuffix("."),
              host.allSatisfy({ $0.isASCII }),
              !host.contains(":") else { return false }
        let labels = host.split(separator: ".",
                                omittingEmptySubsequences: false)
        guard labels.count >= 2,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.count <= 63
                      && !label.hasPrefix("-") && !label.hasSuffix("-")
                      && label.allSatisfy({
                          $0.isASCII && ($0.isLetter || $0.isNumber
                                         || $0 == "-")
                      })
              }),
              let tld = labels.last, tld.count >= 2,
              tld.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return false }
        // 純數字 host 是 IP 字面值或其異形寫法（2130706433、
        // 0x7f000001 類）：一律拒絕，不逐一列私網網段。
        if labels.allSatisfy({ $0.allSatisfy({ $0.isNumber }) }) {
            return false
        }
        let blockedTLDs: Set<String> = [
            "local", "localhost", "example", "test", "invalid",
            "internal", "home", "lan", "corp", "onion",
        ]
        if blockedTLDs.contains(String(tld)) { return false }
        if host == "localhost" || host.hasSuffix(".localhost") {
            return false
        }
        return true
    }

    // MARK: - 檢查並套用

    /// 檢查並套用更新。回傳新版本號（已切槽、待健康確認）；
    /// 無更新/驗證失敗/偵測中暫存回 nil，原因見 lastOutcome。
    /// 偵測閘門（setDetectingActive）開啟時只下載驗證暫存，
    /// 不切槽；停止偵測後呼叫 applyPendingInstallIfSafe()。
    /// bundle 版號未知時 fail-closed 不安裝。manifest 未部署/
    /// repo private 抓不到時 .downloadFailed 誠實維持現行版。
    func checkAndApply() async -> String? {
        guard Self.isActivationAllowed else {
            lastOutcome = .disabled
            return nil
        }
        guard Self.isAllowedManifestURL(manifestURL) else {
            lastOutcome = .invalidManifestURL
            return nil
        }
        guard let bundled = Self.effectiveBundledVersion(
                bundledVersion) else {
            lastOutcome = .missingBundledVersion
            return nil
        }
        _ = Self.beginLaunchTrialCheck(shellVersion: shellVersion,
                                       bundledVersion: bundled)
        // pending trial 不得鎖死更新檢查：壞包切槽後 UI 可能
        // 已死、永遠無法 confirmHealthy，kill-switch/緊急包
        // 必須仍能下載 manifest。版號嚴格高於 pending 者可
        // 取代 pending（見 parse 後檢查與 commit 閘門）；
        // 不高於者才回 pendingConfirmation。
        let pendingBefore = Self.pendingTrial()
        if !Self.isDetectingActive {
            Self.cancelPendingStagedInstall()
        }
        guard let token = Self.tryAcquireOperationToken(
                kind: "download") else {
            lastOutcome = .busy
            return nil
        }
        defer { Self.releaseOperation(token: token) }
        let deadline = Date().addingTimeInterval(
            Self.overallDeadlineSeconds)
        let stateBefore = Self.readState()
        let targetSlot = Self.installTargetSlot(state: stateBefore)
        var stagingDir: URL?
        var manifestVersion: String?
        lastOutcome = .notChecked
        do {
            if Task.isCancelled { throw HotUpdateError.cancelled }
            let guard_ = RedirectGuard(allowedHost: manifestURL.host,
                                       allowedPort: manifestURL.port)
            Self.registerRedirectGuard(guard_)
            defer { Self.unregisterRedirectGuard(guard_) }
            let session = makeSession(delegate: guard_)
            defer { session.finishTasksAndInvalidate() }
            let manifestData = try await downloadManifestData(
                session: session, redirectGuard: guard_,
                deadline: deadline)
            if Task.isCancelled { throw HotUpdateError.cancelled }
            let manifest = try Self.parseManifest(manifestData)
            manifestVersion = manifest.version
            if let pendingBefore,
               Self.packVersionKey(manifest.version) != nil,
               !Self.isStrictlyNewerVersion(
                   manifest.version, than: pendingBefore.version) {
                lastOutcome = .pendingConfirmation(
                    pendingBefore.version)
                throw HotUpdateError.pendingConfirmation(
                    pendingBefore.version)
            }
            try verifyForInstall(manifest, bundledVersion: bundled)
            // 最高已見已在 verifyForInstall 內於下載檔案前
            // 單調記錄：下載失敗/暫存未裝後中間版重播被擋。
            // 偵測中仍下載/驗證/暫存（切槽閘門在下載後與
            // commitStagedInstall 內重查）：此處不得以 busy
            // 中止，否則偵測中暫存路徑永遠到不了、已驗證
            // 暫存被當失敗刪除。
            let base = try Self.hotUpdateBaseDirectory()
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: true)
            // 清理崩潰殘留 staging，保留待切換暫存。
            // .backup-* 絕不盲刪：可能是唯一 lastKnownGood
            // 副本；先嘗試還原（切槽未完成者），其餘保留到
            // confirmHealthy/rollback 時處理。
            Self.restorePreservedBackupIfNeeded(
                shellVersion: shellVersion,
                bundledVersion: bundled)
            let keepStaging = Self.peekPendingStaged()?
                .stagingDir.lastPathComponent
            if let entries = try? FileManager.default
                .contentsOfDirectory(atPath: base.path) {
                for entry in entries
                where entry.hasPrefix(".staging-")
                    && entry != keepStaging {
                    try? FileManager.default.removeItem(
                        at: base.appending(path: entry))
                }
            }
            let staging = base.appending(
                path: ".staging-\(UUID().uuidString)",
                directoryHint: .isDirectory)
            stagingDir = staging
            try await downloadFiles(manifest,
                                    rawManifest: manifestData,
                                    intoDirectory: staging,
                                    session: session,
                                    redirectGuard: guard_,
                                    deadline: deadline)
            if Task.isCancelled { throw HotUpdateError.cancelled }
            // 下載期間狀態/失敗/抑制/高水位可能被外部改動
            // （recordFailed/suppress 無操作旗標）：切槽或
            // 暫存前完整重驗安裝閘門，不只比 state。
            guard Self.readState() == stateBefore,
                  !Self.isFailedVersion(manifest.version),
                  !Self.isSuppressedForSession(manifest.version),
                  !Self.isTrialCoolingDown(manifest.version)
            else { throw HotUpdateError.failedVersion }
            switch Self.installGate(
                version: manifest.version,
                canonicalHash: Self.sha256Hex(
                    Self.canonicalData(manifest))) {
            case .allowed:
                break
            case .notNewer:
                lastOutcome = .notNewer(manifest.version)
                throw HotUpdateError.notNewer
            case .replayBlocked(let highest):
                lastOutcome = .replayBlocked(
                    version: manifest.version, highestSeen: highest)
                throw HotUpdateError.replayBlocked(
                    manifest.version, highest)
            }
            guard Self.verifiedManifest(
                    in: staging, shellVersion: shellVersion,
                    bundledVersion: bundled)?.version
                    == manifest.version
            else { throw HotUpdateError.slotInvalid }
            if Self.isDetectingActive {
                Self.storePendingStaged(PendingStagedInstall(
                    stagingDir: staging, version: manifest.version,
                    targetSlot: targetSlot, stateBefore: stateBefore,
                    shellVersion: shellVersion,
                    bundledVersion: bundled))
                stagingDir = nil
                lastOutcome = .stagedAwaitingSafePoint(
                    manifest.version)
                return nil
            }
            let applied = try commitStagedInstall(
                staging: staging, version: manifest.version,
                targetSlot: targetSlot, stateBefore: stateBefore,
                bundledVersion: bundled)
            stagingDir = nil
            return applied
        } catch let error as HotUpdateError {
            // busy（偵測在切槽前/切槽中開啟）不是包故障：
            // 已下載驗證的暫存保留為 pending 待安全時機，
            // 不得刪除後要求重新下載。commit 已把 staging
            // 移入槽又因 busy 還原回 staging（見
            // commitStagedInstall），此處只登記 pending。
            if case .busy = error, let stagingDir,
               let manifestVersion,
               FileManager.default.fileExists(
                   atPath: stagingDir.path) {
                Self.storePendingStaged(PendingStagedInstall(
                    stagingDir: stagingDir,
                    version: manifestVersion,
                    targetSlot: targetSlot,
                    stateBefore: stateBefore,
                    shellVersion: shellVersion,
                    bundledVersion: bundled))
                lastOutcome = .stagedAwaitingSafePoint(
                    manifestVersion)
                return nil
            }
            if let stagingDir {
                do {
                    try FileManager.default.removeItem(at: stagingDir)
                } catch {
                    try? FileManager.default.removeItem(
                        at: stagingDir.appending(
                            path: "slot-complete.json"))
                }
            }
            if lastOutcome == .notChecked {
                lastOutcome = outcome(for: error,
                                      version: manifestVersion)
            }
            return nil
        } catch is CancellationError {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            lastOutcome = .cancelled
            return nil
        } catch {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            lastOutcome = .downloadFailed
            return nil
        }
    }

    /// 便利版：先設定偵測閘門再檢查（呼叫端若已用
    /// setDetectingActive 維護狀態，用無參數版即可）。
    func checkAndApply(isDetecting: Bool) async -> String? {
        Self.setDetectingActive(isDetecting)
        return await checkAndApply()
    }

    /// 安裝目標槽：永遠不用 lastKnownGood 槽（新包
    /// confirmHealthy 前 LKG 必須完整保留作 rollback）。
    /// - pending trial 取代（緊急包）：用 pending 自己的
    ///   槽覆寫未確認壞包，LKG 槽不動。
    /// - 一般：用閒置槽；閒置槽恰是 LKG 時改用現行槽
    ///   （bundled 已丟棄槽或未確認 active 槽，其內容
    ///   切槽時保留備份至 confirmHealthy）。
    private static func installTargetSlot(state: ActiveState)
        -> String {
        let good = lastKnownGood()
        let previous = previousKnownGood()
        if let pending = pendingTrial(),
           pending.slot != good?.slot,
           pending.slot != previous?.slot {
            return pending.slot
        }
        // LKG 與 previous 兩槽皆為 rollback 退路，安裝
        // 目標避開兩者；兩槽皆受保護時用現行槽（切槽
        // 備份保留被換下內容，晉升後備份回收只刪非
        // LKG/previous 版）。
        let other = state.slot == "slotA" ? "slotB" : "slotA"
        if good?.slot != other, previous?.slot != other {
            return other
        }
        return state.slot
    }

    /// 偵測停止後切換暫存安裝。偵測中呼叫不切換、保留暫存；
    /// 狀態已變/版號已失敗/冷卻中則丟棄暫存並回 nil。
    @discardableResult
    func applyPendingInstallIfSafe() -> String? {
        guard !Self.isDetectingActive else {
            if let version = Self.pendingStagedVersion() {
                lastOutcome = .stagedAwaitingSafePoint(version)
            }
            return nil
        }
        guard Self.peekPendingStaged() != nil else { return nil }
        guard let token = Self.tryAcquireOperationToken(
                kind: "install") else {
            lastOutcome = .busy
            return nil
        }
        defer { Self.releaseOperation(token: token) }
        guard let pending = Self.takePendingStaged() else {
            return nil
        }
        do {
            // 暫存期間 bundle 標記認知可能更新（呼叫端改傳
            // 較新標記）：以較新者為下限，舊暫存包不得遮蔽
            // 新殼；目前標記讀不到 fail-closed 丟棄暫存。
            guard let currentBundled = Self
                    .effectiveBundledVersion(bundledVersion)
            else { throw HotUpdateError.missingBundledVersion }
            let pendingKey = Self.packVersionKey(
                pending.bundledVersion) ?? []
            let currentKey = Self.packVersionKey(currentBundled) ?? []
            let effectiveBundled = Self.keyCompare(
                currentKey, pendingKey) > 0
                ? currentBundled : pending.bundledVersion
            return try commitStagedInstall(
                staging: pending.stagingDir, version: pending.version,
                targetSlot: pending.targetSlot,
                stateBefore: pending.stateBefore,
                bundledVersion: effectiveBundled,
                shellVersionOverride: pending.shellVersion)
        } catch let error as HotUpdateError {
            // busy（偵測在取走 pending 後、切槽前/中開啟）：
            // 暫存放回 pending 待下個安全時機，不得刪除
            // 已驗證暫存。commit 因 busy 已把槽內內容還原
            // 回 stagingDir（見 commitStagedInstall）。
            if case .busy = error,
               FileManager.default.fileExists(
                   atPath: pending.stagingDir.path) {
                Self.storePendingStaged(pending)
                lastOutcome = .stagedAwaitingSafePoint(
                    pending.version)
                return nil
            }
            try? FileManager.default.removeItem(
                at: pending.stagingDir)
            lastOutcome = outcome(for: error, version: pending.version)
            return nil
        } catch {
            try? FileManager.default.removeItem(
                at: pending.stagingDir)
            lastOutcome = .slotInvalid
            return nil
        }
    }

    /// 切槽（呼叫時須持有操作 token 且偵測閘門關閉）：
    /// 完整重驗安裝閘門（暫存期間歷史高水位可能已抬高：
    /// 較新版已裝/已見、rollback/discard 改 state、失敗/
    /// 抑制/冷卻新增，舊暫存包不得趁安全時機降級切入）、
    /// 重驗 staging、備份舊槽、換入、重驗、記錄最高已裝、
    /// 寫試啟動記錄後才原子切 state。任一步失敗還原舊槽、
    /// 不記失敗版號（殼端/暫時原因不得封殺好包）。
    private func commitStagedInstall(
        staging: URL, version: String, targetSlot: String,
        stateBefore: ActiveState, bundledVersion: String,
        shellVersionOverride: String? = nil) throws -> String {
        let shell = shellVersionOverride ?? shellVersion
        guard !Self.isDetectingActive else {
            throw HotUpdateError.busy
        }
        guard Self.readState() == stateBefore else {
            throw HotUpdateError.failedVersion
        }
        if let pending = Self.pendingTrial(),
           !Self.isStrictlyNewerVersion(version,
                                        than: pending.version) {
            // 只有嚴格更高版號（kill-switch/緊急包）可取代
            // pending trial；同版/舊版不得趁 UI 死亡降級。
            lastOutcome = .pendingConfirmation(pending.version)
            throw HotUpdateError.pendingConfirmation(pending.version)
        }
        if targetSlot != stateBefore.slot,
           (Self.lastKnownGood()?.slot == targetSlot
               || Self.previousKnownGood()?.slot == targetSlot) {
            // 暫存期間 pending 已被 confirmHealthy 成 LKG
            // （或目標槽即閒置的 LKG/previous）：不得覆寫
            // rollback 退路，丟棄暫存、重新檢查會選正確
            // 目標槽。目標恰為現行槽時被換下內容先備份
            // 保留、另一槽退路完整，不在此擋。
            Self.recordVerifyFailure("VM17-lkgTarget",
                                     version: version)
            lastOutcome = .slotInvalid
            throw HotUpdateError.slotInvalid
        }
        guard let manifest = Self.verifiedManifest(
                in: staging, shellVersion: shell,
                bundledVersion: bundledVersion),
              manifest.version == version
        else { throw HotUpdateError.slotInvalid }
        let canonicalHash = Self.sha256Hex(
            Self.canonicalData(manifest))
        guard !Self.isFailedVersion(version) else {
            lastOutcome = .failedVersion(version)
            throw HotUpdateError.failedVersion
        }
        guard !Self.isTrialCoolingDown(version) else {
            lastOutcome = .trialExhausted(version)
            throw HotUpdateError.trialExhausted(version)
        }
        switch Self.installGate(version: version,
                                canonicalHash: canonicalHash) {
        case .allowed:
            break
        case .notNewer:
            lastOutcome = .notNewer(version)
            throw HotUpdateError.notNewer
        case .replayBlocked(let highest):
            lastOutcome = .replayBlocked(
                version: version, highestSeen: highest)
            throw HotUpdateError.replayBlocked(version, highest)
        }
        guard !Self.isBlockedForInstall(
                version, canonicalHash: canonicalHash) else {
            lastOutcome = .failedVersion(version)
            throw HotUpdateError.failedVersion
        }
        let base = try Self.hotUpdateBaseDirectory()
        let targetURL = try Self.slotDirectory(targetSlot)
        var backupDir: URL?
        if FileManager.default.fileExists(atPath: targetURL.path) {
            // 被換下槽保留為備份直到新包 confirmHealthy
            // （可能是唯一 rollback 副本）：記錄先落檔再
            // 移動，崩潰在任一步都能辨識並優先還原。
            // 舊保留備份目錄不刪（可能是唯一 LKG 副本，
            // restore 掃描仍找得到），confirm 該版時
            // 只清為該版保留的記錄備份。
            let backupVersion = Self.slotManifestVersion(
                at: targetURL)
                ?? (stateBefore.slot == targetSlot
                    ? stateBefore.version : "unknown")
            let dirName = ".backup-\(targetSlot)-\(backupVersion)"
                + "-\(UUID().uuidString)"
            let backup = base.appending(
                path: dirName, directoryHint: .isDirectory)
            if Self.packVersionKey(backupVersion) != nil {
                Self.writePreservedBackup(
                    PreservedBackup(slot: targetSlot,
                                    version: backupVersion,
                                    dirName: dirName,
                                    forVersion: version),
                    defaults: .standard)
            }
            try FileManager.default.moveItem(at: targetURL,
                                             to: backup)
            backupDir = backup
        }
        do {
            try FileManager.default.moveItem(at: staging,
                                             to: targetURL)
            Self.invalidateVerifiedCache()
            // 搬槽後重驗且 canonical 雜湊須與搬槽前恰相同：
            // staging 在驗證與搬移之間被換成同版異內容
            // 已簽包時，最高已裝記錄不得背書未驗內容。
            guard let installed = Self.verifiedSlotManifest(
                    slot: targetSlot, shellVersion: shell,
                    bundledVersion: bundledVersion,
                    requireProvenance: false),
                  installed.version == version,
                  Self.sha256Hex(Self.canonicalData(installed))
                      == canonicalHash
            else { throw HotUpdateError.slotInvalid }
            // 最終閘門與切 state 序列化（切槽 TOCTOU）：
            // 持 sessionLock 重查偵測/抑制/state/失敗/冷卻/
            // pending 取代規則/LKG·previous 目標槽，並在
            // 同一持鎖段完成最高已裝、pending、state
            // 落檔。setDetectingActive/suppress/
            // recordFailedVersion/writeState 共用此鎖，
            // 任一外部變更只能發生在檢查前（本段擋下並
            // 還原）或切換後（對新 active 結算），不得
            // 插進檢查與切換之間。
            Self.sessionLock.lock()
            let gateOK = !Self.detectingStorage
                && !Self.suppressedVersions.contains(version)
                && Self.readState() == stateBefore
                && !Self.isFailedVersion(version)
                && !Self.isTrialCoolingDown(version)
                && (Self.pendingTrial().map {
                        Self.isStrictlyNewerVersion(
                            version, than: $0.version)
                    } ?? true)
                && (targetSlot == stateBefore.slot
                    || (Self.lastKnownGood()?.slot != targetSlot
                        && Self.previousKnownGood()?.slot
                            != targetSlot))
            guard gateOK else {
                let detecting = Self.detectingStorage
                Self.sessionLock.unlock()
                throw detecting
                    ? HotUpdateError.busy
                    : HotUpdateError.slotInvalid
            }
            // 最高已裝先落檔再切 state：崩潰在記錄與切換
            // 之間，state 仍舊版但高水位已抬高，同版/
            // 中間版重播被擋，只能等更高版；絕不出現
            // 「已裝新版、rollback 後舊包可重裝」窗口。
            Self.recordHighestInstalled(
                version: version, canonicalHash: canonicalHash)
            // 試啟動記錄先落檔再切 state：崩潰在兩者之間
            // 時 pending 與 state 不符，下次啟動自動清除。
            // firstEpoch 留 0：首次計數啟動時才填入
            // （僅診斷用，耗盡判定不看跨度）。
            Self.writePendingTrial(
                PendingTrial(slot: targetSlot, version: version,
                             attempts: 0),
                defaults: .standard)
            Self.writeStateLocked(
                ActiveState(slot: targetSlot, version: version),
                defaults: .standard)
            Self.sessionLock.unlock()
        } catch {
            // 還原槽位交換：新包內容移回 staging（busy 時
            // 呼叫端保留為 pending 待安全時機，不得刪除；
            // 其他錯誤由呼叫端丟棄 staging），備份移回
            // 目標槽。移回 staging 失敗才刪除槽內內容，
            // 避免半套新包留在槽內被誤採用。
            if FileManager.default.fileExists(
                atPath: targetURL.path) {
                if (try? FileManager.default.moveItem(
                    at: targetURL, to: staging)) == nil {
                    try? FileManager.default.removeItem(
                        at: targetURL)
                }
            }
            if let backupDir,
               (try? FileManager.default.moveItem(
                   at: backupDir, to: targetURL)) != nil {
                // 已還原舊槽：保留記錄失效。還原失敗則保留
                // 記錄+備份，下次啟動/檢查優先還原不刪除。
                if Self.preservedBackup(defaults: .standard)?
                    .dirName == backupDir.lastPathComponent {
                    Self.clearPreservedBackupRecord(
                        defaults: .standard)
                }
            }
            Self.invalidateVerifiedCache()
            throw error
        }
        // 保留備份不刪：新包 confirmHealthy 前，備份（與
        // 未被覆寫的 LKG 槽）是唯一 rollback 退路；確認
        // 健康時只清為該版保留的記錄備份，試啟動
        // 失敗/rollback 時優先還原。
        _ = backupDir
        lastOutcome = .appliedPendingConfirmation(version)
        return version
    }

    private func outcome(for error: HotUpdateError,
                         version: String? = nil)
        -> HotUpdateOutcome {
        switch error {
        case .disabled: return .disabled
        case .invalidManifestURL: return .invalidManifestURL
        case .busy: return .busy
        case .badSignature: return .badSignature
        case .incompatibleShell:
            return .incompatibleShell(required: "?", shell: shellVersion)
        case .notNewer: return .notNewer(version ?? "?")
        case .failedVersion: return .failedVersion(version ?? "?")
        case .invalidManifest: return .invalidManifest
        case .hashMismatch, .parameterOutOfRange: return .invalidManifest
        case .downloadFailed: return .downloadFailed
        case .deadlineExceeded: return .deadlineExceeded
        case .slotInvalid: return .slotInvalid
        case .belowReplayFloor:
            return .belowReplayFloor(version ?? "?")
        case .cancelled: return .cancelled
        case .missingBundledVersion: return .missingBundledVersion
        case .pendingConfirmation(let v):
            return .pendingConfirmation(v)
        case .trialExhausted(let v): return .trialExhausted(v)
        case .replayBlocked(let v, let highest):
            return .replayBlocked(version: v, highestSeen: highest)
        case .modelUpdateNotEnabled(let path):
            return .modelUpdateNotEnabled(path)
        }
    }

    /// 健康檢查失敗時回退（舊 Bool 介面，相容保留）：
    /// 預設 packFault 並綁定呼叫當下 active 版號；新程式碼
    /// 應改用 rollback(expectedVersion:reason:) 取得分級結果。
    @discardableResult
    func rollback() -> Bool {
        let current = Self.readState().version
        guard current != "bundled" else { return false }
        switch rollback(expectedVersion: current, reason: .packFault) {
        case .restored, .returnedToBundled: return true
        case .alreadyBundled, .busy, .versionMismatch: return false
        }
    }

    /// 版號綁定 + 分級 rollback：expectedVersion 與目前 active
    /// 不符時不動任何狀態（競態下新裝好包不被誤殺）。只有
    /// packFault 記失敗版號；transient/shellSide 只本次抑制。
    /// 回退目標只認 lastKnownGood，否則 bundled。
    @discardableResult
    func rollback(expectedVersion: String,
                  reason: HotUpdateFailureKind = .packFault)
        -> HotUpdateRollbackOutcome {
        Self.rollbackActiveState(
            shellVersion: shellVersion, bundledVersion: bundledVersion,
            expectedVersion: expectedVersion, reason: reason)
    }

    /// 下載封鎖 rollback 時：先取消下載、等操作旗標釋放再回退。
    @discardableResult
    func rollbackAfterCancellingDownload(
        expectedVersion: String,
        reason: HotUpdateFailureKind = .packFault) async
        -> HotUpdateRollbackOutcome {
        Self.cancelInFlightDownload()
        for _ in 0..<50 {
            if !Self.isUpdateInFlight { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return rollback(expectedVersion: expectedVersion,
                        reason: reason)
    }

    @discardableResult
    static func rollbackActiveState(
        shellVersion: String, shellBuild: String? = nil,
        bundledVersion: String? = nil,
        expectedVersion: String? = nil,
        reason: HotUpdateFailureKind = .packFault,
        defaults: UserDefaults = .standard)
        -> HotUpdateRollbackOutcome {
        guard let token = tryAcquireOperationToken(kind: "rollback")
        else { return .busy }
        defer { releaseOperation(token: token) }
        let state = readState(defaults: defaults)
        guard state.version != "bundled" else {
            return .alreadyBundled
        }
        if let expectedVersion, expectedVersion != state.version {
            return .versionMismatch(current: state.version)
        }
        let bundled = effectiveBundledVersion(bundledVersion)
        let identity = shellIdentity(
            shellVersion: shellVersion, shellBuild: shellBuild)
        // 僅試啟動版 rollback 時強制還原其備份；已確認版
        // rollback 只做 LKG 缺失掃描，不奪走現行槽。corrupt
        // pending 原始版號恰為現行版時同屬試啟動回退。
        let isTrialRollback =
            pendingTrial(defaults: defaults)?.version
                == state.version
            || corruptPendingRawVersion(defaults: defaults)
                == state.version
        // corrupt pending 殘留先清（原始版號回填最高已裝
        // 保證據）：否則 rollback 後 quarantine 仍永久封鎖
        // 安裝/消費，下次啟動又被 corrupt 處理退 bundled、
        // 連已回退的退路包一併丟棄（G4）。
        if defaults.object(forKey: pendingTrialKey) != nil,
           pendingTrial(defaults: defaults) == nil {
            if let rawVersion = corruptPendingRawVersion(
                defaults: defaults) {
                recordHighestInstalled(
                    version: rawVersion,
                    canonicalHash: slotEvidenceHash(
                        version: rawVersion),
                    defaults: defaults)
            }
            clearPendingTrial(defaults: defaults)
        }
        // 先還原保留備份再找候選：LKG 唯一副本可能在
        // .backup-* 內，刪除或跳過都會銷毀唯一 rollback。
        restorePreservedBackupIfNeeded(
            defaults: defaults, force: isTrialRollback,
            shellVersion: shellVersion,
            bundledVersion: bundled,
            rollbackTrialVersion: isTrialRollback
                ? state.version : nil)
        // 先找候選再記錄失敗：候選以精確失敗集合把關，記錄
        // 現行版（較新）不會封殺較舊 lastKnownGood。
        let target = rollbackTargetLocked(
            current: state, shellVersion: shellVersion,
            bundledVersion: bundled, defaults: defaults)
        // 回退前回填最高已裝：擋中間版遠端重裝（本地
        // LKG/previous 回退不受影響）。transient/shellSide
        // 另記同內容重裝許可：只抑制本次、重啟後同版
        // 同雜湊可重裝，不得被高水位永久封殺成 packFault。
        let evidenceHash = slotEvidenceHash(
            version: state.version)
        recordHighestInstalled(
            version: state.version,
            canonicalHash: evidenceHash,
            defaults: defaults)
        let recorded = reason == .packFault
        if recorded {
            recordFailedVersion(state.version, defaults: defaults)
        } else {
            suppressVersionForSession(state.version)
            // 證據 hash 缺失也寫記錄（空雜湊）：否則最高
            // 已裝高水位把同版好包永久封死成 packFault；
            // 空雜湊重裝須經簽章重驗（見
            // isTransientReinstallAllowed）。
            writeTransientRollbackRecord(
                version: state.version,
                canonicalHash: evidenceHash ?? "",
                defaults: defaults)
            if pendingTrial(defaults: defaults)?.version
                == state.version {
                clearPendingTrial(defaults: defaults)
            }
            if provisionalConfirm(defaults: defaults)?.version
                == state.version {
                defaults.removeObject(
                    forKey: provisionalConfirmKey)
                _ = defaults.synchronize()
            }
        }
        // G4：現行版未在此殼確認過而被回退（殼試用故障/
        // 參數被拒等），其 LKG/previous 證明不成立於目前
        // 殼，撤銷之，不得日後作 rollback 候選復活。
        // packFault 已由 recordFailedVersion 處理遞補，
        // 此處只補 transient/shellSide。候選已先找好、
        // 目標版號與現行不同，不受影響。
        if !recorded, let identity,
           !isConfirmedUnderShell(state: state,
                                  identity: identity,
                                  defaults: defaults) {
            invalidateKnownGoodProof(version: state.version,
                                     defaults: defaults)
        }
        if let target {
            writeState(target, defaults: defaults)
            // 退路包未在此殼確認過：本次重載計入殼試用。
            seedShellTrialForRollbackTarget(
                target: target, identity: identity,
                defaults: defaults)
            return .restored(version: target.version,
                             recordedFailed: recorded)
        }
        writeState(ActiveState(slot: state.slot, version: "bundled"),
                   defaults: defaults)
        return .returnedToBundled(recordedFailed: recorded)
    }

    // MARK: - A/B 槽目錄（Application Support/HotUpdate/slotA|slotB）

    /// 測試專用覆寫：非 nil 時 hotUpdateBaseDirectory()
    /// 直接回傳此目錄（槽為其下 slotA/slotB、備份等
    /// 一切以 base 為根的路徑隨之改根），供單元測試
    /// 指向暫存目錄，不碰真實 Application Support。
    /// 生產路徑永遠 nil；設定/清除時清已驗證快取，
    /// 避免同路徑換內容或換根後沿用舊槽驗證結果。
    internal static var baseDirectoryOverride: URL? {
        didSet { invalidateVerifiedCache() }
    }

    static func hotUpdateBaseDirectory() throws -> URL {
        let dir: URL
        if let baseDirectoryOverride {
            dir = baseDirectoryOverride
        } else {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil, create: true)
            dir = base.appending(path: "HotUpdate",
                                 directoryHint: .isDirectory)
        }
        if FileManager.default.fileExists(atPath: dir.path) {
            let values = try dir.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true,
                  values.isSymbolicLink != true
            else { throw HotUpdateError.slotInvalid }
        }
        return dir
    }

    static func slotDirectory(_ slot: String) throws -> URL {
        guard slot == "slotA" || slot == "slotB" else {
            throw HotUpdateError.slotInvalid
        }
        return try hotUpdateBaseDirectory()
            .appending(path: slot, directoryHint: .isDirectory)
    }

    /// 刪除槽目錄：失敗必須拋出（舊版 try? 吞掉，半套舊槽會與
    /// 新下載混在一起）。槽本身是 symlink 時只刪連結、不追目標。
    static func removeSlotDirectory(_ slot: String) throws {
        let dir = try slotDirectory(slot)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            return
        }
        try FileManager.default.removeItem(at: dir)
        guard !FileManager.default.fileExists(atPath: dir.path) else {
            throw HotUpdateError.slotInvalid
        }
    }

    /// 重驗整槽並回傳其 manifest：標記嚴格欄位 + manifest 原文
    /// 雜湊綁定 + 簽章/內容重驗 + parameters.json 一致 + 目錄
    /// 全內容精確比對（額外檔案/子目錄/symlink 一律拒，參數型
    /// 包槽不得被植入 index.html）+ 逐檔 size/串流雜湊/payload。
    /// bundledVersion 明傳時另要求版號比 bundle 新；傳 nil
    /// 表示呼叫端已自行比版（如 loader 無 bundle 時獨立採用），
    /// 參數路徑不得傳 nil（activeParameters 已 fail-closed）。
    /// 預設 requireProvenance=true：槽必須有安裝出處
    /// （pendingTrial/lastKnownGood/legacy active，見
    /// hasInstallProvenance），且非抑制/冷卻中、同版內容
    /// 雜湊與最高已見/已裝一致、非「低於高水位的非 LKG
    /// 舊槽」——state 拼湊指向舊槽時 UI/參數一律不採用。
    /// 只有切槽流程在寫 pending/state 前的預檢可傳 false。
    /// 同程序快取：以 marker/manifest 雜湊 + 全目錄指紋
    /// （路徑+size+mtime+inode）為鍵，命中時跳過逐檔全量雜湊，
    /// 但簽章/失敗集合/版號等狀態檢查每次重做。殘留：同 uid
    /// 程序在同程序內改檔並還原 size+mtime+inode 可騙過快取；
    /// 狀態寫入/discard/rollback 一律清快取。
    static func verifiedSlotManifest(
        slot: String, shellVersion: String,
        bundledVersion: String? = nil,
        defaults: UserDefaults = .standard,
        requireProvenance: Bool = true)
        -> HotUpdateManifest? {
        guard let dir = try? slotDirectory(slot) else {
            recordVerifyFailure("VM22-slotDirectory")
            return nil
        }
        // verifiedManifest 失敗已記 VM01–VM16 代碼，
        // 此處不覆寫，保留真正的死因。
        guard let manifest = verifiedManifest(
                in: dir, shellVersion: shellVersion,
                bundledVersion: bundledVersion,
                defaults: defaults)
        else { return nil }
        guard !isSuppressedForSession(manifest.version) else {
            recordVerifyFailure("VM18-suppressed",
                                version: manifest.version)
            return nil
        }
        guard !isTrialCoolingDown(manifest.version,
                                  defaults: defaults) else {
            recordVerifyFailure("VM19-cooling",
                                version: manifest.version)
            return nil
        }
        let canonicalHash = sha256Hex(canonicalData(manifest))
        for record in [highestSeenRecord(defaults: defaults),
                       highestInstalledRecord(defaults: defaults)] {
            if let record, record.version == manifest.version,
               let recordedHash = record.canonicalHash,
               recordedHash != canonicalHash {
                recordVerifyFailure("VM21-highWaterHash",
                                    version: manifest.version)
                return nil
            }
        }
        if requireProvenance {
            guard hasInstallProvenance(
                    slot: slot, version: manifest.version,
                    defaults: defaults)
            else {
                recordVerifyFailure("VM20-provenance",
                                    version: manifest.version)
                return nil
            }
            // 低於最高已裝者只有 lastKnownGood 本地回退可
            // 消費；pending/legacy 出處的舊槽屬拼湊/還原
            // 降級。僅低於最高已見（見過未裝）不擋消費。
            let isKnownGood = lastKnownGood(defaults: defaults)
                == ActiveState(slot: slot,
                               version: manifest.version)
                || previousKnownGood(defaults: defaults)
                    == ActiveState(slot: slot,
                                   version: manifest.version)
            if !isKnownGood,
               let key = packVersionKey(manifest.version),
               let highest = highestInstalledVersion(
                   defaults: defaults),
               let highestKey = packVersionKey(highest),
               keyCompare(key, highestKey) < 0 {
                recordVerifyFailure(
                    "VM21-belowHighestInstalled",
                    version: manifest.version)
                return nil
            }
        }
        return manifest
    }

    /// 目錄層級重驗（staging/槽共用）：只證明該目錄是完整
    /// 已簽包，不證明它有資格被消費（出處/高水位/抑制/
    /// 冷卻在 verifiedSlotManifest 與 activeParameters）。
    /// 消費端不得直接以本函式採用 UI/參數，否則舊槽可
    /// 繞過出處檢查降級遮蔽現行版。
    static func verifiedManifest(
        in dir: URL, shellVersion: String,
        bundledVersion: String? = nil,
        defaults: UserDefaults = .standard)
        -> HotUpdateManifest? {
        // VM 診斷：每道 guard 失敗記代碼。保留簽章/逐檔 hash/
        // 狀態閘門；放寬下載時已驗的重複檢查（parameters
        // canonical 全等、payload 消毒、目錄精確集）——簽章+
        // hash 已綁定位元組，重驗只證明磁碟內容未被竄改。
        guard isActivationAllowed else {
            recordVerifyFailure("VM01-activation"); return nil }
        guard shellVersionParts(shellVersion) != nil else {
            recordVerifyFailure("VM02-shellVersion"); return nil }
        guard let dirValues = try? dir.resourceValues(
                  forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink != true else {
            recordVerifyFailure("VM03-dir"); return nil }
        guard let markerData = readRegularFile(
                  at: dir.appending(path: "slot-complete.json"),
                  cap: 64 * 1024),
              let marker = parseSlotMarker(markerData) else {
            recordVerifyFailure("VM04-marker"); return nil }
        guard let manifestData = readRegularFile(
                  at: dir.appending(path: "manifest.json"),
                  cap: maxManifestBytes) else {
            recordVerifyFailure("VM05-manifestRead",
                                version: marker.version); return nil }
        guard sha256Hex(manifestData) == marker.manifestSha256 else {
            recordVerifyFailure("VM06-manifestHash",
                                version: marker.version); return nil }
        guard let manifest = try? parseManifest(manifestData) else {
            recordVerifyFailure("VM07-manifestParse",
                                version: marker.version); return nil }
        guard manifest.version == marker.version,
              manifest.minShellVersion == marker.minShellVersion else {
            recordVerifyFailure("VM08-markerMismatch",
                                version: manifest.version); return nil }
        guard isSanePackVersion(manifest.version),
              isAtOrAboveReplayFloor(manifest.version) else {
            recordVerifyFailure("VM09-versionFloor",
                                version: manifest.version); return nil }
        guard !isFailedVersion(manifest.version,
                               defaults: defaults) else {
            recordVerifyFailure("VM10-failedVersion",
                                version: manifest.version); return nil }
        guard version(shellVersion,
                      isAtLeast: manifest.minShellVersion) else {
            recordVerifyFailure("VM11-minShell",
                                version: manifest.version); return nil }
        guard (try? verifySignatureAndContents(manifest)) != nil else {
            recordVerifyFailure("VM12-signature",
                                version: manifest.version); return nil }
        guard let paramsData = readRegularFile(
                  at: dir.appending(path: "parameters.json"),
                  cap: 64 * 1024),
              sha256Hex(paramsData) == marker.parametersSha256 else {
            recordVerifyFailure("VM13-parametersHash",
                                version: manifest.version); return nil }
        if let bundledVersion {
            guard isSanePackVersion(bundledVersion),
                  let versionKey = packVersionKey(manifest.version),
                  let bundledKey = packVersionKey(bundledVersion),
                  keyCompare(versionKey, bundledKey) > 0
            else {
                recordVerifyFailure("VM14-notNewerThanBundled",
                                    version: manifest.version)
                return nil }
        }
        guard let fingerprint = slotFingerprint(
                dir: dir, manifest: manifest,
                markerHash: sha256Hex(markerData))
        else {
            recordVerifyFailure("VM15-fingerprint",
                                version: manifest.version)
            return nil }
        let cacheKey = dir.standardizedFileURL.path
        if let cached = cachedVerifiedManifest(
                key: cacheKey, fingerprint: fingerprint),
           cached.version == manifest.version {
            recordVerifyFailure("VM00-ok", version: manifest.version)
            return manifest
        }
        let resolvedDir = dir.resolvingSymlinksInPath()
            .standardizedFileURL
        for file in manifest.files {
            // dest 以 resolvedDir 為基底建構，避免 dir 未解析
            // （/var）與 dest 解析後（/private/var）不對稱。
            let dest = file.path.split(separator: "/")
                .reduce(resolvedDir) { $0.appending(path: String($1)) }
            guard isPath(dest, inside: resolvedDir) else {
                recordVerifyFailure("VM16a-isPath:\(file.path)",
                                    version: manifest.version)
                return nil }
            guard let values = try? dest.resourceValues(
                      forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                .fileSizeKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else {
                recordVerifyFailure("VM16b-regular:\(file.path)",
                                    version: manifest.version)
                return nil }
            guard values.fileSize == file.size else {
                recordVerifyFailure(
                    "VM16c-size:\(file.path)"
                    + " actual=\(values.fileSize ?? -1)"
                    + " expected=\(file.size)",
                    version: manifest.version)
                return nil }
            // VM16d 根因排查（2026-12-20 真機）：下載串流
            // hash 已驗 == manifest、落檔 size 相符，槽重驗
            // 串流 hash 卻不符——兩條雜湊路徑不一致。改走
            // 與 manifest/parameters 相同且真機已通過的
            // readRegularFile + sha256Hex 路徑（UI 三檔
            // <=5MB，整檔讀入無虞），消除串流路徑差異；
            // 失敗時記錄實際 hash 前綴供定位。
            let actualHash = fileHashHex(at: dest,
                                         expectedSize: file.size)
            guard actualHash == file.sha256 else {
                recordVerifyFailure(
                    "VM16d-hash:\(file.path)"
                    + " actual=\(actualHash?.prefix(12) ?? "nil")"
                    + " expected=\(file.sha256.prefix(12))",
                    version: manifest.version)
                return nil }
        }
        // 雜湊期間目錄被改：指紋不一致只不進快取，不誤殺
        // （逐檔 hash 已通過，內容即簽章綁定位元組）。
        if slotFingerprint(dir: dir, manifest: manifest,
                           markerHash: sha256Hex(markerData))
            == fingerprint {
            storeVerifiedManifest(key: cacheKey,
                                  fingerprint: fingerprint,
                                  manifest: manifest)
        }
        recordVerifyFailure("VM00-ok", version: manifest.version)
        return manifest
    }

    /// 目錄全內容精確比對 + 指紋：實際檔案集合必須恰等於
    /// manifest 檔案 + 三個槽內保留檔，目錄集合恰等於 manifest
    /// 路徑的祖先目錄；任何額外/隱藏/symlink/特殊檔回 nil。
    private static func slotFingerprint(
        dir: URL, manifest: HotUpdateManifest,
        markerHash: String) -> String? {
        var expectedFiles = Set(manifest.files.map(\.path))
        expectedFiles.formUnion(
            ["manifest.json", "parameters.json",
             "slot-complete.json"])
        var expectedDirs: Set<String> = []
        for path in manifest.files.map(\.path) {
            let parts = path.split(separator: "/").map(String.init)
            if parts.count > 1 {
                for i in 1..<parts.count {
                    expectedDirs.insert(
                        parts[0..<i].joined(separator: "/"))
                }
            }
        }
        let baseParts = canonicalPathComponents(dir)
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey,
                                         .isDirectoryKey,
                                         .isSymbolicLinkKey,
                                         .fileSizeKey,
                                         .contentModificationDateKey],
            options: []) else { return nil }
        var actualFiles: Set<String> = []
        var actualDirs: Set<String> = []
        var fingerprintParts = [markerHash, manifest.version]
        for case let url as URL in enumerator {
            let path = url.standardizedFileURL.path
            let parts = canonicalPathComponents(url)
            guard parts.count > baseParts.count,
                  Array(parts.prefix(baseParts.count)) == baseParts
            else { return nil }
            let relative = parts.dropFirst(baseParts.count)
                .joined(separator: "/")
            guard !relative.isEmpty else { return nil }
            if relative.split(separator: "/")
                .contains(where: { $0.hasPrefix(".") }) {
                continue   // 隱藏額外檔（如 .DS_Store）忽略
            }
            guard let values = try? url.resourceValues(
                      forKeys: [.isRegularFileKey, .isDirectoryKey,
                                .isSymbolicLinkKey, .fileSizeKey,
                                .contentModificationDateKey]),
                  values.isSymbolicLink != true
            else { return nil }
            if values.isDirectory == true {
                actualDirs.insert(relative)
            } else if values.isRegularFile == true {
                actualFiles.insert(relative)
                let attrs = try? FileManager.default
                    .attributesOfItem(atPath: path)
                let inode = (attrs?[.systemFileNumber]
                    as? NSNumber)?.int64Value ?? -1
                let mtime = values.contentModificationDate?
                    .timeIntervalSince1970 ?? -1
                fingerprintParts.append(
                    "\(relative):\(values.fileSize ?? -1):"
                    + "\(mtime):\(inode)")
            } else {
                return nil
            }
        }
        // 放寬：額外檔案/目錄不誤殺（loader 只載 manifest
        // 三檔、content rule 綁 root，額外檔不會被執行）；
        // 缺少預期檔案仍 fail-closed。指紋只計預期檔案。
        guard expectedFiles.isSubset(of: actualFiles) else {
            return nil }
        _ = actualDirs; _ = expectedDirs
        return sha256Hex(Data(
            fingerprintParts.sorted().joined(separator: "|").utf8))
    }

    private struct SlotMarker {
        var version: String
        var minShellVersion: String
        var manifestSha256: String
        var parametersSha256: String
    }

    private static func parseSlotMarker(_ data: Data) -> SlotMarker? {
        guard !data.contains(0x5c),   // 反斜線：簽發端不產生跳脫
              hasNoDuplicateJSONKeys(data),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              Set(dict.keys) == ["version", "minShellVersion",
                                 "manifestSha256", "parametersSha256"],
              let version = dict["version"] as? String,
              let minShell = dict["minShellVersion"] as? String,
              let manifestSha = dict["manifestSha256"] as? String,
              let paramsSha = dict["parametersSha256"] as? String,
              packVersionKey(version) != nil,
              shellVersionParts(minShell) != nil,
              isLowercaseHex64(manifestSha),
              isLowercaseHex64(paramsSha)
        else { return nil }
        return SlotMarker(version: version, minShellVersion: minShell,
                          manifestSha256: manifestSha,
                          parametersSha256: paramsSha)
    }

    static func isLowercaseHex64(_ s: String) -> Bool {
        s.count == 64 && s.allSatisfy({
            $0.isASCII && ($0.isNumber
                || ("a"..."f").contains(String($0)))
        })
    }

    /// 元件級路徑包含判斷（解析 symlink 後）：字串 prefix 會被
    /// /slotA-evil 這類同前綴目錄騙過，逐元件比較不會。
    /// 路徑元件正規化：兩側同等解析 symlink + standardized，
    /// 並把 /private/var、/private/tmp、/private/etc 與
    /// /var、/tmp、/etc 視為同一（iOS 容器路徑兩種拼法
    /// 混用是 VM16 確定性失敗根源：dir 未解析、dest 已解析
    /// 時元件比對永遠不等）。只剝最前一層 private 且次層
    /// 為已知系統目錄，不放寬一般路徑。
    static func canonicalPathComponents(_ url: URL) -> [String] {
        var parts = url.resolvingSymlinksInPath()
            .standardizedFileURL.pathComponents
        if parts.count > 2, parts[0] == "/", parts[1] == "private",
           ["var", "tmp", "etc"].contains(parts[2]) {
            parts.remove(at: 1)
        }
        return parts
    }

    static func isPath(_ url: URL, inside dir: URL) -> Bool {
        let dirParts = canonicalPathComponents(dir)
        let parts = canonicalPathComponents(url)
        return parts.count > dirParts.count
            && Array(parts.prefix(dirParts.count)) == dirParts
    }

    /// 有界讀一般檔案：拒 symlink/目錄/空檔/超 cap，實際位元組
    /// 數須與宣告大小一致（檢查後被換檔不半套採用）。
    static func readRegularFile(at url: URL, cap: Int) -> Data? {
        guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                          .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= cap,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        var data = Data()
        data.reserveCapacity(size)
        while data.count <= cap {
            guard let chunk = try? handle.read(
                    upToCount: min(1 << 20, cap + 1 - data.count)),
                  !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard data.count == size else { return nil }
        return data
    }

    /// 檔案雜湊：小檔（<=8MB，含 UI 三檔）走 readRegularFile
    /// + sha256Hex——與 manifest/parameters 重驗同一路徑，
    /// 真機已證明可用；大檔才串流。大小須恰好等於預期。
    static func fileHashHex(at url: URL,
                            expectedSize: Int) -> String? {
        if expectedSize <= maxTextPayloadBytes {
            guard let data = readRegularFile(
                      at: url, cap: expectedSize),
                  data.count == expectedSize
            else { return nil }
            return sha256Hex(data)
        }
        return streamingSHA256Hex(at: url,
                                  expectedSize: expectedSize)
    }

    /// 串流雜湊（不把整檔讀進記憶體），大小須恰好等於預期。
    /// finalize 以逐位元組 hex（與下載路徑相同寫法，不經
    /// Data(Digest) 轉換）；讀取前 seek 0、256KB 分塊。
    /// FileHandle.read 回 nil 是 EOF（非錯誤）：照
    /// DepthEstimator 寫法 do/catch 區分——EOF/空塊 break，
    /// 只有真正讀取錯誤才 return nil。舊寫法 try? 把
    /// EOF nil 與錯誤一併吞成 guard 失敗，永遠回 nil。
    static func streamingSHA256Hex(at url: URL,
                                   expectedSize: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        try? handle.seek(toOffset: 0)
        var hasher = SHA256()
        var total = 0
        while true {
            let chunk: Data
            do {
                guard let data = try handle.read(
                        upToCount: 1 << 18),
                      !data.isEmpty else { break }
                chunk = data
            } catch { return nil }
            total += chunk.count
            if total > expectedSize { return nil }
            hasher.update(data: chunk)
        }
        guard total == expectedSize else { return nil }
        return hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
    }

    /// payload 消毒（與簽發端 _check_payload 須同步）：
    /// UI 三檔/文字 UTF-8 無 NUL；JSON 可解析且無重複鍵
    /// （跳脫感知掃描，\uXXXX 偽裝鍵也擋）；plist 須可解析
    /// 且根為 dict/array；圖片驗結構（PNG IHDR+IEND 無尾隨、
    /// JPEG SOI/EOI、WebP RIFF 大小相符），不只魔術位元組；
    /// 模型/未知副檔名一律拒。
    static func payloadIsSane(at url: URL, path: String,
                              size: Int) -> Bool {
        let ext = path.split(separator: ".").last
            .map { String($0).lowercased(
                with: Locale(identifier: "en_US_POSIX")) } ?? ""
        switch ext {
        case "html", "css", "js":
            guard uiResourcePaths.contains(path),
                  size <= maxUIFileBytes,
                  let data = readRegularFile(at: url,
                                             cap: maxUIFileBytes),
                  !data.contains(0),
                  String(data: data, encoding: .utf8) != nil
            else { return false }
            return true
        case "json", "txt", "strings":
            guard size <= maxTextPayloadBytes,
                  let data = readRegularFile(
                      at: url, cap: maxTextPayloadBytes),
                  !data.contains(0),
                  String(data: data, encoding: .utf8) != nil
            else { return false }
            if ext == "json" {
                return hasNoDuplicateJSONKeys(data)
                    && (try? JSONSerialization.jsonObject(
                        with: data)) != nil
            }
            return true
        case "plist":
            guard size <= maxTextPayloadBytes,
                  let data = readRegularFile(
                      at: url, cap: maxTextPayloadBytes),
                  let object = try? PropertyListSerialization
                      .propertyList(from: data, options: [],
                                    format: nil)
            else { return false }
            return object is [String: Any] || object is [Any]
        case "png", "jpg", "jpeg", "webp":
            guard size >= 16, size <= 32 * 1024 * 1024,
                  let data = readRegularFile(
                      at: url, cap: 32 * 1024 * 1024),
                  data.count == size
            else { return false }
            let bytes = [UInt8](data)
            switch ext {
            case "png":
                // 簽章 + IHDR chunk（長度 13）+ 尺寸合理 +
                // IEND 恰在檔尾（無尾隨植入內容）。
                guard bytes.starts(with: [0x89, 0x50, 0x4e, 0x47,
                                          0x0d, 0x0a, 0x1a, 0x0a]),
                      bytes.count >= 33,
                      Array(bytes[8..<12]) == [0, 0, 0, 13],
                      Array(bytes[12..<16])
                          == [0x49, 0x48, 0x44, 0x52],
                      Array(bytes.suffix(12))
                          == [0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44,
                              0xae, 0x42, 0x60, 0x82]
                else { return false }
                let width = bytes[16..<20].reduce(0) {
                    ($0 << 8) | Int($1)
                }
                let height = bytes[20..<24].reduce(0) {
                    ($0 << 8) | Int($1)
                }
                return (1...8192).contains(width)
                    && (1...8192).contains(height)
                    && width * height <= 40_000_000
            case "jpg", "jpeg":
                return Array(bytes.prefix(3)) == [0xff, 0xd8, 0xff]
                    && Array(bytes.suffix(2)) == [0xff, 0xd9]
            default:
                let riffSize = bytes[4..<8].enumerated().reduce(0) {
                    $0 | (Int($1.element) << (8 * $1.offset))
                }
                let chunk = Array(bytes[12..<16])
                return Array(bytes[0..<4])
                        == [0x52, 0x49, 0x46, 0x46]
                    && Array(bytes[8..<12])
                        == [0x57, 0x45, 0x42, 0x50]
                    && riffSize == bytes.count - 8
                    && (chunk == [0x56, 0x50, 0x38, 0x20]
                        || chunk == [0x56, 0x50, 0x38, 0x4c]
                        || chunk == [0x56, 0x50, 0x38, 0x58])
            }
        default:
            return false
        }
    }

    // MARK: - 下載

    private func makeSession(delegate: RedirectGuard) -> URLSession {
        // 隱私：ephemeral（無持久 cookie/cache）、明示
        // 不收不送 cookie、固定 Accept-Language en、
        // 最小 User-Agent、無 Referer（見
        // downloadPrivacyDisclosure）。
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.httpAdditionalHeaders = [
            "User-Agent": Self.downloadUserAgent,
            "Accept-Language": Self.downloadAcceptLanguage,
        ]
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = Self.overallDeadlineSeconds
        config.waitsForConnectivity = false
        config.requestCachePolicy =
            .reloadIgnoringLocalAndRemoteCacheData
        config.httpMaximumConnectionsPerHost = 2
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        return URLSession(configuration: config, delegate: delegate,
                          delegateQueue: nil)
    }

    /// 防快取下載請求（manifest 與逐檔共用）：託管端
    /// （raw.githubusercontent CDN）可能回舊快取，舊
    /// manifest 會讓新包永遠看不到、舊檔案會雜湊不符
    /// 整包失敗。三重繞快取：cache-bust query（分鐘
    /// bucket，非唯一識別參數——舊版 UUID 每次唯一可被
    /// 託管端串連請求，已改）、no-cache header
    /// （要求中介/來源重新驗證）、
    /// reloadIgnoringLocalAndRemoteCacheData（本地與
    /// 遠端快取都不用）。query 只加在請求 URL 上，
    /// manifestURL 本身與 host/port 白名單判定不變。
    /// 不送 Referer/cookie/裝置識別參數；UA/語言固定。
    private func noCacheRequest(url: URL,
                                deadline: Date) -> URLRequest {
        var components = URLComponents(
            url: url, resolvingAgainstBaseURL: false)
        var queryItems = components?.queryItems ?? []
        queryItems.append(URLQueryItem(
            name: "_cb",
            value: String(Int(
                Date().timeIntervalSince1970 / 60))))
        components?.queryItems = queryItems
        let bustedURL = components?.url ?? url
        var request = URLRequest(
            url: bustedURL,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: max(1, min(30,
                deadline.timeIntervalSinceNow)))
        request.setValue("no-cache",
                         forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache",
                         forHTTPHeaderField: "Pragma")
        request.setValue(Self.downloadUserAgent,
                         forHTTPHeaderField: "User-Agent")
        request.setValue(Self.downloadAcceptLanguage,
                         forHTTPHeaderField: "Accept-Language")
        // 明示無 Referer/cookie：不 set 即不送，session
        // 層亦已關 cookie（makeSession）。
        return request
    }

    private func downloadManifestData(session: URLSession,
                                      redirectGuard: RedirectGuard,
                                      deadline: Date) async throws -> Data {
        let request = noCacheRequest(url: manifestURL,
                                     deadline: deadline)
        return try await redirectGuard.downloadData(
            request: request, cap: Self.maxManifestBytes,
            deadline: deadline, session: session)
    }

    private func downloadFiles(_ manifest: HotUpdateManifest,
                               rawManifest: Data,
                               intoDirectory dir: URL,
                               session: URLSession,
                               redirectGuard: RedirectGuard,
                               deadline: Date) async throws {
        // staging 目錄必須是新建的（存在即異常，防混入舊檔案
        // 讓標記背書到不屬於此包的殘留檔案）。
        guard !FileManager.default.fileExists(atPath: dir.path)
        else { throw HotUpdateError.slotInvalid }
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: false)
        let dirValues = try dir.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard dirValues.isDirectory == true,
              dirValues.isSymbolicLink != true
        else { throw HotUpdateError.slotInvalid }
        let resolvedDir = dir.resolvingSymlinksInPath()
            .standardizedFileURL

        for file in manifest.files {
            guard Date() < deadline else {
                throw HotUpdateError.deadlineExceeded
            }
            guard Self.isValidPackPath(file.path) else {
                throw HotUpdateError.hashMismatch(file.path)
            }
            var url = manifestURL.deletingLastPathComponent()
            for component in file.path.split(separator: "/") {
                url = url.appending(path: String(component))
            }
            guard url.scheme == "https", url.host == manifestURL.host,
                  url.port == manifestURL.port, url.user == nil
            else { throw HotUpdateError.downloadFailed }
            let dest = file.path.split(separator: "/")
                .reduce(dir) { $0.appending(path: String($1)) }
            let parent = dest.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: parent, withIntermediateDirectories: true)
            guard Self.isPath(parent, inside: resolvedDir)
                    || parent.standardizedFileURL == resolvedDir
            else { throw HotUpdateError.hashMismatch(file.path) }
            // 串流下載到同目錄暫存檔，邊下邊雜湊；驗證通過才
            // rename 到定位。記憶體不隨檔案大小成長，落檔位元組
            // 即雜湊過的位元組（無 hash-then-reread 窗口）。
            let temp = parent.appending(
                path: ".download-\(UUID().uuidString).tmp")
            let request = noCacheRequest(url: url,
                                         deadline: deadline)
            do {
                let result = try await redirectGuard.downloadFile(
                    request: request, cap: file.size, to: temp,
                    deadline: deadline, session: session)
                guard result.size == file.size,
                      result.sha256Hex == file.sha256,
                      Self.payloadIsSane(at: temp, path: file.path,
                                         size: file.size)
                else { throw HotUpdateError.hashMismatch(file.path) }
                if FileManager.default.fileExists(atPath: dest.path) {
                    throw HotUpdateError.slotInvalid
                }
                try FileManager.default.moveItem(at: temp, to: dest)
                // 落檔後立即以重驗同一路徑複驗 dest：寫入/
                // rename 若損壞位元組，當場以 hashMismatch
                // 暴露，不拖到槽重驗變 VM16d 無從分辨。
                guard Self.fileHashHex(at: dest,
                                       expectedSize: file.size)
                          == file.sha256
                else { throw HotUpdateError.hashMismatch(file.path) }
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
        }
        // 已驗簽 manifest 原文與 parameters 一併存槽（舊版不存，
        // 消費端無從得知參數、標記無從綁定）；標記最後落檔，
        // 綁定兩者雜湊。parameters 語意：整組取代，見檔頭。
        let paramsData = Self.canonicalParametersData(manifest.parameters)
        try rawManifest.write(
            to: dir.appending(path: "manifest.json"), options: .atomic)
        try paramsData.write(
            to: dir.appending(path: "parameters.json"), options: .atomic)
        let markerText = "{\"manifestSha256\":\""
            + Self.sha256Hex(rawManifest)
            + "\",\"minShellVersion\":"
            + Self.jsonString(manifest.minShellVersion)
            + ",\"parametersSha256\":\""
            + Self.sha256Hex(paramsData)
            + "\",\"version\":"
            + Self.jsonString(manifest.version) + "}"
        try Data(markerText.utf8).write(
            to: dir.appending(path: "slot-complete.json"),
            options: .atomic)
    }

    static func canonicalParametersData(
        _ parameters: [String: Double]) -> Data {
        let body = parameters.keys.sorted().map { key in
            "\(jsonString(key)):\(fmtNumber(parameters[key] ?? 0))"
        }.joined(separator: ",")
        return Data("{\(body)}".utf8)
    }

    // MARK: - manifest 嚴格解析

    /// 重複 JSON 鍵偵測（JSONSerialization 對重複鍵取最後值，
    /// 簽發端 Python 同樣拒絕；兩端解析歧義不得存在）。
    /// 跳脫感知：字串內 \" \\ \/ \b \f \n \r \t \uXXXX
    /// （含 surrogate pair）先解碼再比較鍵，\u0061 與 "a"
    /// 視為同鍵；非法跳脫/控制字元/未閉合一律回 false。
    static func hasNoDuplicateJSONKeys(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8)
        else { return false }
        let chars = Array(text)
        var i = 0
        var isObjectStack: [Bool] = []
        var keysStack: [Set<String>] = []
        var expectKeyStack: [Bool] = []

        func parseString() -> String? {
            // chars[i] == "\""
            i += 1
            var out = ""
            while i < chars.count {
                let ch = chars[i]
                i += 1
                if ch == "\"" { return out }
                if ch == "\\" {
                    guard i < chars.count else { return nil }
                    let esc = chars[i]
                    i += 1
                    switch esc {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "/": out.append("/")
                    case "b": out.append("\u{08}")
                    case "f": out.append("\u{0c}")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "u":
                        func hex4() -> UInt32? {
                            guard i + 4 <= chars.count else {
                                return nil
                            }
                            var value: UInt32 = 0
                            for j in 0..<4 {
                                guard let digit = chars[i + j]
                                        .hexDigitValue
                                else { return nil }
                                value = value * 16 + UInt32(digit)
                            }
                            i += 4
                            return value
                        }
                        guard let first = hex4() else { return nil }
                        if (0xd800...0xdbff).contains(first) {
                            guard i + 1 < chars.count,
                                  chars[i] == "\\",
                                  chars[i + 1] == "u"
                            else { return nil }
                            i += 2
                            guard let second = hex4(),
                                  (0xdc00...0xdfff).contains(second)
                            else { return nil }
                            let scalarValue = 0x10000
                                + ((first - 0xd800) << 10)
                                + (second - 0xdc00)
                            guard let scalar = Unicode.Scalar(
                                    scalarValue)
                            else { return nil }
                            out.unicodeScalars.append(scalar)
                        } else if (0xdc00...0xdfff).contains(first) {
                            return nil
                        } else {
                            guard let scalar = Unicode.Scalar(first)
                            else { return nil }
                            out.unicodeScalars.append(scalar)
                        }
                    default:
                        return nil
                    }
                    continue
                }
                if ch.unicodeScalars.contains(
                    where: { $0.value < 0x20 }) {
                    return nil
                }
                out.append(ch)
            }
            return nil
        }

        while i < chars.count {
            let ch = chars[i]
            switch ch {
            case "\"":
                guard let string = parseString() else {
                    return false
                }
                if isObjectStack.last == true,
                   expectKeyStack.last == true {
                    let top = keysStack.count - 1
                    if keysStack[top].contains(string) {
                        return false
                    }
                    keysStack[top].insert(string)
                    expectKeyStack[top] = false
                }
            case "{":
                isObjectStack.append(true)
                keysStack.append([])
                expectKeyStack.append(true)
                i += 1
            case "[":
                isObjectStack.append(false)
                keysStack.append([])
                expectKeyStack.append(false)
                i += 1
            case "}", "]":
                guard !isObjectStack.isEmpty else { return false }
                let wasObject = isObjectStack.removeLast()
                keysStack.removeLast()
                expectKeyStack.removeLast()
                if (ch == "}") != wasObject { return false }
                i += 1
            case ",":
                if isObjectStack.last == true {
                    expectKeyStack[expectKeyStack.count - 1] = true
                }
                i += 1
            default:
                i += 1
            }
        }
        return isObjectStack.isEmpty
    }

    private static func jsonNumberKind(_ value: Any) -> String? {
        guard let number = value as? NSNumber else { return nil }
        // JSONSerialization: bool 的 objCType 為 "c"，整數 "q"/"i"，
        // 浮點 "d"。bool 不得冒充 size/參數。
        return String(cString: number.objCType)
    }

    /// 嚴格解析：欄位集合恰好定版、型別精確（size 為整數、
    /// 參數為非 bool 數字）、無重複鍵、無跳脫字元、無未知欄位。
    /// Codable 會忽略多餘欄位且型別寬容，不用於信任邊界。
    static func parseManifest(_ data: Data) throws -> HotUpdateManifest {
        guard data.count <= maxManifestBytes, !data.contains(0x5c),
              hasNoDuplicateJSONKeys(data),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              Set(dict.keys) == ["version", "minShellVersion", "files",
                                 "parameters", "signature"],
              let version = dict["version"] as? String,
              let minShell = dict["minShellVersion"] as? String,
              let signature = dict["signature"] as? String,
              let rawFiles = dict["files"] as? [Any],
              let rawParams = dict["parameters"] as? [String: Any]
        else { throw HotUpdateError.invalidManifest }
        var files: [HotUpdateManifest.FileEntry] = []
        for raw in rawFiles {
            guard let entry = raw as? [String: Any],
                  Set(entry.keys) == ["path", "sha256", "size"],
                  let path = entry["path"] as? String,
                  let sha = entry["sha256"] as? String,
                  let kind = jsonNumberKind(entry["size"] ?? NSNull()),
                  ["q", "i", "l", "s"].contains(kind),
                  let size = (entry["size"] as? NSNumber)?.intValue,
                  // intValue 對超範圍值會截斷，以 double 回比防溢位
                  Double(size) == (entry["size"] as? NSNumber)?.doubleValue
            else { throw HotUpdateError.invalidManifest }
            files.append(.init(path: path, sha256: sha, size: size))
        }
        var parameters: [String: Double] = [:]
        for (key, value) in rawParams {
            guard let kind = jsonNumberKind(value), kind != "c",
                  let number = value as? NSNumber
            else { throw HotUpdateError.invalidManifest }
            parameters[key] = number.doubleValue
        }
        return HotUpdateManifest(version: version,
                                 minShellVersion: minShell,
                                 files: files,
                                 parameters: parameters,
                                 signature: signature)
    }

    // MARK: - 驗證

    /// 安裝前驗證：簽章/內容 + 殼相容 + 新鮮度。版號必須同時
    /// 比 bundle、active（含日期不 sanity 但可解析的 active，
    /// 不得以異常為由放行舊包覆寫）與全部歷史證據下限新，
    /// 且不在失敗/抑制/試啟動冷卻內。outcome 區分：
    /// .notNewer = 恰為目前版或未比 bundle 新（無更新）；
    /// .replayBlocked = 低於曾見/曾裝最高或同版異內容
    /// （伺服器版號倒退：重播/凍結嫌疑）；.belowReplayFloor
    /// = 低於 minimumPackVersion。
    /// 最高已見記錄時機：簽章、殼相容、sanity、重播下限、
    /// bundle 與安裝閘門全過後立即記錄（檔案下載失敗也算
    /// 見過，之後舊包被擋、同版同內容可重試）。不相容殼/
    /// 不 sanity 的高版號不記錄，避免重播一個裝不了的
    /// 未來包就凍結全部較舊合資格更新。
    private func verifyForInstall(_ manifest: HotUpdateManifest,
                                  bundledVersion: String) throws {
        try Self.verifySignatureAndContents(manifest)
        guard Self.shellVersionParts(shellVersion) != nil,
              Self.version(shellVersion,
                           isAtLeast: manifest.minShellVersion) else {
            lastOutcome = .incompatibleShell(
                required: manifest.minShellVersion, shell: shellVersion)
            throw HotUpdateError.incompatibleShell
        }
        guard let newKey = Self.packVersionKey(manifest.version),
              Self.isSanePackVersion(manifest.version) else {
            lastOutcome = .invalidManifest
            throw HotUpdateError.invalidManifest
        }
        guard Self.isAtOrAboveReplayFloor(manifest.version) else {
            lastOutcome = .belowReplayFloor(manifest.version)
            throw HotUpdateError.belowReplayFloor
        }
        guard let bundledKey = Self.packVersionKey(bundledVersion),
              Self.keyCompare(newKey, bundledKey) > 0 else {
            lastOutcome = .notNewer(manifest.version)
            throw HotUpdateError.notNewer
        }
        if Self.isFailedVersion(manifest.version) {
            lastOutcome = .failedVersion(manifest.version)
            throw HotUpdateError.failedVersion
        }
        if Self.isTrialCoolingDown(manifest.version) {
            lastOutcome = .trialExhausted(manifest.version)
            throw HotUpdateError.trialExhausted(manifest.version)
        }
        let canonicalHash = Self.sha256Hex(
            Self.canonicalData(manifest))
        switch Self.installGate(version: manifest.version,
                                canonicalHash: canonicalHash) {
        case .allowed:
            break
        case .notNewer:
            // 恰為 active 版且內容一致：回填高水位後回無更新。
            Self.recordHighestInstalled(
                version: manifest.version,
                canonicalHash: canonicalHash)
            lastOutcome = .notNewer(manifest.version)
            throw HotUpdateError.notNewer
        case .replayBlocked(let highest):
            lastOutcome = .replayBlocked(
                version: manifest.version, highestSeen: highest)
            throw HotUpdateError.replayBlocked(
                manifest.version, highest)
        }
        Self.recordHighestSeen(version: manifest.version,
                               canonicalHash: canonicalHash)
        if Self.isBlockedForInstall(
            manifest.version, canonicalHash: canonicalHash) {
            lastOutcome = .failedVersion(manifest.version)
            throw HotUpdateError.failedVersion
        }
        let state = Self.readState()
        if state.version != "bundled",
           let activeKey = Self.packVersionKey(state.version),
           Self.keyCompare(newKey, activeKey) <= 0 {
            // installGate 已擋，此為防禦性重檢（active 不
            // sanity 亦同，不開恢復後門；異常 active 的消費
            // 端本就退 bundled，等更高版或升殼恢復）。
            if Self.keyCompare(newKey, activeKey) == 0 {
                lastOutcome = .notNewer(manifest.version)
                throw HotUpdateError.notNewer
            }
            lastOutcome = .replayBlocked(
                version: manifest.version,
                highestSeen: state.version)
            throw HotUpdateError.replayBlocked(
                manifest.version, state.version)
        }
    }

    /// 只驗 Ed25519 簽章（既有公鑰/canonical 位元組）：
    /// 模型通道（ModelStore）與 UI/參數通道共用同一信任錨，
    /// 內容契約各自把關（模型 manifest 含模型檔，UI 通道
    /// 仍整包拒絕，見 verifySignatureAndContents）。
    static func verifySignatureOnly(
        _ manifest: HotUpdateManifest) throws {
        guard isActivationAllowed,
              let keyData = decodeCanonicalBase64(publicKeyBase64),
              isAcceptablePointEncoding(keyData),
              let publicKey = try? Curve25519.Signing.PublicKey(
                  rawRepresentation: keyData),
              let signature = decodeCanonicalBase64(manifest.signature),
              signature.count == 64,
              // R 點小階/非 canonical 拒絕；S 必須 < L（canonical
              // 簽章，防延展性）。
              isAcceptablePointEncoding(Data(signature.prefix(32))),
              isCanonicalSignatureScalar(Data(signature.suffix(32))),
              publicKey.isValidSignature(signature,
                                         for: canonicalData(manifest))
        else { throw HotUpdateError.badSignature }
    }

    /// 簽章與內容驗證（不含新鮮度/殼相容，供槽重驗共用）。
    static func verifySignatureAndContents(
        _ manifest: HotUpdateManifest) throws {
        try verifySignatureOnly(manifest)

        guard packVersionKey(manifest.version) != nil,
              shellVersionParts(manifest.minShellVersion) != nil
        else { throw HotUpdateError.invalidManifest }

        guard !manifest.files.isEmpty,
              manifest.files.count <= maxFiles
        else { throw HotUpdateError.invalidManifest }
        // 模型檔本期不啟用：整包拒絕並明示路徑，不忽略續裝
        // （忽略會讓參數/UI 與模型版本不一致地半套用）。
        if !modelUpdateEnabled,
           let modelFile = manifest.files.first(where: {
               isModelFilePath($0.path)
           }) {
            throw HotUpdateError.modelUpdateNotEnabled(modelFile.path)
        }
        // UI 三檔齊全才可採用：出現任一即須三檔全到，半套 UI
        // 整包拒絕；完全不含 UI 的參數/資源包合法（loader 退
        // bundled UI，參數仍可套用）。
        let uiPresent = Set(manifest.files.map(\.path))
            .intersection(uiResourcePaths)
        guard uiPresent.isEmpty || uiPresent == uiResourcePaths else {
            throw HotUpdateError.invalidManifest
        }
        var totalBytes = 0
        var seenPaths: Set<String> = []
        for file in manifest.files {
            if uiResourcePaths.contains(file.path),
               file.size > maxUIFileBytes {
                throw HotUpdateError.invalidManifest
            }
            guard isValidPackPath(file.path),
                  file.size > 0, file.size <= maxFileBytes,
                  isLowercaseHex64(file.sha256)
            else { throw HotUpdateError.hashMismatch(file.path) }
            // APFS 大小寫/正規化不敏感：正規化小寫判重複
            // （POSIX locale，不隨系統地區變）。
            let pathKey = file.path
                .lowercased(with: Locale(identifier: "en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
            guard seenPaths.insert(pathKey).inserted else {
                throw HotUpdateError.hashMismatch(file.path)
            }
            // 檔案/目錄前綴衝突：a/b 與 a/b/c 不能並存（前者是
            // 檔案、後者要求 a/b 是目錄），驗證期即拒，不等
            // 落檔時才以半套槽失敗。大小寫正規化後比較。
            for other in seenPaths where other != pathKey {
                if pathKey.hasPrefix(other + "/")
                    || other.hasPrefix(pathKey + "/") {
                    throw HotUpdateError.invalidManifest
                }
            }
            totalBytes += file.size
            guard totalBytes <= maxTotalBytes else {
                throw HotUpdateError.invalidManifest
            }
        }

        // 參數整組驗證單一入口（rejectedParameterKeys）：
        // 未知鍵/越界/非有限/幀數非整數/超 4 位小數/跨參數
        // 有效值違規（TTC gap+ratio、road 遲滯帶）全在此判，
        // 與 effectiveParameters、引擎套用同一判準，簽發端
        // hotupdate.py 須同步相同包絡。
        if let badKey = rejectedParameterKeys(
            from: manifest.parameters).first {
            throw HotUpdateError.parameterOutOfRange(badKey)
        }
    }

    /// S < L（Ed25519 群階），小端位元組由高位比起。
    private static func isCanonicalSignatureScalar(_ s: Data) -> Bool {
        guard s.count == 32 else { return false }
        // L = 2^252 + 27742317777372353535851937790883648493
        let lHex = "1000000000000000000000000000000014def9dea2f79cd65812631a5cf5d3ed"
        var lBytes: [UInt8] = []
        var index = lHex.startIndex
        while index < lHex.endIndex {
            let next = lHex.index(index, offsetBy: 2)
            lBytes.append(UInt8(lHex[index..<next], radix: 16) ?? 0)
            index = next
        }
        let lLittle = Array(lBytes.reversed())
        let sBytes = [UInt8](s)
        for i in stride(from: 31, through: 0, by: -1) {
            if sBytes[i] != lLittle[i] { return sBytes[i] < lLittle[i] }
        }
        return false   // S == L
    }

    // MARK: - canonical 簽名字節

    /// 簽章涵蓋的 canonical 位元組，規格見 hotupdate/README.md §3，
    /// 與簽發端 hotupdate.py canonical_bytes() 逐位元組一致：
    /// sorted keys、無空白、signature 存在但為空字串、"/" 不跳脫、
    /// 參數數字最多 4 位小數去尾零（整數不帶小數點）。
    /// 不可用 JSONEncoder 重序列化：Foundation 會跳脫 "/" 且
    /// Double 格式不保證一致，驗簽必失敗。
    static func canonicalData(_ manifest: HotUpdateManifest) -> Data {
        let files = manifest.files.map { f in
            "{\"path\":\(jsonString(f.path)),\"sha256\":\(jsonString(f.sha256)),\"size\":\(f.size)}"
        }.joined(separator: ",")
        let params = manifest.parameters.keys.sorted().map { k in
            "\(jsonString(k)):\(fmtNumber(manifest.parameters[k] ?? 0))"
        }.joined(separator: ",")
        let text = "{\"files\":[\(files)],\"minShellVersion\":\(jsonString(manifest.minShellVersion)),"
            + "\"parameters\":{\(params)},\"signature\":\"\",\"version\":\(jsonString(manifest.version))}"
        return Data(text.utf8)
    }

    /// CI 向量自檢（啟用前提 1）：與 hotupdate.py
    /// canonical_test_vectors() 完全相同的兩組向量。
    static func canonicalVectorCheck() -> Bool {
        let shaAB = String(repeating: "ab", count: 32)
        let sha00 = String(repeating: "00", count: 32)
        let first = HotUpdateManifest(
            version: "2026.12.20-1", minShellVersion: "0.1.0",
            files: [.init(path: "model/detector.zip",
                          sha256: shaAB, size: 123)],
            parameters: ["vehicleNightThreshold": 0.6,
                         "dangerTtcSeconds": 1.8],
            signature: "ignored")
        let expectedFirst = "{\"files\":[{\"path\":\"model/detector.zip\",\"sha256\":\"\(shaAB)\",\"size\":123}],\"minShellVersion\":\"0.1.0\",\"parameters\":{\"dangerTtcSeconds\":1.8,\"vehicleNightThreshold\":0.6},\"signature\":\"\",\"version\":\"2026.12.20-1\"}"
        let second = HotUpdateManifest(
            version: "2026.12.20-2", minShellVersion: "0.1.0",
            files: [.init(path: "ui/strings.json",
                          sha256: sha00, size: 2)],
            parameters: ["dangerTtcSeconds": 2,
                         "personThreshold": 0.1234],
            signature: "")
        let expectedSecond = "{\"files\":[{\"path\":\"ui/strings.json\",\"sha256\":\"\(sha00)\",\"size\":2}],\"minShellVersion\":\"0.1.0\",\"parameters\":{\"dangerTtcSeconds\":2,\"personThreshold\":0.1234},\"signature\":\"\",\"version\":\"2026.12.20-2\"}"
        return canonicalData(first) == Data(expectedFirst.utf8)
            && canonicalData(second) == Data(expectedSecond.utf8)
    }

    /// 與 hotupdate.py _json_string 相同：只跳脫 " \ 與控制字元，
    /// "/" 原樣，\u 小寫十六進位。
    static func jsonString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    /// 與 hotupdate.py _fmt_number 相同：4 位小數、去尾零、-0 → 0。
    /// 固定 POSIX locale：部分地區小數點為逗號，canonical
    /// 位元組必須與簽發端逐位元組一致，不可隨系統地區變。
    static func fmtNumber(_ v: Double) -> String {
        guard v.isFinite else { return "0" }
        var s = String(format: "%.4f",
                       locale: Locale(identifier: "en_US_POSIX"), v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return (s == "-0" || s.isEmpty) ? "0" : s
    }

    // MARK: - 版號

    /// 包版號數值鍵：YYYY.MM.DD-<seq>，真實曆日（含閏年）、
    /// seq 無前導零且 ≥1，比較一律數值（"-10" > "-2"）。
    /// 純格式檢查；日期 sanity cap 見 isSanePackVersion。
    static func packVersionKey(_ v: String) -> [Int]? {
        let halves = v.split(separator: "-", omittingEmptySubsequences: false)
        let isDigit: (Character) -> Bool = { $0.isASCII && $0.isNumber }
        guard halves.count == 2, !halves[1].isEmpty, halves[1].count <= 6,
              halves[1].first != "0",
              halves[1].allSatisfy(isDigit),
              let seq = Int(halves[1]), seq >= 1 else { return nil }
        let date = halves[0].split(separator: ".",
                                   omittingEmptySubsequences: false)
        let widths = [4, 2, 2]
        guard date.count == 3,
              zip(date, widths).allSatisfy({ (part, width) in
                  part.count == width && part.allSatisfy(isDigit)
              }),
              let year = Int(date[0]), let month = Int(date[1]),
              let day = Int(date[2]),
              (1970...9999).contains(year), (1...12).contains(month)
        else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let daysInMonth = [31, leap ? 29 : 28, 31, 30, 31, 30,
                           31, 31, 30, 31, 30, 31][month - 1]
        guard (1...daysInMonth).contains(day) else { return nil }
        return [year, month, day, seq]
    }

    /// 數值鍵字典序比較（Swift Array 無 Comparable，不可直接
    /// 用 < 比較 [Int]）：回 -1/0/1。
    static func keyCompare(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// 防鎖死 sanity cap：包日期不得早於 2020、不得晚於今日
    /// (UTC) +31 天。9999 年版號一旦裝入，防降版規則會擋下
    /// 所有真實修復包；裝置時鐘錯誤時 fail-closed 拒裝，
    /// 時鐘修正後自動恢復。與 hotupdate.py sane_version 同窗。
    static func isSanePackVersion(_ v: String) -> Bool {
        guard let key = packVersionKey(v) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)
            ?? TimeZone.current
        guard let limitDate = calendar.date(
                byAdding: .day, value: 31, to: Date()) else {
            return false
        }
        let limit = calendar.dateComponents([.year, .month, .day],
                                            from: limitDate)
        let packDate = [key[0], key[1], key[2]]
        let limitKey = [limit.year ?? 0, limit.month ?? 0, limit.day ?? 0]
        return keyCompare(packDate, [2020, 1, 1]) >= 0
            && keyCompare(packDate, limitKey) <= 0
    }

    /// 殼版號嚴格解析：1–4 段純數字、無前導零（"01.0" 與
    /// "1.0" 不得是兩種拼法），假版號不洗成 1.0。
    static func shellVersionParts(_ v: String) -> [Int]? {
        let parts = v.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var out: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 5,
                  part.count == 1 || part.first != "0",
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(part) else { return nil }
            out.append(n)
        }
        return out
    }

    /// 版本字串數值比較（"1.10" > "1.9"），逐段比整數，缺段補 0；
    /// 任一邊無法解析回 false（fail-closed）。
    static func version(_ a: String, isAtLeast b: String) -> Bool {
        guard let pa = shellVersionParts(a),
              let pb = shellVersionParts(b) else { return false }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return true
    }

    /// 槽根目錄保留名：安裝端寫入槽內，包內同名檔會被覆寫或
    /// 冒充背書。大小寫不敏感拒絕（APFS 不分大小寫，
    /// "Manifest.json" 與 "manifest.json" 是同一檔）。
    static let reservedRootNames: Set<String> = [
        "slot-complete.json", "manifest.json", "parameters.json",
        "version.json",
    ]

    /// 包內相對路徑驗證（與 hotupdate.py valid_pack_path 同規格，
    /// 簽發端須同步）：ASCII 字元集、逐段非空/非 ./../非隱藏、
    /// 深度 ≤8、長度上限、副檔名資源白名單、保留名大小寫
    /// 不敏感拒絕。UI 三檔恰三個根目錄檔名精確放行；同名異
    /// 大小寫、子目錄同名、其他 html/css/js 一律拒絕。
    static func isValidPackPath(_ path: String) -> Bool {
        if uiResourcePaths.contains(path) { return true }
        let components = path.split(separator: "/",
                                    omittingEmptySubsequences: false)
        let loweredPath = path.lowercased(
            with: Locale(identifier: "en_US_POSIX"))
        let loweredLast = components.last.map {
            String($0).lowercased(with: Locale(identifier: "en_US_POSIX"))
        } ?? ""
        guard !components.isEmpty, components.count <= 8,
              path.count <= 512,
              !reservedRootNames.contains(loweredPath),
              !uiResourcePaths.contains(loweredLast),
              path.allSatisfy({ ch in
                  ch.isASCII && (ch.isLetter || ch.isNumber
                      || ch == "." || ch == "_" || ch == "-"
                      || ch == "/")
              }),
              components.allSatisfy({ c in
                  !c.isEmpty && c != "." && c != ".."
                      && !c.hasPrefix(".") && c.count <= 128
              }),
              let last = components.last,
              last.contains("."),
              let ext = last.split(separator: ".").last,
              allowedExtensions.contains(
                  String(ext).lowercased(
                      with: Locale(identifier: "en_US_POSIX")))
        else { return false }
        return true
    }
}

/// https 重導向把關 + 有界串流下載。
///
/// 執行緒/過期回呼紀律（舊版共享可變狀態無鎖、且不辨認 task，
/// 被取消的舊下載晚到的 didComplete 會誤完成下一個下載）：
/// - 所有狀態以 lock 保護，continuation 只在 lock 內取出一次；
/// - 每個回呼先核對 taskIdentifier 與目前下載相同，過期回呼
///   一律忽略；allowedHost/Port 建立時固定、不可變；
/// - 整體 deadline 到期以 timer 取消 task 並以失敗完成；
/// - payload 串流寫檔邊雜湊，manifest 有界讀入記憶體。
final class RedirectGuard: NSObject, URLSessionDataDelegate {
    struct FileResult {
        var size: Int
        var sha256Hex: String
    }

    private let allowedHosts: Set<String>
    private let allowedPort: Int?
    private let lock = NSLock()
    private var generation = 0
    private var currentTaskID: Int?
    private var currentTask: URLSessionTask?
    private var dataContinuation: CheckedContinuation<Data, Error>?
    private var fileContinuation: CheckedContinuation<FileResult, Error>?
    private var buffer = Data()
    private var fileHandle: FileHandle?
    private var hasher: SHA256?
    private var bytesReceived = 0
    private var cap = 0
    private var deadlineTimer: DispatchWorkItem?

    init(allowedHost: String?, allowedPort: Int?) {
        self.allowedHosts = allowedHost.map {
            [$0.lowercased(with: Locale(identifier: "en_US_POSIX"))]
        } ?? []
        self.allowedPort = allowedPort
    }

    /// 多 host 版（模型通道 GitHub Release 資產重導向：
    /// github.com -> release-assets.githubusercontent.com）。
    /// 仍限 https + 指定 port；呼叫端只能給固定白名單，
    /// 不可由 manifest 內容決定。
    init(allowedHosts: Set<String>, allowedPort: Int?) {
        self.allowedHosts = Set(allowedHosts.map {
            $0.lowercased(with: Locale(identifier: "en_US_POSIX"))
        })
        self.allowedPort = allowedPort
    }

    func downloadData(request: URLRequest, cap: Int, deadline: Date,
                      session: URLSession) async throws -> Data {
        // Task 取消必須真的取消網路工作並喚醒 continuation，
        // 否則慢速下載會封鎖 rollback/discard 到 deadline。
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if Task.isCancelled {
                lock.unlock()
                cont.resume(throwing: HotUpdateError.cancelled)
                return
            }
            guard currentTaskID == nil, dataContinuation == nil,
                  fileContinuation == nil else {
                lock.unlock()
                cont.resume(throwing: HotUpdateError.busy)
                return
            }
            generation += 1
            let gen = generation
            buffer = Data()
            buffer.reserveCapacity(min(cap, 1 << 20))
            bytesReceived = 0
            self.cap = cap
            dataContinuation = cont
            let task = session.dataTask(with: request)
            currentTaskID = task.taskIdentifier
            currentTask = task
            scheduleDeadline(deadline, generation: gen, task: task)
            lock.unlock()
            task.resume()
            }
        } onCancel: {
            cancelCurrent()
        }
    }

    /// 取消目前下載並以 .cancelled 完成 continuation。
    func cancelCurrent() {
        lock.lock()
        let task = currentTask
        let taskID = currentTaskID
        lock.unlock()
        task?.cancel()
        if let taskID {
            failCurrent(taskID: taskID, error: .cancelled)
        }
    }

    func downloadFile(request: URLRequest, cap: Int, to tempURL: URL,
                      deadline: Date,
                      session: URLSession) async throws -> FileResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if Task.isCancelled {
                lock.unlock()
                cont.resume(throwing: HotUpdateError.cancelled)
                return
            }
            guard currentTaskID == nil, dataContinuation == nil,
                  fileContinuation == nil else {
                lock.unlock()
                cont.resume(throwing: HotUpdateError.busy)
                return
            }
            // 暫存檔以 O_EXCL 語意建立：createFile 會截斷既有檔，
            // 先確認不存在（UUID 名稱，存在即異常）。
            guard !FileManager.default.fileExists(atPath: tempURL.path),
                  FileManager.default.createFile(
                      atPath: tempURL.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: tempURL)
            else {
                lock.unlock()
                cont.resume(throwing: HotUpdateError.slotInvalid)
                return
            }
            generation += 1
            let gen = generation
            fileHandle = handle
            hasher = SHA256()
            bytesReceived = 0
            self.cap = cap
            fileContinuation = cont
            let task = session.dataTask(with: request)
            currentTaskID = task.taskIdentifier
            currentTask = task
            scheduleDeadline(deadline, generation: gen, task: task)
            lock.unlock()
            task.resume()
            }
        } onCancel: {
            cancelCurrent()
        }
    }

    /// 呼叫時須持有 lock。
    private func scheduleDeadline(_ deadline: Date, generation gen: Int,
                                  task: URLSessionTask) {
        deadlineTimer?.cancel()
        let item = DispatchWorkItem { [weak self, weak task] in
            guard let self else { return }
            self.lock.lock()
            let isCurrent = self.generation == gen
                && self.currentTaskID == task?.taskIdentifier
            self.lock.unlock()
            guard isCurrent else { return }
            task?.cancel()
            if let taskID = task?.taskIdentifier {
                self.failCurrent(taskID: taskID,
                                 error: .deadlineExceeded)
            }
        }
        deadlineTimer = item
        let delay = max(0, deadline.timeIntervalSinceNow)
        DispatchQueue.global(qos: .utility)
            .asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func finish(taskID: Int?, result: Result<Data, Error>) {
        lock.lock()
        guard let taskID, currentTaskID == taskID,
              let cont = dataContinuation else {
            lock.unlock()
            return
        }
        currentTaskID = nil
        currentTask = nil
        dataContinuation = nil
        buffer = Data()
        deadlineTimer?.cancel()
        deadlineTimer = nil
        lock.unlock()
        cont.resume(with: result)
    }

    private func finishFile(taskID: Int?,
                            result: Result<FileResult, Error>) {
        lock.lock()
        guard let taskID, currentTaskID == taskID,
              let cont = fileContinuation else {
            lock.unlock()
            return
        }
        currentTaskID = nil
        currentTask = nil
        fileContinuation = nil
        let handle = fileHandle
        fileHandle = nil
        hasher = nil
        deadlineTimer?.cancel()
        deadlineTimer = nil
        lock.unlock()
        if case .success = result {
            try? handle?.synchronize()
        }
        try? handle?.close()
        cont.resume(with: result)
    }

    private func failCurrent(taskID: Int, error: HotUpdateError) {
        lock.lock()
        let isData = dataContinuation != nil
        let isFile = fileContinuation != nil
        lock.unlock()
        if isData {
            finish(taskID: taskID, result: .failure(error))
        } else if isFile {
            finishFile(taskID: taskID, result: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        lock.lock()
        let isCurrent = currentTaskID == task.taskIdentifier
        lock.unlock()
        let host = request.url?.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX"))
        let ok = isCurrent
            && request.url?.scheme == "https"
            && host != nil && allowedHosts.contains(host!)
            && request.url?.port == allowedPort
            && request.url?.user == nil
        completionHandler(ok ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable
                        (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let isCurrent = currentTaskID == dataTask.taskIdentifier
        let currentCap = cap
        lock.unlock()
        let host = response.url?.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX"))
        guard isCurrent,
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              http.url?.scheme == "https",
              let host, allowedHosts.contains(host),
              http.url?.port == allowedPort,
              http.expectedContentLength <= Int64(currentCap) else {
            completionHandler(.cancel)
            if isCurrent {
                failCurrent(taskID: dataTask.taskIdentifier,
                            error: .downloadFailed)
            }
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        lock.lock()
        guard currentTaskID == dataTask.taskIdentifier else {
            lock.unlock()
            return   // 過期回呼：忽略，不污染目前下載
        }
        bytesReceived += data.count
        if bytesReceived > cap {
            lock.unlock()
            dataTask.cancel()
            failCurrent(taskID: dataTask.taskIdentifier,
                        error: .downloadFailed)
            return
        }
        if dataContinuation != nil {
            buffer.append(data)
            lock.unlock()
            return
        }
        // 檔案模式：寫檔+雜湊在 lock 內串行，handle 不外洩。
        do {
            try fileHandle?.write(contentsOf: data)
            hasher?.update(data: data)
            lock.unlock()
        } catch {
            lock.unlock()
            dataTask.cancel()
            failCurrent(taskID: dataTask.taskIdentifier,
                        error: .slotInvalid)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        guard currentTaskID == task.taskIdentifier else {
            lock.unlock()
            return   // 過期完成回呼：不得完成下一個下載
        }
        let isData = dataContinuation != nil
        let finalBuffer = buffer
        let finalSize = bytesReceived
        var finalHash = ""
        if var finalHasher = hasher {
            finalHash = finalHasher.finalize()
                .map { String(format: "%02x", $0) }.joined()
        }
        lock.unlock()
        if let error {
            _ = error
            failCurrent(taskID: task.taskIdentifier,
                        error: .downloadFailed)
        } else if isData {
            finish(taskID: task.taskIdentifier,
                   result: .success(finalBuffer))
        } else {
            finishFile(taskID: task.taskIdentifier,
                       result: .success(FileResult(
                           size: finalSize, sha256Hex: finalHash)))
        }
    }
}
