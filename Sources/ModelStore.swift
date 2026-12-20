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
/// CoreML 介面可用。切換 active 前可由呼叫端以
/// healthCheck 對 staging 雙模型做成對載入 smoke，
/// 失敗即隔離該版（failed 集合 + 刪目錄）且不切換；
/// 切換後該版進入 pendingHealth 試用狀態，呼叫端
/// 成對載入成功必須 confirmVersionHealthy，任一顆
/// 失敗必須 quarantineFailedVersion 後成對退回
/// 上一版/bundled（見兩 API 註解，WarningEngine 接線
/// 契約）。未確認即結束程序者，下次程序選到該版時
/// 直接隔離並退回，不讓壞包 crash-loop 或被
/// alreadyCurrent 留置。failed 版離線永不選、線上
/// 永不重裝，修復必須發新版號。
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
    /// 健康確認尚未完成：呼叫端須成對載入後
    /// confirmVersionHealthy / quarantineFailedVersion。
    case pendingHealthConfirmation(String)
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

struct DownloadedModels {
    var version: String
    var detectorURL: URL   // .../model/YOLO26n.mlpackage
    var depthURL: URL      // .../model/YOLO26nDepth.mlpackage
    /// manifest canonical SHA-256（內容身分，健康確認/
    /// 隔離以 version 為鍵、此值供呼叫端核對載入對象）。
    var canonicalHash: String
    var minShellVersion: String
}

