import Foundation
import os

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
/// 必須發新版號。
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
    private var released = false
    fileprivate init() {}
    /// 目前登記的版號（verifiedInstalledModels 選中後寫入）。
    var version: String? {
        lock.lock(); defer { lock.unlock() }
        return registeredVersion
    }
    fileprivate func register(version: String) {
        lock.lock()
        let old = registeredVersion
        registeredVersion = version
        let alreadyReleased = released
        lock.unlock()
        if let old, old != version {
            ModelStore.releaseSharedLease(version: old)
        }
        if alreadyReleased {
            ModelStore.releaseSharedLease(version: version)
        }
    }
    func release() {
        lock.lock()
        guard !released else { lock.unlock(); return }
        released = true
        let version = registeredVersion
        registeredVersion = nil
        lock.unlock()
        if let version {
            ModelStore.releaseSharedLease(version: version)
        }
    }
    deinit { release() }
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

    // MARK: - Lease 登記（shared 載入 / exclusive 安裝）

    /// lease 登記鎖（與 storeLock 分開；不巢狀持有：
    /// leaseLock 內不取 storeLock，反之亦然，延後刪除
    /// 的指標核對在釋放 leaseLock 後另取 storeLock）。
    private static let leaseLock = NSLock()
    /// 版號 → shared lease 計數（載入端持有中）。
    private static var sharedLeaseCounts: [String: Int] = [:]
    /// 安裝端 exclusive lease 是否持有中（dest 替換＋
    /// pointer 切換＋prune 的短臨界區）。
    private static var exclusiveLeaseHeld = false
    /// quarantine 已標 failed/改指標、但因 leased 延後
    /// 實體刪除的版號；lease 計數歸零時執行刪除。
    private static var deferredDeletionVersions: Set<String> = []

    /// 目前 leased 版號集合（prune keep 用）。
    private static func leasedVersions() -> Set<String> {
        leaseLock.lock(); defer { leaseLock.unlock() }
        return Set(sharedLeaseCounts.filter { $0.value > 0 }.keys)
    }

    /// 取得某版號 shared lease 計數。exclusive 持有中
    /// （安裝短臨界區）短暫等待（上限約 2 秒，載入端在
    /// 背景執行緒；逾時回 false，呼叫端 fail-closed 退
    /// bundled，不記模型失敗、不 quarantine）。
    private static func acquireSharedLease(
        version: String) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while true {
            leaseLock.lock()
            if !exclusiveLeaseHeld {
                sharedLeaseCounts[version, default: 0] += 1
                leaseLock.unlock()
                return true
            }
            leaseLock.unlock()
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    fileprivate static func releaseSharedLease(version: String) {
        leaseLock.lock()
        let count = (sharedLeaseCounts[version] ?? 0) - 1
        if count > 0 {
            sharedLeaseCounts[version] = count
            leaseLock.unlock()
            return
        }
        sharedLeaseCounts.removeValue(forKey: version)
        let shouldDelete = deferredDeletionVersions
            .remove(version) != nil
        leaseLock.unlock()
        guard shouldDelete else { return }
        // 延後刪除執行前核對指標：版號若已被重新指為
        // active/previous/pending（不應發生，failed 版
        // 不得復活）寧留目錄也不刪服役版。
        storeLock.lock()
        let pointer = pointerState(defaults: .standard)
        storeLock.unlock()
        if let pointer,
           pointer.activeVersion == version
            || pointer.previousVersion == version
            || pointer.pendingVersion == version {
            log.error("deferred deletion skipped for \(version, privacy: .public): still referenced by pointer")
            return
        }
        if let base = try? modelsBaseDirectory() {
            try? FileManager.default.removeItem(
                at: base.appending(path: version,
                                   directoryHint: .isDirectory))
        }
        log.info("deferred deletion done for quarantined models \(version, privacy: .public)")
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

    /// 指標組（active/previous/pending 一組原子狀態）。
    /// hash 欄位可為 nil（舊版安裝遺留無雜湊綁定，
    /// 沿用既有語意：active 無雜湊拒選、previous 無
    /// 雜湊靠簽章+高水位且不得提升）。pending 以
    /// component mask 追蹤：pendingMask 位元 = 尚未
    /// confirmed 的元件（detector=1、depth=2），各元件
    /// 另有 trial state 與 attempts；mask=0 即雙元件
    /// 皆 confirmed（寫入時清 pendingVersion）。
    private struct PointerState: Equatable {
        var activeVersion: String?
        var activeHash: String?
        var previousVersion: String?
        var previousHash: String?
        var pendingVersion: String?
        var pendingMask: Int = 0
        var detectorTrial: ComponentTrialState = .untested
        var detectorAttempts: Int = 0
        var depthTrial: ComponentTrialState = .untested
        var depthAttempts: Int = 0

        var isEmpty: Bool {
            activeVersion == nil && activeHash == nil
                && previousVersion == nil && previousHash == nil
                && pendingVersion == nil
        }

        func trialState(
            for component: ModelComponent) -> ComponentTrialState {
            component == .detector ? detectorTrial : depthTrial
        }
        func attempts(for component: ModelComponent) -> Int {
            component == .detector
                ? detectorAttempts : depthAttempts
        }
        mutating func setTrial(
            _ state: ComponentTrialState, attempts: Int,
            for component: ModelComponent) {
            if component == .detector {
                detectorTrial = state
                detectorAttempts = attempts
            } else {
                depthTrial = state
                depthAttempts = attempts
            }
        }
        /// 舊殼鏡像 attempts：任一元件 attempted 未確認
        /// 時寫其 attempts（舊殼下次程序 fail-closed
        /// quarantine，與新殼語意一致）；僅 untested/
        /// confirmed 時寫 0（舊殼成對試用把關）。
        var legacyPendingAttempts: Int {
            var result = 0
            for component in ModelComponent.allCases
            where trialState(for: component) == .attempted {
                result = max(result, attempts(for: component))
            }
            return result
        }
        /// mask/state/attempts 一致性（寫入與解碼共用）：
        /// confirmed 元件不在 mask、untested/attempted
        /// 元件在 mask（pending 存在時）；untested 的
        /// attempts=0、attempted/confirmed 的 attempts≥1；
        /// 無 pending 時 mask 必須為 0。
        var pendingConsistent: Bool {
            guard (0...3).contains(pendingMask) else { return false }
            if pendingVersion == nil { return pendingMask == 0 }
            for component in ModelComponent.allCases {
                let inMask = pendingMask & component.bit != 0
                switch trialState(for: component) {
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
    }

    /// 複合記錄格式 v2（11 欄）：
    /// "active|activeHash|previous|previousHash|
    /// pendingVersion|legacyAttempts|pendingMask|
    /// detectorState|detectorAttempts|depthState|
    /// depthAttempts"。第 6 欄保留舊 attempts 語意供
    /// 降版舊殼讀鏡像時一致（見 legacyPendingAttempts）；
    /// 舊 6 欄記錄解碼時遷移（見 decodePointerState）。
    private static func encodePointerState(
        _ state: PointerState) -> String {
        [state.activeVersion ?? "", state.activeHash ?? "",
         state.previousVersion ?? "", state.previousHash ?? "",
         state.pendingVersion ?? "",
         state.pendingVersion == nil
            ? "" : String(state.legacyPendingAttempts),
         String(state.pendingMask),
         String(state.detectorTrial.rawValue),
         String(state.detectorAttempts),
         String(state.depthTrial.rawValue),
         String(state.depthAttempts)]
            .joined(separator: "|")
    }

    /// 舊 pending（單一 attempts、無元件資訊）遷移：
    /// attempts=0 → 雙元件 untested、mask=3；attempts≥1
    /// 無法分辨是哪顆元件被嘗試過，雙元件皆標 attempted
    /// （attempts 沿用舊值）維持 fail-closed：下次程序
    /// 選中任一元件即 quarantine，不洗白成未嘗試。
    private static func migrateLegacyPending(
        _ state: inout PointerState, attempts: Int) {
        guard state.pendingVersion != nil else { return }
        state.pendingMask = 3
        if attempts == 0 {
            state.setTrial(.untested, attempts: 0, for: .detector)
            state.setTrial(.untested, attempts: 0, for: .depth)
        } else {
            state.setTrial(.attempted, attempts: attempts,
                           for: .detector)
            state.setTrial(.attempted, attempts: attempts,
                           for: .depth)
        }
    }

    /// 複合記錄解析：欄位數/版號/attempts 不合法回
    /// nil（損壞）。接受 v2 11 欄與舊 6 欄（遷移見
    /// migrateLegacyPending）。空字串欄位 = 無該指標；
    /// hash 存在但其 version 不存在視為損壞（半套指標
    /// 不進權威記錄）。hash 格式本身不在此驗：非法
    /// 格式 hash（舊鍵遺留/竄改）由候選選取與綁定
    /// 比對層拒選該版（沿用原語意），不使整組記錄
    /// 損壞而磚化之後所有指標寫入。
    private static func decodePointerState(
        _ raw: String) -> PointerState? {
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count == 6 || parts.count == 11
        else { return nil }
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
              previousHash == nil || previous != nil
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
        if parts.count == 6 {
            migrateLegacyPending(&state, attempts: attempts)
            return state.pendingConsistent ? state : nil
        }
        guard let mask = Int(parts[6]),
              let detectorRaw = Int(parts[7]),
              let detectorTrial =
                ComponentTrialState(rawValue: detectorRaw),
              let detectorAttempts = Int(parts[8]),
              detectorAttempts >= 0,
              let depthRaw = Int(parts[9]),
              let depthTrial =
                ComponentTrialState(rawValue: depthRaw),
              let depthAttempts = Int(parts[10]),
              depthAttempts >= 0
        else { return nil }
        state.pendingMask = mask
        state.setTrial(detectorTrial, attempts: detectorAttempts,
                       for: .detector)
        state.setTrial(depthTrial, attempts: depthAttempts,
                       for: .depth)
        // 第 6 欄須與元件狀態推導的 legacy attempts
        // 一致，否則記錄被竄改/半套，損壞 fail-closed。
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
            state.pendingVersion = String(parts[0])
            migrateLegacyPending(&state, attempts: attempts)
        }
        return state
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
        if state.activeVersion == nil { state.activeHash = nil }
        if state.previousVersion == nil { state.previousHash = nil }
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
        func hasCrossProcessAttemptLocked() -> Bool {
            ModelComponent.allCases.contains { component in
                state.trialState(for: component) == .attempted
                    && !trialAttemptedThisProcess.contains(
                        "\(version)|\(component.rawValue)")
            }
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

    /// 切換後健康確認成功：呼叫端（WarningEngine）真正
    /// 載入成功哪些元件就 confirm 哪些（相對深度模式
    /// 只 confirm detector，depth 保持 untested 無限期
    /// pending；YOLO depth 模式雙元件皆載入才雙 confirm）。
    /// 只動相符版號 pending 中指定元件的 mask/state；
    /// mask 清零才清 pendingVersion。已隔離版不得藉
    /// 確認復活。回傳是否確實提交（無 pending/版號不符/
    /// 落盤失敗回 false，呼叫端不得據此宣稱已確認）。
    @discardableResult
    static func confirmVersionHealthy(
        _ version: String,
        components: Set<ModelComponent> = [.detector, .depth],
        defaults: UserDefaults = .standard) -> Bool {
        guard !components.isEmpty else { return false }
        storeLock.lock(); defer { storeLock.unlock() }
        guard !isFailedVersion(version, defaults: defaults),
              var state = pointerState(defaults: defaults),
              state.pendingVersion == version
        else { return false }
        for component in components {
            state.setTrial(
                .confirmed,
                attempts: max(1, state.attempts(for: component)),
                for: component)
            state.pendingMask &= ~component.bit
        }
        if state.pendingMask == 0 {
            state.pendingVersion = nil
        }
        // 原子提交且落盤驗證通過才算確認：落盤失敗
        // 回 false，pending 仍在，下次程序試用閘門
        // 照常把關，不假裝已確認。
        guard writePointerStateLocked(state, defaults: defaults)
        else { return false }
        for component in components {
            trialAttemptedThisProcess.remove(
                "\(version)|\(component.rawValue)")
        }
        log.info("downloaded models \(version, privacy: .public) confirmed healthy components=\(components.map(\.rawValue).sorted().joined(separator: ","), privacy: .public) pendingMask=\(state.pendingMask)")
        return true
    }

    /// 隔離失敗版（切換前 staging smoke 失敗、切換後
    /// 載入任一顆失敗、或 attempted 未確認跨程序重現
    /// 時呼叫）：立即記入 failed 集合、清 pending、改
    /// 指標；實體目錄刪除在該版仍被 shared lease 持有
    /// 時延後 lease 釋放（載入端正持 lease 呼叫本函式
    /// 是正常路徑），未 leased 才立即刪除。
    /// 若它正是 active，指標退回 previous（previous
    /// 須未失敗且其 canonical 雜湊合法，否則清 active
    /// 退 bundled，previous 仍留作離線候選）；若它正是
    /// previous，清 previous 指標。呼叫端契約
    /// （WarningEngine 成對退回）：偵測/深度任一顆載入
    /// downloaded 版失敗即整對不用——先呼叫本函式，
    /// 再重新 verifiedInstalledModels() 取上一版雙模型
    /// 成對載入，取不到則兩顆皆退 bundled；不得一顆
    /// 新版一顆舊版/bundled 混搭服役。
    static func quarantineFailedVersion(
        _ version: String,
        defaults: UserDefaults = .standard) {
        guard HotUpdater.packVersionKey(version) != nil else { return }
        storeLock.lock()
        // failed 集合先落盤（單鍵，含讀回驗證；失敗已
        // 記 MM22 診斷，指標/目錄防線仍續行）。
        recordFailedVersionLocked(version, defaults: defaults)
        for component in ModelComponent.allCases {
            trialAttemptedThisProcess.remove(
                "\(version)|\(component.rawValue)")
        }
        // 指標組一次原子提交：清 pending、active 退
        // previous 或清除、previous 為該版時清除，
        // 不再分鍵寫出半套指標。複合記錄損壞時
        // pointerState 回 nil：不覆寫損壞記錄（全域
        // fail-closed 已拒選一切下載版），只靠 failed
        // 集合 + 目錄刪除隔離。
        if var state = pointerState(defaults: defaults) {
            if state.pendingVersion == version {
                state.pendingVersion = nil
                state.pendingMask = 0
                state.setTrial(.untested, attempts: 0,
                               for: .detector)
                state.setTrial(.untested, attempts: 0, for: .depth)
            }
            if state.activeVersion == version {
                if let previous = state.previousVersion,
                   HotUpdater.packVersionKey(previous) != nil,
                   previous != version,
                   !isFailedVersion(previous, defaults: defaults),
                   let previousHash = state.previousHash,
                   HotUpdater.isLowercaseHex64(previousHash) {
                    state.activeVersion = previous
                    state.activeHash = previousHash
                    state.previousVersion = nil
                    state.previousHash = nil
                } else {
                    state.activeVersion = nil
                    state.activeHash = nil
                }
            }
            if state.previousVersion == version {
                state.previousVersion = nil
                state.previousHash = nil
            }
            if !writePointerStateLocked(state, defaults: defaults) {
                // 指標未提交：failed 集合已先落盤，該版
                // 離線永不選、線上永不重裝，指標殘留
                // 不會讓壞包服役；診斷已由 MM20/MM21 記錄。
                log.error("quarantine pointer commit failed for \(version, privacy: .public); failed-set isolation stands")
            }
        } else {
            recordModelVerifyFailure(
                "MM23-quarantinePointerCorrupt", version: version)
        }
        storeLock.unlock()
        // 實體刪除：failed 集合已先落盤，即使刪除失敗/
        // 程序被殺，該版離線永不選、線上永不重裝。仍被
        // shared lease 持有（載入端 load 失敗後持 lease
        // 呼叫本函式）時只登記延後刪除，lease 釋放時
        // 執行，不在載入端腳下刪目錄。
        leaseLock.lock()
        let leased = (sharedLeaseCounts[version] ?? 0) > 0
        if leased {
            deferredDeletionVersions.insert(version)
        }
        leaseLock.unlock()
        if leased {
            log.error("downloaded models \(version, privacy: .public) quarantined as failed; physical deletion deferred until lease release")
        } else {
            if let base = try? modelsBaseDirectory() {
                try? FileManager.default.removeItem(
                    at: base.appending(path: version,
                                       directoryHint: .isDirectory))
            }
            log.error("downloaded models \(version, privacy: .public) quarantined as failed")
        }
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
    /// 回傳值帶 shared lease 登記選中版號，涵蓋呼叫端
    /// load→confirm/quarantine，呼叫端用完 release。
    /// 每次呼叫全量雜湊約 15MB，只在載入模型時呼叫，
    /// 不可逐幀。
    static func verifiedInstalledModels(
        components: Set<ModelComponent> = [.detector, .depth],
        shellVersion: String? = nil,
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main) -> DownloadedModels? {
        guard !components.isEmpty,
              HotUpdater.isActivationAllowed,
              let shell = resolvedShellVersion(
                  shellVersion, bundle: bundle),
              let base = try? modelsBaseDirectory() else { return nil }
        // 隔離未確認試用後重選上一版，最多兩輪
        // （active 被隔離 → previous；previous 不可能是
        // pending 版，pending 只綁切換後的 active）。
        for _ in 0..<2 {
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
                guard acquireSharedLease(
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
                    releaseSharedLease(version: candidate.version)
                    continue
                }
                if var models = verifyInstalledDirectory(
                    dir, version: candidate.version,
                    expectedCanonicalHash: candidate.hash,
                    shellVersion: shell, defaults: defaults) {
                    let lease = ModelLoadLease()
                    lease.register(version: candidate.version)
                    // register 已登記計數，但 acquire 的計數
                    // 才是本函式取得的那一份：register 不
                    // 增計數（只記版號），釋放時 release 一次
                    // 與 acquire 配對，不重複計數。
                    models.lease = lease
                    models.pendingMask =
                        pointer.pendingVersion == candidate.version
                        ? pointer.pendingMask : 0
                    selected = models
                    break
                }
                releaseSharedLease(version: candidate.version)
                log.error("downloaded models \(candidate.version, privacy: .public) failed re-verification; falling back")
            }
            guard var selected else { return nil }
            // 試用閘門（component mask）：只看本次真正
            // 載入元件。attempted 元件跨程序未確認重現
            // → 隔離整版；untested 元件首次嘗試記
            // attempted 落盤才服役；confirmed 元件與未
            // 載入元件（相對模式 depth）不消耗 attempt。
            guard let pending = pendingHealth(defaults: defaults),
                  pending.version == selected.version,
                  pending.mask != 0
            else { return selected }
            storeLock.lock()
            guard var state = pointerState(defaults: defaults),
                  state.pendingVersion == selected.version
            else {
                storeLock.unlock()
                recordModelVerifyFailure(
                    "MM26-trialStateChanged",
                    version: selected.version)
                selected.lease?.release()
                return nil
            }
            let crossProcessAttempt = components.contains {
                component in
                state.trialState(for: component) == .attempted
                    && !trialAttemptedThisProcess.contains(
                        "\(selected.version)|\(component.rawValue)")
            }
            if crossProcessAttempt {
                storeLock.unlock()
                log.error("downloaded models \(selected.version, privacy: .public) component attempted but never confirmed; quarantining")
                // lease 持有中 quarantine：立即標 failed/
                // 改指標，實體刪除延後 lease 釋放執行。
                quarantineFailedVersion(selected.version,
                                        defaults: defaults)
                selected.lease?.release()
                continue
            }
            var newlyAttempted: [ModelComponent] = []
            for component in components
            where state.trialState(for: component) == .untested {
                state.setTrial(.attempted, attempts: 1,
                               for: component)
                newlyAttempted.append(component)
            }
            if !newlyAttempted.isEmpty {
                // attempted 原子提交且落盤驗證通過才服役
                // 試用元件：落盤失敗就服役等於試用閘門不
                // 存在（crash 後仍 untested 無限試用），
                // 故失敗回 nil 退 bundled，不隔離（檔案
                // 本身已重驗通過，屬狀態落盤問題而非模型
                // 健康問題）。
                guard writePointerStateLocked(
                        state, defaults: defaults)
                else {
                    storeLock.unlock()
                    selected.lease?.release()
                    return nil
                }
                for component in newlyAttempted {
                    trialAttemptedThisProcess.insert(
                        "\(selected.version)|\(component.rawValue)")
                }
                selected.pendingMask = state.pendingMask
            }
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

    /// staging 內建強制 smoke：隔離 Detector/
    /// DepthEstimator 載入 staging 雙模型（各自介面
    /// 驗證+合成推論 smoke，深度 smoke 只證 liveness
    /// 見 DepthEstimator），任一失敗回 false。不碰
    /// 服役中物件；切 active 前必過此關，pending mask
    /// 保留作服役防線（服役載入仍須 confirm/quarantine）。
    private static func stagingSmoke(
        _ models: DownloadedModels) -> Bool {
        let detector = Detector()
        let depth = DepthEstimator()
        let detectorOK = detector.load(
            modelURL: models.detectorURL,
            version: "staging-\(models.version)")
        let depthOK = depth.load(
            modelURL: models.depthURL,
            version: "staging-\(models.version)",
            backend: .yolo26Depth)
        detector.unload()
        depth.unload()
        if !detectorOK || !depthOK {
            log.error("staging smoke failed for \(models.version, privacy: .public) detector=\(detectorOK) depth=\(depthOK); refusing to switch active")
        }
        return detectorOK && depthOK
    }

    private static func retainedStagingURL(
        base: URL, version: String) -> URL {
        base.appending(path: ".staging-pending-\(version)",
                       directoryHint: .isDirectory)
    }

    /// 安裝已下載 staging（同步，呼叫端以 detached task
    /// 執行不阻塞 MainActor）：重驗（retained 重試時）→
    /// 內建 smoke → exclusive try-acquire → dest 替換＋
    /// dest 重驗＋pointer 切換（pending mask=3 雙元件
    /// untested）＋prune。下載網路/staging/smoke 全在
    /// exclusive 鎖外；exclusive 忙碌保留 staging 為
    /// .staging-pending-<version> 回 installDeferred，
    /// 下次 checkAndDownload 閒置重試重驗、不重下載。
    /// 本函式接管 staging 目錄所有權（成功/失敗/保留
    /// 皆處置完畢，呼叫端不得再刪）。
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
        guard stagingSmoke(stagingModels) else {
            try? FileManager.default.removeItem(at: staging)
            quarantineFailedVersion(version, defaults: defaults)
            return .healthCheckFailed(version)
        }
        guard tryAcquireExclusiveLease() else {
            // 忙碌保留 staging 待安裝：改名為 retained
            // （同版舊 retained 先刪，內容 canonical 相同
            // 才會走到此處的同版重試）。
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
            log.info("model install deferred for \(version, privacy: .public): load lease busy, staging retained")
            return .installDeferred(version)
        }
        defer { releaseExclusiveLease() }
        // 安裝：rename 進版號目錄（同卷原子）。既有同版
        // 目錄完好則保留它、丟 staging；損壞則先移開，
        // 新版就位後刪除移開者；staging 就位失敗還原
        // 移開者，不留 active 指向不存在目錄。
        let dest = base.appending(path: version,
                                  directoryHint: .isDirectory)
        var aside: URL?
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                if verifyInstalledDirectory(
                    dest, version: version,
                    expectedCanonicalHash: canonicalHash,
                    shellVersion: shellVersion,
                    defaults: defaults) != nil {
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
        // 切換前最後重驗 dest 本身（rename 後的實體
        // 目錄，非 staging）：失敗即隔離該版、不切換，
        // active 維持舊版/previous/bundled。
        guard verifyInstalledDirectory(
                dest, version: version,
                expectedCanonicalHash: canonicalHash,
                shellVersion: shellVersion,
                defaults: defaults) != nil
        else {
            quarantineFailedVersion(version, defaults: defaults)
            return .verificationFailed
        }
        // 指標切換：上一版（未隔離者）保留作備援並綁
        // 其 canonical 雜湊，其餘舊版修剪。新版進入
        // pending 試用（mask=3、雙元件 untested），
        // 呼叫端依真正載入元件 confirm、失敗 quarantine
        // 成對退回。整組指標單鍵原子提交；提交失敗不
        // 宣稱 installed——檔案已就位但指標維持舊版，
        // 下次檢查同版修復路徑會重試切換，不隔離
        // （模型本身已重驗+smoke 通過）。
        storeLock.lock()
        guard var state = pointerState(defaults: defaults)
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
                state.previousVersion = current
                state.previousHash = state.activeHash.flatMap {
                    HotUpdater.isLowercaseHex64($0) ? $0 : nil
                }
            } else {
                state.previousVersion = nil
                state.previousHash = nil
            }
        }
        state.activeVersion = version
        state.activeHash = canonicalHash
        state.pendingVersion = version
        state.pendingMask = 3
        state.setTrial(.untested, attempts: 0, for: .detector)
        state.setTrial(.untested, attempts: 0, for: .depth)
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
        if let healthCheck,
           await healthCheck(stagingModels) == false {
            try? FileManager.default.removeItem(at: staging)
            quarantineFailedVersion(version, defaults: defaults)
            return .healthCheckFailed(version)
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
        healthCheck: ((DownloadedModels) async -> Bool)? = nil)
        async -> ModelDownloadOutcome {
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
                let crossProcess =
                    pending.hasCrossProcessAttemptLocked()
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
            if active == manifest.version,
               pointer.activeHash == canonicalHash,
               !pendingHealthCorrupt(defaults: defaults),
               let base = try? modelsBaseDirectory(),
               verifyInstalledDirectory(
                   base.appending(path: manifest.version,
                                  directoryHint: .isDirectory),
                   version: manifest.version,
                   expectedCanonicalHash: canonicalHash,
                   shellVersion: shellVersion,
                   defaults: defaults) != nil {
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
            guard let stagingModels = verifyInstalledDirectory(
                    staging, version: manifest.version,
                    expectedCanonicalHash: canonicalHash,
                    shellVersion: shellVersion,
                    defaults: defaults)
            else {
                try? FileManager.default.removeItem(at: staging)
                stagingDir = nil
                return finish(.verificationFailed)
            }
            // 呼叫端額外 healthCheck（內建 staging smoke
            // 在 installStaging 強制執行，不依賴此參數）：
            // 回 false 即隔離該版、刪 staging、active 不動。
            if let healthCheck,
               await healthCheck(stagingModels) == false {
                try? FileManager.default.removeItem(at: staging)
                stagingDir = nil
                quarantineFailedVersion(manifest.version,
                                        defaults: defaults)
                return finish(.healthCheckFailed(manifest.version))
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
