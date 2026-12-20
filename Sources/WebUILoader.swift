import CryptoKit
import Darwin
import Foundation

/// WebUI 介面檔案的載入優先序（熱更新接通定案）。
///
/// 優先序（啟動時 resolve() 一次，偵測進行中不切換，與 HotUpdate 同規則）：
///   1. 熱更新槽（HotUpdater 狀態指向的 slotA/slotB）內 UI 三檔
///      index.html / style.css / bridge.js——必須通過下方全部
///      信任檢查，且回傳的是驗證後位元組的快照目錄（見下）。
///      不再經 Documents/WebUI 中轉：安裝端把三檔下載進槽，
///      loader 直接讀槽，少一份副本少一個不一致窗口
///      （Documents/WebUI 僅 discard 時清理舊殘留）。
///   2. App bundle 內建版（WebUI/ 子目錄，退而求其次 bundle 根目錄）
///   3. 兩者皆無/皆壞 → nil，呼叫端顯示原生錯誤畫面，不可載入半套 UI
///
/// 信任鏈（fail-closed，沿用 HotUpdate 機制，本檔不自創信任來源）：
/// 熱更新版只有在下列全部成立時才採用，任一失敗 → 整組忽略、
/// 改用 bundle 版（不刪除、不半套用，保留現場供 debug/回退）：
///   a. 啟用閘門全過（hotUpdateEnabled / activationPrerequisitesMet /
///      HotUpdater.isActivationAllowed，含公鑰已填入與 canonical
///      向量自檢；公鑰已填入）。
///   b. HotUpdater 單一鍵狀態 (slot, version) 指向非 bundled 版號，
///      版號格式合法、日期 sanity、達重播下限
///      minimumPackVersion、不在精確失敗集合、未被本次抑制。
///   c. 該槽經 HotUpdater.verifiedSlotManifest 重驗通過：已驗簽
///      manifest 原文存於槽內、標記綁定其雜湊、逐檔雜湊相符，
///      且 manifest 版號與狀態版號相等、殼版相容。
///   d. manifest 恰含 UI 三檔（index.html/style.css/bridge.js
///      根目錄精確檔名，安裝端已拒半套 UI），三檔在槽內齊全、
///      一般檔案、非 symlink、解析路徑在槽內、非空、單檔
///      ≤ 5 MB，SHA-256 與已驗簽 manifest 相符。
///   e. 熱更新版號必須比 bundle 內建版號新（數值比較）。
///      bundle 無 version.json 標記時無法證明熱更新包比新殼
///      內建 UI 新，保守退 bundled（舊包不得遮蔽新殼）；
///      bundle 標記已補齊（2026.12.19-1），此比較放行
///      較新的熱更新 UI（如首包 2026.12.20-1）。bundle 不存在時熱更新
///      版可獨立採用（無內建 UI 可退）。
///
/// Hash-to-load TOCTOU：resolve 驗證的位元組與 WKWebView 之後
/// 載入的位元組必須同一組。resolve 把已驗證的三檔位元組寫入
/// Application Support/WebUISnapshot/<version>-<manifest全雜湊>/
/// 快照目錄（0700、暫存目錄寫入+逐檔 fsync+目錄 fsync+
/// rename+父目錄 fsync、rename 前後重驗雜湊）並回傳快照
/// 路徑，不直接回傳槽路徑。既有快照半套/損壞時先 rename
/// 隔離、替代快照就緒後才刪隔離目錄，絕不就地遞迴刪除
/// 仍被引用的目錄；本程序已交出的快照損壞時退 bundled、
/// 不銷毀它，下次啟動才隔離重寫。殘留：同 uid 程序仍可
/// 換快照檔（載入前 isResolutionStillCurrent 以內容雜湊
/// 重驗，換檔即拒載）；徹底修法是 WKURLSchemeHandler
/// 記憶體供檔（需改 WebBridge，未做）。fsync 非
/// F_FULLFSYNC，斷電仍可能留下半套快照——下一啟動雜湊
/// 重驗必然識破並隔離重寫或退 bundled，不載半套。
///
/// 崩潰/斷電原則（切槽崩潰不得銷毀 rollback）：任何崩潰點
/// 重啟後至少 bundled 可用、lastKnownGood 記錄與其快照不被
/// 無辜銷毀、不載半套/未驗證 UI。loader 對槽/state 不一致
/// （半套槽、state 指向損壞槽）只 fail-closed 退 bundled，
/// 絕不因此記失敗、刪槽或刪 LKG；快照清理只刪非
/// active/LKG/pendingTrial 且非本程序已交出的舊快照與
/// 暫存/隔離殘留，state/LKG/pending 記錄損壞到無法解析時
/// 連版本化快照都不清（寧可累積，不可誤刪可退版本）。
///
/// 健康檢查失敗：discardHotUpdate(expectedVersion:reason:)
/// 版號綁定 + 分級——只有 packFault 記精確失敗集合並切回
/// bundled；transient/shellSide 只本次抑制、不永久封殺好包，
/// 且不刪任何檔案（該版下次啟動可重試、LKG 快照不受波及）。
/// packFault 順序固定：先記失敗、再寫 state、兩者都重讀
/// 驗證落盤後，才刪「該版」快照與舊 Documents/WebUI 殘留；
/// state 未確認切到 bundled 或 LKG 仍指向該版時不刪任何
/// 快照（回 cleanupFailed），崩潰在任一步都留有可退版本：
/// 記失敗後崩潰→失敗集合擋載+試啟動自動回退 LKG；
/// 切 state 後崩潰→bundled，殘留快照由後續清理回收。
/// 結果以 DiscardOutcome 區分 busy/versionMismatch/
/// cleanupFailed，不再混雜成 Bool。與 rollback 語意分工：
/// discard = 此版 UI 壞、退 bundled；rollback = 退
/// lastKnownGood。resolve 有互斥與同程序快取（快取只在
/// 記憶體，崩潰即消失，不存在跨啟動誤信；命中仍重驗
/// manifest 身分與快照內容雜湊，不信 mtime/inode 指紋），
/// 版號比較在寫快照前完成，寫後重查 state 與 manifest；
/// 非同步 content-rule 編譯窗口後呼叫端應以
/// isResolutionStillCurrent 重查再載入。
///
/// 試啟動交互：計數在載入前由 beginLaunchTrialCheck 落盤，
/// 載入中崩潰必然計數，壞包有界回退；若計數因 busy
/// （安裝/rollback 進行中）未執行且 pendingTrial 正是
/// 目前版，resolve 退 bundled 不載未計數的試啟動版，
/// 避免崩潰迴圈永不回退，計數留待下一次 resolve。
/// 快照寫入/槽重驗暫時失敗而退 bundled 時該次計數已消耗，
/// 這是試啟動設計的有界代價（3 次後回退 LKG，不記失敗；
/// 第二輪耗盡才封殺），loader 不另行加計或退計。
///
/// 邊界：本 loader 只決定「載哪一份顯示層檔案」，不下載、不驗簽
/// （槽重驗委派 HotUpdater）。警告決策永遠在原生殼，WebUI 只是
/// 顯示層；UI 三檔白名單已定案（恰三名），其餘可執行內容仍拒。
enum WebUILoader {

