import Foundation
import os
import UIKit

/// 模型下載式（與 UI/參數熱更新分開的模型通道）：
/// 首次連網下載雙模型到 Application Support/Models/<version>/，
/// 之後離線直接用下載版；bundle 內建模型永遠保留作備援
/// （下載版缺失/損壞/載入 smoke 失敗時 WarningEngine 退回
/// bundled，絕不因下載失敗變成無模型）。換模型 = 發新版
/// model manifest，不必重簽殼；UI 熱更新包仍不含模型
/// （HotUpdater.modelUpdateEnabled=false 不變，兩通道不混，
/// 避免 UI 試啟動健康確認連帶背書未 smoke 的模型）。
///
/// manifest 格式與熱更新完全相同（HotUpdateManifest：
/// version/minShellVersion/files/parameters/signature，
/// canonical 簽名字節同一規格），簽章用既有 hotupdate
/// Ed25519 公鑰（HotUpdater.publicKeyBase64），逐檔
/// SHA-256 + size。差別只在內容契約：files 恰為雙模型
/// .mlpackage 的 6 個檔案（見 expectedPaths）、parameters
/// 必須為空。打包工具：hotupdate/model_pack.py。
///
/// 託管：預設指向公開 dist repo 的 GitHub Release 資產
/// （原 repo Howard4995/pedestrian-alert-ios 為 private，
/// 其 release 資產未登入抓不到，故模型與 manifest 放公開
/// dist repo，原始碼維持 private）。Release 資產名不能含
/// "/"，故下載檔名為路徑把 "/" 換 "__" 的扁平名
/// （assetName(for:)），manifest 與資產同 release。
/// releases/latest/download/ 會 302 到 tag 再 302 到
/// release-assets.githubusercontent.com，RedirectGuard
/// 因此對 github.com manifest 額外放行該資產 host
/// （仍限 https；簽章+雜湊才是信任根，host 白名單只是
/// 防重導向去私網/任意站）。URL 可設定：UserDefaults
/// "modelStore.manifestURL" > Info.plist "ModelManifestURL"
/// > 預設；設定值不合 HotUpdater.isAllowedManifestURL
/// 一律 fail-closed 不下載，不偷偷退回預設來源。
///
/// 防降版：重播下限（floor）= max（最高已見、active、
/// previous、failed 最大值、pending、Models/ 下版號目錄），
/// 低於 floor 的 manifest 重播一律拒絕；等於 floor 只在
/// canonical 雜湊有既有綁定（最高已見/active/previous
/// 雜湊）且相符時允許同版修復，同版異內容拒絕（須升
/// 版號）。最高已見在簽章/殼相容/下限全過即記錄，下載
/// 失敗也算見過。安裝保留目前版 + 上一版兩份，active
/// 損壞時先退上一版下載版，再退 bundled。最高已見記錄
/// 損壞，或遺失但仍有任一歷史證據（active/previous/
/// pending/failed 非空、或 Models/ 下有版號目錄）一律
/// fail-closed：離線不選下載版、線上不下載（連 manifest
/// 都不抓）不寫高水位，不把遺失當「從未見過」洗白舊包。
///
/// 健康確認（P0）：雜湊/簽章只證明檔案完整，不證明
/// CoreML 介面可用。切換 active 前內建強制以隔離的
/// Detector/DepthEstimator 對 staging 雙模型 smoke
/// （呼叫端 healthCheck 只是額外把關，不再是唯一防線），
/// 失敗即隔離該版（failed 集合 + 刪目錄）且不切換；
/// 切換後該版進入 pending 試用狀態，以 component mask
/// （detector/depth 各自 untested/attempted/confirmed）
/// 追蹤：verifiedInstalledModels 只消耗本次真正載入
/// 元件的 attempt，相對深度模式（V2/DA3）只 confirm
/// detector，depth 保持 untested 可無限期 pending、
/// 不 increment、不 quarantine、不反覆 reload；切回
/// YOLO depth 首次嘗試才記 attempted，成功 confirm、
/// 失敗/crash 下一程序 quarantine。alreadyCurrent 僅
/// mask=0。failed 版離線永不選、線上永不重裝，修復
/// 必須發新版號。殼版號變更視同試用（F1）：已確認
/// 下載版在新殼首次載入前，本次真正載入元件先由
/// confirmed 退回 attempted 並落盤（沿用同一 trial
/// 記錄，不另造 WAL），必跑 smoke；成功 confirm 才
/// 記錄該元件已在此殼確認，載入中 crash 則下一程序
/// 由同一試用閘 quarantine 退 previous/bundled，
/// confirmed 包不在新殼 crash-loop。已在此殼確認的
/// 元件才可介面驗證免 smoke（見 DownloadedModels
/// .confirmedMask）；staging/pending 未確認必 smoke。
///
/// Lease（P1）：載入端 shared lease 涵蓋
/// verifiedInstalledModels→load→confirm/quarantine 並
/// 登記選中版號（DownloadedModels.lease，呼叫端用完
/// release、deinit 兜底）；下載網路/staging/smoke 在
/// 鎖外，只有 dest 替換＋pointer 切換＋prune 需
/// exclusive try-acquire，忙碌保留 staging 待安裝
/// （.staging-pending-<version>）、下次 checkAndDownload
/// 閒置重試重驗，不阻塞 MainActor、不重下載。Prune
/// keep=active+previous+pending+leased；quarantine 立即
/// 標 failed/改指標，實體刪除延後 lease 釋放；檔案因
/// 競態消失不得記模型失敗（不進 failed 集合）。
///
/// 狀態原子性：active/previous/pending 三組指標原為
/// 5 個 UserDefaults 鍵分次寫，程序在中途被殺/落盤
/// 部分完成會留下半套指標（如 active 已切新版但
/// pending 仍是舊版 → 新版永遠不進試用閘門，壞包
/// crash-loop 無人隔離）。現以單鍵複合記錄
/// （pointerStateKey）為權威：一次 set 寫完整組、
/// synchronize 回傳值 + 讀回比對都過才算提交，舊
/// 5 鍵只作提交後的鏡像（供降版舊殼讀取；新殼在
/// 複合記錄存在時一律忽略鏡像，鏡像寫一半不影響
/// 權威狀態）。複合記錄不存在時讀舊鍵（升級遷移，
/// 下一次寫入即落複合記錄）；複合記錄損壞一律
/// fail-closed，不退回讀可能半套的舊鍵。高水位
/// （highestSeen）同理：寫入失敗/被拒不再靜默，
/// recordHighestSeen 回傳成功與否，失敗即中止
/// 下載/安裝（見該函式）。
enum ModelDownloadOutcome: Equatable {
    case notChecked
    /// 新版已下載、驗證、安裝（下次載入模型時生效；
    /// 呼叫端閒置時可立即 reload）。
    case installed(String)
    /// 伺服器版即本機已裝版、本機檔案重驗通過、且該版
    /// 已通過切換後健康確認（pending 未確認者不回此值，
    /// 壞包不得被 alreadyCurrent 留置）。
    case alreadyCurrent(String)
    /// 伺服器版即本機 active 版且檔案完好，但切換後
    /// 健康確認尚未完成（pending mask≠0 且含已嘗試或
    /// 雙元件皆未確認）：呼叫端須載入後依元件
    /// confirmVersionHealthy / quarantineFailedVersion。
    case pendingHealthConfirmation(String)
    /// active 版僅剩 depth 元件 untested（相對深度模式
    /// 已 confirm detector 的穩態）：depth 可無限期
    /// pending，不觸發 reload、不 increment、不
    /// quarantine；切回 YOLO depth 載入時才嘗試。
    /// alreadyCurrent 仍僅 mask=0，此 case 不冒充已確認。
    case pendingDepthUntested(String)
    /// 新版已下載/重驗/smoke 通過，但安裝 exclusive
    /// lease 忙碌（載入端 shared lease 在手）：staging
    /// 已保留待安裝，下次 checkAndDownload 閒置重試
    /// 重驗，不重下載、不阻塞 MainActor。
    case installDeferred(String)
    /// 該版已被判失敗隔離，永不重裝（修復須升版號）。
    case failedVersionBlocked(String)
    /// 切換前 healthCheck 成對載入失敗：該版已隔離、
    /// active 指標未動。
    case healthCheckFailed(String)
    /// 最高已見記錄損壞，或遺失但仍有歷史證據（active/
    /// previous/pending/failed 非空、Models/ 下有版號
    /// 目錄），或該等狀態記錄損壞無法算 floor：
    /// fail-closed 不下載、不寫高水位、不洗白。
    case highestSeenCorrupt
    case busy
    case disabled
    case invalidManifestURL
    case incompatibleShell(required: String, shell: String)
    case badSignature
    case invalidManifest
    case belowReplayFloor(String)
    /// 伺服器版低於本機曾見/曾裝最高版，或同版異內容。
    case replayBlocked(version: String, highestSeen: String)
    case downloadFailed
    case deadlineExceeded
    case verificationFailed
    case cancelled
}

/// 下載雙模型的元件身分（pending mask 的位元來源）。
enum ModelComponent: String, CaseIterable {
    case detector
    case depth
    var bit: Int {
        switch self {
        case .detector: return 1
        case .depth: return 2
        }
    }
    static func mask(of components: Set<ModelComponent>) -> Int {
        components.reduce(0) { $0 | $1.bit }
    }
}

/// 載入端 shared lease：涵蓋 verifiedInstalledModels→
/// load→confirm/quarantine，登記選中版號，安裝端
/// exclusive lease 與 prune/quarantine 實體刪除都避開
/// leased 版號。呼叫端用完呼叫 release()（冪等），
/// deinit 兜底釋放；release 時執行延後的 quarantine
/// 實體刪除。
final class ModelLoadLease {
    private let lock = NSLock()
    private var registeredVersion: String?
    private var registeredGeneration: Int = 0
    private var released = false
    fileprivate init() {}
    /// 目前登記的版號（verifiedInstalledModels 選中後寫入）。
    var version: String? {
        lock.lock(); defer { lock.unlock() }
        return registeredVersion
    }
    /// 登記當下的 lease generation：quarantine tombstone
    /// 會遞增 generation，舊 lease 釋放不得觸發新一代
    /// 目錄的刪除（見 ModelStore.releaseSharedLease）。
    var generation: Int {
        lock.lock(); defer { lock.unlock() }
        return registeredGeneration
    }
    fileprivate func register(version: String, generation: Int) {
        lock.lock()
        let old = registeredVersion
        let oldGeneration = registeredGeneration
        registeredVersion = version
        registeredGeneration = generation
        let alreadyReleased = released
        lock.unlock()
        if let old, old != version {
            ModelStore.releaseSharedLease(
                version: old, generation: oldGeneration)
        }
        if alreadyReleased {
            ModelStore.releaseSharedLease(
                version: version, generation: generation)
        }
    }
    func release() {
        lock.lock()
        guard !released else { lock.unlock(); return }
        released = true
        let version = registeredVersion
        let generation = registeredGeneration
        registeredVersion = nil
        lock.unlock()
        if let version {
            ModelStore.releaseSharedLease(
                version: version, generation: generation)
        }
    }
    deinit { release() }
}

/// 待安裝 staging 的可查狀態（供 UI 揭露；retained
/// staging 目錄本身是持久待辦，attempts/nextRetry 為
/// 退避記帳，重啟後由目錄掃描重建 version）。
struct ModelDeferredInstallStatus: Equatable {
    var version: String?
    var attempts: Int = 0
    var nextRetryAt: Date?
    var lastReason: String?
    var retained: Bool = false
    var detectionRunning: Bool = false
}

/// confirm 落盤/狀態失敗的可查診斷：失敗不宣稱 healthy，
/// pending 保留，閒置重試排程狀態在此揭露。
struct ModelConfirmStatus: Equatable {
    var version: String?
    var components: [String] = []
    var lastFailure: String?
    var retryAttempts: Int = 0
    var retryScheduled: Bool = false
}

struct DownloadedModels {
    var version: String
    var detectorURL: URL   // .../model/YOLO26n.mlpackage
    var depthURL: URL      // .../model/YOLO26nDepth.mlpackage
    /// manifest canonical SHA-256（內容身分，健康確認/
    /// 隔離以 version 為鍵、此值供呼叫端核對載入對象）。
    var canonicalHash: String
    var minShellVersion: String
    /// 選中當下的 pending component mask 快照（0=雙元件
    /// 皆已確認；供呼叫端 log/判讀，不作權威狀態）。
    var pendingMask: Int = 0
    /// 選中當下已確認且已在此殼成功載入過的元件 mask
    /// （F1）：只有這些元件可跳過 smoke 只做介面驗證；
    /// pending/attempted/殼變更未重試元件不在此 mask，
    /// 必 smoke。預設 0 = 全 smoke（staging 安全預設）。
    var confirmedMask: Int = 0
    func isConfirmed(_ component: ModelComponent) -> Bool {
        confirmedMask & component.bit != 0
    }
    /// shared lease（見 ModelLoadLease）：呼叫端載入＋
    /// confirm/quarantine 完成後 release；未 release 時
    /// 本 struct 釋放後 lease deinit 兜底。
    var lease: ModelLoadLease? = nil
}

final class ModelStore {
    private static let log = Logger(
        subsystem: "pedestrian.native", category: "ModelStore")

    /// 模型重驗/狀態寫入診斷代碼（MM01…，對應
    /// HotUpdater 的 VM 代碼）：verifyInstalledDirectory
    /// 每道 guard 失敗、串流 hash 不符/讀取失敗、指標
    /// 與高水位落盤失敗都記錄代碼 + 版號 + 檔案相對
    /// 路徑/雜湊前綴（皆為 manifest 公開內容，不記
    /// 本機絕對路徑與檔案內容），供真機 log 定位死因，
    /// 不再只回 nil/靜默失敗。成功不覆寫 lastModelFailure。
    private static let diagLock = NSLock()
    private static var _lastModelFailure = "（尚無）"
    static var lastModelFailure: String {
        diagLock.lock(); defer { diagLock.unlock() }
        return _lastModelFailure
    }

    static func recordModelVerifyFailure(
        _ code: String, version: String? = nil) {
        let text = version.map { "\(code) version=\($0)" } ?? code
        diagLock.lock()
        let changed = text != _lastModelFailure
        _lastModelFailure = text
        diagLock.unlock()
        guard changed else { return }
        log.error("model verify \(text, privacy: .public)")
        // 同步進 WebDiagnostics 診斷 log（經 HotUpdater
        // 既有轉送，真機複製/分享 log 時看得到 MM 代碼
        // 序列）；HotUpdater 的 lastVerifyFailure 會被
        // MM 代碼覆寫屬預期——兩通道死因同一面板呈現。
        HotUpdater.recordVerifyFailure(code, version: version)
    }

    /// 預設託管：公開 dist repo 的最新 release 資產。
    /// dist repo 已建立並發 models release（2026-12-20）；抓不到 →
    /// .downloadFailed，誠實維持下載版/bundled，不假裝。
    static let defaultManifestURLString =
        "https://github.com/Howard4995/pedestrian-alert-dist"
        + "/releases/latest/download/model-manifest.json"
    static let manifestURLOverrideKey = "modelStore.manifestURL"
    static let activeVersionKey = "modelStore.activeVersion"
    static let activeHashKey = "modelStore.activeCanonicalHash"
    static let previousVersionKey = "modelStore.previousVersion"
    static let previousHashKey = "modelStore.previousCanonicalHash"
    static let highestSeenKey = "modelStore.highestSeenVersion"
    /// 已判失敗隔離的版號集合（[String]，精確比對；
    /// 離線永不選、線上永不重裝，修復須升版號）。
    static let failedVersionsKey = "modelStore.failedVersions"
    /// 切換後待健康確認的試用記錄鏡像（"version|attempts"；
    /// attempts = legacyPendingAttempts，權威狀態在
    /// 複合記錄的 component mask）。
    static let pendingHealthKey = "modelStore.pendingHealthVersion"
    /// 指標組權威記錄（單鍵複合，見檔頭「狀態原子性」）：
    /// v2 11 欄（見 encodePointerState），舊 6 欄解碼
    /// 時遷移。空欄位 = 無。上列 active/previous/
    /// pending 五鍵自此只是鏡像。
    static let pointerStateKey = "modelStore.pointerState.v1"
    /// Smoke WAL：未受信任模型載入前同步落盤
    /// "version|canonicalHash|component|phase" 集合
    /// （phase=smokeStarted/smokePassed/smokeFailed）。
    /// 啟動發現 smokeStarted 未完成（載入中 crash）→
    /// quarantine 該版同雜湊、刪 staging，永不重試。
    static let smokeWALKey = "modelStore.smokeWAL.v1"
    /// 已確認下載版最後成功載入的殼版號＋元件 mask
    /// （"shell|mask"，F1 殼試用）：殼變更（或記錄
    /// 缺失/損壞）時 mask 視為 0，本次載入元件先記
    /// attempted 落盤再載入+smoke，confirm 成功才更新
    /// 此記錄。bundled 載入不寫此鍵（不替下載版背書）。
    static let lastConfirmedShellKey =
        "modelStore.lastConfirmedShell.v1"
    /// InstallDeferred 退避記帳（retained staging 目錄
    /// 本身為持久待辦）： "version|attempts|nextEpoch|reason"。
    static let deferredInstallKey = "modelStore.deferredInstall.v1"
    /// 雙模型約 15MB；慢速網路給 600 秒整體 deadline，
    /// 單一請求 30 秒無資料即逾時（session 設定）。
    static let overallDeadlineSeconds: TimeInterval = 600

    static let detectorPackagePath = "model/YOLO26n.mlpackage"
    static let depthPackagePath = "model/YOLO26nDepth.mlpackage"
    /// manifest files 恰此 6 檔（.mlpackage 目錄的完整內容，
    /// 與 ci/model_hashes.json 的 Models/ 清單對應）。
    static let expectedPaths: Set<String> = [
        "model/YOLO26n.mlpackage/Manifest.json",
        "model/YOLO26n.mlpackage/Data/com.apple.CoreML/model.mlmodel",
        "model/YOLO26n.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
        "model/YOLO26nDepth.mlpackage/Manifest.json",
        "model/YOLO26nDepth.mlpackage/Data/com.apple.CoreML/model.mlmodel",
        "model/YOLO26nDepth.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
    ]

    /// Release 資產扁平名：路徑 "/" → "__"（打包工具同步）。
    static func assetName(for path: String) -> String {
        path.replacingOccurrences(of: "/", with: "__")
    }