final class ModelStore {
    private static let log = Logger(
        subsystem: "pedestrian.native", category: "ModelStore")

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
    /// 切換後待健康確認的試用記錄（"version|attempts"；
    /// attempts = 已在幾個程序被選中試用仍未確認）。
    static let pendingHealthKey = "modelStore.pendingHealthVersion"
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
        let version = defaults.string(forKey: activeVersionKey)
        guard let version,
              HotUpdater.packVersionKey(version) != nil
        else { return nil }
        return version
    }

    // MARK: - 失敗隔離 / 健康確認狀態

    /// 指標/試用/失敗集合的 defaults 寫入互斥（雜湊重驗
    /// 不持鎖，只鎖狀態讀寫的短臨界區）。
    private static let storeLock = NSLock()
    /// 本程序已選中試用中的版號：同程序重複
    /// verifiedInstalledModels（loadModels 重試）不重複
    /// 計 attempts；跨程序未確認才隔離。
    private static var trialAttemptedThisProcess: Set<String> = []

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
        var attempts: Int
    }

    private static func pendingHealth(
        defaults: UserDefaults) -> PendingHealth? {
        guard let raw = defaults.string(forKey: pendingHealthKey)
        else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 2,
              HotUpdater.packVersionKey(String(parts[0])) != nil,
              let attempts = Int(parts[1]), attempts >= 0
        else { return nil }
        return PendingHealth(version: String(parts[0]),
                             attempts: attempts)
    }

    /// pending 記錄損壞（鍵存在但無法解析/型別錯誤）：
    /// 可能藏著未確認的壞包試用，離線 fail-closed。
    private static func pendingHealthCorrupt(
        defaults: UserDefaults) -> Bool {
        defaults.object(forKey: pendingHealthKey) != nil
            && pendingHealth(defaults: defaults) == nil
    }

    /// 目前待健康確認的版號（供 UI/呼叫端呈現試用狀態）。
    static func pendingHealthVersion(
        defaults: UserDefaults = .standard) -> String? {
        pendingHealth(defaults: defaults)?.version
    }

    /// 記錄失敗版號（呼叫端須持 storeLock）。集合上限
    /// 256，淘汰最舊版號；最高已見高水位仍擋其重裝，
    /// 淘汰不會復活舊壞包。
    private static func recordFailedVersionLocked(
        _ version: String, defaults: UserDefaults) {
        guard HotUpdater.packVersionKey(version) != nil,
              !failedRecordCorrupt(defaults: defaults)
        else { return }   // 損壞記錄不覆寫洗白（全域 fail-closed）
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
    }

    /// 切換後健康確認成功：呼叫端（WarningEngine）成對
    /// 載入 downloaded 雙模型且兩顆皆 smoke 通過後呼叫。
    /// 只清相符版號的 pending；已隔離版不得藉確認復活。
    /// 回傳是否確實清除了該版的 pending（無 pending 或
    /// 版號不符回 false，呼叫端不得據此宣稱已確認）。
    @discardableResult
    static func confirmVersionHealthy(
        _ version: String,
        defaults: UserDefaults = .standard) -> Bool {
        storeLock.lock(); defer { storeLock.unlock() }
        guard !isFailedVersion(version, defaults: defaults),
              pendingHealth(defaults: defaults)?.version == version
        else { return false }
        defaults.removeObject(forKey: pendingHealthKey)
        trialAttemptedThisProcess.remove(version)
        _ = defaults.synchronize()
        log.info("downloaded models \(version, privacy: .public) confirmed healthy")
        return true
    }

    /// 隔離失敗版（切換前 healthCheck 失敗、切換後成對
    /// 載入任一顆失敗、或未確認試用跨程序重現時呼叫）：
    /// 記入 failed 集合、清 pending、刪除該版目錄；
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
        recordFailedVersionLocked(version, defaults: defaults)
        if pendingHealth(defaults: defaults)?.version == version {
            defaults.removeObject(forKey: pendingHealthKey)
        }
        trialAttemptedThisProcess.remove(version)
        if activeVersion(defaults: defaults) == version {
            let previous = defaults.string(
                forKey: previousVersionKey)
            let previousHash = defaults.string(
                forKey: previousHashKey)
            if let previous,
               HotUpdater.packVersionKey(previous) != nil,
               previous != version,
               !isFailedVersion(previous, defaults: defaults),
               let previousHash,
               HotUpdater.isLowercaseHex64(previousHash) {
                defaults.set(previous, forKey: activeVersionKey)
                defaults.set(previousHash, forKey: activeHashKey)
                defaults.removeObject(forKey: previousVersionKey)
                defaults.removeObject(forKey: previousHashKey)
            } else {
                defaults.removeObject(forKey: activeVersionKey)
                defaults.removeObject(forKey: activeHashKey)
            }
        }
        if defaults.string(forKey: previousVersionKey) == version {
            defaults.removeObject(forKey: previousVersionKey)
            defaults.removeObject(forKey: previousHashKey)
        }
        _ = defaults.synchronize()
        storeLock.unlock()
        // 目錄刪除在鎖外：failed 集合已先落盤，即使刪除
        // 失敗/程序被殺，該版離線永不選、線上永不重裝。
        if let base = try? modelsBaseDirectory() {
            try? FileManager.default.removeItem(
                at: base.appending(path: version,
                                   directoryHint: .isDirectory))
        }
        log.error("downloaded models \(version, privacy: .public) quarantined as failed")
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
    /// pending 試用版首次被選中即記 attempts；未經
    /// confirmVersionHealthy 就在新程序再次被選中者，
    /// 先隔離該版再退上一版/bundled（壞包不 crash-loop）。
    /// 每次呼叫全量雜湊約 15MB，只在載入模型時呼叫，
    /// 不可逐幀。呼叫端成對載入後必須 confirm/quarantine
    /// （見 quarantineFailedVersion 契約）。
    static func verifiedInstalledModels(
        shellVersion: String? = nil,
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main) -> DownloadedModels? {
        guard HotUpdater.isActivationAllowed,
              let shell = resolvedShellVersion(
                  shellVersion, bundle: bundle),
              let base = try? modelsBaseDirectory() else { return nil }
        // 隔離未確認試用後重選上一版，最多兩輪
        // （active 被隔離 → previous；previous 不可能是
        // pending 版，pending 只綁切換後的 active）。
        for _ in 0..<2 {
            guard !highestSeenCorrupt(defaults: defaults),
                  !failedRecordCorrupt(defaults: defaults),
                  !pendingHealthCorrupt(defaults: defaults)
            else {
                log.error("model store state record corrupt; refusing downloaded models offline")
                return nil
            }
            var candidates: [(version: String, hash: String?)] = []
            if let active = activeVersion(defaults: defaults) {
                // activeHash 缺失/非法：內容身分無從綁定，
                // 拒選 active（不因格式錯誤就略過雜湊檢查）。
                if let hash = defaults.string(forKey: activeHashKey),
                   HotUpdater.isLowercaseHex64(hash) {
                    candidates.append((active, hash))
                } else {
                    log.error("active model hash missing/illegal; refusing active \(active, privacy: .public)")
                }
            }
            if let previous = defaults.string(
                    forKey: previousVersionKey),
               HotUpdater.packVersionKey(previous) != nil,
               previous != candidates.first?.version {
                let hash = defaults.string(forKey: previousHashKey)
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
                if let models = verifyInstalledDirectory(
                    dir, version: candidate.version,
                    expectedCanonicalHash: candidate.hash,
                    shellVersion: shell, defaults: defaults) {
                    selected = models
                    break
                }
                log.error("downloaded models \(candidate.version, privacy: .public) failed re-verification; falling back")
            }
            guard let selected else { return nil }
            // 試用閘門：pending 版跨程序未確認重現 → 隔離。
            guard let pending = pendingHealth(defaults: defaults),
                  pending.version == selected.version
            else { return selected }
            storeLock.lock()
            if trialAttemptedThisProcess.contains(selected.version) {
                storeLock.unlock()
                return selected
            }
            if pending.attempts >= 1 {
                storeLock.unlock()
                log.error("downloaded models \(selected.version, privacy: .public) never confirmed healthy; quarantining")
                quarantineFailedVersion(selected.version,
                                        defaults: defaults)
                continue
            }
            trialAttemptedThisProcess.insert(selected.version)
            defaults.set("\(selected.version)|1",
                         forKey: pendingHealthKey)
            _ = defaults.synchronize()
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
        guard let dirValues = try? dir.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink != true,
              let markerData = HotUpdater.readRegularFile(
                  at: dir.appending(path: "complete.json"),
                  cap: 64 * 1024),
              let marker = parseCompleteMarker(markerData),
              marker.version == version,
              let manifestData = HotUpdater.readRegularFile(
                  at: dir.appending(path: "manifest.json"),
                  cap: HotUpdater.maxManifestBytes),
              HotUpdater.sha256Hex(manifestData)
                  == marker.manifestSha256,
              let manifest = try? HotUpdater.parseManifest(manifestData),
              manifest.version == version,
              (try? HotUpdater.verifySignatureOnly(manifest)) != nil,
              validateModelManifest(manifest),
              HotUpdater.isSanePackVersion(manifest.version),
              HotUpdater.isAtOrAboveReplayFloor(manifest.version),
              HotUpdater.shellVersionParts(shellVersion) != nil,
              HotUpdater.version(
                  shellVersion, isAtLeast: manifest.minShellVersion),
              !isFailedVersion(version, defaults: defaults)
        else { return nil }
        let canonicalHash = HotUpdater.sha256Hex(
            HotUpdater.canonicalData(manifest))
        if let expectedCanonicalHash {
            guard HotUpdater.isLowercaseHex64(expectedCanonicalHash),
                  canonicalHash == expectedCanonicalHash
            else { return nil }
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
        else { return nil }
        let seenOrder = HotUpdater.keyCompare(versionKey, seenKey)
        guard seenOrder <= 0,
              seenOrder < 0 || seen.hash == nil
                  || seen.hash == canonicalHash
        else { return nil }
        guard directoryContentsMatch(dir: dir, manifest: manifest)
        else { return nil }
        let resolvedDir = dir.resolvingSymlinksInPath()
            .standardizedFileURL
        for file in manifest.files {
            let dest = file.path.split(separator: "/")
                .reduce(dir) { $0.appending(path: String($1)) }
            guard HotUpdater.isPath(dest, inside: resolvedDir),
                  let values = try? dest.resourceValues(
                      forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                .fileSizeKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  values.fileSize == file.size,
                  HotUpdater.streamingSHA256Hex(
                      at: dest, expectedSize: file.size) == file.sha256
            else { return nil }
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
    /// minShell 可解析。CoreML 介面契約（640/COCO/深度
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
        var evidence = false
        var versions: [String] = []
        let seen = highestSeenRecord(defaults: defaults)
        if let seen { versions.append(seen.version) }
        if defaults.object(forKey: activeVersionKey) != nil {
            evidence = true
            if let active = activeVersion(defaults: defaults) {
                versions.append(active)
            } else {
                corrupt = true
            }
        }
        if defaults.object(forKey: previousVersionKey) != nil {
            evidence = true
            if let previous = defaults.string(
                    forKey: previousVersionKey),
               HotUpdater.packVersionKey(previous) != nil {
                versions.append(previous)
            } else {
                corrupt = true
            }
        }
        if defaults.object(forKey: pendingHealthKey) != nil {
            evidence = true
            if let pending = pendingHealth(defaults: defaults) {
                versions.append(pending.version)
            } else {
                corrupt = true
            }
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
        // 版號指標已清但雜湊鍵殘留同樣是安裝歷史證據
        // （正常流程兩者同清；殘留 = 狀態被部分還原/竄改）。
        if defaults.object(forKey: activeHashKey) != nil
            || defaults.object(forKey: previousHashKey) != nil {
            evidence = true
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

    private static func recordHighestSeen(
        version: String, canonicalHash: String,
        defaults: UserDefaults) {
        guard HotUpdater.isLowercaseHex64(canonicalHash),
              let newKey = HotUpdater.packVersionKey(version)
        else { return }
        storeLock.lock(); defer { storeLock.unlock() }
        if highestSeenCorrupt(defaults: defaults) {
            return   // 損壞記錄不覆寫、不洗白
        }
        // 最後防線（checkAndDownload 已先擋，防狀態在檢查
        // 後被併發改動）：高水位遺失但有歷史證據時拒寫，
        // 不把遺失洗白成「從未見過」；新版低於 floor
        // （含 active/previous/failed/pending/磁碟目錄）
        // 同樣拒寫，後續重驗自然 fail-closed。
        let state = replayFloorState(defaults: defaults)
        if state.corrupt { return }
        if state.seen == nil, state.hasHistoryEvidence { return }
        if let floor = state.floorVersion,
           let floorKey = HotUpdater.packVersionKey(floor),
           HotUpdater.keyCompare(newKey, floorKey) < 0 {
            return
        }
        if let existing = highestSeenRecord(defaults: defaults),
           let existingKey = HotUpdater.packVersionKey(existing.version) {
            let order = HotUpdater.keyCompare(newKey, existingKey)
            if order < 0 { return }   // 單調不降
            if order == 0 {
                // 同版只補未知雜湊；異內容保留先見者，
                // 後來者由防重播檢查拒絕，不改寫歷史。
                guard existing.hash == nil else { return }
            }
        }
        defaults.set("\(version)|\(canonicalHash)",
                     forKey: highestSeenKey)
        _ = defaults.synchronize()
    }

    /// 檢查並下載模型（首次下載與熱更新同一入口）。
    /// 任一步失敗維持現行下載版/bundled，不半套用；
    /// 結果見回傳值與 lastOutcome。偵測進行中呼叫端不應
    /// 立即 reload 模型（下載本身不碰服役中模型，安裝只
    /// 換目錄指標），停止偵測後再 reload。
    ///
    /// healthCheck（切換前健康確認）：staging 全量重驗
    /// 通過後、rename 與 active 指標切換前呼叫，傳入
    /// staging 雙模型路徑；呼叫端須成對載入 smoke
    /// （偵測+深度兩顆皆通過才回 true）。回 false 即
    /// 隔離該版、刪 staging、active 不動，回
    /// .healthCheckFailed。注意 healthCheck 若已把
    /// staging 模型載入服役物件，失敗時呼叫端須自行
    /// 成對退回舊模型/bundled（ModelStore 只管指標
    /// 與隔離，不管服役中物件）。未提供 healthCheck
    /// 時靠切換後 pending 試用把關：安裝回 .installed
    /// 後呼叫端 reload 成對載入，成功
    /// confirmVersionHealthy、任一失敗
    /// quarantineFailedVersion 後成對退回。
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
        guard let manifestURL = resolvedManifestURL(
            defaults: defaults) else {
            return finish(.invalidManifestURL)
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
            // 未確認試用跨程序重現：active 正是 pending 版
            // 且已在先前程序被選中試用仍未確認（本程序
            // 尚未選中它），視同健康確認失敗先隔離，
            // 不得靠重下同版重置試用計數續命壞包。
            if let pending = pendingHealth(defaults: defaults),
               pending.version == manifest.version,
               pending.attempts >= 1,
               activeVersion(defaults: defaults) == manifest.version {
                storeLock.lock()
                let attemptedHere = trialAttemptedThisProcess
                    .contains(manifest.version)
                storeLock.unlock()
                if !attemptedHere {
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
            let active = activeVersion(defaults: defaults)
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
                       let activeHash = defaults.string(
                           forKey: activeHashKey),
                       HotUpdater.isLowercaseHex64(activeHash) {
                        bindings.append(activeHash)
                    }
                    if defaults.string(
                           forKey: previousVersionKey) == floor,
                       let previousHash = defaults.string(
                           forKey: previousHashKey),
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
               defaults.string(forKey: activeHashKey) == canonicalHash,
               !pendingHealthCorrupt(defaults: defaults),
               let base = try? modelsBaseDirectory(),
               verifyInstalledDirectory(
                   base.appending(path: manifest.version,
                                  directoryHint: .isDirectory),
                   version: manifest.version,
                   expectedCanonicalHash: canonicalHash,
                   shellVersion: shellVersion,
                   defaults: defaults) != nil {
                recordHighestSeen(version: manifest.version,
                                  canonicalHash: canonicalHash,
                                  defaults: defaults)
                // 檔案完好但健康未確認：不得回 alreadyCurrent
                // 把未 smoke 的包當最新留置；呼叫端須成對
                // 載入後 confirm/quarantine。
                if pendingHealth(defaults: defaults)?.version
                    == manifest.version {
                    return finish(.pendingHealthConfirmation(
                        manifest.version))
                }
                return finish(.alreadyCurrent(manifest.version))
            }
            recordHighestSeen(version: manifest.version,
                              canonicalHash: canonicalHash,
                              defaults: defaults)

            let base = try modelsBaseDirectory()
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: true)
            // 清崩潰殘留 staging/corrupt（busy 旗標保證
            // 無並行下載）。
            if let entries = try? FileManager.default
                .contentsOfDirectory(atPath: base.path) {
                for entry in entries
                where entry.hasPrefix(".staging-")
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
            // 切換前健康確認：成對載入 smoke 失敗即隔離
            // 該版（failed 集合 + 刪同版目錄/退指標），
            // staging 一併刪除，active 不切換。
            var stagingHealthy = true
            if let healthCheck {
                stagingHealthy = await healthCheck(stagingModels)
            }
            if !stagingHealthy {
                try? FileManager.default.removeItem(at: staging)
                stagingDir = nil
                quarantineFailedVersion(manifest.version,
                                        defaults: defaults)
                return finish(.healthCheckFailed(manifest.version))
            }
            if Task.isCancelled { throw HotUpdateError.cancelled }

            // 安裝：rename 進版號目錄（同卷原子）。既有同版
            // 目錄完好則保留它、丟 staging；損壞則先移開，
            // 新版就位後刪除移開者。
            let dest = base.appending(path: manifest.version,
                                      directoryHint: .isDirectory)
            var aside: URL?
            if FileManager.default.fileExists(atPath: dest.path) {
                if verifyInstalledDirectory(
                    dest, version: manifest.version,
                    expectedCanonicalHash: canonicalHash,
                    shellVersion: shellVersion,
                    defaults: defaults) != nil {
                    try? FileManager.default.removeItem(at: staging)
                    stagingDir = nil
                } else {
                    let asideURL = base.appending(
                        path: ".corrupt-\(UUID().uuidString)",
                        directoryHint: .isDirectory)
                    try FileManager.default.moveItem(
                        at: dest, to: asideURL)
                    aside = asideURL
                    try FileManager.default.moveItem(
                        at: staging, to: dest)
                    stagingDir = nil
                }
            } else {
                try FileManager.default.moveItem(
                    at: staging, to: dest)
                stagingDir = nil
            }
            if let aside {
                try? FileManager.default.removeItem(at: aside)
            }
            // 切換前最後重驗 dest 本身（rename 後的實體
            // 目錄，非 staging）：失敗即隔離該版、不切換，
            // active 維持舊版/previous/bundled。
            guard verifyInstalledDirectory(
                    dest, version: manifest.version,
                    expectedCanonicalHash: canonicalHash,
                    shellVersion: shellVersion,
                    defaults: defaults) != nil
            else {
                quarantineFailedVersion(manifest.version,
                                        defaults: defaults)
                return finish(.verificationFailed)
            }
            // 指標切換：上一版（未隔離者）保留作備援並綁
            // 其 canonical 雜湊，其餘舊版修剪。新版進入
            // pending 試用（attempts=0），呼叫端成對載入
            // 成功 confirm、失敗 quarantine 成對退回。
            storeLock.lock()
            if let active, active != manifest.version,
               !isFailedVersion(active, defaults: defaults) {
                defaults.set(active, forKey: previousVersionKey)
                if let activeHash = defaults.string(
                        forKey: activeHashKey),
                   HotUpdater.isLowercaseHex64(activeHash) {
                    defaults.set(activeHash,
                                 forKey: previousHashKey)
                } else {
                    defaults.removeObject(forKey: previousHashKey)
                }
            } else if let active, active != manifest.version {
                // 舊 active 已隔離：不得留作備援。
                defaults.removeObject(forKey: previousVersionKey)
                defaults.removeObject(forKey: previousHashKey)
            }
            defaults.set(manifest.version, forKey: activeVersionKey)
            defaults.set(canonicalHash, forKey: activeHashKey)
            defaults.set("\(manifest.version)|0",
                         forKey: pendingHealthKey)
            trialAttemptedThisProcess.remove(manifest.version)
            _ = defaults.synchronize()
            storeLock.unlock()
            pruneOldVersions(base: base, defaults: defaults)
            log.info("models \(manifest.version, privacy: .public) downloaded and installed")
            return finish(.installed(manifest.version))
        } catch let error as HotUpdateError {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            switch error {
            case .cancelled:
                return finish(.cancelled)
            case .deadlineExceeded:
                return finish(.deadlineExceeded)
            case .hashMismatch, .slotInvalid:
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

    private static func pruneOldVersions(
        base: URL, defaults: UserDefaults) {
        let keep: Set<String> = [
            defaults.string(forKey: activeVersionKey),
            defaults.string(forKey: previousVersionKey),
        ].compactMap { $0 }.reduce(into: Set<String>()) {
            $0.insert($1)
        }
        guard let entries = try? FileManager.default
            .contentsOfDirectory(atPath: base.path) else { return }
        for entry in entries
        where HotUpdater.packVersionKey(entry) != nil
            && (!keep.contains(entry)
                || isFailedVersion(entry, defaults: defaults)) {
            try? FileManager.default.removeItem(
                at: base.appending(path: entry))
        }
    }
}