    enum Source: Equatable {
        case hotUpdate   // 已驗證快照目錄
        case bundled     // App bundle 內建版
    }

    struct Resolution: Equatable {
        /// 要載入的 index.html。
        let indexURL: URL
        /// loadFileURL(_:allowingReadAccessTo:) 應給的根目錄。
        let rootURL: URL
        /// 熱更新版為 manifest 版號；bundle 版為其 version.json
        /// 版號，無標記時為 "bundled"。
        let version: String
        let source: Source
        /// 熱更新版綁定的槽（slotA/slotB）；bundle 版 nil。
        /// 同版號換槽（rollback/重裝）靠此識破，不只比版號。
        let slot: String?
        /// 熱更新版已驗簽 manifest 的 canonical 全雜湊；
        /// 快照目錄名與快取驗證都綁此值，舊快照不得冒充
        /// 同版號新 manifest。bundle 版 nil。
        let manifestHash: String?
        /// 熱更新版三檔的已驗證 SHA-256（恰 requiredFiles）；
        /// 載入前以內容雜湊重驗快照，不信 mtime/inode。
        /// bundle 版空字典。
        let fileHashes: [String: String]
    }

    /// WebUI 恰好三檔；多一檔少一檔都不採用（與
    /// HotUpdater.uiResourcePaths 同步，順序供快照寫入用）。
    static let requiredFiles = ["index.html", "style.css", "bridge.js"]
    static let maxFileBytes = HotUpdater.maxUIFileBytes
    static let maxMarkerBytes = 64 * 1024

    /// 熱更新 UI 總開關（接通定案：true，公鑰已填入、本機
    /// 已接通未部署）。真正啟用仍須 HotUpdater.isActivationAllowed
    /// 全閘門；manifest 抓不到時誠實維持 bundled。
    static let hotUpdateEnabled = true
    /// 啟用前提（接通定案：true）：UI 三檔白名單、槽內直讀、
    /// 缺 bundle 標記保守退 bundled、discard 版號綁定分級、
    /// 試啟動/lastKnownGood 已完成。部署與呼叫端接線見
    /// HotUpdater.activationPrerequisitesMet 現況說明。
    static let activationPrerequisitesMet = true

    typealias DiscardReason = HotUpdateFailureKind

    /// discard 結果：busy 與刪除失敗、版號不符明確區分。
    enum DiscardOutcome: Equatable {
        case discarded(version: String, recordedFailed: Bool)
        case alreadyBundled
        case busy
        case versionMismatch(current: String)
        case cleanupFailed(version: String, recordedFailed: Bool)
    }

    /// resolve/discard/快照寫入/清理共用互斥。以下 Locked
    /// 後綴與快取、handedOut 存取都假設已持有此鎖；
    /// isResolutionStillCurrent 不取鎖（resolve 持鎖時也會
    /// 呼叫它），只讀 resolution 欄位與檔案內容。
    private static let resolveLock = NSLock()
    private static var cachedResolution: Resolution?
    private static var cachedKey: String?
    /// 本程序已交出（可能正被 WKWebView 載入或偵測中凍結
    /// 重載）的快照目錄路徑。清理永不刪這些；崩潰即消失，
    /// 下一程序的凍結引用不存在，舊快照才可回收。
    private static var handedOutSnapshotPaths: Set<String> = []

    private static func clearResolutionCacheLocked() {
        cachedResolution = nil
        cachedKey = nil
    }

    /// 快照內容重驗：目錄本身非 symlink、恰三檔（不多不少）、
    /// 每檔一般檔案非 symlink 非 hardlink（linkCount==1，
    /// 防與槽外檔案共享 inode 被外部改寫）、內容 SHA-256
    /// 與已驗證雜湊相符。取代舊 size+mtime+inode 指紋：
    /// mtime 可還原、inode 刪除後可重用，兩者都不能證明
    /// 位元組未變；內容雜湊可以。expectedHashes 必須恰
    /// requiredFiles 且皆 lowercase hex64，否則 fail-closed。
    private static func snapshotContentsValid(
        root: URL, expectedHashes: [String: String]) -> Bool {
        guard Set(expectedHashes.keys) == Set(requiredFiles),
              let dirValues = try? root.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink != true,
              let existing = try? FileManager.default
                .contentsOfDirectory(atPath: root.path),
              Set(existing) == Set(requiredFiles)
        else { return false }
        for name in requiredFiles {
            let url = root.appending(path: name)
            guard let expected = expectedHashes[name],
                  HotUpdater.isLowercaseHex64(expected),
                  let values = try? url.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                              .linkCountKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  (values.linkCount ?? 1) == 1,
                  let data = HotUpdater.readRegularFile(
                      at: url, cap: maxFileBytes),
                  HotUpdater.sha256Hex(data) == expected
            else { return false }
        }
        return true
    }