    /// manifest URL 解析：UserDefaults 覆寫 > Info.plist
    /// ModelManifestURL > 預設公開 dist。任一設定值存在但
    /// 不合法回 nil（fail-closed，不退回其他來源）。
    static func resolvedManifestURL(
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main) -> URL? {
        let configured = defaults.string(forKey: manifestURLOverrideKey)
            ?? bundle.object(forInfoDictionaryKey: "ModelManifestURL")
                as? String
            ?? defaultManifestURLString
        guard let url = URL(string: configured),
              HotUpdater.isAllowedManifestURL(url) else { return nil }
        return url
    }

    /// 下載允許的 host 集合：manifest host 本身；github.com
    /// 另放行 release 資產重導向 host（見檔頭）。
    static func allowedHosts(for manifestURL: URL) -> Set<String> {
        guard let host = manifestURL.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX")) else { return [] }
        var hosts: Set<String> = [host]
        if host == "github.com" {
            hosts.formUnion([
                "release-assets.githubusercontent.com",
                "objects.githubusercontent.com",
            ])
        }
        return hosts
    }

    // MARK: - 本機已裝模型（離線路徑）

    static func modelsBaseDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let dir = base.appending(path: "Models",
                                 directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: dir.path) {
            let values = try dir.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true,
                  values.isSymbolicLink != true
            else { throw HotUpdateError.slotInvalid }
        }
        return dir
    }

    static func activeVersion(
        defaults: UserDefaults = .standard) -> String? {
        // 複合記錄損壞回 nil（fail-closed 不選下載版；
        // 損壞判定另見 pointerStateCorrupt，線上路徑
        // 據此拒絕下載，不把損壞當「未安裝」）。
        guard let state = pointerState(defaults: defaults),
              let version = state.activeVersion,
              HotUpdater.packVersionKey(version) != nil
        else { return nil }
        return version
    }

    // MARK: - 失敗隔離 / 健康確認狀態

    /// 指標/試用/失敗集合的 defaults 寫入互斥（雜湊重驗
    /// 不持鎖，只鎖狀態讀寫的短臨界區）。
    private static let storeLock = NSLock()
    /// 本程序已選中試用中的「版號|元件」：同程序重複
    /// verifiedInstalledModels（loadModels 重試）不重複
    /// 計該元件 attempts；跨程序 attempted 未確認才隔離。
    private static var trialAttemptedThisProcess: Set<String> = []
    /// 本程序正在 smoke 的 WAL 鍵：啟動復原掃描不得把
    /// 進行中的 smoke 誤判 crash 殘留而 quarantine。
    private static var activeSmokeKeys: Set<String> = []
    /// 呼叫端回報的服役元件（相對深度模式只 [.detector]）：
    /// 線上試用閘與離線共用 evaluateTrialGate，未服役
    /// 元件的 attempted 不 quarantine 整版、只保留記錄。
    private static var servingComponentsStorage:
        Set<ModelComponent> = [.detector, .depth]
    /// 偵測進行中旗標（呼叫端回報或 provider）：staging
    /// smoke/compile/install/reload 等偵測停止，不搶 ANE；
    /// 下載/hash 可低優先進行。
    private static var detectionRunningStorage = false
    private static var detectionRunningProvider: (() -> Bool)?
    private static var deferredRetryShellVersion: String?
    private static var deferredRetryHealthCheck:
        ((DownloadedModels) async -> Bool)?
    private static var deferredRetryObserverInstalled = false
    /// 延後模型工作閘門（v1.42 閃退修復）：冷啟動期
    /// 只允許一條模型載入路徑（WarningEngine prepare
    /// 背景 interfaceOnly 載入），staging smoke/安裝
    /// 在介面 ready（bridge ready）或使用者啟動/停止
    /// 偵測前一律不跑，避免與啟動載入並行 compile/
    /// smoke 搶 ANE/記憶體。預設關閉，allowDeferred-
    /// ModelWork 開啟後才排 retained staging 重試；
    /// 未開啟期間 staging 原地保留不丟棄。
    private static var deferredModelWorkAllowedStorage = false
    /// 前景快照（storeLock 保護）：staging smoke 在
    /// detached/nonisolated 執行，不可直讀
    /// UIApplication.shared.applicationState（UIKit
    /// 狀態限主執行緒，編譯器亦擋）。由
    /// configureDeferredRetry 初始值（MainActor 呼叫端
    /// 傳入）＋ didBecomeActive/willResignActive/
    /// didEnterBackground 通知更新；預設 false =
    /// backgroundSafe，寧可只證明 ANE 槽、不在背景
    /// 誤碰 GPU。
    private static var appForegroundStorage = false
    static var isAppForegroundSnapshot: Bool {
        storeLock.lock(); defer { storeLock.unlock() }
        return appForegroundStorage
    }
    private static func setAppForegroundSnapshot(_ fg: Bool) {
        storeLock.lock()
        appForegroundStorage = fg
        storeLock.unlock()
    }
    /// deferred 安裝成功回呼（MainActor）：安裝只換
    /// 指標不換服役模型，呼叫端（WarningEngine）據此
    /// 閒置 reload 成對載入確認，不留已裝未載。
    private static var deferredRetryOnInstalled:
        (@MainActor () -> Void)?
    /// 模型 compile/smoke 全域序列化閘門：服役成對
    /// 載入（WarningEngine.loadModels）與 staging
    /// smoke 共用同一把鎖，任一時刻只有一條路徑在
    /// compile/smoke，不並行搶 ANE。只在背景執行緒
    /// 持有（detached/utility），主執行緒不取此鎖。
    private static let modelCompileGate = NSLock()

    /// 在 compile/smoke 序列化閘門內執行（背景限定）。
    static func withModelCompileGate<T>(
        _ body: () -> T) -> T {
        modelCompileGate.lock()
        defer { modelCompileGate.unlock() }
        return body()
    }

    static var isDeferredModelWorkAllowed: Bool {
        storeLock.lock(); defer { storeLock.unlock() }
        return deferredModelWorkAllowedStorage
    }

    /// 開啟延後模型工作（介面 ready/使用者啟動或停止
    /// 偵測後由 WarningEngine 呼叫）：開啟後立即排一
    /// 次 retained staging 重試（偵測中仍由
    /// isDetectionRunning 把關不搶 ANE）。
    static func allowDeferredModelWork(reason: String) {
        storeLock.lock()
        let wasAllowed = deferredModelWorkAllowedStorage
        deferredModelWorkAllowedStorage = true
        storeLock.unlock()
        if !wasAllowed {
            log.info("deferred model work allowed reason=\(reason, privacy: .public)")
        }
        scheduleDeferredRetry(reason: reason)
    }
    private static var confirmStatusStorage = ModelConfirmStatus()
    /// 最近一次 smoke 降級揭露（cpuOnly 緊急服役/統計擋
    /// 切換等），供 UI/log 查，不冒充正常 ANE 確認。
    private static var lastSmokeDegradationStorage: String?
    static var lastSmokeDegradation: String? {
        diagLock.lock(); defer { diagLock.unlock() }
        return lastSmokeDegradationStorage
    }
    static var confirmStatus: ModelConfirmStatus {
        diagLock.lock(); defer { diagLock.unlock() }
        return confirmStatusStorage
    }
    private static func setConfirmStatus(
        _ status: ModelConfirmStatus) {
        diagLock.lock()
        confirmStatusStorage = status
        diagLock.unlock()
    }
    private static func recordSmokeDegradation(_ text: String?) {
        diagLock.lock()
        lastSmokeDegradationStorage = text
        diagLock.unlock()
        if let text {
            log.error("model smoke degradation: \(text, privacy: .public)")
        }
    }

    /// 回報目前真正服役/載入的元件（相對深度模式傳
    /// [.detector]，切回 YOLO depth 傳雙元件）：線上
    /// checkAndDownload 未明傳 servingComponents 時用此值，
    /// depth attempted 在相對模式不 quarantine 整版。
    static func noteServingComponents(
        _ components: Set<ModelComponent>) {
        guard !components.isEmpty else { return }
        storeLock.lock()
        servingComponentsStorage = components
        storeLock.unlock()
    }

    /// 回報偵測進行狀態；停止偵測（false）時觸發
    /// retained staging 待安裝重試（已 configure 時）。
    static func noteDetectionRunning(_ running: Bool) {
        storeLock.lock()
        let was = detectionRunningStorage
        detectionRunningStorage = running
        storeLock.unlock()
        if was, !running {
            scheduleDeferredRetry(reason: "detectionStopped")
        }
    }

    private static func isDetectionRunning(
        explicit: Bool? = nil) -> Bool {
        if let explicit { return explicit }
        storeLock.lock()
        let provider = detectionRunningProvider
        let stored = detectionRunningStorage
        storeLock.unlock()
        return provider?() ?? stored
    }

    // MARK: - Lease 登記（shared 載入 / exclusive 安裝）

    /// lease 登記鎖（與 storeLock 分開；不巢狀持有：
    /// leaseLock 內不取 storeLock，反之亦然，延後刪除
    /// 的指標核對在釋放 leaseLock 後另取 storeLock）。
    private static let leaseLock = NSCondition()
    /// 版號 → shared lease 計數（載入端持有中）。
    private static var sharedLeaseCounts: [String: Int] = [:]
    /// 安裝端 exclusive lease 是否持有中（dest 替換＋
    /// pointer 切換＋prune 的短臨界區；全量 hash 在
    /// exclusive 外完成）。
    private static var exclusiveLeaseHeld = false
    /// quarantine tombstone：原子標記後 acquireSharedLease
    /// 一律拒絕該版，杜絕「檢查 leased→刪除」之間新
    /// lease 進來在腳下被刪的競態。
    private static var tombstoneVersions: Set<String> = []
    /// 版號 → lease generation（quarantine 遞增）。
    private static var leaseGenerations: [String: Int] = [:]
    /// quarantine 延後實體刪除：版號 → tombstone
    /// generation；只在 lease count=0 且 generation
    /// 相符時由 lease manager 執行刪除。
    private static var deferredDeletionGenerations: [String: Int] = [:]
    /// 實體刪除進行中版號（acquire 同樣拒絕）。
    private static var deletingVersions: Set<String> = []

    /// 目前 leased 版號集合（prune keep 用）。
    private static func leasedVersions() -> Set<String> {
        leaseLock.lock(); defer { leaseLock.unlock() }
        return Set(sharedLeaseCounts.filter { $0.value > 0 }.keys)
    }

    /// 取得某版號 shared lease，回傳 generation（nil =
    /// 拒絕）。tombstone/deleting 版一律拒；exclusive
    /// 持有中以 NSCondition 有界等待（背景上限 0.5 秒，
    /// 主執行緒不 spin、不等待立即降級 bundled 並揭露
    /// 診斷），逾時回 nil，呼叫端 fail-closed 退 bundled，
    /// 不記模型失敗、不 quarantine。
    private static func acquireSharedLease(
        version: String) -> Int? {
        let deadline = Date().addingTimeInterval(
            Thread.isMainThread ? 0 : 0.5)
        leaseLock.lock()
        defer { leaseLock.unlock() }
        while true {
            if tombstoneVersions.contains(version)
                || deletingVersions.contains(version) {
                recordModelVerifyFailure(
                    "MM40-leaseTombstone", version: version)
                return nil
            }
            if !exclusiveLeaseHeld {
                sharedLeaseCounts[version, default: 0] += 1
                return leaseGenerations[version] ?? 0
            }
            guard Date() < deadline else {
                recordModelVerifyFailure(
                    "MM41-leaseBusyDegradedBundled",
                    version: version)
                log.error("model lease busy; degrading to bundled for \(version, privacy: .public) mainThread=\(Thread.isMainThread)")
                return nil
            }
            _ = leaseLock.wait(until: deadline)
        }
    }

    /// quarantine 原子標 tombstone 並遞增 generation；
    /// 回傳 (generation, 是否仍 leased)。標記後新 lease
    /// 一律拒絕，實體刪除只由 lease manager 在
    /// count=0 且 generation 相符時執行。
    private static func markTombstone(
        version: String) -> (generation: Int, leased: Bool) {
        leaseLock.lock()
        tombstoneVersions.insert(version)
        let generation = (leaseGenerations[version] ?? 0) + 1
        leaseGenerations[version] = generation
        let leased = (sharedLeaseCounts[version] ?? 0) > 0
        if leased {
            deferredDeletionGenerations[version] = generation
        }
        leaseLock.broadcast()
        leaseLock.unlock()
        return (generation, leased)
    }

    fileprivate static func releaseSharedLease(
        version: String, generation: Int = 0) {
        leaseLock.lock()
        let count = (sharedLeaseCounts[version] ?? 0) - 1
        if count > 0 {
            sharedLeaseCounts[version] = count
            leaseLock.unlock()
            scheduleDeferredRetry(reason: "leaseRelease")
            return
        }
        sharedLeaseCounts.removeValue(forKey: version)
        var deleteGeneration: Int?
        if let deferred = deferredDeletionGenerations[version] {
            if deferred == (leaseGenerations[version] ?? 0),
               tombstoneVersions.contains(version),
               !deletingVersions.contains(version) {
                // generation 相符才認領刪除；認領後
                // deleting 擋新 lease，刪除在鎖外執行。
                deferredDeletionGenerations.removeValue(
                    forKey: version)
                deletingVersions.insert(version)
                deleteGeneration = deferred
            } else {
                log.error("deferred deletion generation mismatch for \(version, privacy: .public) leaseGen=\(generation) deferredGen=\(deferred); not deleting")
            }
        }
        leaseLock.broadcast()
        leaseLock.unlock()
        if deleteGeneration != nil {
            performDeferredDeletion(version: version)
        }
        scheduleDeferredRetry(reason: "leaseRelease")
    }

    /// lease manager 實體刪除（已認領 deleting）：刪除前
    /// 核對指標，版號若仍被 active/previous/pending 引用
    /// （不應發生）寧留目錄；完成後清 deleting 並喚醒。
    private static func performDeferredDeletion(version: String) {
        storeLock.lock()
        let pointer = pointerState(defaults: .standard)
        storeLock.unlock()
        let referenced = pointer.map {
            $0.activeVersion == version
                || $0.previousVersion == version
                || $0.pendingVersion == version
        } ?? false
        if referenced {
            log.error("deferred deletion skipped for \(version, privacy: .public): still referenced by pointer")
        } else if let base = try? modelsBaseDirectory() {
            try? FileManager.default.removeItem(
                at: base.appending(path: version,
                                   directoryHint: .isDirectory))
            log.info("deferred deletion done for quarantined models \(version, privacy: .public)")
        }
        leaseLock.lock()
        deletingVersions.remove(version)
        leaseLock.broadcast()
        leaseLock.unlock()
    }

    /// 安裝端 exclusive try-acquire：任一 shared lease
    /// 在手或 exclusive 已持有即回 false（不等待、不
    /// 阻塞 MainActor，呼叫端保留 staging 待安裝）。
    private static func tryAcquireExclusiveLease() -> Bool {
        leaseLock.lock(); defer { leaseLock.unlock() }
        guard !exclusiveLeaseHeld,
              sharedLeaseCounts.values.allSatisfy({ $0 <= 0 })
        else { return false }
        exclusiveLeaseHeld = true
        return true
    }

    private static func releaseExclusiveLease() {
        leaseLock.lock()
        exclusiveLeaseHeld = false
        leaseLock.broadcast()
        leaseLock.unlock()
    }

    /// 單元件試用狀態：untested（未曾被真正載入嘗試）、
    /// attempted（已在某程序被選中嘗試、未確認）、
    /// confirmed（載入成功已確認）。
    private enum ComponentTrialState: Int, Equatable {
        case untested = 0
        case attempted = 1
        case confirmed = 2
    }

    /// 單一版本的逐元件試用記錄（version+component：
    /// state untested/attempted/confirmed + attempts；
    /// hash 綁定在 PointerState 的 activeHash/previousHash）。
    /// active 與 previous 各自保留一份：安裝新版不得
    /// 覆寫舊 active 的 trial 記錄，previous 提升前先
    /// 恢復其 mask/attempted 再過試用閘。
    private struct TrialRecord: Equatable {
        var mask: Int = 0
        var detectorState: ComponentTrialState = .untested
        var detectorAttempts: Int = 0
        var depthState: ComponentTrialState = .untested
        var depthAttempts: Int = 0
        static var untestedAll: TrialRecord {
            TrialRecord(mask: 3)
        }
        static var confirmedAll: TrialRecord {
            TrialRecord(mask: 0, detectorState: .confirmed,
                        detectorAttempts: 1,
                        depthState: .confirmed, depthAttempts: 1)
        }
        func state(for component: ModelComponent)
            -> ComponentTrialState {
            component == .detector ? detectorState : depthState
        }
        func attempts(for component: ModelComponent) -> Int {
            component == .detector
                ? detectorAttempts : depthAttempts
        }
        mutating func set(_ state: ComponentTrialState,
                          attempts: Int,
                          for component: ModelComponent) {
            if component == .detector {
                detectorState = state
                detectorAttempts = attempts
            } else {
                depthState = state
                depthAttempts = attempts
            }
            mask = ModelComponent.allCases.reduce(0) {
                $0 | (self.state(for: $1) == .confirmed
                      ? 0 : $1.bit)
            }
        }
        /// mask/state/attempts 一致性：confirmed 不在 mask
        /// 且 attempts≥1；untested 在 mask 且 attempts=0；
        /// attempted 在 mask 且 attempts≥1。
        var isConsistent: Bool {
            guard (0...3).contains(mask) else { return false }
            for component in ModelComponent.allCases {
                let inMask = mask & component.bit != 0
                switch state(for: component) {
                case .confirmed:
                    if inMask || attempts(for: component) < 1 {
                        return false
                    }
                case .untested:
                    if !inMask || attempts(for: component) != 0 {
                        return false
                    }
                case .attempted:
                    if !inMask || attempts(for: component) < 1 {
                        return false
                    }
                }
            }
            return true
        }
        var legacyAttempts: Int {
            ModelComponent.allCases
                .filter { state(for: $0) == .attempted }
                .map { attempts(for: $0) }.max() ?? 0
        }
    }

    /// 指標組（active/previous/pending 一組原子狀態）。
    /// 不變式（解碼與所有入口/寫入共用 pendingConsistent）：
    /// pending 非空必須等於 active（舊格式語意），且
    /// pendingMask == activeTrial.mask ≠ 0；pending 空
    /// 必須 activeTrial.mask == 0（或無 active）。不一致
    /// 視為損壞 fail-closed：拒選下載版、拒 alreadyCurrent、
    /// 不得自動清 pending 洗白。previousTrial 獨立保留，
    /// previous 未確認時 pending 仍只綁 active，提升時
    /// 才把 previousTrial 恢復為 activeTrial+pending。
    private struct PointerState: Equatable {
        var activeVersion: String?
        var activeHash: String?
        var previousVersion: String?
        var previousHash: String?
        var pendingVersion: String?
        var activeTrial: TrialRecord = .confirmedAll
        var previousTrial: TrialRecord = .confirmedAll

        var isEmpty: Bool {
            activeVersion == nil && activeHash == nil
                && previousVersion == nil && previousHash == nil
                && pendingVersion == nil
        }
        /// 相容舊呼叫點：pending mask 即 active trial mask。
        var pendingMask: Int {
            get { activeTrial.mask }
            set { activeTrial.mask = newValue }
        }
        func trialState(
            for component: ModelComponent) -> ComponentTrialState {
            activeTrial.state(for: component)
        }
        func attempts(for component: ModelComponent) -> Int {
            activeTrial.attempts(for: component)
        }
        mutating func setTrial(
            _ state: ComponentTrialState, attempts: Int,
            for component: ModelComponent) {
            activeTrial.set(state, attempts: attempts,
                            for: component)
            syncPending()
        }
        /// pending 與 activeTrial 同步：mask≠0 且有 active
        /// 才 pending=active，mask=0 清 pending。
        mutating func syncPending() {
            pendingVersion = activeTrial.mask != 0
                ? activeVersion : nil
        }
        func trialRecord(forVersion version: String)
            -> TrialRecord? {
            if version == activeVersion { return activeTrial }
            if version == previousVersion { return previousTrial }
            return nil
        }
        mutating func setTrialRecord(
            _ record: TrialRecord, forVersion version: String)
            -> Bool {
            if version == activeVersion {
                activeTrial = record
                syncPending()
                return true
            }
            if version == previousVersion {
                previousTrial = record
                return true
            }
            return false
        }
        var legacyPendingAttempts: Int {
            activeTrial.legacyAttempts
        }
        var pendingConsistent: Bool {
            guard activeTrial.isConsistent,
                  previousTrial.isConsistent else { return false }
            if activeVersion == nil {
                // 無 active 不得有 pending；trial 記錄須為
                // confirmedAll 正規形，不藏未確認試用。
                guard pendingVersion == nil,
                      activeTrial == .confirmedAll
                else { return false }
            } else if activeTrial.mask == 0 {
                guard pendingVersion == nil else { return false }
            } else {
                guard pendingVersion == activeVersion
                else { return false }
            }
            if previousVersion == nil {
                guard previousTrial == .confirmedAll
                else { return false }
            }
            if let activeVersion, let previousVersion,
               activeVersion == previousVersion {
                return false
            }
            return true
        }
    }

    /// 試用閘判定（線上/離線共用同一 evaluateTrialGate）：
    /// serve = 可服役（untested 元件須先記 attempted 落盤）；
    /// quarantine = 服役元件 attempted 跨程序未確認；
    /// corrupt = pending!=active 等不變式破壞，fail-closed。
    /// 未服役元件（相對模式 depth）attempted 不觸發
    /// quarantine、記錄原樣保留，切回才執行其閘。
    private enum TrialGateDecision: Equatable {
        case serve(markAttempted: [ModelComponent])
        case quarantine
        case corrupt
        case notPending
    }

    private static func evaluateTrialGate(
        state: PointerState, version: String,
        components: Set<ModelComponent>,
        attemptedThisProcess: Set<String>) -> TrialGateDecision {
        guard state.pendingConsistent else { return .corrupt }
        guard let record = state.trialRecord(forVersion: version)
        else { return .corrupt }
        if record.mask == 0 { return .notPending }
        let crossProcess = components.contains { component in
            record.state(for: component) == .attempted
                && !attemptedThisProcess.contains(
                    "\(version)|\(component.rawValue)")
        }
        if crossProcess { return .quarantine }
        let mark = components.filter {
            record.state(for: $0) == .untested
        }.sorted { $0.rawValue < $1.rawValue }
        return .serve(markAttempted: mark)
    }

    /// 複合記錄格式 v3（16 欄）：前 11 欄同 v2
    /// （active 試用），後 5 欄 previous 試用
    /// （previousMask|previousDetectorState|
    /// previousDetectorAttempts|previousDepthState|
    /// previousDepthAttempts）。舊 6/11 欄解碼遷移：
    /// previous 試用未知 → untested mask=3（提升時進
    /// 試用閘，不無閘服役、不直接 quarantine）。
    private static func encodePointerState(
        _ state: PointerState) -> String {
        var parts: [String] = []
        parts.append(state.activeVersion ?? "")
        parts.append(state.activeHash ?? "")
        parts.append(state.previousVersion ?? "")
        parts.append(state.previousHash ?? "")
        parts.append(state.pendingVersion ?? "")
        parts.append(state.pendingVersion == nil
            ? "" : String(state.legacyPendingAttempts))
        parts.append(String(state.activeTrial.mask))
        parts.append(String(state.activeTrial.detectorState.rawValue))
        parts.append(String(state.activeTrial.detectorAttempts))
        parts.append(String(state.activeTrial.depthState.rawValue))
        parts.append(String(state.activeTrial.depthAttempts))
        parts.append(String(state.previousTrial.mask))
        parts.append(String(state.previousTrial.detectorState.rawValue))
        parts.append(String(state.previousTrial.detectorAttempts))
        parts.append(String(state.previousTrial.depthState.rawValue))
        parts.append(String(state.previousTrial.depthAttempts))
        return parts.joined(separator: "|")
    }

    /// 舊 pending（單一 attempts）遷移至 activeTrial：
    /// attempts=0 → untested；≥1 無法分辨元件 → 雙
    /// attempted fail-closed。pending!=active 由呼叫端
    /// 先判損壞，不在此洗白。
    private static func migrateLegacyPending(
        _ state: inout PointerState, attempts: Int) {
        guard state.pendingVersion != nil else {
            state.activeTrial = .confirmedAll
            return
        }
        if attempts == 0 {
            state.activeTrial = .untestedAll
        } else {
            var record = TrialRecord(mask: 3)
            record.set(.attempted, attempts: attempts,
                       for: .detector)
            record.set(.attempted, attempts: attempts,
                       for: .depth)
            state.activeTrial = record
        }
    }

    /// 複合記錄解析：接受 v3 16 欄、v2 11 欄、舊 6 欄。
    /// pending 非空且 != active 一律損壞（半套繞試用閘
    /// 不得自動清 pending 洗白）；mask/state/attempts
    /// 不一致、legacy attempts 不符亦損壞 fail-closed。
    private static func decodePointerState(
        _ raw: String) -> PointerState? {
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
            .map(String.init)
        guard [6, 11, 16].contains(parts.count) else { return nil }
        func version(_ s: String) -> String?? {
            if s.isEmpty { return .some(nil) }
            return HotUpdater.packVersionKey(s) != nil
                ? .some(s) : nil
        }
        func hash(_ s: String) -> String?? {
            if s.isEmpty { return .some(nil) }
            return s.count <= 128 ? .some(s) : nil
        }
        guard let active = version(parts[0]),
              let activeHash = hash(parts[1]),
              let previous = version(parts[2]),
              let previousHash = hash(parts[3]),
              let pending = version(parts[4]),
              activeHash == nil || active != nil,
              previousHash == nil || previous != nil,
              pending == nil || pending == active
        else { return nil }
        var attempts = 0
        if pending != nil {
            guard let parsed = Int(parts[5]), parsed >= 0
            else { return nil }
            attempts = parsed
        } else if !parts[5].isEmpty {
            return nil
        }
        var state = PointerState(
            activeVersion: active, activeHash: activeHash,
            previousVersion: previous, previousHash: previousHash,
            pendingVersion: pending)
        // 舊格式 previous 試用未知：有 previous 時標
        // untested（提升進閘），無 previous 正規形。
        state.previousTrial = previous == nil
            ? .confirmedAll : .untestedAll
        if parts.count == 6 {
            if active == nil {
                guard pending == nil else { return nil }
                state.activeTrial = .confirmedAll
            } else {
                migrateLegacyPending(&state, attempts: attempts)
            }
            return state.pendingConsistent ? state : nil
        }
        func record(maskIndex: Int) -> TrialRecord? {
            guard let mask = Int(parts[maskIndex]),
                  let detRaw = Int(parts[maskIndex + 1]),
                  let det = ComponentTrialState(rawValue: detRaw),
                  let detAttempts = Int(parts[maskIndex + 2]),
                  detAttempts >= 0,
                  let depRaw = Int(parts[maskIndex + 3]),
                  let dep = ComponentTrialState(rawValue: depRaw),
                  let depAttempts = Int(parts[maskIndex + 4]),
                  depAttempts >= 0
            else { return nil }
            return TrialRecord(
                mask: mask, detectorState: det,
                detectorAttempts: detAttempts, depthState: dep,
                depthAttempts: depAttempts)
        }
        guard let activeRecord = record(maskIndex: 6)
        else { return nil }
        state.activeTrial = activeRecord
        if parts.count == 16 {
            guard let previousRecord = record(maskIndex: 11)
            else { return nil }
            state.previousTrial = previousRecord
        }
        guard state.pendingConsistent,
              pending == nil
                || attempts == state.legacyPendingAttempts
        else { return nil }
        return state
    }

    /// 複合記錄存在但無法解析/型別錯誤。
    static func pointerStateCorrupt(
        defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: pointerStateKey) != nil
        else { return false }
        guard let raw = defaults.string(forKey: pointerStateKey)
        else { return true }
        return decodePointerState(raw) == nil
    }

    /// 讀指標組：複合記錄存在以它為權威（損壞回 nil，
    /// 不退回可能半套的舊鍵鏡像）；不存在時由舊五鍵
    /// 合成（升級遷移讀取，舊鍵各自的損壞語意保留：
    /// 非法版號欄位視為無、pending 無法解析由
    /// pendingHealthCorrupt 另行 fail-closed，故合成
    /// 時 pending 解析失敗回 nil 整組不可信）。
    private static func pointerState(
        defaults: UserDefaults) -> PointerState? {
        if defaults.object(forKey: pointerStateKey) != nil {
            guard let raw = defaults.string(
                    forKey: pointerStateKey)
            else { return nil }
            return decodePointerState(raw)
        }
        var state = PointerState()
        if let active = defaults.string(forKey: activeVersionKey),
           HotUpdater.packVersionKey(active) != nil {
            state.activeVersion = active
            state.activeHash = defaults.string(
                forKey: activeHashKey)
        } else if defaults.object(forKey: activeVersionKey) != nil
            || defaults.object(forKey: activeHashKey) != nil {
            // 舊鍵殘留但版號非法：保留 hash 殘留作歷史
            // 證據（replayFloorState 據 isEmpty/欄位判
            // evidence），active 本身不選。
            state.activeHash = defaults.string(
                forKey: activeHashKey)
        }
        if let previous = defaults.string(
                forKey: previousVersionKey),
           HotUpdater.packVersionKey(previous) != nil {
            state.previousVersion = previous
            state.previousHash = defaults.string(
                forKey: previousHashKey)
        } else if defaults.object(
                    forKey: previousVersionKey) != nil
            || defaults.object(forKey: previousHashKey) != nil {
            state.previousHash = defaults.string(
                forKey: previousHashKey)
        }
        if defaults.object(forKey: pendingHealthKey) != nil {
            guard let raw = defaults.string(
                    forKey: pendingHealthKey)
            else { return nil }
            let parts = raw.split(separator: "|",
                                  omittingEmptySubsequences: false)
            guard parts.count == 2,
                  HotUpdater.packVersionKey(
                    String(parts[0])) != nil,
                  let attempts = Int(parts[1]), attempts >= 0
            else { return nil }
            // pending!=active 半套：整組損壞 fail-closed，
            // 不自動清 pending 洗白、不猜 pending 屬誰。
            guard String(parts[0]) == state.activeVersion
            else { return nil }
            state.pendingVersion = String(parts[0])
            migrateLegacyPending(&state, attempts: attempts)
        } else {
            state.activeTrial = .confirmedAll
        }
        state.previousTrial = state.previousVersion == nil
            ? .confirmedAll : .untestedAll
        return state.pendingConsistent ? state : nil
    }

    /// 原子提交指標組（呼叫端須持 storeLock）：單鍵
    /// set + synchronize 回傳檢查 + 讀回逐字比對，三者
    /// 全過才算提交成功；成功後才鏡像舊五鍵（鏡像
    /// 失敗只 log 不回滾權威記錄——新殼不讀鏡像；
    /// 鏡像順序 pending → previous → activeHash →
    /// activeVersion 最後，使降版舊殼即使讀到寫一半
    /// 的鏡像也 fail-closed：pending 先到使新版必進
    /// 試用閘門、activeHash 先到使舊 active 因雜湊
    /// 不符被拒而退 previous/bundled，不出現新
    /// active 無 pending/無雜湊綁定的半套服役）。
    /// 回 false = 未提交，呼叫端不得宣稱切換/確認
    /// 已生效（安裝中止、confirm 回 false、試用不服役）。
    @discardableResult
    private static func writePointerStateLocked(
        _ state: PointerState, defaults: UserDefaults) -> Bool {
        // 寫入前驗證欄位可被 decode 還原（版號非法/
        // 分隔符污染等不得寫進權威記錄變成自製損壞
        // 記錄）：不合法即拒寫、維持原狀態，
        // fail-closed 由呼叫端處置。
        func validVersion(_ v: String?) -> Bool {
            v.map { HotUpdater.packVersionKey($0) != nil } ?? true
        }
        // hash 格式非法允許原樣保留（候選/綁定層拒選，
        // 見 decodePointerState），只擋超長與分隔符。
        func validHash(_ h: String?) -> Bool {
            h.map { !$0.isEmpty && $0.count <= 128
                && !$0.contains("|") } ?? true
        }
        // 無版號的 hash 殘留（舊鍵合成）不進權威記錄：
        // 其歷史證據角色由 failed/高水位/磁碟目錄接手，
        // 且任一寫入路徑發生時必已有其他證據（見各
        // 呼叫端），正規化丟棄不會洗白重播下限。
        var state = state
        // pending!=active 不正規化洗白：直接拒寫損壞狀態。
        guard state.pendingVersion == nil
                || state.pendingVersion == state.activeVersion
        else {
            recordModelVerifyFailure("MM21-pointerInvalid")
            return false
        }
        if state.activeVersion == nil {
            state.activeHash = nil
            state.activeTrial = .confirmedAll
            state.pendingVersion = nil
        }
        if state.previousVersion == nil {
            state.previousHash = nil
            state.previousTrial = .confirmedAll
        }
        guard validVersion(state.activeVersion),
              validVersion(state.previousVersion),
              validVersion(state.pendingVersion),
              validHash(state.activeHash),
              validHash(state.previousHash),
              state.pendingConsistent
        else {
            log.error("model pointer state invalid; refusing to persist")
            recordModelVerifyFailure("MM21-pointerInvalid")
            return false
        }
        let raw = encodePointerState(state)
        defaults.set(raw, forKey: pointerStateKey)
        guard defaults.synchronize(),
              defaults.string(forKey: pointerStateKey) == raw
        else {
            log.error("model pointer state persist failed; not committed")
            recordModelVerifyFailure("MM20-pointerPersist")
            return false
        }
        func mirror(_ value: String?, _ key: String) {
            if let value {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        mirror(state.pendingVersion.map {
            "\($0)|\(state.legacyPendingAttempts)"
        }, pendingHealthKey)
        mirror(state.previousVersion, previousVersionKey)
        mirror(state.previousHash, previousHashKey)
        mirror(state.activeHash, activeHashKey)
        mirror(state.activeVersion, activeVersionKey)
        if !defaults.synchronize() {
            log.error("model pointer legacy mirror persist failed (authoritative record committed)")
        }
        return true
    }

    /// failed 集合記錄是否損壞（鍵存在但型別非 [String]）：
    /// 損壞時視為全部失敗，fail-closed 不選下載版。
    static func failedRecordCorrupt(
        defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: failedVersionsKey) != nil
            && defaults.stringArray(forKey: failedVersionsKey) == nil
    }

    static func failedVersions(
        defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: failedVersionsKey) ?? [])
    }

    /// 版號是否已被隔離。版號無法解析、或 failed 記錄
    /// 損壞，一律 fail-closed 視為失敗。
    static func isFailedVersion(
        _ version: String,
        defaults: UserDefaults = .standard) -> Bool {
        guard HotUpdater.packVersionKey(version) != nil else {
            return true
        }
        if failedRecordCorrupt(defaults: defaults) { return true }
        return failedVersions(defaults: defaults).contains(version)
    }

    private struct PendingHealth {
        var version: String
        var mask: Int
        var state: PointerState
        /// 任一元件 attempted 未確認、且本程序未嘗試過
        /// 該元件（跨程序未確認重現，fail-closed 隔離）。
        /// 呼叫端須持 storeLock 讀 trialAttemptedThisProcess。
        func hasCrossProcessAttemptLocked(
            components: Set<ModelComponent> =
                [.detector, .depth]) -> Bool {
            evaluateTrialGate(
                state: state, version: version,
                components: components,
                attemptedThisProcess: trialAttemptedThisProcess)
                == .quarantine
        }
    }

    private static func pendingHealth(
        defaults: UserDefaults) -> PendingHealth? {
        guard let state = pointerState(defaults: defaults),
              let version = state.pendingVersion
        else { return nil }
        return PendingHealth(version: version,
                             mask: state.pendingMask, state: state)
    }

    /// pending 記錄損壞（複合記錄損壞，或遷移前舊
    /// pending 鍵存在但無法解析/型別錯誤）：可能藏著
    /// 未確認的壞包試用，離線 fail-closed。
    private static func pendingHealthCorrupt(
        defaults: UserDefaults) -> Bool {
        if pointerStateCorrupt(defaults: defaults) { return true }
        guard defaults.object(forKey: pointerStateKey) == nil,
              defaults.object(forKey: pendingHealthKey) != nil
        else { return false }
        return pendingHealth(defaults: defaults) == nil
    }

    /// 目前待健康確認的版號（供 UI/呼叫端呈現試用狀態）。
    static func pendingHealthVersion(
        defaults: UserDefaults = .standard) -> String? {
        pendingHealth(defaults: defaults)?.version
    }

    /// 記錄失敗版號（呼叫端須持 storeLock）。集合上限
    /// 256，淘汰最舊版號；最高已見高水位仍擋其重裝，
    /// 淘汰不會復活舊壞包。回傳是否確實落盤
    /// （synchronize + 讀回含該版號）：隔離的第一道
    /// 防線落盤失敗不得靜默，呼叫端須 log 診斷（指標
    /// 與目錄刪除仍續行，多重防線不因一層失敗全棄）。
    @discardableResult
    private static func recordFailedVersionLocked(
        _ version: String, defaults: UserDefaults) -> Bool {
        guard HotUpdater.packVersionKey(version) != nil,
              !failedRecordCorrupt(defaults: defaults)
        else {
            // 損壞記錄不覆寫洗白（全域 fail-closed）；
            // 損壞本身即全域拒選，視為已隔離。
            return failedRecordCorrupt(defaults: defaults)
        }
        var set = failedVersions(defaults: defaults)
        set.insert(version)
        if set.count > 256 {
            let sorted = set.sorted {
                HotUpdater.keyCompare(
                    HotUpdater.packVersionKey($0) ?? [],
                    HotUpdater.packVersionKey($1) ?? []) > 0
            }
            set = Set(sorted.prefix(256))
        }
        defaults.set(Array(set), forKey: failedVersionsKey)
        let persisted = defaults.synchronize()
            && failedVersions(defaults: defaults) == set
        if !persisted {
            recordModelVerifyFailure(
                "MM22-failedPersist", version: version)
        }
        return persisted
    }

    /// 此殼已確認元件 mask（呼叫端須持 storeLock）：
    /// 記錄缺失/損壞/殼不符一律 0（fail-closed 重走
    /// 試用，不猜已確認）。
    private static func lastConfirmedShellMaskLocked(
        shell: String, defaults: UserDefaults) -> Int {
        guard let raw = defaults.string(
                forKey: lastConfirmedShellKey)
        else { return 0 }
        let parts = raw.split(separator: "|",
                              maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0] == shell,
              HotUpdater.shellVersionParts(parts[0]) != nil,
              let mask = Int(parts[1]), (0...3).contains(mask)
        else { return 0 }
        return mask
    }

    /// 記錄元件已在此殼成功載入（呼叫端須持
    /// storeLock；confirm 落盤成功後才呼叫）：同殼
    /// mask 累加、換殼重置為本次元件。寫入失敗只
    /// log——下一程序殼試用重跑，安全不洗白。
    @discardableResult
    private static func recordLastConfirmedShellLocked(
        components: Set<ModelComponent>,
        defaults: UserDefaults) -> Bool {
        guard let shell = resolvedShellVersion(nil) else {
            log.error("shell version unreadable; not recording last confirmed shell")
            return false
        }
        let mask = lastConfirmedShellMaskLocked(
            shell: shell, defaults: defaults)
            | ModelComponent.mask(of: components)
        let raw = "\(shell)|\(mask)"
        defaults.set(raw, forKey: lastConfirmedShellKey)
        let ok = defaults.synchronize()
            && defaults.string(forKey: lastConfirmedShellKey)
                == raw
        if !ok {
            recordModelVerifyFailure("MM45-shellRecordPersist")
            log.error("last confirmed shell persist failed shell=\(shell, privacy: .public) mask=\(mask); shell trial will rerun next launch")
        }
        return ok
    }

    /// 健康確認成功：真正載入成功哪些元件就 confirm
    /// 哪些（相對模式只 detector，depth 保持原記錄）。
    /// active/previous 各自記錄：confirm previous 備援
    /// 服役版只動 previousTrial，不冒充 active pending
    /// 已清。回傳是否確實提交；失敗（落盤/狀態不符/
    /// 已隔離）記錄診斷、保留 unconfirmed、安排閒置
    /// 重試（退避上限 5 次），呼叫端不得宣稱 healthy。
    @discardableResult
    static func confirmVersionHealthy(
        _ version: String,
        components: Set<ModelComponent> = [.detector, .depth],
        defaults: UserDefaults = .standard) -> Bool {
        confirmVersionHealthyInternal(
            version, components: components, defaults: defaults,
            retryAttempt: 0)
    }

    private static func confirmVersionHealthyInternal(
        _ version: String, components: Set<ModelComponent>,
        defaults: UserDefaults, retryAttempt: Int) -> Bool {
        func fail(_ reason: String) -> Bool {
            recordModelVerifyFailure(
                "MM42-confirmFailed:\(reason)", version: version)
            let willRetry = retryAttempt < 5
                && reason == "persist"
            setConfirmStatus(ModelConfirmStatus(
                version: version,
                components: components.map(\.rawValue).sorted(),
                lastFailure: reason,
                retryAttempts: retryAttempt,
                retryScheduled: willRetry))
            log.error("confirmVersionHealthy failed \(version, privacy: .public) reason=\(reason, privacy: .public) retry=\(willRetry); staying unconfirmed")
            if willRetry {
                let delay = min(30.0, pow(2.0, Double(retryAttempt)))
                DispatchQueue.global(qos: .utility)
                    .asyncAfter(deadline: .now() + delay) {
                        // 閒置重試：狀態仍 pending 同版才重試，
                        // 已 quarantine/切換則不復活確認。
                        guard pendingHealth(defaults: defaults)?
                                .version == version
                                || pointerState(defaults: defaults)?
                                    .trialRecord(forVersion: version)?
                                    .mask != 0
                        else { return }
                        _ = confirmVersionHealthyInternal(
                            version, components: components,
                            defaults: defaults,
                            retryAttempt: retryAttempt + 1)
                    }
            }
            return false
        }
        guard !components.isEmpty else { return fail("empty") }
        storeLock.lock()
        guard !isFailedVersion(version, defaults: defaults),
              var state = pointerState(defaults: defaults),
              state.pendingConsistent,
              var record = state.trialRecord(forVersion: version)
        else {
            storeLock.unlock()
            return fail("stateMismatch")
        }
        // 已確認元件重複 confirm（F1 介面驗證免 smoke
        // 的常態重載）冪等成功：不報 MM42、不重寫指標；
        // 仍記殼 mask（本次確實在此殼載入成功）。
        if components.allSatisfy({
            record.state(for: $0) == .confirmed
        }) {
            _ = recordLastConfirmedShellLocked(
                components: components, defaults: defaults)
            storeLock.unlock()
            setConfirmStatus(ModelConfirmStatus(
                version: version,
                components: components.map(\.rawValue).sorted(),
                lastFailure: nil, retryAttempts: retryAttempt,
                retryScheduled: false))
            return true
        }
        for component in components {
            record.set(.confirmed,
                       attempts: max(1, record.attempts(
                           for: component)),
                       for: component)
        }
        guard state.setTrialRecord(record, forVersion: version)
        else {
            storeLock.unlock()
            return fail("stateMismatch")
        }
        guard writePointerStateLocked(state, defaults: defaults)
        else {
            storeLock.unlock()
            return fail("persist")
        }
        // 指標確認落盤後才記殼 mask：兩者之間 crash，
        // 下一程序殼不符重走試用，不洗白。
        _ = recordLastConfirmedShellLocked(
            components: components, defaults: defaults)
        for component in components {
            trialAttemptedThisProcess.remove(
                "\(version)|\(component.rawValue)")
        }
        storeLock.unlock()
        setConfirmStatus(ModelConfirmStatus(
            version: version,
            components: components.map(\.rawValue).sorted(),
            lastFailure: nil, retryAttempts: retryAttempt,
            retryScheduled: false))
        log.info("downloaded models \(version, privacy: .public) confirmed healthy components=\(components.map(\.rawValue).sorted().joined(separator: ","), privacy: .public) mask=\(record.mask)")
        return true
    }

    /// 隔離失敗版：先原子標 tombstone（新 lease 一律
    /// 拒），再 failed 集合落盤、指標原子提交；實體
    /// 刪除只在 lease count=0 且 generation 相符時由
    /// lease manager 執行（未 leased 立即認領刪除）。
    /// active 被隔離時 previous 提升前恢復其 trial
    /// 記錄：previous 若服役元件 attempted 且跨程序
    /// 未確認，不得無閘服役——連 previous 一併
    /// quarantine 退 bundled；untested/confirmed 才
    /// 提升並進試用閘（pending=previous）。previous
    /// 無合法 hash 不提升（退 bundled，previous 仍留
    /// 離線候選但其 trial 記錄保留）。
    static func quarantineFailedVersion(
        _ version: String,
        defaults: UserDefaults = .standard) {
        guard HotUpdater.packVersionKey(version) != nil else { return }
        let tombstone = markTombstone(version: version)
        storeLock.lock()
        recordFailedVersionLocked(version, defaults: defaults)
        for component in ModelComponent.allCases {
            trialAttemptedThisProcess.remove(
                "\(version)|\(component.rawValue)")
        }
        var alsoQuarantinePrevious: String?
        if var state = pointerState(defaults: defaults) {
            if state.activeVersion == version {
                if let previous = state.previousVersion,
                   HotUpdater.packVersionKey(previous) != nil,
                   previous != version,
                   !isFailedVersion(previous, defaults: defaults),
                   let previousHash = state.previousHash,
                   HotUpdater.isLowercaseHex64(previousHash) {
                    // 提升前恢復 previous pending mask；
                    // attempted 跨程序未確認（服役元件）
                    // 不得無閘服役，quarantine previous。
                    // 已持 storeLock，直接讀服役元件。
                    let serving = servingComponentsStorage
                    let decision = evaluateTrialGate(
                        state: state, version: previous,
                        components: serving,
                        attemptedThisProcess:
                            trialAttemptedThisProcess)
                    if decision == .quarantine
                        || decision == .corrupt {
                        alsoQuarantinePrevious = previous
                        state.activeVersion = nil
                        state.activeHash = nil
                        state.activeTrial = .confirmedAll
                        state.pendingVersion = nil
                        state.previousVersion = nil
                        state.previousHash = nil
                        state.previousTrial = .confirmedAll
                    } else {
                        state.activeVersion = previous
                        state.activeHash = previousHash
                        state.activeTrial = state.previousTrial
                        state.previousVersion = nil
                        state.previousHash = nil
                        state.previousTrial = .confirmedAll
                        state.syncPending()
                    }
                } else {
                    state.activeVersion = nil
                    state.activeHash = nil
                    state.activeTrial = .confirmedAll
                    state.pendingVersion = nil
                }
            } else if state.previousVersion == version {
                state.previousVersion = nil
                state.previousHash = nil
                state.previousTrial = .confirmedAll
            }
            if !writePointerStateLocked(state, defaults: defaults) {
                log.error("quarantine pointer commit failed for \(version, privacy: .public); failed-set isolation stands")
            }
        } else {
            recordModelVerifyFailure(
                "MM23-quarantinePointerCorrupt", version: version)
        }
        storeLock.unlock()
        if let alsoQuarantinePrevious {
            log.error("previous \(alsoQuarantinePrevious, privacy: .public) attempted unconfirmed across processes; quarantining instead of ungated promotion")
            quarantineFailedVersion(
                alsoQuarantinePrevious, defaults: defaults)
        }
        if tombstone.leased {
            log.error("downloaded models \(version, privacy: .public) quarantined; deletion deferred until lease release gen=\(tombstone.generation)")
        } else {
            // 未 leased：認領刪除（generation 相符才刪）。
            leaseLock.lock()
            let canDelete = (sharedLeaseCounts[version] ?? 0) == 0
                && (leaseGenerations[version] ?? 0)
                    == tombstone.generation
                && !deletingVersions.contains(version)
            if canDelete { deletingVersions.insert(version) }
            leaseLock.unlock()
            if canDelete {
                performDeferredDeletion(version: version)
            }
            log.error("downloaded models \(version, privacy: .public) quarantined as failed")
        }
    }

    private static func servingComponents()
        -> Set<ModelComponent> {
        storeLock.lock(); defer { storeLock.unlock() }
        return servingComponentsStorage
    }

    // MARK: - Smoke WAL

    private static func smokeWALRecords(
        defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: smokeWALKey) ?? [])
    }

    /// WAL 同步落盤 + 讀回確認：未受信任模型載入前
    /// 寫 smokeStarted，讀回不符不載入（fail-closed）。
    @discardableResult
    private static func writeSmokeWAL(
        version: String, hash: String,
        component: ModelComponent, phase: String,
        defaults: UserDefaults) -> Bool {
        let prefix = "\(version)|\(hash)|\(component.rawValue)|"
        let record = prefix + phase
        storeLock.lock()
        var records = smokeWALRecords(defaults: defaults)
        records = records.filter { !$0.hasPrefix(prefix) }
        records.insert(record)
        // 上限防無界成長：保留最近 64 筆（字典序截斷
        // 只影響舊 passed/failed 診斷，failed 版另有
        // failedVersions 集合把關）。
        if records.count > 64 {
            records = Set(records.sorted().suffix(64))
        }
        defaults.set(Array(records), forKey: smokeWALKey)
        let ok = defaults.synchronize()
            && smokeWALRecords(defaults: defaults).contains(record)
        if phase == "smokeStarted", ok {
            activeSmokeKeys.insert(record)
        } else {
            activeSmokeKeys.remove(prefix + "smokeStarted")
        }
        storeLock.unlock()
        if !ok {
            recordModelVerifyFailure(
                "MM43-smokeWALPersist", version: version)
        }
        return ok
    }

    private static func smokeWALPhase(
        version: String, hash: String,
        component: ModelComponent,
        defaults: UserDefaults) -> String? {
        let prefix = "\(version)|\(hash)|\(component.rawValue)|"
        return smokeWALRecords(defaults: defaults)
            .first { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
    }

    /// 啟動復原：發現未完成 smokeStarted（非本程序
    /// 進行中）= 載入中 crash，quarantine 該版、刪
    /// retained staging，永不重試同版同雜湊（failed
    /// 集合 + smokeFailed WAL 雙把關）。各入口呼叫，
    /// 進行中 smoke 以 activeSmokeKeys 豁免。
    static func recoverIncompleteSmokeWAL(
        defaults: UserDefaults = .standard) {
        storeLock.lock()
        let records = smokeWALRecords(defaults: defaults)
        let active = activeSmokeKeys
        storeLock.unlock()
        var incomplete: [(version: String, hash: String,
                          component: ModelComponent)] = []
        for record in records where record.hasSuffix("|smokeStarted")
            && !active.contains(record) {
            let parts = record.split(separator: "|")
                .map(String.init)
            guard parts.count == 4,
                  HotUpdater.packVersionKey(parts[0]) != nil,
                  let component = ModelComponent(rawValue: parts[2])
            else { continue }
            incomplete.append((parts[0], parts[1], component))
        }
        for item in incomplete {
            log.error("incomplete smoke WAL \(item.version, privacy: .public) \(item.component.rawValue, privacy: .public); quarantining, never retry same version+hash")
            _ = writeSmokeWAL(
                version: item.version, hash: item.hash,
                component: item.component, phase: "smokeFailed",
                defaults: defaults)
            if let base = try? modelsBaseDirectory() {
                try? FileManager.default.removeItem(
                    at: retainedStagingURL(
                        base: base, version: item.version))
            }
            quarantineFailedVersion(item.version, defaults: defaults)
        }
    }

    // MARK: - InstallDeferred 持久待辦

    private static func recordDeferredInstall(
        version: String, reason: String,
        defaults: UserDefaults) {
        storeLock.lock()
        var attempts = 1
        if let raw = defaults.string(forKey: deferredInstallKey) {
            let parts = raw.split(separator: "|").map(String.init)
            if parts.count >= 2, parts[0] == version,
               let prior = Int(parts[1]) {
                attempts = prior + 1
            }
        }
        // 退避上限 300 秒：2,4,8,... 封頂。
        let backoff = min(300.0, pow(2.0, Double(min(attempts, 9))))
        let next = Date().addingTimeInterval(backoff)
        let raw = "\(version)|\(attempts)|"
            + "\(next.timeIntervalSince1970)|\(reason)"
        defaults.set(raw, forKey: deferredInstallKey)
        _ = defaults.synchronize()
        storeLock.unlock()
        log.info("model install deferred \(version, privacy: .public) reason=\(reason, privacy: .public) attempts=\(attempts) backoff=\(backoff)s")
    }

    private static func clearDeferredInstall(
        version: String, defaults: UserDefaults) {
        storeLock.lock()
        if let raw = defaults.string(forKey: deferredInstallKey),
           raw.split(separator: "|").first.map(String.init)
               == version {
            defaults.removeObject(forKey: deferredInstallKey)
            _ = defaults.synchronize()
        }
        storeLock.unlock()
    }

    /// 待安裝狀態（供 UI 揭露）：掃 retained staging
    /// 目錄為準（持久待辦），退避記帳為輔。
    static func deferredInstallStatus(
        defaults: UserDefaults = .standard)
        -> ModelDeferredInstallStatus {
        var status = ModelDeferredInstallStatus()
        status.detectionRunning = isDetectionRunning()
        if let base = try? modelsBaseDirectory(),
           let entries = try? FileManager.default
               .contentsOfDirectory(atPath: base.path) {
            let prefix = ".staging-pending-"
            let retained = entries
                .filter { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)) }
                .filter { HotUpdater.packVersionKey($0) != nil }
                .sorted()
            if let version = retained.last {
                status.version = version
                status.retained = true
            }
        }
        if let raw = defaults.string(forKey: deferredInstallKey) {
            let parts = raw.split(separator: "|").map(String.init)
            if parts.count >= 4 {
                if status.version == nil { status.version = parts[0] }
                status.attempts = Int(parts[1]) ?? 0
                if let epoch = Double(parts[2]) {
                    status.nextRetryAt = Date(
                        timeIntervalSince1970: epoch)
                }
                status.lastReason = parts[3]
            }
        }
        return status
    }

    /// 設定 deferred 重試觸發器：啟動（configure 當下）、
    /// 停止偵測（noteDetectionRunning false）、lease
    /// release、回前景（UIApplicationDidBecomeActive）
    /// 皆掃 retained staging 重試；偵測中/退避未到不搶。
    static func configureDeferredRetry(
        shellVersion: String,
        initialForeground: Bool = false,
        isDetectionRunning provider: (() -> Bool)? = nil,
        healthCheck: ((DownloadedModels) async -> Bool)? = nil,
        onInstalled: (@MainActor () -> Void)? = nil) {
        setAppForegroundSnapshot(initialForeground)
        storeLock.lock()
        deferredRetryShellVersion = shellVersion
        detectionRunningProvider = provider
        deferredRetryHealthCheck = healthCheck
        if let onInstalled {
            deferredRetryOnInstalled = onInstalled
        }
        let installObserver = !deferredRetryObserverInstalled
        deferredRetryObserverInstalled = true
        storeLock.unlock()
        if installObserver {
            NotificationCenter.default.addObserver(
                forName: Notification.Name(
                    "UIApplicationDidBecomeActiveNotification"),
                object: nil, queue: nil) { _ in
                setAppForegroundSnapshot(true)
                scheduleDeferredRetry(reason: "foreground")
            }
            for name in [
                "UIApplicationWillResignActiveNotification",
                "UIApplicationDidEnterBackgroundNotification"] {
                NotificationCenter.default.addObserver(
                    forName: Notification.Name(name),
                    object: nil, queue: nil) { _ in
                    setAppForegroundSnapshot(false)
                }
            }
        }
        scheduleDeferredRetry(reason: "startup")
    }

    private static func scheduleDeferredRetry(reason: String) {
        // 冷啟動閘門未開（介面未 ready、使用者未啟動/
        // 停止偵測）：不掃目錄、不 smoke，retained
        // staging 原地保留，allowDeferredModelWork
        // 開啟時再排（v1.42 單一路徑）。
        guard isDeferredModelWorkAllowed else { return }
        storeLock.lock()
        let shell = deferredRetryShellVersion
        let healthCheck = deferredRetryHealthCheck
        let onInstalled = deferredRetryOnInstalled
        storeLock.unlock()
        guard let shell else { return }
        // F1：retained 目錄掃描亦在 detached 內做，
        // configure（engine init/主執行緒）不同步碰 FS。
        Task.detached(priority: .utility) {
            guard deferredInstallStatus().retained else { return }
            let outcome = await retryDeferredInstallIfIdle(
                shellVersion: shell, healthCheck: healthCheck,
                trigger: reason)
            // 安裝成功只換指標：通知呼叫端閒置 reload
            // 成對載入確認（偵測中由呼叫端排隊/停止後
            // 補上，不在此換服役模型）。
            if case .installed = outcome, let onInstalled {
                await MainActor.run { onInstalled() }
            }
        }
    }

    /// 閒置重試 retained staging：偵測中、退避未到、
    /// 無 retained 回 nil；其餘走 attemptRetainedStaging
    /// （重驗+smoke+install，smoke 前再查 isRunning）。
    @discardableResult
    static func retryDeferredInstallIfIdle(
        shellVersion: String,
        defaults: UserDefaults = .standard,
        healthCheck: ((DownloadedModels) async -> Bool)? = nil,
        trigger: String = "manual")
        async -> ModelDownloadOutcome? {
        recoverIncompleteSmokeWAL(defaults: defaults)
        let status = deferredInstallStatus(defaults: defaults)
        guard status.retained, let version = status.version
        else { return nil }
        if isDetectionRunning() {
            recordDeferredInstall(
                version: version, reason: "detectionRunning",
                defaults: defaults)
            return .installDeferred(version)
        }
        if let next = status.nextRetryAt, next > Date(),
           trigger != "manual" {
            return .installDeferred(version)
        }
        guard HotUpdater.shellVersionParts(shellVersion) != nil
        else { return nil }
        stateLock.lock()
        if inFlight {
            stateLock.unlock()
            return .busy
        }
        inFlight = true
        stateLock.unlock()
        defer {
            stateLock.lock()
            inFlight = false
            stateLock.unlock()
        }
        let outcome = await attemptRetainedStaging(
            shellVersion: shellVersion, defaults: defaults,
            healthCheck: healthCheck)
        if let outcome {
            setOutcome(outcome)
            if case .installed = outcome {
                clearDeferredInstall(
                    version: version, defaults: defaults)
            }
        }
        return outcome
    }

    /// 目前殼版號：呼叫端明傳優先，nil 時讀 bundle
    /// CFBundleShortVersionString；讀不到/格式不合法
    /// 回 nil（minShell 檢查 fail-closed，不猜版號）。
    static func resolvedShellVersion(
        _ provided: String?, bundle: Bundle = .main) -> String? {
        let shell = provided ?? bundle.object(
            forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String
        guard let shell,
              HotUpdater.shellVersionParts(shell) != nil
        else { return nil }
        return shell
    }

    /// 離線入口：重驗已裝下載版（簽章 + 逐檔雜湊 + 目錄
    /// 精確比對 + minShell 對目前殼版號）才回傳；active
    /// 損壞/已隔離/activeHash 缺失或非法退上一版；
    /// highestSeen/failed/pending 記錄損壞一律不選
    /// 下載版。皆不可用回 nil，呼叫端退 bundled。
    /// components = 本次真正會載入的元件（相對深度模式
    /// 只傳 [.detector]）：只消耗這些元件的 pending
    /// attempt——untested 元件首次被選中記 attempted
    /// 並落盤才服役；attempted 元件跨程序未確認重現
    /// 先隔離該版再退上一版/bundled（壞包不 crash-loop）；
    /// 未傳入的元件（相對模式的 depth）保持 untested
    /// 無限期 pending，不 increment、不 quarantine。
    /// 已確認元件若未在此殼成功載入（殼變更/記錄缺失）
    /// 同樣先記 attempted 落盤（殼試用，F1），回傳
    /// confirmedMask 不含該元件、呼叫端必 smoke；
    /// 已在此殼確認者 confirmedMask 含之、可免 smoke。
    /// 回傳值帶 shared lease 登記選中版號，涵蓋呼叫端
    /// load→confirm/quarantine，呼叫端用完 release。
    /// 每次呼叫全量雜湊約 15MB，只在載入模型時呼叫，
    /// 不可逐幀。
    static func verifiedInstalledModels(
        components: Set<ModelComponent> = [.detector, .depth],
        shellVersion: String? = nil,
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main) -> DownloadedModels? {
        recoverIncompleteSmokeWAL(defaults: defaults)
        noteServingComponents(components)
        guard !components.isEmpty,
              HotUpdater.isActivationAllowed,
              let shell = resolvedShellVersion(
                  shellVersion, bundle: bundle),
              let base = try? modelsBaseDirectory() else { return nil }
        // 隔離未確認試用後重選上一版，最多三輪
        // （active 被隔離 → previous 提升恢復其 trial；
        // previous attempted 跨程序未確認亦 quarantine
        // 退 bundled，不無閘服役）。
        for _ in 0..<3 {
            guard !highestSeenCorrupt(defaults: defaults),
                  !failedRecordCorrupt(defaults: defaults),
                  !pendingHealthCorrupt(defaults: defaults),
                  !pointerStateCorrupt(defaults: defaults),
                  let pointer = pointerState(defaults: defaults)
            else {
                recordModelVerifyFailure("MM24-stateCorruptOffline")
                log.error("model store state record corrupt; refusing downloaded models offline")
                return nil
            }
            var candidates: [(version: String, hash: String?)] = []
            if let active = pointer.activeVersion,
               HotUpdater.packVersionKey(active) != nil {
                // activeHash 缺失/非法：內容身分無從綁定，
                // 拒選 active（不因格式錯誤就略過雜湊檢查）。
                if let hash = pointer.activeHash,
                   HotUpdater.isLowercaseHex64(hash) {
                    candidates.append((active, hash))
                } else {
                    recordModelVerifyFailure(
                        "MM25-activeHashMissing", version: active)
                    log.error("active model hash missing/illegal; refusing active \(active, privacy: .public)")
                }
            }
            if let previous = pointer.previousVersion,
               HotUpdater.packVersionKey(previous) != nil,
               previous != candidates.first?.version {
                let hash = pointer.previousHash
                // previousHash 有記錄但非法同樣拒選；無記錄
                // 為舊版安裝遺留，靠簽章+最高已見綁定，
                // 且不得被提升為 active（見 quarantine）。
                if hash.map(HotUpdater.isLowercaseHex64) ?? true {
                    candidates.append((previous, hash))
                }
            }
            var selected: DownloadedModels?
            for candidate in candidates
            where !isFailedVersion(candidate.version,
                                   defaults: defaults) {
                let dir = base.appending(
                    path: candidate.version,
                    directoryHint: .isDirectory)
                // 先取 shared lease 再重驗：安裝端 exclusive
                // /prune 不得在重驗→load 窗口刪換目錄。
                // exclusive 忙碌逾時回 nil 退 bundled，
                // 不記模型失敗、不 quarantine。
                guard let leaseGeneration = acquireSharedLease(
                        version: candidate.version)
                else {
                    log.error("model lease busy (install in progress); refusing downloaded models this round")
                    return nil
                }
                // 目錄不存在（競態消失/被清）：不記模型
                // 失敗、不 quarantine，跳過候選退上一版/
                // bundled，線上檢查同版修復路徑會重下載。
                guard FileManager.default.fileExists(
                        atPath: dir.path)
                else {
                    recordModelVerifyFailure(
                        "MM38-dirMissing",
                        version: candidate.version)
                    releaseSharedLease(
                        version: candidate.version,
                        generation: leaseGeneration)
                    continue
                }
                if var models = verifyInstalledDirectory(
                    dir, version: candidate.version,
                    expectedCanonicalHash: candidate.hash,
                    shellVersion: shell, defaults: defaults) {
                    let lease = ModelLoadLease()
                    lease.register(version: candidate.version,
                                   generation: leaseGeneration)
                    // register 已登記計數，但 acquire 的計數
                    // 才是本函式取得的那一份：register 不
                    // 增計數（只記版號），釋放時 release 一次
                    // 與 acquire 配對，不重複計數。
                    models.lease = lease
                    models.pendingMask = pointer
                        .trialRecord(forVersion: candidate.version)?
                        .mask ?? 0
                    selected = models
                    break
                }
                releaseSharedLease(
                    version: candidate.version,
                    generation: leaseGeneration)
                log.error("downloaded models \(candidate.version, privacy: .public) failed re-verification; falling back")
            }
            guard var selected else { return nil }
            // 試用閘（線上/離線共用 evaluateTrialGate）：
            // 只看本次真正載入元件；previous 候選同樣過閘
            // （其 trial 記錄獨立保留）。attempted 跨程序
            // 未確認 → quarantine 整版後重選；untested
            // 首次嘗試記 attempted 落盤才服役；未載入元件
            // （相對模式 depth）attempted/untested 皆保留
            // 原記錄，不 quarantine、不 increment。
            storeLock.lock()
            guard var state = pointerState(defaults: defaults),
                  state.pendingConsistent,
                  var record = state.trialRecord(
                      forVersion: selected.version)
            else {
                storeLock.unlock()
                recordModelVerifyFailure(
                    "MM26-trialStateChanged",
                    version: selected.version)
                selected.lease?.release()
                return nil
            }
            let decision = evaluateTrialGate(
                state: state, version: selected.version,
                components: components,
                attemptedThisProcess: trialAttemptedThisProcess)
            // 殼試用（F1）：已確認但未在此殼成功載入的
            // 本次元件，先退回 attempted 落盤才服役並必
            // smoke；crash 下一程序由上方同一試用閘
            // quarantine。未載入元件不消耗、不標記。
            let shellProvenMask = lastConfirmedShellMaskLocked(
                shell: shell, defaults: defaults)
            let shellUnproven = components.filter {
                record.state(for: $0) == .confirmed
                    && shellProvenMask & $0.bit == 0
            }.sorted { $0.rawValue < $1.rawValue }
            let markAttempted: [ModelComponent]
            switch decision {
            case .corrupt:
                storeLock.unlock()
                recordModelVerifyFailure(
                    "MM44-trialGateCorrupt",
                    version: selected.version)
                selected.lease?.release()
                return nil
            case .quarantine:
                storeLock.unlock()
                log.error("downloaded models \(selected.version, privacy: .public) component attempted but never confirmed; quarantining")
                quarantineFailedVersion(selected.version,
                                        defaults: defaults)
                selected.lease?.release()
                continue
            case .notPending:
                markAttempted = shellUnproven
            case .serve(let mark):
                markAttempted = (mark + shellUnproven)
                    .sorted { $0.rawValue < $1.rawValue }
            }
            if !markAttempted.isEmpty {
                for component in markAttempted {
                    record.set(
                        .attempted,
                        attempts: max(
                            1, record.attempts(for: component)),
                        for: component)
                }
                guard state.setTrialRecord(
                        record, forVersion: selected.version),
                      writePointerStateLocked(
                        state, defaults: defaults)
                else {
                    storeLock.unlock()
                    selected.lease?.release()
                    return nil
                }
                for component in markAttempted {
                    trialAttemptedThisProcess.insert(
                        "\(selected.version)|\(component.rawValue)")
                }
                if !shellUnproven.isEmpty {
                    log.info("shell trial: downloaded models \(selected.version, privacy: .public) shell=\(shell, privacy: .public) components=\(shellUnproven.map(\.rawValue).joined(separator: ","), privacy: .public) marked attempted before first load on this shell; smoke required")
                }
            }
            selected.pendingMask = record.mask
            // 標記後仍 confirmed 者才可免 smoke：殼試用/
            // pending 元件已退 attempted，不在此 mask。
            selected.confirmedMask = ModelComponent.allCases
                .filter { record.state(for: $0) == .confirmed }
                .reduce(0) { $0 | $1.bit }
            storeLock.unlock()
            return selected
        }
        return nil
    }

    /// 目錄重驗：complete.json 標記綁 manifest 雜湊，
    /// manifest 驗簽 + 內容契約 + minShell 對目前殼版號
    /// （離線亦查：殼降版/換殼後舊下載版不得續用），
    /// 逐檔 size/串流 SHA-256，目錄檔案集合精確比對
    /// （額外/隱藏/symlink 一律拒）。expectedCanonicalHash
    /// 有給但格式非法一律拒（不得略過綁定）；該版已隔離、
    /// 最高已見記錄損壞/遺失、版號高於最高已見、或同版
    /// 內容與最高已見雜湊不符，一律拒。
    static func verifyInstalledDirectory(
        _ dir: URL, version: String,
        expectedCanonicalHash: String? = nil,
        shellVersion: String,
        defaults: UserDefaults = .standard) -> DownloadedModels? {
        // 每道 guard 分開記錄 MM 診斷碼（原為單一複合
        // guard 只回 nil，真機失敗無從定位是哪道）；
        // 判定條件與原複合 guard 完全相同，只加診斷。
        func fail(_ code: String) -> DownloadedModels? {
            recordModelVerifyFailure(code, version: version)
            return nil
        }
        guard let dirValues = try? dir.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink != true
        else { return fail("MM01-dir") }
        guard let markerData = HotUpdater.readRegularFile(
                at: dir.appending(path: "complete.json"),
                cap: 64 * 1024),
              let marker = parseCompleteMarker(markerData)
        else { return fail("MM02-marker") }
        guard marker.version == version
        else { return fail("MM03-markerVersion") }
        guard let manifestData = HotUpdater.readRegularFile(
                at: dir.appending(path: "manifest.json"),
                cap: HotUpdater.maxManifestBytes)
        else { return fail("MM04-manifestRead") }
        guard HotUpdater.sha256Hex(manifestData)
                == marker.manifestSha256
        else { return fail("MM05-manifestHash") }
        guard let manifest = try? HotUpdater.parseManifest(
                manifestData)
        else { return fail("MM06-manifestParse") }
        guard manifest.version == version
        else { return fail("MM07-manifestVersion") }
        guard (try? HotUpdater.verifySignatureOnly(manifest)) != nil
        else { return fail("MM08-signature") }
        guard validateModelManifest(manifest)
        else { return fail("MM09-contract") }
        guard HotUpdater.isSanePackVersion(manifest.version),
              HotUpdater.isAtOrAboveReplayFloor(manifest.version)
        else { return fail("MM10-versionFloor") }
        guard HotUpdater.shellVersionParts(shellVersion) != nil,
              HotUpdater.version(
                  shellVersion, isAtLeast: manifest.minShellVersion)
        else { return fail("MM11-minShell") }
        guard !isFailedVersion(version, defaults: defaults)
        else { return fail("MM12-failedVersion") }
        let canonicalHash = HotUpdater.sha256Hex(
            HotUpdater.canonicalData(manifest))
        if let expectedCanonicalHash {
            guard HotUpdater.isLowercaseHex64(expectedCanonicalHash),
                  canonicalHash == expectedCanonicalHash
            else { return fail("MM13-canonicalHash") }
        }
        // 最高已見綁定：安裝流程在切換前必先記錄高水位，
        // 故已裝目錄重驗時記錄缺失/損壞 = 證據遺失，
        // fail-closed；版號不得高於已見，同版內容須與
        // 已見雜湊一致（已見雜湊為空為舊記錄，靠簽章與
        // activeHash 綁定，不在此放寬同版異內容線上重裝）。
        guard !highestSeenCorrupt(defaults: defaults),
              let seen = highestSeenRecord(defaults: defaults),
              let seenKey = HotUpdater.packVersionKey(seen.version),
              let versionKey = HotUpdater.packVersionKey(version)
        else { return fail("MM14-highestSeenMissing") }
        let seenOrder = HotUpdater.keyCompare(versionKey, seenKey)
        guard seenOrder <= 0,
              seenOrder < 0 || seen.hash == nil
                  || seen.hash == canonicalHash
        else { return fail("MM15-highestSeenBinding") }
        guard directoryContentsMatch(dir: dir, manifest: manifest)
        else { return fail("MM16-contents") }
        let resolvedDir = dir.resolvingSymlinksInPath()
            .standardizedFileURL
        for file in manifest.files {
            let dest = file.path.split(separator: "/")
                .reduce(dir) { $0.appending(path: String($1)) }
            guard HotUpdater.isPath(dest, inside: resolvedDir)
            else { return fail("MM17a-isPath:\(file.path)") }
            guard let values = try? dest.resourceValues(
                      forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                .fileSizeKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true
            else { return fail("MM17b-regular:\(file.path)") }
            guard values.fileSize == file.size
            else {
                return fail("MM17c-size:\(file.path)"
                    + " actual=\(values.fileSize ?? -1)"
                    + " expected=\(file.size)")
            }
            // 雜湊走 HotUpdater.fileHashHex（與 UI 通道
            // VM16d 同一結論）：<=8MB 的 Manifest.json/
            // model.mlmodel 走真機已證明的 readRegularFile
            // + sha256Hex 路徑，不經串流；weight.bin 大檔
            // 才串流。原直接 streamingSHA256Hex 全檔串流，
            // 且失敗只回 nil 分不清讀取錯誤與內容不符；
            // 現記錄實際 hash 前綴，nil = 讀取/大小中途
            // 變化，prefix 不符 = 內容確實不同。
            let actualHash = HotUpdater.fileHashHex(
                at: dest, expectedSize: file.size)
            guard actualHash == file.sha256
            else {
                return fail("MM18-hash:\(file.path)"
                    + " actual=\(actualHash?.prefix(12) ?? "nil")"
                    + " expected=\(file.sha256.prefix(12))")
            }
        }
        func packageURL(_ path: String) -> URL {
            path.split(separator: "/")
                .reduce(dir) { $0.appending(path: String($1)) }
        }
        return DownloadedModels(
            version: version,
            detectorURL: packageURL(detectorPackagePath),
            depthURL: packageURL(depthPackagePath),
            canonicalHash: canonicalHash,
            minShellVersion: manifest.minShellVersion)
    }

    private struct CompleteMarker {
        var version: String
        var manifestSha256: String
    }

    private static func parseCompleteMarker(
        _ data: Data) -> CompleteMarker? {
        guard !data.contains(0x5c),
              HotUpdater.hasNoDuplicateJSONKeys(data),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              Set(dict.keys) == ["version", "manifestSha256"],
              let version = dict["version"] as? String,
              let sha = dict["manifestSha256"] as? String,
              HotUpdater.packVersionKey(version) != nil,
              HotUpdater.isLowercaseHex64(sha)
        else { return nil }
        return CompleteMarker(version: version, manifestSha256: sha)
    }

    private static func directoryContentsMatch(
        dir: URL, manifest: HotUpdateManifest) -> Bool {
        var expectedFiles = Set(manifest.files.map(\.path))
        expectedFiles.formUnion(["manifest.json", "complete.json"])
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
        let basePath = dir.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey,
                                         .isDirectoryKey,
                                         .isSymbolicLinkKey],
            options: []) else { return false }
        var actualFiles: Set<String> = []
        var actualDirs: Set<String> = []
        for case let url as URL in enumerator {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(basePath + "/") else { return false }
            let relative = String(path.dropFirst(basePath.count + 1))
            guard !relative.isEmpty,
                  !relative.split(separator: "/")
                      .contains(where: { $0.hasPrefix(".") }),
                  let values = try? url.resourceValues(
                      forKeys: [.isRegularFileKey, .isDirectoryKey,
                                .isSymbolicLinkKey]),
                  values.isSymbolicLink != true
            else { return false }
            if values.isDirectory == true {
                actualDirs.insert(relative)
            } else if values.isRegularFile == true {
                actualFiles.insert(relative)
            } else {
                return false
            }
        }
        return actualFiles == expectedFiles
            && actualDirs == expectedDirs
    }

    /// 模型 manifest 內容契約（簽章另驗）：恰 6 檔、
    /// parameters 空、size/雜湊格式/總量上限、版號與
    /// minShell 可解析。CoreML 介面契約（偵測640/COCO/深度768
    /// 形狀）由 Detector/DepthEstimator 載入 smoke 把關，
    /// 失敗保留舊模型/退 bundled，不在此重複實作。
    static func validateModelManifest(
        _ manifest: HotUpdateManifest) -> Bool {
        guard HotUpdater.packVersionKey(manifest.version) != nil,
              HotUpdater.shellVersionParts(
                  manifest.minShellVersion) != nil,
              manifest.parameters.isEmpty,
              Set(manifest.files.map(\.path)) == expectedPaths,
              manifest.files.count == expectedPaths.count
        else { return false }
        var total = 0
        for file in manifest.files {
            guard file.size > 0,
                  file.size <= HotUpdater.maxFileBytes,
                  HotUpdater.isLowercaseHex64(file.sha256)
            else { return false }
            total += file.size
            guard total <= HotUpdater.maxTotalBytes else { return false }
        }
        return true
    }

    // MARK: - 下載 / 熱更新模型

    private static let stateLock = NSLock()
    private static var inFlight = false
    private static weak var currentGuard: RedirectGuard?
    private static var lastOutcomeStorage: ModelDownloadOutcome =
        .notChecked

    static var lastOutcome: ModelDownloadOutcome {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastOutcomeStorage
    }

    private static func setOutcome(_ outcome: ModelDownloadOutcome) {
        stateLock.lock()
        lastOutcomeStorage = outcome
        stateLock.unlock()
    }

    static var isDownloadInFlight: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return inFlight
    }

    @discardableResult
    static func cancelInFlightDownload() -> Bool {
        stateLock.lock()
        let guard_ = currentGuard
        stateLock.unlock()
        guard let guard_ else { return false }
        guard_.cancelCurrent()
        return true
    }

    private static func highestSeenRecord(
        defaults: UserDefaults) -> (version: String, hash: String?)? {
        guard let raw = defaults.string(forKey: highestSeenKey)
        else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 2,
              HotUpdater.packVersionKey(String(parts[0])) != nil,
              parts[1].isEmpty
                  || HotUpdater.isLowercaseHex64(String(parts[1]))
        else { return nil }
        return (String(parts[0]),
                parts[1].isEmpty ? nil : String(parts[1]))
    }

    /// 最高已見鍵存在但無法解析/型別錯誤：證據損壞，
    /// 線上不下載、離線不選下載版，且不得覆寫洗白。
    static func highestSeenCorrupt(
        defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: highestSeenKey) != nil
        else { return false }
        return highestSeenRecord(defaults: defaults) == nil
    }

    /// 線上重播下限的狀態快照。floor = max（最高已見、
    /// active、previous、failed 最大值、pending、Models/
    /// 下版號目錄）；hasHistoryEvidence = 最高已見以外
    /// 任一歷史證據存在（active/previous/pending/failed
    /// 非空、其雜湊鍵殘留、或 Models/ 下有版號目錄）。
    /// corrupt = 任一狀態記錄存在但無法解析（最高已見/
    /// failed/pending 損壞、active/previous 非版號、版號
    /// 名稱的非目錄/symlink 條目、Models/ 無法列舉）：
    /// floor 無從可信計算，一律 fail-closed。
    private struct ReplayFloorState {
        var seen: (version: String, hash: String?)?
        var floorVersion: String?
        var hasHistoryEvidence: Bool
        var corrupt: Bool
    }

    private static func replayFloorState(
        defaults: UserDefaults) -> ReplayFloorState {
        var corrupt = highestSeenCorrupt(defaults: defaults)
            || failedRecordCorrupt(defaults: defaults)
            || pendingHealthCorrupt(defaults: defaults)
            || pointerStateCorrupt(defaults: defaults)
        var evidence = false
        var versions: [String] = []
        let seen = highestSeenRecord(defaults: defaults)
        if let seen { versions.append(seen.version) }
        // 指標組以複合記錄為權威（遷移前由舊鍵合成）：
        // 任一欄位非空即歷史證據，版號進 floor 計算；
        // 複合記錄損壞（pointerState nil）證據視同存在
        // 且 corrupt，fail-closed 不洗白。舊鍵鏡像在
        // 複合記錄存在時不讀（鏡像寫一半的殘留不算
        // 證據、也不算損壞，權威記錄已完整提交）。
        if let pointer = pointerState(defaults: defaults) {
            if !pointer.isEmpty { evidence = true }
            for version in [pointer.activeVersion,
                            pointer.previousVersion,
                            pointer.pendingVersion]
                    .compactMap({ $0 }) {
                if HotUpdater.packVersionKey(version) != nil {
                    versions.append(version)
                } else {
                    corrupt = true
                }
            }
            if defaults.object(forKey: pointerStateKey) == nil {
                // 遷移前舊鍵：版號鍵存在但合成不出合法
                // 版號 = 記錄損壞；雜湊鍵殘留（版號已清）
                // 同樣是安裝歷史證據（正常流程兩者同清，
                // 殘留 = 狀態被部分還原/竄改）。
                if defaults.object(forKey: activeVersionKey) != nil,
                   pointer.activeVersion == nil {
                    corrupt = true
                    evidence = true
                }
                if defaults.object(forKey: previousVersionKey) != nil,
                   pointer.previousVersion == nil {
                    corrupt = true
                    evidence = true
                }
                if defaults.object(forKey: activeHashKey) != nil
                    || defaults.object(forKey: previousHashKey) != nil {
                    evidence = true
                }
            }
        } else {
            corrupt = true
            evidence = true
        }
        if defaults.object(forKey: failedVersionsKey) != nil {
            if let failed = defaults.stringArray(
                    forKey: failedVersionsKey) {
                if !failed.isEmpty { evidence = true }
                for version in failed {
                    if HotUpdater.packVersionKey(version) != nil {
                        versions.append(version)
                    } else {
                        corrupt = true
                    }
                }
            } else {
                corrupt = true
            }
        }
        do {
            let base = try modelsBaseDirectory()
            if FileManager.default.fileExists(atPath: base.path) {
                let entries = try FileManager.default
                    .contentsOfDirectory(atPath: base.path)
                for entry in entries
                where HotUpdater.packVersionKey(entry) != nil {
                    evidence = true
                    let url = base.appending(
                        path: entry, directoryHint: .isDirectory)
                    let values = try? url.resourceValues(
                        forKeys: [.isDirectoryKey,
                                  .isSymbolicLinkKey])
                    if values?.isDirectory == true,
                       values?.isSymbolicLink != true {
                        versions.append(entry)
                    } else {
                        // 版號名稱的檔案/symlink 不是合法
                        // 安裝目錄：證據損壞，fail-closed。
                        corrupt = true
                    }
                }
            }
        } catch {
            corrupt = true
        }
        let floor = versions.max {
            HotUpdater.keyCompare(
                HotUpdater.packVersionKey($0) ?? [],
                HotUpdater.packVersionKey($1) ?? []) < 0
        }
        return ReplayFloorState(
            seen: seen, floorVersion: floor,
            hasHistoryEvidence: evidence, corrupt: corrupt)
    }

    /// 記錄最高已見高水位。回傳是否已確實記錄
    /// （含「同版同雜湊已在記錄中」的冪等成功）：
    /// 原為 Void 且各拒寫分支靜默 return、synchronize
    /// 回傳值被丟棄——呼叫端誤以為已記錄而繼續下載/
    /// 安裝，結果新版高於高水位被離線重驗拒選
    /// （MM15）、或防重播下限未抬升。現拒寫/落盤
    /// 失敗一律回 false 並記 MM 診斷，呼叫端必須
    /// 中止（不下載、不安裝、不回 alreadyCurrent）。
    @discardableResult
    private static func recordHighestSeen(
        version: String, canonicalHash: String,
        defaults: UserDefaults) -> Bool {
        guard HotUpdater.isLowercaseHex64(canonicalHash),
              let newKey = HotUpdater.packVersionKey(version)
        else {
            recordModelVerifyFailure(
                "MM30-highWaterInput", version: version)
            return false
        }
        storeLock.lock(); defer { storeLock.unlock() }
        if highestSeenCorrupt(defaults: defaults) {
            // 損壞記錄不覆寫、不洗白。
            recordModelVerifyFailure(
                "MM31-highWaterCorrupt", version: version)
            return false
        }
        // 最後防線（checkAndDownload 已先擋，防狀態在檢查
        // 後被併發改動）：高水位遺失但有歷史證據時拒寫，
        // 不把遺失洗白成「從未見過」；新版低於 floor
        // （含 active/previous/failed/pending/磁碟目錄）
        // 同樣拒寫。拒寫回 false 由呼叫端中止，不再
        // 靠「後續重驗自然 fail-closed」靜默收尾。
        let state = replayFloorState(defaults: defaults)
        if state.corrupt {
            recordModelVerifyFailure(
                "MM32-highWaterStateCorrupt", version: version)
            return false
        }
        if state.seen == nil, state.hasHistoryEvidence {
            recordModelVerifyFailure(
                "MM33-highWaterMissingWithEvidence",
                version: version)
            return false
        }
        if let floor = state.floorVersion,
           let floorKey = HotUpdater.packVersionKey(floor),
           HotUpdater.keyCompare(newKey, floorKey) < 0 {
            recordModelVerifyFailure(
                "MM34-highWaterBelowFloor", version: version)
            return false
        }
        if let existing = highestSeenRecord(defaults: defaults),
           let existingKey = HotUpdater.packVersionKey(existing.version) {
            let order = HotUpdater.keyCompare(newKey, existingKey)
            if order < 0 {
                // 單調不降：已有更高版被見過，本版不得
                // 靠安裝繞過（併發下狀態已變），中止。
                recordModelVerifyFailure(
                    "MM34-highWaterBelowFloor", version: version)
                return false
            }
            if order == 0 {
                if existing.hash == canonicalHash {
                    return true   // 冪等：已記錄同版同內容
                }
                // 同版只補未知雜湊；異內容保留先見者，
                // 後來者中止，不改寫歷史。
                guard existing.hash == nil else {
                    recordModelVerifyFailure(
                        "MM36-highWaterSameVersionDiffHash",
                        version: version)
                    return false
                }
            }
        }
        let raw = "\(version)|\(canonicalHash)"
        defaults.set(raw, forKey: highestSeenKey)
        guard defaults.synchronize(),
              defaults.string(forKey: highestSeenKey) == raw
        else {
            recordModelVerifyFailure(
                "MM35-highWaterPersist", version: version)
            log.error("highest-seen persist failed for \(version, privacy: .public); aborting install path")
            return false
        }
        return true
    }

    private enum SmokeOutcome {
        case passed, failed, deferred
    }

    /// 是否有可用 incumbent（active/previous 未隔離且
    /// 目錄存在）或 bundled 雙模型資源：有則 cpuOnly
    /// smoke 通過不得換掉正常 ANE 舊模型、統計異常可
    /// 擋下載版切換；皆無才緊急降級並揭露。
    private static func incumbentOrBundledAvailable(
        defaults: UserDefaults, bundle: Bundle = .main) -> Bool {
        if let pointer = pointerState(defaults: defaults),
           let base = try? modelsBaseDirectory() {
            for version in [pointer.activeVersion,
                            pointer.previousVersion]
                    .compactMap({ $0 })
            where !isFailedVersion(version, defaults: defaults) {
                if FileManager.default.fileExists(
                    atPath: base.appending(path: version).path) {
                    return true
                }
            }
        }
        let detectorBundled = bundle.url(
            forResource: "YOLO26n", withExtension: "mlmodelc") != nil
            || bundle.url(forResource: "YOLO26n",
                          withExtension: "mlpackage") != nil
        let depthBundled = bundle.url(
            forResource: "YOLO26nDepth",
            withExtension: "mlmodelc") != nil
            || bundle.url(forResource: "YOLO26nDepth",
                          withExtension: "mlpackage") != nil
        return detectorBundled && depthBundled
    }

    /// staging 內建強制 smoke（WAL 把關）：每元件載入前
    /// 同步落盤 smokeStarted 並讀回確認才載入，通過寫
    /// smokePassed，失敗寫 smokeFailed；crash 殘留
    /// smokeStarted 由 recoverIncompleteSmokeWAL
    /// quarantine 永不重試同版同雜湊。detector/depth
    /// 之間再查 isRunning，偵測啟動即 deferred 保留
    /// staging、不搶 ANE（已通過元件 WAL 保留）。
    /// cpuOnly：有 incumbent/bundled 時不允許 fallback
    /// （cpuOnly 通過不得 confirm healthy 換掉 ANE 舊
    /// 模型）；無 incumbent 且 bundled 不可用才緊急
    /// 降級並揭露 lastSmokeDegradation。depth 統計
    /// 異常（近常數/負值為主/近全零/飽和為主）僅在舊
    /// 模型可用時擋切換，bundled 唯一模型不自殺；
    /// 方向/語意不做裝置端閘（離線 golden 把關）。
    private static func stagingSmoke(
        _ models: DownloadedModels,
        defaults: UserDefaults) -> SmokeOutcome {
        // 冷啟動閘門未開：staging smoke 一律延後
        // （回 deferred 保留 staging 待安裝），啟動期
        // 只有服役載入一條 compile 路徑（v1.42）。
        guard isDeferredModelWorkAllowed else {
            return .deferred
        }
        // 與服役成對載入共用 compile 閘門序列化，
        // 不並行 compile/smoke。
        return withModelCompileGate {
            stagingSmokeLocked(models, defaults: defaults)
        }
    }

    private static func stagingSmokeLocked(
        _ models: DownloadedModels,
        defaults: UserDefaults) -> SmokeOutcome {
        recoverIncompleteSmokeWAL(defaults: defaults)
        for component in ModelComponent.allCases {
            if smokeWALPhase(
                version: models.version,
                hash: models.canonicalHash,
                component: component,
                defaults: defaults) == "smokeFailed" {
                log.error("staging smoke previously failed \(models.version, privacy: .public) \(component.rawValue, privacy: .public); never retry same version+hash")
                return .failed
            }
        }
        if isDetectionRunning() { return .deferred }
        let incumbent = incumbentOrBundledAvailable(
            defaults: defaults)
        let allowCPU = !incumbent
        let detector = Detector()
        // v1.54 雙槽 staging：僅前景快照為真才宣告
        // 前景，使 GPU 槽一併 smoke；背景 staging 維持
        // backgroundSafe，不在背景碰 GPU（GPU 槽延後
        // 回前景補建，staging 只證明 ANE 槽）。快照由
        // configureDeferredRetry/生命週期通知維護，
        // 此處 nonisolated 不直讀 UIKit。
        if isAppForegroundSnapshot {
            detector.setExecutionState(.foreground)
        }
        let depth = DepthEstimator()
        defer {
            detector.unload()
            depth.unload()
        }
        guard writeSmokeWAL(
            version: models.version, hash: models.canonicalHash,
            component: .detector, phase: "smokeStarted",
            defaults: defaults) else { return .failed }
        let detectorResult = detector.loadDetailed(
            modelURL: models.detectorURL,
            version: "staging-\(models.version)",
            allowCPUOnlyFallback: allowCPU)
        guard detectorResult.success else {
            _ = writeSmokeWAL(
                version: models.version,
                hash: models.canonicalHash, component: .detector,
                phase: "smokeFailed", defaults: defaults)
            log.error("staging detector smoke failed \(models.version, privacy: .public) units=\(detectorResult.computeUnits, privacy: .public) latencyMs=\(detectorResult.smokeLatencyMs)")
            return .failed
        }
        // GPU-only staging 把關：有 incumbent/bundled
        // 舊模型時，新版缺背景槽（ANE/cpu 皆無）不得
        // confirm 換掉舊模型——PiP 背景偵測是硬要求，
        // 不以前景 GPU 幀率換背景失明。staging 用
        // 全新 Detector 實例，Detector.load 的
        // incumbentHasBackground 守衛看不到舊模型，
        // 故在此層擋（回 .failed 隔離此版、舊模型
        // 不動）。無 incumbent 時放行並由下方降級
        // 揭露記錄，不讓唯一模型自殺。
        if incumbent,
           !detectorResult.backgroundDetectionAvailable {
            _ = writeSmokeWAL(
                version: models.version,
                hash: models.canonicalHash,
                component: .detector,
                phase: "smokeFailed", defaults: defaults)
            recordSmokeDegradation(
                "detector GPU-only staging blocked (incumbent kept, PiP background slot missing) version=\(models.version)")
            log.error("staging detector GPU-only blocked \(models.version, privacy: .public); incumbent kept")
            return .failed
        }
        _ = writeSmokeWAL(
            version: models.version, hash: models.canonicalHash,
            component: .detector, phase: "smokePassed",
            defaults: defaults)
        if detectorResult.cpuOnlyDegraded {
            recordSmokeDegradation(
                "detector cpuOnly emergency (no incumbent/bundled) version=\(models.version)")
        }
        // v1.54 雙槽揭露：缺 GPU 槽（前景慢）或缺背景
        // 槽（PiP 背景不可續跑）不靜默，記降級供診斷。
        if !detectorResult.foregroundGPUAvailable
            || !detectorResult.backgroundDetectionAvailable {
            recordSmokeDegradation(
                "detector slot degraded fgGPU=\(detectorResult.foregroundGPUAvailable) bgANE=\(detectorResult.backgroundDetectionAvailable) version=\(models.version)")
        }
        // detector/depth smoke 之間再查：偵測已啟動就
        // 保留 staging 待閒置，不搶 ANE 跑 depth smoke。
        if isDetectionRunning() { return .deferred }
        guard writeSmokeWAL(
            version: models.version, hash: models.canonicalHash,
            component: .depth, phase: "smokeStarted",
            defaults: defaults) else { return .failed }
        let depthResult = depth.loadDetailed(
            modelURL: models.depthURL,
            version: "staging-\(models.version)",
            backend: .yolo26Depth,
            allowCPUOnlyFallback: allowCPU)
        guard depthResult.success else {
            _ = writeSmokeWAL(
                version: models.version,
                hash: models.canonicalHash, component: .depth,
                phase: "smokeFailed", defaults: defaults)
            log.error("staging depth smoke failed \(models.version, privacy: .public) units=\(depthResult.computeUnits, privacy: .public) latencyMs=\(depthResult.smokeLatencyMs)")
            return .failed
        }
        // 統計異常軟性擋切換（僅舊模型可用時）：近常數/
        // 負值為主/近全零/飽和為主。liveness 已過，
        // 此為切換保護非語意證明；無 incumbent 時放行
        // 並揭露，不讓唯一模型自殺。
        if let diag = depth.lastSmokeDiagnostics,
           diag.isAnomalous {
            if incumbent {
                _ = writeSmokeWAL(
                    version: models.version,
                    hash: models.canonicalHash, component: .depth,
                    phase: "smokeFailed", defaults: defaults)
                recordSmokeDegradation(
                    "depth smoke stats anomalous, switch blocked (incumbent kept) version=\(models.version) \(diag.summary)")
                return .failed
            }
            recordSmokeDegradation(
                "depth smoke stats anomalous but no incumbent; emergency serve version=\(models.version) \(diag.summary)")
        }
        _ = writeSmokeWAL(
            version: models.version, hash: models.canonicalHash,
            component: .depth, phase: "smokePassed",
            defaults: defaults)
        if depthResult.cpuOnlyDegraded {
            recordSmokeDegradation(
                "depth cpuOnly emergency (no incumbent/bundled) version=\(models.version)")
        }
        log.info("staging smoke passed \(models.version, privacy: .public) detectorUnits=\(detectorResult.computeUnits, privacy: .public) detectorMs=\(detectorResult.smokeLatencyMs) depthUnits=\(depthResult.computeUnits, privacy: .public) depthMs=\(depthResult.smokeLatencyMs)")
        return .passed
    }

    /// 外部 healthCheck 同納 WAL：呼叫前雙元件
    /// smokeStarted 落盤確認，偵測中 deferred 不呼叫；
    /// 通過 smokePassed、失敗 smokeFailed。crash 殘留
    /// 由啟動復原 quarantine。
    private static func runHealthCheckWAL(
        _ models: DownloadedModels, defaults: UserDefaults,
        healthCheck: (DownloadedModels) async -> Bool)
        async -> SmokeOutcome {
        recoverIncompleteSmokeWAL(defaults: defaults)
        if isDetectionRunning() { return .deferred }
        for component in ModelComponent.allCases {
            if smokeWALPhase(
                version: models.version,
                hash: models.canonicalHash,
                component: component,
                defaults: defaults) == "smokeFailed" {
                return .failed
            }
            guard writeSmokeWAL(
                version: models.version,
                hash: models.canonicalHash, component: component,
                phase: "smokeStarted", defaults: defaults)
            else { return .failed }
        }
        let ok = await healthCheck(models)
        for component in ModelComponent.allCases {
            _ = writeSmokeWAL(
                version: models.version,
                hash: models.canonicalHash, component: component,
                phase: ok ? "smokePassed" : "smokeFailed",
                defaults: defaults)
        }
        return ok ? .passed : .failed
    }

    private static func retainedStagingURL(
        base: URL, version: String) -> URL {
        base.appending(path: ".staging-pending-\(version)",
                       directoryHint: .isDirectory)
    }

    /// 保留 staging 為待安裝（deferred 持久待辦）並
    /// 記退避狀態；回 installDeferred。
    private static func retainStagingDeferred(
        staging: URL, base: URL, version: String,
        reason: String,
        defaults: UserDefaults) -> ModelDownloadOutcome {
        let retained = retainedStagingURL(
            base: base, version: version)
        if staging.standardizedFileURL
            != retained.standardizedFileURL {
            try? FileManager.default.removeItem(at: retained)
            do {
                try FileManager.default.moveItem(
                    at: staging, to: retained)
            } catch {
                log.error("retain staging failed for \(version, privacy: .public): \(error.localizedDescription, privacy: .public)")
                try? FileManager.default.removeItem(at: staging)
                return .verificationFailed
            }
        }
        recordDeferredInstall(
            version: version, reason: reason, defaults: defaults)
        return .installDeferred(version)
    }

    /// 安裝已下載 staging（detached 執行）：全量重驗
    /// （staging 與既有 dest 皆在 exclusive 外 hash）→
    /// smoke（WAL，偵測中 deferred）→ exclusive
    /// try-acquire（內只 rename+marker 輕驗+pointer+
    /// prune，不做全量 hash）→ pointer 切換：舊 active
    /// 降 previous 並保留其 trial 記錄，新版 untested
    /// pending。安裝失敗不丟棄好 previous（prune 只在
    /// 成功切換後，keep=active+previous+pending+leased）。
    private static func installStaging(
        staging: URL, base: URL, version: String,
        canonicalHash: String, shellVersion: String,
        defaults: UserDefaults,
        preVerified: Bool) -> ModelDownloadOutcome {
        let stagingModels: DownloadedModels
        if preVerified {
            func packageURL(_ path: String) -> URL {
                path.split(separator: "/")
                    .reduce(staging) {
                        $0.appending(path: String($1))
                    }
            }
            stagingModels = DownloadedModels(
                version: version,
                detectorURL: packageURL(detectorPackagePath),
                depthURL: packageURL(depthPackagePath),
                canonicalHash: canonicalHash,
                minShellVersion: shellVersion)
        } else if let verified = verifyInstalledDirectory(
            staging, version: version,
            expectedCanonicalHash: canonicalHash,
            shellVersion: shellVersion, defaults: defaults) {
            stagingModels = verified
        } else {
            try? FileManager.default.removeItem(at: staging)
            return .verificationFailed
        }
        // 既有 dest 全量重驗在 exclusive 外先做。
        let dest = base.appending(path: version,
                                  directoryHint: .isDirectory)
        let destPreVerified = FileManager.default.fileExists(
            atPath: dest.path)
            && verifyInstalledDirectory(
                dest, version: version,
                expectedCanonicalHash: canonicalHash,
                shellVersion: shellVersion,
                defaults: defaults) != nil
        switch stagingSmoke(stagingModels, defaults: defaults) {
        case .failed:
            try? FileManager.default.removeItem(at: staging)
            quarantineFailedVersion(version, defaults: defaults)
            return .healthCheckFailed(version)
        case .deferred:
            return retainStagingDeferred(
                staging: staging, base: base, version: version,
                reason: isDeferredModelWorkAllowed
                    ? "detectionRunning"
                    : "awaitingInterfaceReady",
                defaults: defaults)
        case .passed:
            break
        }
        if isDetectionRunning() {
            return retainStagingDeferred(
                staging: staging, base: base, version: version,
                reason: "detectionRunning", defaults: defaults)
        }
        guard tryAcquireExclusiveLease() else {
            return retainStagingDeferred(
                staging: staging, base: base, version: version,
                reason: "leaseBusy", defaults: defaults)
        }
        defer { releaseExclusiveLease() }
        var aside: URL?
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                if destPreVerified {
                    try? FileManager.default.removeItem(at: staging)
                } else {
                    let asideURL = base.appending(
                        path: ".corrupt-\(UUID().uuidString)",
                        directoryHint: .isDirectory)
                    try FileManager.default.moveItem(
                        at: dest, to: asideURL)
                    aside = asideURL
                    do {
                        try FileManager.default.moveItem(
                            at: staging, to: dest)
                    } catch {
                        try? FileManager.default.moveItem(
                            at: asideURL, to: dest)
                        aside = nil
                        throw error
                    }
                }
            } else {
                try FileManager.default.moveItem(
                    at: staging, to: dest)
            }
        } catch {
            log.error("model install move failed for \(version, privacy: .public): \(error.localizedDescription, privacy: .public)")
            try? FileManager.default.removeItem(at: staging)
            if let aside {
                try? FileManager.default.removeItem(at: aside)
            }
            return .verificationFailed
        }
        if let aside {
            try? FileManager.default.removeItem(at: aside)
        }
        // exclusive 內只輕驗 marker/manifest 綁定（全量
        // hash 已在 exclusive 外對 staging/dest 完成，
        // rename 同卷原子不改內容）。
        guard let markerData = HotUpdater.readRegularFile(
                at: dest.appending(path: "complete.json"),
                cap: 64 * 1024),
              let marker = parseCompleteMarker(markerData),
              marker.version == version,
              let manifestData = HotUpdater.readRegularFile(
                at: dest.appending(path: "manifest.json"),
                cap: HotUpdater.maxManifestBytes),
              HotUpdater.sha256Hex(manifestData)
                == marker.manifestSha256,
              let manifest = try? HotUpdater.parseManifest(
                manifestData),
              HotUpdater.sha256Hex(
                HotUpdater.canonicalData(manifest))
                == canonicalHash
        else {
            quarantineFailedVersion(version, defaults: defaults)
            return .verificationFailed
        }
        storeLock.lock()
        guard var state = pointerState(defaults: defaults),
              state.pendingConsistent
        else {
            storeLock.unlock()
            recordModelVerifyFailure(
                "MM28-pointerCorruptAtSwitch", version: version)
            return .highestSeenCorrupt
        }
        if let current = state.activeVersion,
           HotUpdater.packVersionKey(current) != nil,
           current != version {
            if !isFailedVersion(current, defaults: defaults) {
                // 舊 active 降 previous，trial 記錄原樣
                // 保留（不得覆寫其 pending mask/attempted）。
                state.previousVersion = current
                state.previousHash = state.activeHash.flatMap {
                    HotUpdater.isLowercaseHex64($0) ? $0 : nil
                }
                state.previousTrial = state.activeTrial
            } else {
                state.previousVersion = nil
                state.previousHash = nil
                state.previousTrial = .confirmedAll
            }
        } else if state.activeVersion == version {
            // 同版修復重裝：previous 不動，active trial
            // 重置 untested 重新試用（內容同 canonical）。
        }
        if state.previousVersion == version {
            state.previousVersion = nil
            state.previousHash = nil
            state.previousTrial = .confirmedAll
        }
        state.activeVersion = version
        state.activeHash = canonicalHash
        state.activeTrial = .untestedAll
        state.syncPending()
        let committed = writePointerStateLocked(
            state, defaults: defaults)
        if committed {
            for component in ModelComponent.allCases {
                trialAttemptedThisProcess.remove(
                    "\(version)|\(component.rawValue)")
            }
        }
        storeLock.unlock()
        guard committed else {
            recordModelVerifyFailure(
                "MM29-pointerCommitAtSwitch", version: version)
            return .verificationFailed
        }
        clearDeferredInstall(version: version, defaults: defaults)
        pruneOldVersions(base: base, defaults: defaults)
        log.info("models \(version, privacy: .public) installed (pending mask=3)")
        return .installed(version)
    }

    /// 保留 staging 待安裝的閒置重試（checkAndDownload
    /// 入口、連網前）：掃 .staging-pending-<version>，
    /// 重驗 manifest 簽章/契約/高水位綁定後走
    /// installStaging（重驗+smoke+exclusive）。回 nil =
    /// 無保留 staging 或已陳舊/損壞已清除，呼叫端續走
    /// 線上檢查；回 outcome = 本次已處置（installed/
    /// installDeferred/healthCheckFailed 等），不連網、
    /// 不重下載。
    private static func attemptRetainedStaging(
        shellVersion: String, defaults: UserDefaults,
        healthCheck: ((DownloadedModels) async -> Bool)?)
        async -> ModelDownloadOutcome? {
        guard let base = try? modelsBaseDirectory(),
              FileManager.default.fileExists(atPath: base.path),
              let entries = try? FileManager.default
                .contentsOfDirectory(atPath: base.path)
        else { return nil }
        let prefix = ".staging-pending-"
        let retained = entries
            .filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
            .filter { HotUpdater.packVersionKey($0) != nil }
            .sorted {
                HotUpdater.keyCompare(
                    HotUpdater.packVersionKey($0) ?? [],
                    HotUpdater.packVersionKey($1) ?? []) > 0
            }
        guard let version = retained.first else { return nil }
        // 較舊 retained 只會降版，清除不留積。
        for stale in retained.dropFirst() {
            try? FileManager.default.removeItem(
                at: retainedStagingURL(base: base, version: stale))
        }
        let staging = retainedStagingURL(base: base, version: version)
        func discardAndProceed() -> ModelDownloadOutcome? {
            try? FileManager.default.removeItem(at: staging)
            return nil
        }
        if isFailedVersion(version, defaults: defaults) {
            return discardAndProceed()
        }
        guard let pointer = pointerState(defaults: defaults)
        else { return .highestSeenCorrupt }
        if let active = pointer.activeVersion,
           let activeKey = HotUpdater.packVersionKey(active),
           let versionKey = HotUpdater.packVersionKey(version),
           HotUpdater.keyCompare(versionKey, activeKey) <= 0 {
            // 已安裝同版或 retained 較舊：陳舊清除，續走
            // 線上檢查（alreadyCurrent/pending 判定）。
            return discardAndProceed()
        }
        let floorState = replayFloorState(defaults: defaults)
        if floorState.corrupt
            || (floorState.seen == nil
                && floorState.hasHistoryEvidence) {
            return .highestSeenCorrupt
        }
        if let floor = floorState.floorVersion,
           let floorKey = HotUpdater.packVersionKey(floor),
           let versionKey = HotUpdater.packVersionKey(version),
           HotUpdater.keyCompare(versionKey, floorKey) < 0 {
            return discardAndProceed()
        }
        // manifest 重驗：簽章/契約/minShell/版號一致才
        // 續裝；損壞清除後續走線上重下載修復。
        guard let manifestData = HotUpdater.readRegularFile(
                at: staging.appending(path: "manifest.json"),
                cap: HotUpdater.maxManifestBytes),
              let manifest = try? HotUpdater.parseManifest(
                manifestData),
              manifest.version == version,
              validateModelManifest(manifest),
              HotUpdater.isSanePackVersion(manifest.version),
              HotUpdater.version(
                shellVersion, isAtLeast: manifest.minShellVersion),
              (try? HotUpdater.verifySignatureOnly(manifest)) != nil
        else { return discardAndProceed() }
        let canonicalHash = HotUpdater.sha256Hex(
            HotUpdater.canonicalData(manifest))
        guard recordHighestSeen(
                version: version, canonicalHash: canonicalHash,
                defaults: defaults)
        else { return .highestSeenCorrupt }
        // 全量重驗在 detached 執行（雜湊約 15MB，不堵
        // MainActor）；外部 healthCheck 額外把關同 fresh。
        let stagingModels = await Task.detached(
            priority: .utility) {
            verifyInstalledDirectory(
                staging, version: version,
                expectedCanonicalHash: canonicalHash,
                shellVersion: shellVersion, defaults: defaults)
        }.value
        guard let stagingModels else {
            return discardAndProceed()
        }
        if let healthCheck {
            switch await runHealthCheckWAL(
                stagingModels, defaults: defaults,
                healthCheck: healthCheck) {
            case .failed:
                try? FileManager.default.removeItem(at: staging)
                quarantineFailedVersion(version, defaults: defaults)
                return .healthCheckFailed(version)
            case .deferred:
                recordDeferredInstall(
                    version: version, reason: "detectionRunning",
                    defaults: defaults)
                return .installDeferred(version)
            case .passed:
                break
            }
        }
        return await Task.detached(priority: .utility) {
            installStaging(
                staging: staging, base: base, version: version,
                canonicalHash: canonicalHash,
                shellVersion: shellVersion, defaults: defaults,
                preVerified: false)
        }.value
    }

    /// 檢查並下載模型（首次下載與熱更新同一入口）。
    /// 任一步失敗維持現行下載版/bundled，不半套用；
    /// 結果見回傳值與 lastOutcome。偵測進行中呼叫端不應
    /// 立即 reload 模型（下載本身不碰服役中模型，安裝只
    /// 換目錄指標），停止偵測後再 reload。
    ///
    /// 切換前健康確認內建強制：staging 全量重驗通過後
    /// 以隔離 Detector/DepthEstimator 雙模型 smoke
    /// （stagingSmoke），失敗隔離該版、刪 staging、
    /// active 不動，回 .healthCheckFailed。healthCheck
    /// 參數保留作呼叫端額外把關（同樣失敗即隔離），
    /// 不再是唯一防線；注意 healthCheck 若已把 staging
    /// 模型載入服役物件，失敗時呼叫端須自行成對退回
    /// 舊模型/bundled。安裝 exclusive lease 忙碌回
    /// .installDeferred 並保留 staging，下次呼叫閒置
    /// 重試重驗不重下載。安裝回 .installed 後呼叫端
    /// reload，依真正載入元件 confirmVersionHealthy、
    /// 任一失敗 quarantineFailedVersion 後成對退回。
    @discardableResult
    static func checkAndDownload(
        shellVersion: String,
        defaults: UserDefaults = .standard,
        healthCheck: ((DownloadedModels) async -> Bool)? = nil,
        servingComponents explicitServing:
            Set<ModelComponent>? = nil,
        isDetectionRunning explicitRunning: Bool? = nil)
        async -> ModelDownloadOutcome {
        recoverIncompleteSmokeWAL(defaults: defaults)
        if let explicitServing, !explicitServing.isEmpty {
            noteServingComponents(explicitServing)
        }
        if let explicitRunning {
            noteDetectionRunning(explicitRunning)
        }
        func finish(_ outcome: ModelDownloadOutcome)
            -> ModelDownloadOutcome {
            setOutcome(outcome)
            return outcome
        }
        guard HotUpdater.isActivationAllowed else {
            return finish(.disabled)
        }
        guard HotUpdater.shellVersionParts(shellVersion) != nil else {
            return finish(.invalidManifest)
        }
        stateLock.lock()
        if inFlight {
            stateLock.unlock()
            return finish(.busy)
        }
        inFlight = true
        stateLock.unlock()
        defer {
            stateLock.lock()
            inFlight = false
            currentGuard = nil
            stateLock.unlock()
        }
        // 線上入口先查歷史證據（連 manifest 都不抓）：
        // 最高已見遺失但 active/previous/pending/failed
        // 非空或 Models/ 下有版號目錄 = 高水位證據遺失，
        // fail-closed 回 corrupt/missing，不下載、不寫
        // 高水位；狀態記錄損壞無法算 floor 同樣拒絕。
        // 真正首次安裝（無任何證據）才放行往下抓。
        let preState = replayFloorState(defaults: defaults)
        guard !preState.corrupt,
              !(preState.seen == nil
                && preState.hasHistoryEvidence)
        else {
            log.error("model store highest-seen missing/corrupt with history evidence; refusing online check")
            return finish(.highestSeenCorrupt)
        }
        // 保留 staging 待安裝先閒置重試（連網前、不重
        // 下載；manifest URL 設定損壞也不擋已驗證 staging
        // 的安裝）。已處置即回 outcome，未處置續線上檢查。
        if let retainedOutcome = await attemptRetainedStaging(
            shellVersion: shellVersion, defaults: defaults,
            healthCheck: healthCheck) {
            return finish(retainedOutcome)
        }
        if Task.isCancelled {
            return finish(.cancelled)
        }
        guard let manifestURL = resolvedManifestURL(
            defaults: defaults) else {
            return finish(.invalidManifestURL)
        }
        let deadline = Date().addingTimeInterval(
            overallDeadlineSeconds)
        let guard_ = RedirectGuard(
            allowedHosts: allowedHosts(for: manifestURL),
            allowedPort: manifestURL.port)
        stateLock.lock()
        currentGuard = guard_
        stateLock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = overallDeadlineSeconds
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 2
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let session = URLSession(configuration: config,
                                 delegate: guard_,
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var stagingDir: URL?
        do {
            if Task.isCancelled { throw HotUpdateError.cancelled }
            var request = URLRequest(url: manifestURL)
            request.timeoutInterval = max(
                1, min(30, deadline.timeIntervalSinceNow))
            let manifestData = try await guard_.downloadData(
                request: request, cap: HotUpdater.maxManifestBytes,
                deadline: deadline, session: session)
            if Task.isCancelled { throw HotUpdateError.cancelled }
            let manifest = try HotUpdater.parseManifest(manifestData)
            // 驗簽（既有 hotupdate 公鑰）先於一切內容信任。
            do {
                try HotUpdater.verifySignatureOnly(manifest)
            } catch {
                return finish(.badSignature)
            }
            guard validateModelManifest(manifest),
                  HotUpdater.isSanePackVersion(manifest.version)
            else { return finish(.invalidManifest) }
            guard HotUpdater.version(
                shellVersion, isAtLeast: manifest.minShellVersion)
            else {
                return finish(.incompatibleShell(
                    required: manifest.minShellVersion,
                    shell: shellVersion))
            }
            guard HotUpdater.isAtOrAboveReplayFloor(manifest.version)
            else {
                return finish(.belowReplayFloor(manifest.version))
            }
            let canonicalHash = HotUpdater.sha256Hex(
                HotUpdater.canonicalData(manifest))
            // 狀態記錄損壞/高水位遺失 fail-closed（抓
            // manifest 期間狀態可能被併發改動，重新算）：
            // 最高已見損壞、或遺失但有任一歷史證據
            // （active/previous/pending/failed 非空、
            // Models/ 下版號目錄），不得當從未見過放行/
            // 洗白；failed/pending/active/previous 記錄
            // 損壞無法算 floor 同樣拒絕。不下載模型檔、
            // 不寫高水位。
            let state = replayFloorState(defaults: defaults)
            guard !state.corrupt,
                  !(state.seen == nil
                    && state.hasHistoryEvidence)
            else {
                log.error("model store highest-seen missing/corrupt with history evidence; refusing download")
                return finish(.highestSeenCorrupt)
            }
            // 已隔離版永不重裝（含同版同內容修復）：健康
            // 確認失敗證明該內容不可用，修復必須升版號。
            guard !isFailedVersion(manifest.version,
                                   defaults: defaults) else {
                return finish(.failedVersionBlocked(manifest.version))
            }
            // attempted 未確認跨程序重現：active 正是
            // pending 版且任一元件已在先前程序被嘗試仍
            // 未確認（本程序未嘗試該元件），視同健康
            // 確認失敗先隔離，不得靠重下同版重置試用
            // 狀態續命壞包。僅 untested 元件（相對模式
            // depth 無限期 pending）不觸發隔離。
            if let pending = pendingHealth(defaults: defaults),
               pending.version == manifest.version,
               activeVersion(defaults: defaults) == manifest.version {
                storeLock.lock()
                // 線上/離線共用 evaluateTrialGate：相對
                // 模式只服役 detector 時 depth attempted
                // 不 quarantine 整版，記錄保留切回才閘。
                let crossProcess =
                    pending.hasCrossProcessAttemptLocked(
                        components: servingComponentsStorage)
                storeLock.unlock()
                if crossProcess {
                    quarantineFailedVersion(manifest.version,
                                            defaults: defaults)
                    return finish(
                        .failedVersionBlocked(manifest.version))
                }
            }
            // 防降版/重播：floor = max（最高已見、active、
            // previous、failed 最大值、pending、Models/ 下
            // 版號目錄），低於 floor 一律拒（不只比最高
            // 已見/active：previous/failed/pending/磁碟
            // 目錄較新時，舊包不得靠高水位較低重播）。
            // 等於 floor 只在 canonical 雜湊有既有綁定且
            // 全部相符時允許同版修復/已最新（綁定來源：
            // 最高已見雜湊、active 雜湊、previous 雜湊；
            // floor 僅來自 failed/pending/磁碟目錄而無
            // 雜湊綁定者，同版異內容無從分辨，一律拒）；
            // 高於 floor 才算新版。
            // 指標組快照（複合記錄權威）：損壞在此中止，
            // 不以半套舊鍵鏡像算綁定/切換。
            guard let pointer = pointerState(defaults: defaults)
            else {
                recordModelVerifyFailure(
                    "MM27-pointerCorruptOnline",
                    version: manifest.version)
                return finish(.highestSeenCorrupt)
            }
            let active = pointer.activeVersion.flatMap {
                HotUpdater.packVersionKey($0) != nil ? $0 : nil
            }
            if let floor = state.floorVersion,
               let floorKey = HotUpdater.packVersionKey(floor),
               let newKey = HotUpdater.packVersionKey(manifest.version) {
                let order = HotUpdater.keyCompare(newKey, floorKey)
                if order < 0 {
                    return finish(.replayBlocked(
                        version: manifest.version,
                        highestSeen: floor))
                }
                if order == 0 {
                    var bindings: [String] = []
                    if let seen = state.seen,
                       seen.version == floor,
                       let seenHash = seen.hash {
                        bindings.append(seenHash)
                    }
                    if active == floor,
                       let activeHash = pointer.activeHash,
                       HotUpdater.isLowercaseHex64(activeHash) {
                        bindings.append(activeHash)
                    }
                    if pointer.previousVersion == floor,
                       let previousHash = pointer.previousHash,
                       HotUpdater.isLowercaseHex64(previousHash) {
                        bindings.append(previousHash)
                    }
                    if bindings.isEmpty
                        || bindings.contains(
                            where: { $0 != canonicalHash }) {
                        return finish(.replayBlocked(
                            version: manifest.version,
                            highestSeen: floor))
                    }
                }
            }
            // alreadyCurrent 目錄重驗：持 shared lease、
            // detached 非 MainActor 同步全量 hash。
            var alreadyCurrentVerified = false
            if active == manifest.version,
               pointer.activeHash == canonicalHash,
               pointer.pendingConsistent,
               !pendingHealthCorrupt(defaults: defaults),
               let base = try? modelsBaseDirectory(),
               let leaseGeneration = acquireSharedLease(
                   version: manifest.version) {
                let dir = base.appending(
                    path: manifest.version,
                    directoryHint: .isDirectory)
                let version = manifest.version
                alreadyCurrentVerified = await Task.detached(
                    priority: .utility) {
                    verifyInstalledDirectory(
                        dir, version: version,
                        expectedCanonicalHash: canonicalHash,
                        shellVersion: shellVersion,
                        defaults: defaults) != nil
                }.value
                releaseSharedLease(
                    version: manifest.version,
                    generation: leaseGeneration)
            }
            if alreadyCurrentVerified {
                // 高水位記錄失敗不得回 alreadyCurrent/
                // pendingHealthConfirmation 假裝狀態完整：
                // 中止並以狀態記錄異常回報（MM 診斷已記）。
                guard recordHighestSeen(
                        version: manifest.version,
                        canonicalHash: canonicalHash,
                        defaults: defaults)
                else { return finish(.highestSeenCorrupt) }
                // alreadyCurrent 僅 pending mask=0：檔案
                // 完好但任一元件未確認不得冒充已確認。
                // 僅剩 depth untested（相對模式穩態）回
                // pendingDepthUntested，不觸發反覆 reload；
                // 其餘 pending 回 pendingHealthConfirmation
                // 由呼叫端載入 confirm/quarantine。
                if let pending = pendingHealth(
                        defaults: defaults),
                   pending.version == manifest.version,
                   pending.mask != 0 {
                    if pending.mask == ModelComponent.depth.bit,
                       pending.state.trialState(for: .depth)
                        == .untested {
                        return finish(.pendingDepthUntested(
                            manifest.version))
                    }
                    // depth attempted 但目前只服役 detector：
                    // 不 quarantine、不 alreadyCurrent，保留
                    // depth attempted，切回 YOLO depth 才閘；
                    // 以 pendingDepthUntested 揭露未確認 depth
                    // 且不觸發 detector 反覆 reload。
                    if pending.mask == ModelComponent.depth.bit,
                       !servingComponents().contains(.depth) {
                        return finish(.pendingDepthUntested(
                            manifest.version))
                    }
                    return finish(.pendingHealthConfirmation(
                        manifest.version))
                }
                return finish(.alreadyCurrent(manifest.version))
            }
            // 下載前先抬高水位（下載失敗也算見過）；
            // 記錄失敗/被拒即中止，不下載、不安裝未被
            // 高水位綁定的版本（原靜默失敗會裝出離線
            // 重驗必拒的版本且防重播下限未抬升）。
            guard recordHighestSeen(
                    version: manifest.version,
                    canonicalHash: canonicalHash,
                    defaults: defaults)
            else { return finish(.highestSeenCorrupt) }

            let base = try modelsBaseDirectory()
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: true)
            // 清崩潰殘留 staging/corrupt（busy 旗標保證
            // 無並行下載）；.staging-pending-<version> 是
            // 保留待安裝，不得清（閒置重試靠它不重下載）。
            if let entries = try? FileManager.default
                .contentsOfDirectory(atPath: base.path) {
                for entry in entries
                where (entry.hasPrefix(".staging-")
                        && !entry.hasPrefix(".staging-pending-"))
                    || entry.hasPrefix(".corrupt-") {
                    try? FileManager.default.removeItem(
                        at: base.appending(path: entry))
                }
            }
            let staging = base.appending(
                path: ".staging-\(UUID().uuidString)",
                directoryHint: .isDirectory)
            stagingDir = staging
            try FileManager.default.createDirectory(
                at: staging, withIntermediateDirectories: false)
            let resolvedStaging = staging.resolvingSymlinksInPath()
                .standardizedFileURL
            for file in manifest.files {
                guard Date() < deadline else {
                    throw HotUpdateError.deadlineExceeded
                }
                let url = manifestURL.deletingLastPathComponent()
                    .appending(path: assetName(for: file.path))
                guard url.scheme == "https",
                      let host = url.host?.lowercased(
                          with: Locale(identifier: "en_US_POSIX")),
                      allowedHosts(for: manifestURL).contains(host),
                      url.user == nil
                else { throw HotUpdateError.downloadFailed }
                let dest = file.path.split(separator: "/")
                    .reduce(staging) {
                        $0.appending(path: String($1))
                    }
                let parent = dest.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: parent, withIntermediateDirectories: true)
                guard HotUpdater.isPath(parent, inside: resolvedStaging)
                else { throw HotUpdateError.slotInvalid }
                let temp = parent.appending(
                    path: ".download-\(UUID().uuidString).tmp")
                var fileRequest = URLRequest(url: url)
                fileRequest.timeoutInterval = max(
                    1, min(30, deadline.timeIntervalSinceNow))
                do {
                    let result = try await guard_.downloadFile(
                        request: fileRequest, cap: file.size,
                        to: temp, deadline: deadline,
                        session: session)
                    guard result.size == file.size,
                          result.sha256Hex == file.sha256
                    else {
                        throw HotUpdateError.hashMismatch(file.path)
                    }
                    if file.path.hasSuffix("/Manifest.json") {
                        guard let data = HotUpdater.readRegularFile(
                                at: temp, cap: 64 * 1024),
                              (try? JSONSerialization.jsonObject(
                                  with: data)) != nil
                        else {
                            throw HotUpdateError.hashMismatch(
                                file.path)
                        }
                    }
                    try FileManager.default.moveItem(
                        at: temp, to: dest)
                } catch {
                    try? FileManager.default.removeItem(at: temp)
                    throw error
                }
            }
            if Task.isCancelled { throw HotUpdateError.cancelled }
            // manifest 原文 + complete 標記最後落檔，標記
            // 綁 manifest 雜湊；落檔後從磁碟全量重驗才安裝。
            try manifestData.write(
                to: staging.appending(path: "manifest.json"),
                options: .atomic)
            let markerText = "{\"manifestSha256\":\""
                + HotUpdater.sha256Hex(manifestData)
                + "\",\"version\":"
                + HotUpdater.jsonString(manifest.version) + "}"
            try Data(markerText.utf8).write(
                to: staging.appending(path: "complete.json"),
                options: .atomic)
            let stagingVersion = manifest.version
            let verifiedStaging = await Task.detached(
                priority: .utility) {
                verifyInstalledDirectory(
                    staging, version: stagingVersion,
                    expectedCanonicalHash: canonicalHash,
                    shellVersion: shellVersion,
                    defaults: defaults)
            }.value
            guard let stagingModels = verifiedStaging else {
                try? FileManager.default.removeItem(at: staging)
                stagingDir = nil
                return finish(.verificationFailed)
            }
            // 呼叫端額外 healthCheck（內建 staging smoke
            // 在 installStaging 強制執行，不依賴此參數）：
            // 回 false 即隔離該版、刪 staging、active 不動。
            if let healthCheck {
                switch await runHealthCheckWAL(
                    stagingModels, defaults: defaults,
                    healthCheck: healthCheck) {
                case .failed:
                    try? FileManager.default.removeItem(at: staging)
                    stagingDir = nil
                    quarantineFailedVersion(manifest.version,
                                            defaults: defaults)
                    return finish(.healthCheckFailed(manifest.version))
                case .deferred:
                    // 偵測中不跑 healthCheck/smoke：保留
                    // staging 為持久待辦，閒置重試。
                    stagingDir = nil
                    return finish(retainStagingDeferred(
                        staging: staging, base: base,
                        version: manifest.version,
                        reason: "detectionRunning",
                        defaults: defaults))
                case .passed:
                    break
                }
            }
            if Task.isCancelled { throw HotUpdateError.cancelled }
            // 安裝（內建 smoke + exclusive try-acquire +
            // dest/pointer/prune）在 detached 執行不阻塞
            // MainActor；staging 所有權移交 installStaging
            // （忙碌保留待安裝回 installDeferred）。
            stagingDir = nil
            let version = manifest.version
            let outcome = await Task.detached(priority: .utility) {
                installStaging(
                    staging: staging, base: base, version: version,
                    canonicalHash: canonicalHash,
                    shellVersion: shellVersion,
                    defaults: defaults, preVerified: true)
            }.value
            return finish(outcome)
        } catch let error as HotUpdateError {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            switch error {
            case .cancelled:
                return finish(.cancelled)
            case .deadlineExceeded:
                return finish(.deadlineExceeded)
            case .hashMismatch(let path):
                // 下載串流 hash 不符：記錄檔案相對路徑
                // 供真機定位（原只回 verificationFailed，
                // 分不清哪個模型檔、串流或落檔問題）。
                recordModelVerifyFailure(
                    "MM19-downloadHash:\(path)")
                return finish(.verificationFailed)
            case .slotInvalid:
                recordModelVerifyFailure("MM19b-slotInvalid")
                return finish(.verificationFailed)
            case .invalidManifest:
                return finish(.invalidManifest)
            case .badSignature:
                return finish(.badSignature)
            default:
                return finish(.downloadFailed)
            }
        } catch is CancellationError {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            return finish(.cancelled)
        } catch {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            return finish(.downloadFailed)
        }
    }

    /// 修剪舊版目錄（呼叫端持 exclusive lease）：
    /// keep = active + previous + pending + leased，
    /// 其餘版號目錄刪除。failed 版若仍在 keep 內（指標
    /// 未移/lease 未釋）不刪，待指標移開/lease 釋放後
    /// 下次 prune 或延後刪除處置，不在載入端腳下刪。
    private static func pruneOldVersions(
        base: URL, defaults: UserDefaults) {
        // keep 集合讀權威複合記錄；記錄損壞時不修剪
        // （不知 active/previous 是誰，寧留舊目錄也
        // 不刪可能服役中的版本）。
        guard let pointer = pointerState(defaults: defaults)
        else {
            recordModelVerifyFailure("MM37-prunePointerCorrupt")
            return
        }
        var keep: Set<String> = [
            pointer.activeVersion, pointer.previousVersion,
            pointer.pendingVersion,
        ].compactMap { $0 }.reduce(into: Set<String>()) {
            $0.insert($1)
        }
        keep.formUnion(leasedVersions())
        guard let entries = try? FileManager.default
            .contentsOfDirectory(atPath: base.path) else { return }
        for entry in entries
        where HotUpdater.packVersionKey(entry) != nil
            && !keep.contains(entry) {
            try? FileManager.default.removeItem(
                at: base.appending(path: entry))
        }
    }
}