    /// 非同步窗口（content-rule 編譯等）後重查：熱更新
    /// resolution 仍對應目前 state 的槽+版號、未被判
    /// 失敗/抑制、版號 sanity/重播下限仍過、快照三檔
    /// 內容雜湊與驗證時相符，才可載入；bundled 版恆 true。
    /// 殘留：同槽同版號 manifest 被換（重裝）而快照位元組
    /// 仍是先前已驗簽的一組時，此處放行舊 UI（位元組已
    /// 驗證、非半套），參數與 UI 可能短暫不同步；下一次
    /// resolve 以 manifest 全雜湊識破並換快照。
    static func isResolutionStillCurrent(
        _ resolution: Resolution,
        defaults: UserDefaults = .standard) -> Bool {
        guard resolution.source == .hotUpdate else { return true }
        let state = HotUpdater.readState(defaults: defaults)
        return state.version == resolution.version
            && resolution.slot != nil
            && state.slot == resolution.slot
            && resolution.manifestHash.map(
                HotUpdater.isLowercaseHex64) == true
            && resolution.indexURL.standardizedFileURL
                == resolution.rootURL.appending(path: "index.html")
                    .standardizedFileURL
            && HotUpdater.isSanePackVersion(resolution.version)
            && HotUpdater.isAtOrAboveReplayFloor(resolution.version)
            && !HotUpdater.isFailedVersion(resolution.version,
                                           defaults: defaults)
            && !HotUpdater.isSuppressedForSession(resolution.version)
            && snapshotContentsValid(root: resolution.rootURL,
                                     expectedHashes:
                                        resolution.fileHashes)
    }

    /// 偵測中凍結版的內容重驗（15c）：凍結 resolution 刻意
    /// 不對應目前 state（state 可能已切新版），故不能用
    /// isResolutionStillCurrent 把關；但熱更新快照位元組
    /// 必須仍與驗證時 fileHashes 相符——只查三檔存在
    /// （呼叫端 snapshotFilesExist）會放行被換檔/竄改的
    /// 快照，凍結重載載入未驗證 UI。bundled 分支：bundle
    /// 唯讀且無 fileHashes（空字典，snapshotContentsValid
    /// 要求恰三檔雜湊必回 false），內容雜湊檢查不適用，
    /// 回 true，存在性/非 symlink/非空由呼叫端把關。
    static func frozenResolutionContentsValid(
        _ resolution: Resolution) -> Bool {
        switch resolution.source {
        case .bundled:
            return true
        case .hotUpdate:
            return snapshotContentsValid(
                root: resolution.rootURL,
                expectedHashes: resolution.fileHashes)
        }
    }

    // MARK: - 入口

    /// App 啟動（或停止偵測後重載 UI）時呼叫。同步、只讀本機
    /// 檔案（熱更新路徑另寫快照）、不連網。
    static func resolve() -> Resolution? {
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask).first
        let shell = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return resolve(bundle: .main, documentsURL: documents,
                       defaults: .standard, shellVersion: shell)
    }

    /// 可注入版本，供單元測試與整合端使用。resolve 互斥
    /// （與 discard 同鎖）。試啟動計數先於任何熱更新載入
    /// 落盤；計數 busy 未執行且目前版正是 pendingTrial 時
    /// 退 bundled，不載未計數的試啟動版。同程序快取命中
    /// 仍重驗 manifest 身分（全雜湊）與快照內容雜湊，
    /// 只省快照重寫，不省信任檢查；版號比較在寫快照前
    /// 完成；回傳前重查 state 未被切槽改動。任何失敗只
    /// 退 bundled，不記失敗、不刪槽/LKG（半套槽可能是
    /// 斷電殘留，修復/回退由試啟動與 rollback 機制決定）。
    static func resolve(bundle: Bundle, documentsURL: URL?,
                        defaults: UserDefaults,
                        shellVersion: String?) -> Resolution? {
        resolveLock.lock()
        defer { resolveLock.unlock() }
        let bundled = bundledResolution(bundle: bundle)
        guard let shellVersion,
              HotUpdater.shellVersionParts(shellVersion) != nil
        else {
            // 殼版號讀不到/不合法是殼端原因：只退 bundled，
            // 不消耗試啟動計數、不清快照，絕不因此把好包
            // 記為失敗或銷毀 LKG；殼修復後試啟動照常計數。
            return bundled
        }
        let bundledVersion = bundled.flatMap {
            HotUpdater.isSanePackVersion($0.version) ? $0.version : nil
        }
        let trialOutcome = HotUpdater.beginLaunchTrialCheck(
            shellVersion: shellVersion,
            bundledVersion: bundledVersion, defaults: defaults)
        var state = HotUpdater.readState(defaults: defaults)
        if trialOutcome == .busy,
           state.version != "bundled",
           let pending = HotUpdater.pendingTrial(defaults: defaults),
           pending.version == state.version {
            // 試啟動計數被安裝/rollback 占用而未落盤：現在
            // 載入並在載入中崩潰將不計數，壞包可無限迴圈
            // 永不回退。本次退 bundled（快取也不得繞過），
            // 計數留待下一次 resolve；不清快照、不動 LKG。
            return bundled
        }
        if state.version != "bundled",
           HotUpdater.isFailedVersion(state.version,
                                      defaults: defaults) {
            // discard 在記失敗後、切 state 前崩潰（或試
            // 啟動耗盡後 state 未切）的殘留：active 已被
            // 精確判失敗卻仍指向壞版。主動 rollback 到
            // LKG（無候選退 bundled），不讓它永遠只剩
            // bundled、LKG 形同被銷毀。busy 時本次退
            // bundled，下次 resolve 再試；版號綁定防競態
            // 誤退新裝好包。
            _ = HotUpdater.rollbackActiveState(
                shellVersion: shellVersion,
                bundledVersion: bundledVersion,
                expectedVersion: state.version,
                reason: .packFault, defaults: defaults)
            state = HotUpdater.readState(defaults: defaults)
            if state.version != "bundled",
               HotUpdater.isFailedVersion(state.version,
                                          defaults: defaults) {
                return bundled
            }
        }
        let cacheKey = "\(state.slot)|\(state.version)|"
            + "\(shellVersion)|\(bundled?.version ?? "none")"
        if let cached = cachedResolution, cachedKey == cacheKey,
           cached.source == .hotUpdate,
           cacheStillValidLocked(cached, state: state,
                                 shellVersion: shellVersion,
                                 bundledVersion: bundled?.version,
                                 hasBundled: bundled != nil,
                                 defaults: defaults) {
            handedOutSnapshotPaths.insert(
                cached.rootURL.standardizedFileURL.path)
            pruneSnapshotsLocked(keepDest: cached.rootURL,
                                 defaults: defaults)
            return cached
        }
        guard let hot = hotUpdateResolution(
                documentsURL: documentsURL, defaults: defaults,
                shellVersion: shellVersion,
                bundledVersion: bundled?.version,
                hasBundled: bundled != nil)
        else {
            clearResolutionCacheLocked()
            // 清理只回收非 active/LKG/pending/已交出的舊
            // 快照與暫存殘留；目前版快照（即使槽暫時重驗
            // 失敗）與 LKG 快照一律保留，rollback 不受影響。
            pruneSnapshotsLocked(keepDest: nil, defaults: defaults)
            return bundled
        }
        // 快照寫入期間 state 被切槽/rollback 改過：不用
        // 這組快照（檔案留待清理回收，不刪 LKG 快照）。
        guard HotUpdater.readState(defaults: defaults) == state,
              isResolutionStillCurrent(hot, defaults: defaults)
        else {
            clearResolutionCacheLocked()
            pruneSnapshotsLocked(keepDest: nil, defaults: defaults)
            return bundled
        }
        cachedResolution = hot
        cachedKey = cacheKey
        handedOutSnapshotPaths.insert(
            hot.rootURL.standardizedFileURL.path)
        pruneSnapshotsLocked(keepDest: hot.rootURL,
                             defaults: defaults)
        return hot
    }

    /// 快取命中重驗（持 resolveLock）：啟用閘門、state
    /// 槽+版號、失敗/抑制、bundle 版號比較、槽 manifest
    /// 全雜湊身分、快照內容雜湊全過才可用。任一不過即
    /// 清快取走完整 resolve——同版號重裝換 manifest、
    /// 快照被換檔（即使還原 mtime/inode）都識破。
    private static func cacheStillValidLocked(
        _ cached: Resolution, state: HotUpdater.ActiveState,
        shellVersion: String, bundledVersion: String?,
        hasBundled: Bool, defaults: UserDefaults) -> Bool {
        guard hotUpdateEnabled, activationPrerequisitesMet,
              HotUpdater.isActivationAllowed,
              cached.slot == state.slot,
              cached.version == state.version,
              let manifestHash = cached.manifestHash,
              HotUpdater.isLowercaseHex64(manifestHash)
        else {
            clearResolutionCacheLocked()
            return false
        }
        if hasBundled {
            guard let bundledVersion,
                  HotUpdater.isSanePackVersion(bundledVersion),
                  let hotKey = HotUpdater.packVersionKey(cached.version),
                  let bundledKey = HotUpdater.packVersionKey(
                      bundledVersion),
                  HotUpdater.keyCompare(hotKey, bundledKey) > 0
            else {
                clearResolutionCacheLocked()
                return false
            }
        }
        guard let manifest = HotUpdater.verifiedSlotManifest(
                slot: state.slot, shellVersion: shellVersion,
                bundledVersion: hasBundled ? bundledVersion : nil,
                defaults: defaults),
              manifest.version == cached.version,
              HotUpdater.sha256Hex(
                HotUpdater.canonicalData(manifest)) == manifestHash,
              isResolutionStillCurrent(cached, defaults: defaults)
        else {
            clearResolutionCacheLocked()
            return false
        }
        return true
    }

    /// 版號綁定 + 分級 discard（新 API）：
    /// - expectedVersion 與目前 active 不符 → .versionMismatch，
    ///   不動任何狀態（競態下新裝好包不被誤記失敗）。
    /// - reason=.packFault：先記精確失敗集合、再切回
    ///   bundled，兩者重讀驗證落盤後才刪該版快照與舊
    ///   Documents/WebUI 殘留；之後 resolve 必回 bundle，
    ///   該版不重裝。絕不刪整個快照目錄——LKG 與其他版
    ///   快照保留，rollback 仍可退。崩潰點：記失敗後→
    ///   失敗集合擋載、試啟動自動回退；切 state 後→
    ///   bundled，殘留快照後續清理；刪除中→半套殘留
    ///   不會被採用（失敗集合+內容雜湊雙擋）。
    /// - reason=.transient/.shellSide：只本次抑制該版
    ///   （resolve 回 bundle），不記失敗、不改 state、
    ///   不刪任何檔案，下次啟動可重試，好包與 LKG
    ///   快照都不受波及。
    /// - 安裝/rollback 進行中 → .busy，不動狀態；下載封鎖時
    ///   用 discardAfterCancellingDownload。
    /// - 清理失敗 → .cleanupFailed，但狀態/抑制已生效，
    ///   殘留檔案不會被重新採用。state 未確認切到 bundled
    ///   或 LKG 仍指向該版時不刪快照，同回 cleanupFailed。
    @discardableResult
    static func discardHotUpdate(
        expectedVersion: String,
        reason: DiscardReason = .packFault,
        documentsURL: URL? = nil,
        defaults: UserDefaults = .standard) -> DiscardOutcome {
        resolveLock.lock()
        defer { resolveLock.unlock() }
        guard let token = HotUpdater.tryAcquireOperationToken(
                kind: "discard") else { return .busy }
        defer { HotUpdater.releaseOperation(token: token) }
        let state = HotUpdater.readState(defaults: defaults)
        guard state.version != "bundled" else {
            clearResolutionCacheLocked()
            return .alreadyBundled
        }
        guard state.version == expectedVersion else {
            return .versionMismatch(current: state.version)
        }
        clearResolutionCacheLocked()
        guard reason == .packFault else {
            HotUpdater.suppressVersionForSession(state.version)
            return HotUpdater.isSuppressedForSession(state.version)
                ? .discarded(version: state.version,
                             recordedFailed: false)
                : .cleanupFailed(version: state.version,
                                 recordedFailed: false)
        }
        // 順序不可換：先記失敗（崩潰後仍擋載並觸發試啟動
        // 回退 LKG），再切 state；兩步都重讀驗證。舊順序
        // 先刪快照再寫 state，崩潰後 LKG 快照已毀、state
        // 仍指壞版，無可退版本。
        HotUpdater.recordFailedVersion(state.version,
                                       defaults: defaults)
        let recorded = HotUpdater.isFailedVersion(
            state.version, defaults: defaults)
        HotUpdater.writeState(
            HotUpdater.ActiveState(slot: state.slot,
                                   version: "bundled"),
            defaults: defaults)
        let switched = HotUpdater.readState(defaults: defaults)
            == HotUpdater.ActiveState(slot: state.slot,
                                      version: "bundled")
        guard switched else {
            // state 未落盤：不刪任何快照，壞版仍被失敗
            // 集合擋載，LKG 完整保留供 rollback/重試。
            return .cleanupFailed(version: state.version,
                                  recordedFailed: recorded)
        }
        // 試啟動已丟棄：優先還原切槽保留備份（可能含唯一
        // lastKnownGood 副本）而非刪除，rollback 才有退路。
        HotUpdater.restorePreservedBackupIfNeeded(
            defaults: defaults, force: true)
        var ok = recorded
        // LKG 仍指向該版（recordFailed 的 LKG 清除未落盤）
        // 時其快照是唯一可退副本，不刪，等記錄一致後
        // 由清理回收。
        if HotUpdater.lastKnownGood(defaults: defaults)?.version
            == state.version {
            ok = false
        } else if !deleteSnapshotsLocked(forVersion: state.version) {
            ok = false
        }
        handedOutSnapshotPaths = handedOutSnapshotPaths.filter {
            snapshotVersion(
                fromDirectoryName: URL(fileURLWithPath: $0)
                    .lastPathComponent) != state.version
        }
        let documents = documentsURL
            ?? FileManager.default.urls(for: .documentDirectory,
                                        in: .userDomainMask).first
        if let documents {
            let dir = documents.appending(path: "WebUI",
                                          directoryHint: .isDirectory)
            if FileManager.default.fileExists(atPath: dir.path) {
                do {
                    // dir 若為 symlink，removeItem 只刪連結
                    // 本身、不追目標；部分刪除殘留不被 loader
                    // 讀取（舊中轉目錄僅清理），下次再清。
                    try FileManager.default.removeItem(at: dir)
                    if FileManager.default.fileExists(
                        atPath: dir.path) {
                        ok = false
                    } else {
                        _ = fsyncDirectory(documents)
                    }
                } catch {
                    ok = false
                }
            }
        }
        pruneSnapshotsLocked(keepDest: nil, defaults: defaults)
        return ok
            ? .discarded(version: state.version,
                         recordedFailed: recorded)
            : .cleanupFailed(version: state.version,
                             recordedFailed: recorded)
    }

    /// 只刪指定版號的快照目錄（全雜湊與舊前綴格式皆含），
    /// 逐一驗證刪除後不存在；部分刪除回 false，殘留半套
    /// 由失敗集合擋載、後續 prune 回收。快照根目錄不存在
    /// 視為已清；根目錄為 symlink/非目錄時不跟隨、不刪除
    /// 根目錄本身，回 false。持 resolveLock 呼叫。
    private static func deleteSnapshotsLocked(
        forVersion version: String) -> Bool {
        guard let base = try? snapshotBaseDirectory() else {
            return false
        }
        guard FileManager.default.fileExists(atPath: base.path)
        else { return true }
        guard let values = try? base.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true,
              values.isSymbolicLink != true,
              let entries = try? FileManager.default
                .contentsOfDirectory(atPath: base.path)
        else { return false }
        var ok = true
        for entry in entries
        where snapshotVersion(fromDirectoryName: entry) == version {
            let dir = base.appending(path: entry,
                                     directoryHint: .isDirectory)
            do {
                try FileManager.default.removeItem(at: dir)
                if FileManager.default.fileExists(atPath: dir.path) {
                    ok = false
                }
            } catch {
                ok = false
            }
        }
        if ok { _ = fsyncDirectory(base) }
        return ok
    }

    /// 下載封鎖 discard 時：先取消下載、等旗標釋放再丟棄。
    @discardableResult
    static func discardAfterCancellingDownload(
        expectedVersion: String,
        reason: DiscardReason = .packFault,
        documentsURL: URL? = nil,
        defaults: UserDefaults = .standard) async -> DiscardOutcome {
        HotUpdater.cancelInFlightDownload()
        for _ in 0..<50 {
            if !HotUpdater.isUpdateInFlight { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return discardHotUpdate(expectedVersion: expectedVersion,
                                reason: reason,
                                documentsURL: documentsURL,
                                defaults: defaults)
    }

    /// 舊 Bool 介面（相容保留，WebBridge 現行呼叫）：綁定
    /// 呼叫當下 active 版號、packFault 分級。新程式碼應改用
    /// discardHotUpdate(expectedVersion:reason:) 並傳入實際
    /// 載入的版號，避免競態誤殺新包。
    @discardableResult
    static func discardHotUpdate(documentsURL: URL? = nil,
                                 defaults: UserDefaults = .standard)
        -> Bool {
        let current = HotUpdater.readState(defaults: defaults).version
        guard current != "bundled" else { return true }
        switch discardHotUpdate(expectedVersion: current,
                                reason: .packFault,
                                documentsURL: documentsURL,
                                defaults: defaults) {
        case .discarded, .alreadyBundled:
            return true
        case .busy, .versionMismatch, .cleanupFailed:
            return false
        }
    }

    // MARK: - 熱更新版（槽內三檔 → 快照）

    /// documentsURL 保留供簽名相容（舊 Documents/WebUI 流程），
    /// 現行熱更新 UI 直接讀已驗證槽，不再經 Documents 中轉。
    private static func hotUpdateResolution(
        documentsURL: URL?, defaults: UserDefaults,
        shellVersion: String, bundledVersion: String?,
        hasBundled: Bool) -> Resolution? {
        _ = documentsURL
        guard hotUpdateEnabled, activationPrerequisitesMet,
              HotUpdater.isActivationAllowed
        else { return nil }
        let state = HotUpdater.readState(defaults: defaults)
        // 精確失敗集合 + 重播下限 + 本次抑制把關；槽重驗失敗
        // 只本次退 bundled，絕不在此記失敗（殼端/暫時原因
        // 不得封殺好包，記失敗只由 packFault discard/rollback）。
        guard state.version != "bundled",
              HotUpdater.isSanePackVersion(state.version),
              HotUpdater.isAtOrAboveReplayFloor(state.version),
              !HotUpdater.isFailedVersion(state.version,
                                          defaults: defaults),
              !HotUpdater.isSuppressedForSession(state.version)
        else { return nil }
        // 版號比較在寫快照前：有 bundle 時熱更新必須比 bundle
        // 標記新；標記缺席/損壞（bundledVersion 非 sanity）
        // 保守退 bundled。無 bundle UI 時才允許獨立採用。
        if hasBundled {
            guard let bundledVersion,
                  HotUpdater.isSanePackVersion(bundledVersion),
                  let hotKey = HotUpdater.packVersionKey(state.version),
                  let bundledKey = HotUpdater.packVersionKey(
                      bundledVersion),
                  HotUpdater.keyCompare(hotKey, bundledKey) > 0
            else { return nil }
        }

        // 已驗簽 manifest 背書：槽重驗不過、版號對不上，一律
        // 走 bundle。verifiedManifest 內含簽章/逐檔雜湊/失敗
        // 判準/重播下限/參數有效值全檢查。
        guard let manifest = HotUpdater.verifiedSlotManifest(
                slot: state.slot, shellVersion: shellVersion,
                bundledVersion: hasBundled ? bundledVersion : nil,
                defaults: defaults),
              manifest.version == state.version,
              HotUpdater.version(shellVersion,
                                 isAtLeast: manifest.minShellVersion)
        else { return nil }
        var manifestHashes: [String: String] = [:]
        for file in manifest.files {
            // 同路徑重複條目且雜湊不一：manifest 身分含糊，
            // 不以字典後寫覆蓋前寫的方式猜，整組拒用。
            if let prior = manifestHashes[file.path],
               prior != file.sha256 {
                return nil
            }
            manifestHashes[file.path] = file.sha256
        }
        // 三檔齊全才採用：manifest 缺任一 UI 檔（參數/資源包）
        // 不採用其 UI，退 bundled（參數仍由 activeParameters 套用）。
        guard Set(requiredFiles).isSubset(of: Set(manifestHashes.keys)),
              let slotDir = try? HotUpdater.slotDirectory(state.slot)
        else { return nil }
        let dir = slotDir.standardizedFileURL
        guard let dirValues = try? dir.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink != true else { return nil }
        let resolvedDir = dir.resolvingSymlinksInPath()
            .standardizedFileURL

        // 三檔：實際位元組雜湊 == 已驗簽 manifest 雜湊。
        var verifiedData: [String: Data] = [:]
        for name in requiredFiles {
            let file = dir.appending(path: name).standardizedFileURL
            guard HotUpdater.isPath(file, inside: resolvedDir),
                  let expected = manifestHashes[name],
                  HotUpdater.isLowercaseHex64(expected),
                  let data = HotUpdater.readRegularFile(
                      at: file, cap: maxFileBytes),
                  HotUpdater.sha256Hex(data) == expected
            else { return nil }
            verifiedData[name] = data
        }

        // 快照已驗證位元組，之後載入的是這組位元組的副本。
        // 快照綁 manifest 全雜湊與恰三檔雜湊；寫入期間
        // 切槽/rollback 換了同版號 manifest 時，寫後重驗
        // 身分識破，不把舊 manifest 的 UI 當新版載入
        // （參數已由新 manifest 套用，UI 必須同源）。
        let manifestHash = HotUpdater.sha256Hex(
            HotUpdater.canonicalData(manifest))
        let uiHashes = Dictionary(uniqueKeysWithValues:
            requiredFiles.compactMap { name in
                manifestHashes[name].map { (name, $0) }
            })
        guard uiHashes.count == requiredFiles.count,
              let snapshot = writeSnapshotLocked(
                version: manifest.version,
                manifestHash: manifestHash,
                files: verifiedData,
                expectedHashes: uiHashes),
              HotUpdater.readState(defaults: defaults) == state,
              let currentManifest = HotUpdater.verifiedSlotManifest(
                slot: state.slot, shellVersion: shellVersion,
                bundledVersion: hasBundled ? bundledVersion : nil,
                defaults: defaults),
              currentManifest.version == manifest.version,
              HotUpdater.sha256Hex(
                HotUpdater.canonicalData(currentManifest))
                == manifestHash,
              snapshotContentsValid(root: snapshot,
                                    expectedHashes: uiHashes)
        else { return nil }
        return Resolution(
            indexURL: snapshot.appending(path: "index.html"),
            rootURL: snapshot, version: manifest.version,
            source: .hotUpdate, slot: state.slot,
            manifestHash: manifestHash, fileHashes: uiHashes)
    }

    private static func snapshotBaseDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        return base.appending(path: "WebUISnapshot",
                              directoryHint: .isDirectory)
    }

    /// 目錄 fsync：rename/刪除的目錄項落盤。失敗回 false，
    /// 呼叫端決定 fail-closed 或 best-effort（見各處註解）。
    private static func fsyncDirectory(_ url: URL) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return Darwin.fsync(fd) == 0
    }

    /// 快照目錄名解析版號：<version>-<16 或 64 hex>。
    /// 舊前綴格式仍可解析供 discard/prune 回收；新寫入
    /// 只用 64 全雜湊。無法解析回 nil（未知條目不清）。
    private static func snapshotVersion(
        fromDirectoryName name: String) -> String? {
        guard let dash = name.lastIndex(of: "-") else { return nil }
        let hash = name[name.index(after: dash)...]
        guard hash.count == 16 || hash.count == 64,
              hash.allSatisfy({ $0.isASCII
                  && ($0.isNumber
                      || ("a"..."f").contains(String($0))) })
        else { return nil }
        let version = String(name[..<dash])
        guard HotUpdater.packVersionKey(version) != nil
        else { return nil }
        return version
    }

    /// 快照清理（持 resolveLock）：只刪暫存/隔離殘留與
    /// 非保留版的舊快照。保留集 = 本次 keepDest + 本程序
    /// 已交出 + active/LKG/pendingTrial 版的快照（新舊
    /// 格式皆然）；
    /// 未知條目不刪。state/LKG/pending 記錄存在卻無法
    /// 解析時連版本化快照都不清（無法證明哪版是可退
    /// 版本，寧可累積）；刪除失敗/部分刪除不影響本次
    /// resolve，下次再清，半套殘留永遠不會被採用
    /// （採用前必過內容雜湊重驗）。崩潰在清理中只留下
    /// 待回收殘留，不影響 active/LKG/已交出快照。
    private static func pruneSnapshotsLocked(
        keepDest: URL?, defaults: UserDefaults) {
        guard let base = try? snapshotBaseDirectory(),
              FileManager.default.fileExists(atPath: base.path),
              let values = try? base.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true,
              values.isSymbolicLink != true,
              let entries = try? FileManager.default
                .contentsOfDirectory(atPath: base.path)
        else { return }
        let state = HotUpdater.readState(defaults: defaults)
        let lkg = HotUpdater.lastKnownGood(defaults: defaults)
        let pending = HotUpdater.pendingTrial(defaults: defaults)
        let recordsParseable =
            (defaults.string(forKey: HotUpdater.activeStateKey)
                .map { $0 == "\(state.slot)|\(state.version)" }
                ?? true)
            && (defaults.string(forKey: HotUpdater.lastKnownGoodKey)
                == nil || lkg != nil)
            && (defaults.string(forKey: HotUpdater.pendingTrialKey)
                == nil || pending != nil)
        var keepVersions: Set<String> = []
        if state.version != "bundled" {
            keepVersions.insert(state.version)
        }
        if let lkg { keepVersions.insert(lkg.version) }
        if let pending { keepVersions.insert(pending.version) }
        let keepPath = keepDest?.standardizedFileURL.path
        var deletedAny = false
        for entry in entries {
            let dir = base.appending(path: entry,
                                     directoryHint: .isDirectory)
            let path = dir.standardizedFileURL.path
            if path == keepPath
                || handedOutSnapshotPaths.contains(path) {
                continue
            }
            if entry.hasPrefix(".quarantine-") {
                // 隔離目錄名綁原版號
                // (.quarantine-<version>-<全雜湊>-<UUID>)：
                // 保留版（active/LKG/pending）的隔離副本
                // 可能是替代快照就緒前的唯一舊副本，不清；
                // 記錄不可解析或版號解析不出時也不清。
                let parts = String(entry.dropFirst(
                    ".quarantine-".count))
                    .split(separator: "-",
                           omittingEmptySubsequences: false)
                // version 本身含一個 "-"，UUID 含四個：
                // [date, seq, hash64, uuid x5] 共 8 段。
                let quarantinedVersion: String? =
                    parts.count == 8 && parts[2].count == 64
                    ? "\(parts[0])-\(parts[1])" : nil
                if !recordsParseable
                    || quarantinedVersion == nil
                    || quarantinedVersion
                        .map(keepVersions.contains) == true {
                    continue
                }
            } else if !entry.hasPrefix(".tmp-") {
                guard recordsParseable,
                      let version = snapshotVersion(
                        fromDirectoryName: entry)
                else { continue }
                // 保留版的快照不分新舊格式一律保留：舊
                // 前綴格式可能是 LKG 在槽損壞時的最後
                // 副本，版號離開保留集後才回收。
                if keepVersions.contains(version) {
                    continue
                }
            }
            // symlink 條目 removeItem 只刪連結；遞迴刪除
            // 部分失敗留下半套，下次 prune 再試。
            do {
                try FileManager.default.removeItem(at: dir)
                if !FileManager.default.fileExists(atPath: dir.path) {
                    deletedAny = true
                }
            } catch {
                // 留待下次 prune，不影響本次 resolve。
            }
        }
        if deletedAny { _ = fsyncDirectory(base) }
    }

    /// 寫入/重用快照（持 resolveLock）：目錄名綁版號+
    /// manifest 全雜湊（舊 16 前綴有碰撞冒充空間，棄用）。
    /// 既有快照內容雜湊全對才重用；半套/損壞先 rename
    /// 隔離、替代快照 rename 就緒後才刪隔離目錄，寫入
    /// 失敗則把隔離目錄移回原位——任何崩潰點都不出現
    /// 「舊快照已刪、新快照未就緒」的空窗，更不就地
    /// 遞迴刪除。本程序已交出的 dest 損壞時回 nil 退
    /// bundled，不銷毀可能正被載入/凍結引用的目錄，
    /// 下次啟動再隔離重寫。新快照暫存目錄逐檔寫入+
    /// fsync、目錄 fsync、rename、父目錄 fsync，rename
    /// 前後皆重驗內容雜湊；任一步失敗回 nil 退 bundled，
    /// 暫存殘留由 prune 回收。輸入位元組先與 expectedHashes
    /// 核對，綁定不符不寫入。
    private static func writeSnapshotLocked(
        version: String, manifestHash: String,
        files: [String: Data],
        expectedHashes: [String: String]) -> URL? {
        guard HotUpdater.packVersionKey(version) != nil,
              HotUpdater.isLowercaseHex64(manifestHash),
              Set(files.keys) == Set(requiredFiles),
              Set(expectedHashes.keys) == Set(requiredFiles),
              requiredFiles.allSatisfy({ name in
                  guard let data = files[name],
                        let expected = expectedHashes[name],
                        HotUpdater.isLowercaseHex64(expected)
                  else { return false }
                  return HotUpdater.sha256Hex(data) == expected
              }),
              let base = try? snapshotBaseDirectory()
        else { return nil }
        if FileManager.default.fileExists(atPath: base.path) {
            guard let values = try? base.resourceValues(
                    forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else { return nil }
            // 舊版建立的根目錄可能 0755，收緊為 0700；
            // 失敗不擋重用（app sandbox 仍隔離），但新寫入
            // 前再試一次，見下方。
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: base.path)
        }
        let name = "\(version)-\(manifestHash)"
        let dest = base.appending(path: name,
                                  directoryHint: .isDirectory)
        var quarantine: URL?
        if FileManager.default.fileExists(atPath: dest.path) {
            if snapshotContentsValid(root: dest,
                                     expectedHashes: expectedHashes) {
                return dest
            }
            if handedOutSnapshotPaths.contains(
                dest.standardizedFileURL.path) {
                return nil
            }
            // 半套/損壞/斷電殘留：先隔離，不就地刪除。
            // dest 為 symlink/一般檔案時 rename 只搬連結/
            // 檔案本身，不追目標。
            let aside = base.appending(
                path: ".quarantine-\(name)-\(UUID().uuidString)",
                directoryHint: .isDirectory)
            do {
                try FileManager.default.moveItem(at: dest, to: aside)
            } catch {
                return nil
            }
            guard !FileManager.default.fileExists(atPath: dest.path)
            else { return nil }
            quarantine = aside
            _ = fsyncDirectory(base)
        }
        // 失敗還原：替代快照未就緒前不銷毀隔離的舊快照；
        // dest 仍空缺時移回原位（下次啟動再隔離重寫），
        // 崩潰在此窗只留下 .quarantine-* 待 prune 回收，
        // 槽與 LKG 記錄不受影響，resolve 退 bundled。
        func restoreQuarantine() {
            guard let quarantine,
                  FileManager.default.fileExists(
                    atPath: quarantine.path),
                  !FileManager.default.fileExists(atPath: dest.path)
            else { return }
            try? FileManager.default.moveItem(at: quarantine,
                                              to: dest)
            _ = fsyncDirectory(base)
        }
        do {
            let baseExisted = FileManager.default
                .fileExists(atPath: base.path)
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            if !baseExisted {
                _ = fsyncDirectory(
                    base.deletingLastPathComponent())
            }
            let temp = base.appending(
                path: ".tmp-\(UUID().uuidString)",
                directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: temp, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: temp) }
            for fileName in requiredFiles {
                guard let data = files[fileName] else {
                    restoreQuarantine()
                    return nil
                }
                let fileURL = temp.appending(path: fileName)
                guard FileManager.default.createFile(
                        atPath: fileURL.path, contents: nil,
                        attributes: [.posixPermissions: 0o600])
                else {
                    restoreQuarantine()
                    return nil
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                do {
                    try handle.write(contentsOf: data)
                    // 逐檔 fsync 後才 rename：斷電後 dest
                    // 不得是目錄項已落盤、內容未落盤的半套。
                    try handle.synchronize()
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
            }
            // 寫後重驗：落檔位元組與驗證位元組一致才 rename。
            guard snapshotContentsValid(
                    root: temp, expectedHashes: expectedHashes),
                  fsyncDirectory(temp)
            else {
                restoreQuarantine()
                return nil
            }
            // dest 在隔離後被外部程序搶先建立：不覆寫、
            // 不刪除來路不明目錄，內容全對才重用。
            if FileManager.default.fileExists(atPath: dest.path) {
                if snapshotContentsValid(
                    root: dest, expectedHashes: expectedHashes) {
                    if let quarantine {
                        try? FileManager.default
                            .removeItem(at: quarantine)
                        _ = fsyncDirectory(base)
                    }
                    return dest
                }
                return nil
            }
            try FileManager.default.moveItem(at: temp, to: dest)
            guard fsyncDirectory(base),
                  snapshotContentsValid(
                    root: dest, expectedHashes: expectedHashes)
            else {
                // rename 後驗證失敗（斷電/竄改）：不交出
                // 這組快照，退 bundled；dest 留待下次啟動
                // 隔離重寫，隔離的舊快照因版號在保留集
                // （active）而不會被 prune 誤刪。
                return nil
            }
            if let quarantine {
                // 替代快照已就緒才刪隔離目錄；刪除失敗/
                // 部分刪除只留殘留待 prune，不影響 dest。
                try? FileManager.default.removeItem(at: quarantine)
                _ = fsyncDirectory(base)
            }
            return dest
        } catch {
            restoreQuarantine()
            return nil
        }
    }

    // MARK: - Bundle 內建版

    private static func bundledResolution(bundle: Bundle) -> Resolution? {
        // 優先 WebUI/ 子目錄，其次 bundle 根目錄；半套子目錄不
        // 遮蔽完整的根目錄版。
        let candidates = [
            bundle.url(forResource: "index", withExtension: "html",
                       subdirectory: "WebUI"),
            bundle.url(forResource: "index", withExtension: "html"),
        ]
        var seenDirs: Set<String> = []
        for case let index? in candidates {
            let dir = index.deletingLastPathComponent()
            guard seenDirs.insert(dir.standardizedFileURL.path).inserted
            else { continue }
            guard requiredFiles.allSatisfy({
                isRegularNonEmptyFile(at: dir.appending(path: $0))
            }) else { continue }
            // bundle 標記：WebUI/version.json，
            // 至少含 {"version":"YYYY.MM.DD-<seq>"} 包版號格式
            // （建議與熱更新標記同形：version/minShellVersion/
            // files 雜湊表，loader 只讀 version 比版號）。
            // 標記缺席 → version="bundled"，resolve 保守退
            // bundled；標記存在但損壞/版號不合法 → 哨兵版號，
            // resolve 同樣 fail-closed 偏好 bundle，不讓熱更新
            // 遮蔽可能更新的內建版。
            let markerURL = dir.appending(path: "version.json")
            let version: String
            if FileManager.default.fileExists(atPath: markerURL.path) {
                let markerVersion = readBundledMarkerVersion(at: markerURL)
                version = (markerVersion.flatMap {
                    HotUpdater.packVersionKey($0) != nil ? $0 : nil
                }) ?? "invalid-marker"
            } else {
                version = "bundled"
            }
            return Resolution(indexURL: index, rootURL: dir,
                              version: version, source: .bundled,
                              slot: nil, manifestHash: nil,
                              fileHashes: [:])
        }
        return nil
    }

    private static func readBundledMarkerVersion(at url: URL) -> String? {
        guard let data = HotUpdater.readRegularFile(
                at: url, cap: maxMarkerBytes),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let version = dict["version"] as? String,
              !version.isEmpty
        else { return nil }
        return version
    }

    private static func isRegularNonEmptyFile(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                          .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize, size > 0,
              size <= maxFileBytes else { return false }
        return true
    }
}
