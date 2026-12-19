import CoreHaptics
import Foundation
import UIKit

/// CoreHaptics 方向震動：iPhone 網頁沒有震動 API，這是原生版補上的
/// 主要警告通道（音量 0 會吃掉聲音，震動不會；聲音改走
/// WarningSound 的 .playback session 後靜音開關不再吃掉警告聲）。
///
/// 方向編碼（節奏而非空間位置，單一震動馬達做不到真方向）：
/// - 往左閃避：兩下短震（・ ・）
/// - 往右閃避：一下長震（——）
/// - 請停下（正前方）：三下急震（・・・）
/// - caution：強度 0.5；danger：強度 1.0 且節奏加快。
/// 暫停/恢復編碼（P0 #9，與方向節奏刻意不同，轉換時只發一次）：
/// - 警告暫停/未就緒：兩下長鈍震（—— ——，低 sharpness）
/// - 恢復偵測：一下短震（・）
/// 施工時需真機驗證使用者能否分辨，並提供設定內教學/測試鈕。
final class Haptics {
    // stopped/reset handler 在系統 queue 回呼，prepare/warn/isReady 在
    // 主執行緒；所有可變狀態以 lock 保護，engine 操作在 lock 外做。
    private let lock = NSLock()
    private var engine: CHHapticEngine?
    /// P0：engine 運行中被系統停掉/播放失敗後標記失效。只看 engine 非 nil
    /// 會把已死的 engine 當可用（假震動），isReady 必須同時看此旗標；
    /// 失效 engine 直接丟棄，下次 prepare/warn 重建，不沿用死物件。
    private var engineFailed = false
    /// engine 已成功 start 驗證（isReady 不假就緒，P1）
    private var engineVerified = false
    /// P1：重複節奏閘門（與聲音共用 AlertRepeatGate，見
    /// WarningSound.swift）。震動基本間隔 0.8s，退避上限
    /// caution 4s／danger 2s（比聲音短：震動是主要通道，
    /// 退避不可退到讓人以為警告已解除）。lock 保護。
    private var gate = AlertRepeatGate(baseCaution: 0.8, baseDanger: 0.8,
                                       capCaution: 4.0, capDanger: 2.0)
    private var failureHandler: (() -> Void)?
    /// 使用者意圖（lock）：prepare/warn/訊號後為 true。engine 被
    /// 系統停掉時只在此意圖下排自癒重建（P1-2），不無故啟動。
    private var wantEngine = false
    /// 最近一次 engine 驗證成功時刻（lock，P1-4）：rebuild/reset/
    /// 成功播放時更新；失效時清除，isReady 不沿用過期驗證。
    private var lastVerifiedAt: Date?
    /// 自癒重建 latch + 次數（lock，P1-5）：同時只排一個、
    /// 退避 1/2/4 秒最多 3 次，成功/手動 prepare 時重置。
    private var recoveryWork: DispatchWorkItem?
    private var recoveryAttempts = 0
    /// 訊號播放失敗節流（lock，P1-5，第5輪逐種類）：上層
    /// 未送達逐幀重試時 0.8 秒內不重複重建 engine 洗版；
    /// paused 失敗不連帶節流 resumed（恢復 latch 遺失），
    /// 反之亦然。送達確認失敗清除該種類節流允許立即重播。
    private var lastPausedSignalFailureAt: Date = .distantPast
    private var lastResumedSignalFailureAt: Date = .distantPast
    /// 背景暫停震 keepalive（lock 外原子 claim，第5輪 P0）：
    /// 切背景後無 background task，App 可能在 pattern 播完
    /// 前被 suspend 截斷；訊號開始前申請、確認播完/teardown
    /// 後結束。到期 handler 任意執行緒，原子 claim 防
    /// double-end，世代號防舊 handler 誤殺新 task。
    private var backgroundTask:
        UIBackgroundTaskIdentifier = .invalid
    private let backgroundTaskLock = NSLock()
    private var backgroundTaskGeneration = 0
    /// 快取的 UIApplication 實例（第5輪編譯 P0）：.shared 為
    /// MainActor 隔離，本類別 nonisolated、begin/end 又在任意
    /// 執行緒（到期 handler/teardown）呼叫，不可直接存取
    /// .shared、也不可 assumeIsolated。@MainActor init 讀一次
    /// 快取；begin/endBackgroundTask 本身 nonisolated，經快取
    /// 實例任意執行緒同步呼叫合法，到期 handler 同步 end
    /// 語意不變。唯讀 let，初始化後不再變更。
    private let application: UIApplication
    /// beginBackgroundTask 回 .invalid（系統未給 keepalive，
    /// lock 保護）：訊號仍嘗試播放（completion 確認送達），
    /// 但切背景可能被 suspend 截斷，isReady 誠實降級 +
    /// failureHandler 回報，不假裝已保住。下次 begin 成功
    /// 或 teardown 清除。
    private var backgroundTaskUnavailable = false
    /// isReady 自癒 latch + 退避（lock，第5輪）：驗證過期/
    /// engine 失效且意圖仍在時，isReady 讀取排延遲 prepare，
    /// 不逐幀重建、也不永遠假死。
    private var selfHealWork: DispatchWorkItem?
    private var selfHealAttempts = 0
    /// warn/signal 播放序列化（第5輪 play 競態）：kind/player/
    /// 世代的安裝與 start 不被另一執行緒的播放插隊截斷。
    /// 送達失敗回報一律非同步，避免 handler 重入死鎖。
    private let playLock = NSLock()
    /// engine 世代（lock）：rebuild/stop 遞增。舊 engine 的遲到
    /// handler 以世代辨識，不誤殺新 engine；rebuild 啟動期間被
    /// stoppedHandler 先標失效時，啟動成功可依世代認領回來。
    private var engineGeneration = 0
    /// 目前播放中的 advanced player（lock）：新警告先停舊 pattern
    /// 再播，不重疊混淆方向編碼；completion 驗證真的播完。
    private var currentPlayer: CHHapticAdvancedPatternPlayer?
    /// 明確停止閂鎖（lock）：stop() 後 warn/signal/自癒不復活，
    /// prepare() 才解除（呼叫端接線見回報）。
    private var explicitlyStopped = false
    /// 生命週期世代（lock，P0 停止競態）：stop() 遞增。
    /// stop 前已在途的 warn/signal/prepare/自癒/延遲 teardown
    /// 捕捉舊世代，stop（即使隨後 prepare 重啟）後一律作廢，
    /// 不復活舊警告、不誤殺新 session；stop/teardown/mute/
    /// prepare 另以 playLock 與播放序列化，install/start
    /// 期間 stop 不可插隊截斷後又被舊播放 start 復活。
    private var lifecycleGeneration = 0
    /// 暫停/恢復訊號播放結束時刻 + 延遲停止（lock，第4輪C
    /// P0-1）：切背景先 signalPaused 再 stop() 時不可同步
    /// 截斷訊號震（那是通知使用者警告已暫停的主要通道），
    /// 比照 WarningSound 延遲 teardown 到訊號播完；期間
    /// explicitlyStopped 已成立，新 warn/signal/自癒不復活，
    /// prepare() 重新啟動取消延遲停止。
    private var signalPlaybackEndsAt: Date = .distantPast
    private var deferredStopWork: DispatchWorkItem?
    private var stopPending = false
    /// 在途播放種類 + 送達確認（lock，P0-2）：player.start
    /// 成功只證明已排入，completion 無錯誤才算真的震出；
    /// completion 出錯或看門狗逾時未完成，警告震作廢退避
    /// 待下一幀重播、訊號經 onSignalDeliveryFailure 回報
    /// 上層重播該通道，不 latch 已送達。
    private var currentPlaybackSignalKind: WarningSignalKind?
    private var playbackGeneration = 0
    private var playbackCompletedGeneration = 0
    private var playbackWatchdogWork: DispatchWorkItem?
    /// 暫停/恢復訊號送達確認失敗回報（任意執行緒，接收端
    /// 自行切主執行緒且須冪等）。
    private var signalFailureHandler: ((WarningSignalKind) -> Void)?
    /// 驗證有效期：靜默死亡未必有 handler，過期不假就緒，
    /// 上層 watchdog prepare 重新 start 驗證。
    private static let verificationTTL: TimeInterval = 90

    /// @MainActor init（第5輪編譯 P0）：在此讀一次
    /// UIApplication.shared 快取供 nonisolated 路徑使用
    /// （見 application 宣告）；類別本體維持 nonisolated
    /// （狀態以 lock 保護、handler 任意執行緒）。唯一建立點
    /// WarningEngine（@MainActor）屬性初始化，簽名不變、
    /// 不需改呼叫端。
    @MainActor
    init() {
        application = UIApplication.shared
    }

    /// 以下兩個 helper 須在 lock 持有時呼叫。
    private func lastSignalFailureAtLocked(
        for kind: WarningSignalKind) -> Date {
        kind == .paused ? lastPausedSignalFailureAt
            : lastResumedSignalFailureAt
    }
    private func setLastSignalFailureAtLocked(
        _ date: Date, for kind: WarningSignalKind) {
        if kind == .paused { lastPausedSignalFailureAt = date }
        else { lastResumedSignalFailureAt = date }
    }

    var isSupported: Bool {
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
    }
    /// 引擎真的建起來且未失效才算警告通道可用；不支援/建立失敗/
    /// 運行中被停掉時 WarningEngine 必須降級提示，不可假裝震動會響。
    var isReady: Bool {
        guard isSupported else { return false }
        lock.lock()
        // P1-4 誠實 ready：engine 存在、未失效、且有未過期的
        // 實際 start/播放驗證紀錄才算可用；失效事件清除驗證。
        let engineReady = engine != nil && !engineFailed && engineVerified
            && !explicitlyStopped && !stopPending
            && lastVerifiedAt.map {
                Date().timeIntervalSince($0) <= Self.verificationTTL
            } ?? false
        // bg 保活申請失敗亦降級（切背景訊號可能被截斷）；
        // 自癒只針對 engine 問題排 prepare，保活失敗靠下次
        // begin 成功清除，不逐幀 prepare 洗版。
        let ready = engineReady && !backgroundTaskUnavailable
        // 第5輪自癒：未就緒但意圖仍在（驗證過期/engine 被
        // 系統停掉後自癒次數耗盡）時排退避 prepare 重新
        // 驗證，isReady 不永遠假死；latch 防逐幀重建。
        if !engineReady { scheduleSelfHealLocked() }
        lock.unlock()
        return ready
    }

    /// lock 持有時呼叫：1/2/4/8…30 秒退避排一次 prepare。
    private func scheduleSelfHealLocked() {
        guard wantEngine, !explicitlyStopped, !stopPending,
              selfHealWork == nil else { return }
        selfHealAttempts += 1
        let delay = min(30.0,
                        pow(2.0, Double(min(selfHealAttempts, 5) - 1)))
        // 捕捉生命週期世代：排程後 stop（即使再 prepare）
        // 本自癒作廢，prepare(expectedLifecycle:) 原子複核，
        // 不可在 stop 後清 explicitlyStopped 復活通道。
        let lifecycle = lifecycleGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.selfHealWork = nil
            let shouldHeal = self.wantEngine
                && !self.explicitlyStopped && !self.stopPending
                && self.lifecycleGeneration == lifecycle
            self.lock.unlock()
            if shouldHeal {
                self.prepare(expectedLifecycle: lifecycle)
            }
        }
        selfHealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay,
                                      execute: work)
    }

    /// 失效回報（任意執行緒，接收端自行切主執行緒且須冪等，
    /// 不可同步重入 warn/signal——播放已序列化，同步重入
    /// 會死鎖；切主執行緒非同步處理即可）：
    /// 重試再失敗會再回報，降級狀態另由 isReady 在每幀 publish
    /// 時持續呈現，不靠這一次回報撐住。
    func setFailureHandler(_ handler: @escaping () -> Void) {
        lock.lock(); failureHandler = handler; lock.unlock()
    }

    /// 暫停/恢復訊號送達確認失敗回報設定（P0-2）。
    func setSignalFailureHandler(
        _ handler: @escaping (WarningSignalKind) -> Void) {
        lock.lock(); signalFailureHandler = handler; lock.unlock()
    }

    /// 建立 engine；已健康時 no-op，失效/未建立時重建。
    /// WarningEngine.prepare 有 latch，偶發失敗靠 start() 再呼叫
    /// 本函式重試，不可只在第一次 prepare 試一次就永久無震動。
    func prepare(expectedLifecycle: Int? = nil) {
        guard isSupported else { return }
        // 與播放/stop 序列化（P0 停止競態）：prepare 的
        // start/rebuild 期間 stop 不插隊、stop 後的舊
        // prepare 亦不插隊復活。鎖序 playLock → lock。
        playLock.lock(); defer { playLock.unlock() }
        lock.lock()
        // 自癒排程的 prepare 須世代未變且未被 stop：檢查與
        // 清 explicitlyStopped 同段 lock 原子完成，stop
        // 插在自癒檢查與 prepare 之間亦擋得住。公開
        // prepare（nil）為明確新意圖，才可解除停止閂鎖。
        if let expectedLifecycle,
           expectedLifecycle != lifecycleGeneration
            || explicitlyStopped {
            lock.unlock(); return
        }
        let lifecycle = lifecycleGeneration
        wantEngine = true
        explicitlyStopped = false
        // 延遲停止進行中（暫停訊號未播完）就重新啟動：
        // 取消延遲 teardown，engine 沿用，不截斷訊號也不誤停。
        deferredStopWork?.cancel(); deferredStopWork = nil
        stopPending = false
        recoveryAttempts = 0
        recoveryWork?.cancel(); recoveryWork = nil
        selfHealWork?.cancel(); selfHealWork = nil
        let current = engineFailed ? nil : engine
        let generation = engineGeneration
        lock.unlock()
        if let current {
            // P1-4：健康旗標不算驗證——實際 start 一次確認 engine
            // 真的活著（靜默死亡時 handler 未必觸發），失敗就
            // 標記失效並重建，不沿用假 ready。
            do {
                try current.start()
                clearFailure(for: current, generation: generation)
                // 第5輪 teardown 重用防護：start 期間若被
                // stop/teardown（世代遞增、engine 清除）或被
                // stoppedHandler 標失效，start 成功不可認領
                // 假 ready——handler 世代已過期，之後系統停
                // engine 也無人標失效。核對安裝狀態，不符重建。
                lock.lock()
                let installed = engine === current && !engineFailed
                    && generation == engineGeneration
                    && !explicitlyStopped
                    && lifecycle == lifecycleGeneration
                // stop 已發生（即使隨後 prepare 重啟換世代）：
                // 本次舊 prepare 作廢，不重建、不碰新 session。
                let superseded = explicitlyStopped
                    || lifecycle != lifecycleGeneration
                lock.unlock()
                if installed || superseded { return }
            } catch {
                lock.lock()
                let superseded = explicitlyStopped
                    || lifecycle != lifecycleGeneration
                lock.unlock()
                if superseded { return }
                markFailed(for: current, generation: generation)
            }
        }
        _ = rebuildEngine(expectedLifecycle: lifecycle)
    }

    /// 明確停止：取消自癒、停目前 pattern 與 engine，之後
    /// warn/signal 不自行復活（prepare 才解除）。呼叫端在
    /// 停止偵測/關閉震動時呼叫（WarningEngine.stop 與
    /// vibrationOn 關閉接線，第4輪C P0-1）。
    /// 例外：暫停/恢復訊號剛發出還在播（切背景先
    /// signalPaused 再 stop）時不可同步截斷——延遲 teardown
    /// 到訊號播完，期間 explicitlyStopped 已成立、新警告
    /// 不復活。一般警告震不延遲：主動停止立即安靜。
    /// immediately=true：使用者主動關閉震動（vibrationOn off）
    /// 立即截斷在播訊號，被截斷訊號回報未送達撤銷 latch，
    /// 重開後上層只補發該通道。預設 false = 切背景路徑，
    /// 暫停震完整播完+確認才 teardown（簽名相容）。
    func stop(immediately: Bool = false) {
        // 與在途播放序列化（P0 停止競態）：等 install/start
        // 完成才判定延遲/立即 teardown，舊播放不可在
        // teardown 後 engine.start/player.start 復活。
        playLock.lock(); defer { playLock.unlock() }
        lock.lock()
        lifecycleGeneration += 1
        let lifecycle = lifecycleGeneration
        wantEngine = false
        explicitlyStopped = true
        recoveryWork?.cancel(); recoveryWork = nil
        selfHealWork?.cancel(); selfHealWork = nil
        gate.reset()
        engineVerified = false
        lastVerifiedAt = nil
        let signalRemaining = signalPlaybackEndsAt.timeIntervalSinceNow
        if !immediately, signalRemaining > 0.05, currentPlayer != nil,
           currentPlaybackSignalKind != nil,
           playbackCompletedGeneration != playbackGeneration {
            // 第5輪 P0：延遲 teardown 到訊號長+0.65 秒確認窗
            // 後（background task 保住執行），completion 確認
            // 播完立即 teardown；期間 engine 被系統停掉由
            // stoppedHandler 結案回報未送達，不 latch 假送達。
            stopPending = true
            deferredStopWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                // 世代+stopPending 在 teardown 內原子複核：
                // prepare 已取消延遲停止（即使本 work 已開始
                // 執行、cancel 無效）不可誤殺新 session。
                self.teardownNow(expectedLifecycle: lifecycle,
                                 requireStopPending: true)
            }
            deferredStopWork = work
            lock.unlock()
            DispatchQueue.main.asyncAfter(
                deadline: .now() + signalRemaining + 0.65, execute: work)
            return
        }
        lock.unlock()
        teardownNowLocked(expectedLifecycle: lifecycle)
    }

    /// 使用者主動靜音/關震動當下立即截斷正在震的 pattern
    /// （比照 WarningSound.muteCurrentPlayback，第5輪）：
    /// 不設 explicitlyStopped，取消靜音後通道照常可用；
    /// 被截斷的暫停/恢復訊號回報未送達撤銷該通道 latch，
    /// 上層以開關/靜音狀態把關重播，不假送達。
    func muteCurrentPlayback() {
        // 與播放序列化：mute 後舊播放不可再 start 復活。
        playLock.lock(); defer { playLock.unlock() }
        lock.lock()
        let truncatedKind: WarningSignalKind? =
            (playbackCompletedGeneration != playbackGeneration)
            ? currentPlaybackSignalKind : nil
        playbackGeneration += 1
        playbackCompletedGeneration = playbackGeneration
        currentPlaybackSignalKind = nil
        signalPlaybackEndsAt = .distantPast
        playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
        let player = currentPlayer
        currentPlayer = nil
        gate.reset()
        if let truncatedKind {
            setLastSignalFailureAtLocked(.distantPast, for: truncatedKind)
        }
        let handler = signalFailureHandler
        lock.unlock()
        try? player?.stop(atTime: CHHapticTimeImmediate)
        endBackgroundTaskIfNeeded()
        if let truncatedKind {
            DispatchQueue.main.async { handler?(truncatedKind) }
        }
    }

    /// 立即停目前 pattern 與 engine（延遲停止到期或無訊號
    /// 在播時）。世代遞增作廢在途 handler/rebuild 認領。
    /// 第5輪：engine 必須清除不可重用——舊版 teardown 後
    /// engine 仍在，prepare 以新世代認領舊 engine，但其
    /// stopped/reset handler 捕捉舊世代，之後被系統停掉
    /// 時 handler 世代不符被忽略，isReady 假就緒永不失效。
    /// 未確認的在途訊號回報未送達，不 latch 假送達。
    /// 與播放序列化；expectedLifecycle/requireStopPending
    /// 在鎖內複核，prepare 已重啟時回 false 不誤殺新
    /// session（延遲 teardown/completion/bg 到期競態）。
    @discardableResult
    private func teardownNow(expectedLifecycle: Int? = nil,
                             requireStopPending: Bool = false) -> Bool {
        playLock.lock(); defer { playLock.unlock() }
        return teardownNowLocked(expectedLifecycle: expectedLifecycle,
                                 requireStopPending: requireStopPending)
    }

    /// 須持 playLock 呼叫（stop 已持鎖時走此路徑）。
    @discardableResult
    private func teardownNowLocked(expectedLifecycle: Int? = nil,
                                   requireStopPending: Bool = false) -> Bool {
        lock.lock()
        if requireStopPending, !stopPending {
            lock.unlock(); return false
        }
        if let expectedLifecycle,
           expectedLifecycle != lifecycleGeneration {
            lock.unlock(); return false
        }
        deferredStopWork?.cancel(); deferredStopWork = nil
        recoveryWork?.cancel(); recoveryWork = nil
        selfHealWork?.cancel(); selfHealWork = nil
        stopPending = false
        signalPlaybackEndsAt = .distantPast
        engineGeneration += 1
        playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
        let unconfirmedKind: WarningSignalKind? =
            (playbackCompletedGeneration != playbackGeneration)
            ? currentPlaybackSignalKind : nil
        playbackGeneration += 1
        playbackCompletedGeneration = playbackGeneration
        currentPlaybackSignalKind = nil
        let player = currentPlayer
        currentPlayer = nil
        let current = engine
        engine = nil
        engineFailed = true
        engineVerified = false
        lastVerifiedAt = nil
        // 通道結案：bg 保活失敗降級一併清除，下次啟動重新判定。
        backgroundTaskUnavailable = false
        if let unconfirmedKind {
            setLastSignalFailureAtLocked(.distantPast, for: unconfirmedKind)
        }
        let handler = signalFailureHandler
        lock.unlock()
        try? player?.stop(atTime: CHHapticTimeImmediate)
        current?.stop(completionHandler: nil)
        endBackgroundTaskIfNeeded()
        if let unconfirmedKind {
            DispatchQueue.main.async { handler?(unconfirmedKind) }
        }
        return true
    }

    // MARK: - Background task（背景暫停震 keepalive，第5輪 P0）

    /// 訊號開始前申請：切背景後保住 pattern 播完與送達
    /// 確認/teardown 執行，不被 suspend 截斷。確認播完、
    /// 失敗結案或 teardown 時結束，不長期佔用。
    /// 回傳是否已保住（已有 task 或本次申請成功）；回
    /// .invalid = 系統未給 keepalive，標
    /// backgroundTaskUnavailable 誠實降級（isReady false）
    /// 並經 failureHandler 回報（訊號仍嘗試播放、送達由
    /// completion 確認，不放棄發震、也不假裝已保住）。
    @discardableResult
    private func beginBackgroundTaskIfNeeded() -> Bool {
        // 持 bg 鎖跨 begin+assign 防到期 handler 搶先 claim；
        // 經快取實例呼叫，不碰 MainActor 隔離的 .shared。
        // 降級旗標在 bg 鎖外以 lock 更新，避免 lock 順序反轉。
        backgroundTaskLock.lock()
        guard backgroundTask == .invalid else {
            backgroundTaskLock.unlock()
            lock.lock()
            backgroundTaskUnavailable = false
            lock.unlock()
            return true
        }
        backgroundTaskGeneration += 1
        let generation = backgroundTaskGeneration
        backgroundTask = application.beginBackgroundTask(
            withName: "pedestrian.pause-haptic") { [weak self] in
            // 到期：原子 claim 本世代 task 後同步 end（經快取
            // 實例任意執行緒呼叫），再結案在途訊號（回報未
            // 送達）並 teardown，不假送達；已被 claim 結束者
            // 不 double-end。
            guard let self else { return }
            let task = self.claimBackgroundTask(generation: generation)
            if task != .invalid {
                self.application.endBackgroundTask(task)
            }
            self.lock.lock()
            let pending = self.stopPending
            self.lock.unlock()
            if pending {
                // prepare 已取消延遲停止則不誤殺新 session，
                // 改結案在途（到期即保活耗盡，不假送達）。
                if !self.teardownNow(requireStopPending: true) {
                    self.failInFlightPlayback()
                }
            } else {
                self.failInFlightPlayback()
            }
        }
        let granted = backgroundTask != .invalid
        backgroundTaskLock.unlock()
        lock.lock()
        let shouldReport = !granted && !backgroundTaskUnavailable
        backgroundTaskUnavailable = !granted
        let handler = failureHandler
        lock.unlock()
        // 回報非同步切主執行緒：不與 playSignal 呼叫端重入，
        // 接收端依 failureHandler 約定冪等處理降級呈現。
        if shouldReport {
            DispatchQueue.main.async { handler?() }
        }
        return granted
    }

    private func claimBackgroundTask(
        generation: Int? = nil) -> UIBackgroundTaskIdentifier {
        backgroundTaskLock.lock(); defer { backgroundTaskLock.unlock() }
        if let generation, generation != backgroundTaskGeneration {
            return .invalid
        }
        let task = backgroundTask
        backgroundTask = .invalid
        return task
    }

    /// 任意執行緒（到期 handler/teardown）：經快取實例同步
    /// end，不存取 MainActor 隔離的 .shared、不 assumeIsolated。
    private func endBackgroundTaskIfNeeded() {
        let task = claimBackgroundTask()
        if task != .invalid {
            application.endBackgroundTask(task)
        }
    }

    /// 在途播放確定被截斷（engine 被停/reset/bg 到期）時結案：
    /// 訊號回報未送達、警告震作廢退避；已確認播完者不回報。
    /// 回傳被結案的訊號種類（供呼叫端決定 bg task 結束）。
    @discardableResult
    private func failInFlightPlayback() -> WarningSignalKind? {
        lock.lock()
        guard playbackGeneration > 0,
              playbackCompletedGeneration != playbackGeneration
        else { lock.unlock(); return nil }
        playbackCompletedGeneration = playbackGeneration
        let kind = currentPlaybackSignalKind
        currentPlaybackSignalKind = nil
        signalPlaybackEndsAt = .distantPast
        playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
        let player = currentPlayer
        currentPlayer = nil
        if kind == nil { gate.invalidateLastFire() }
        if let kind {
            setLastSignalFailureAtLocked(.distantPast, for: kind)
        }
        let handler = signalFailureHandler
        lock.unlock()
        try? player?.stop(atTime: CHHapticTimeImmediate)
        if kind != nil { endBackgroundTaskIfNeeded() }
        if let kind {
            DispatchQueue.main.async { handler?(kind) }
        }
        return kind
    }

    /// 警告震動。P1：同等級同方向連續重震走退避（0.8s 起逐次
    /// 加倍到上限，不無限轟炸）；升級 caution→danger 或換方向
    /// 立即震，不被冷卻/退避抑制（舊版固定 0.8s 節流會把升級
    /// 那一下吞掉）。播放失敗不記為已震，0.8s 後重試重建，
    /// engine 全壞時也不可每幀重建洗版。
    /// 回傳 false = 本次震動確定沒響（不支援/重建與重試皆失敗），
    /// 呼叫端必須當場降級提示；退避中或等級不足不算失效，回 true。
    @discardableResult
    func warn(level: WarningLevel, direction: String?) -> Bool {
        guard level >= .caution else { return true }
        guard isSupported else { return false }
        lock.lock()
        if explicitlyStopped { lock.unlock(); return false }
        wantEngine = true
        let due = gate.shouldFire(level: level, direction: direction)
        // 第5輪競態：先預約 recordFire 再播放，另一執行緒
        // 同幀 warn 不會同時通過閘門雙震；播放確定失敗再
        // 作廢預約+失敗節流，下一幀重試。
        if due { gate.recordFire(level: level, direction: direction) }
        let lifecycle = lifecycleGeneration
        lock.unlock()
        guard due else { return true }
        let played = playWithRecovery(
            events(level: level, direction: direction),
            lifecycle: lifecycle)
        if !played {
            lock.lock()
            gate.invalidateLastFire()
            gate.recordFailure()
            lock.unlock()
        }
        return played
    }

    /// 警告解除時呼叫：下一集警告立即震，不沿用退避間隔。
    /// WarningEngine 在無警告目標的分支呼叫（接線見交付回報）；
    /// 未呼叫時 gate 以「呼叫中斷 >2s」自行視為新一集。
    func resetGate() {
        lock.lock(); gate.reset(); lock.unlock()
    }

    /// P0 #9 轉入暫停/未就緒：兩下長鈍震，與左（兩下短銳震）、
    /// 右（一下長震）、停下（三下急震）都不同。只由狀態轉換呼叫一次，
    /// 不吃 warn 的 0.8 秒節流（暫停當下不能被前一發警告震吞掉）。
    @discardableResult
    func signalPaused() -> Bool {
        resetGate()   // P1：暫停後的第一聲警告立即震，不沿用退避
        return playSignal([
            continuous(at: 0, duration: 0.28, intensity: 0.8, sharpness: 0.15),
            continuous(at: 0.42, duration: 0.28, intensity: 0.8, sharpness: 0.15),
        ], kind: .paused)
    }

    /// P0 #9 恢復偵測：一下短震（強度中等、銳利，與暫停的長鈍震對比）。
    @discardableResult
    func signalResumed() -> Bool {
        resetGate()
        return playSignal([transient(at: 0, intensity: 0.6, sharpness: 0.9)],
                          kind: .resumed)
    }

    /// 暫停/恢復訊號共用路徑（P1-5 節流）：上層未送達會逐幀
    /// 重試，engine 全壞時 0.8 秒內不重複重建洗版；節流期間回
    /// false 誠實未送達，上層稍後仍會補發。成功清除節流。
    /// P0-1：stop() 已接線後改以 signalPlaybackEndsAt 延遲
    /// teardown，切背景暫停震可完整播完不被同步截斷（系統
    /// 在背景停掉 engine 時 stoppedHandler 標記失效，送達
    /// 確認失敗另經 signalFailureHandler 回報重播）。
    private func playSignal(_ events: [CHHapticEvent],
                            kind: WarningSignalKind) -> Bool {
        guard isSupported else { return false }
        lock.lock()
        if explicitlyStopped { lock.unlock(); return false }
        wantEngine = true
        let throttled = Date().timeIntervalSince(
            lastSignalFailureAtLocked(for: kind)) < 0.8
        let lifecycle = lifecycleGeneration
        lock.unlock()
        guard !throttled else { return false }
        // 背景 keepalive 先於播放申請（P0）：切背景瞬間
        // suspend 前保住 pattern 完整播完與送達確認。
        let keepaliveGranted = beginBackgroundTaskIfNeeded()
        let played = playWithRecovery(events, signalKind: kind,
                                      lifecycle: lifecycle)
        // P0 背景保活失敗假送達：非前景且 keepalive 未取得
        // 時可能在播完/completion 前被 suspend，排程成功
        // 不證明送達——回 false 不讓上層 latch（仍嘗試
        // 播放、回前景補發）。前景 completion/看門狗可
        // 撤銷暫定 latch。非主執行緒無法確認前景，
        // fail-closed 視同非前景。
        let isActive = Thread.isMainThread
            && MainActor.assumeIsolated {
                application.applicationState == .active
            }
        let delivered = played && (keepaliveGranted || isActive)
        lock.lock()
        setLastSignalFailureAtLocked(delivered ? .distantPast : Date(),
                                     for: kind)
        lock.unlock()
        if !played { endBackgroundTaskIfNeeded() }
        return delivered
    }

    /// 播放並在失效時重建重試一次；回 false = 確定沒響，呼叫端降級。
    /// lifecycle 為呼叫端捕捉的生命週期世代：stop（即使隨後
    /// prepare 重啟）後本播放作廢，不重建/不重試復活舊警告，
    /// 在途訊號結案交給 teardown/deferred stop 回報。
    private func playWithRecovery(_ events: [CHHapticEvent],
                                  signalKind: WarningSignalKind? = nil,
                                  lifecycle: Int) -> Bool {
        // 第5輪序列化：warn/signal 跨執行緒同時播放時，
        // kind/player/世代安裝與 start 不插隊（舊版兩段 lock
        // 之間 kind 已換、player 未換，completion 讀到錯種類）。
        // stop/teardown/mute/prepare 同持 playLock 序列化。
        playLock.lock(); defer { playLock.unlock() }
        guard isSupported else { return false }
        // 世代仍現行才可繼續；最終失敗時結案回報被保留的
        // 在途訊號（見 markFailed reportInFlight:false），
        // 不遺失、不假送達。stop 已介入時不搶結案——
        // teardown/deferred stop 負責回報，避免雙重/誤報
        // 仍可能送達的延遲停止訊號。
        func superseded() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return explicitlyStopped
                || lifecycle != lifecycleGeneration
        }
        func failClaimingInFlight() -> Bool {
            if !superseded() { failInFlightPlayback() }
            return false
        }
        lock.lock()
        if explicitlyStopped || lifecycle != lifecycleGeneration {
            lock.unlock(); return false
        }
        var current: (engine: CHHapticEngine, generation: Int)?
        if !engineFailed, let engine {
            current = (engine, engineGeneration)
        }
        lock.unlock()

        // 運行中失效（stoppedHandler 已標記）或從未建起來：先重建再播。
        if current == nil {
            current = rebuildEngine(expectedLifecycle: lifecycle)
        }
        guard let current else { return failClaimingInFlight() }
        if play(on: current.engine, generation: current.generation,
                lifecycle: lifecycle,
                events: events, signalKind: signalKind) {
            // 成功啟動播放 = 最新驗證（P1-4）；播完/失敗另由
            // advanced player completionHandler 更新。
            clearFailure(for: current.engine,
                         generation: current.generation)
            return true
        }
        if superseded() { return false }
        // 播放失敗不吞掉：標記失效（觸發降級回報）→ 重建 → 重試一次。
        // 中間失敗保留在途訊號狀態（markFailed 不清 player/
        // kind）：重試 play 截斷時回報/同種類接管；重建或
        // 重試最終失敗由 failClaimingInFlight 結案回報，
        // 不再遺失在途訊號造成 latch 假送達。
        markFailed(for: current.engine, generation: current.generation,
                   reportInFlight: false)
        guard let rebuilt = rebuildEngine(
            expectedLifecycle: lifecycle) else {
            return failClaimingInFlight()
        }
        if play(on: rebuilt.engine, generation: rebuilt.generation,
                lifecycle: lifecycle,
                events: events, signalKind: signalKind) {
            clearFailure(for: rebuilt.engine,
                         generation: rebuilt.generation)
            return true
        }
        if superseded() { return false }
        markFailed(for: rebuilt.engine, generation: rebuilt.generation,
                   reportInFlight: false)
        return failClaimingInFlight()
    }

    /// 建新 engine 並啟動；成功回傳新 engine + 世代，失敗標記
    /// 失效並回 nil。已被 stop/更新的 rebuild 取代時不安裝。
    private func rebuildEngine(expectedLifecycle: Int? = nil)
        -> (engine: CHHapticEngine, generation: Int)? {
        lock.lock()
        if explicitlyStopped
            || (expectedLifecycle != nil
                && expectedLifecycle != lifecycleGeneration) {
            lock.unlock(); return nil
        }
        engineGeneration += 1
        let generation = engineGeneration
        lock.unlock()
        let newEngine: CHHapticEngine
        do {
            newEngine = try CHHapticEngine()
        } catch {
            markFailedWithoutEngine(generation: generation)
            return nil
        }
        // 關閉閒置自動關閉：否則 engine 閒置被系統停掉會觸發
        // stoppedHandler 把正常狀態誤標失效、無故降級。關閉後
        // stopped 只剩中斷/背景/系統錯誤等真失效，標記才可信。
        newEngine.isAutoShutdownEnabled = false
        // pattern 只有觸覺事件：playsHapticsOnly 避免 engine
        // 啟用/干擾音訊 session（duck 由 WarningSound 統一管理，
        // P1-3），震動通道不擅自壓低使用者音樂。
        newEngine.playsHapticsOnly = true
        // 背景/PiP 期間 engine 可能被系統 reset，reset 後重啟；
        // 重啟失敗同樣標記失效回報，不可 try? 吞掉假裝可用。
        newEngine.resetHandler = { [weak self, weak newEngine] in
            guard let self, let newEngine else { return }
            // 第5輪 P0：reset 代表在途 pattern 已被系統截斷，
            // 先結案回報該通道未送達（訊號撤 latch、警告震
            // 作廢退避），再重啟 engine 自癒；舊版只重啟，
            // 訊號 latch 假送達永不重播。
            self.lock.lock()
            let isCurrentEngine = self.engine === newEngine
                && generation == self.engineGeneration
            self.lock.unlock()
            if isCurrentEngine { self.failInFlightPlayback() }
            // P0 停止競態：已 stop/延遲 teardown 中或已被
            // 新 engine 取代時不重啟復活；與 stop/teardown
            // 以 playLock 序列化，檢查後 start 不被插隊。
            self.playLock.lock()
            self.lock.lock()
            let mayRestart = self.engine === newEngine
                && generation == self.engineGeneration
                && !self.explicitlyStopped && !self.stopPending
            self.lock.unlock()
            if mayRestart {
                do {
                    try newEngine.start()
                    self.clearFailure(for: newEngine,
                                      generation: generation)
                } catch {
                    self.markFailed(for: newEngine,
                                    generation: generation)
                }
            }
            self.playLock.unlock()
        }
        // P0：運行中被系統停掉（音訊中斷/切背景/系統錯誤）必須
        // 標記失效並回報降級；舊版空實作讓 isReady 繼續假裝可用。
        newEngine.stoppedHandler = { [weak self, weak newEngine] _ in
            guard let self, let newEngine else { return }
            self.markFailed(for: newEngine, generation: generation)
        }
        lock.lock()
        guard generation == engineGeneration, !explicitlyStopped,
              expectedLifecycle == nil
                || expectedLifecycle == lifecycleGeneration else {
            lock.unlock()
            newEngine.stop(completionHandler: nil)
            return nil   // 已被 stop/更新 rebuild 取代，不安裝
        }
        let oldEngine = engine
        engine = newEngine
        // 啟動成功前先標失效，避免重建空窗 isReady 假裝可用。
        engineFailed = true
        engineVerified = false
        lastVerifiedAt = nil
        lock.unlock()
        // 舊 engine 明確停止：其 handler 世代已過期不會誤殺
        // 新 engine，但不停會殘留播放/佔用 session。
        if let oldEngine, oldEngine !== newEngine {
            oldEngine.stop(completionHandler: nil)
        }
        do {
            try newEngine.start()
            clearFailure(for: newEngine, generation: generation)
            lock.lock()
            let installed = engine === newEngine && !engineFailed
                && !explicitlyStopped
                && (expectedLifecycle == nil
                    || expectedLifecycle == lifecycleGeneration)
            lock.unlock()
            // start 期間被 stop/teardown/新 rebuild 取代：
            // 停掉本 engine 不留孤兒復活，呼叫端以 nil 作廢。
            if !installed { newEngine.stop(completionHandler: nil) }
            return installed ? (newEngine, generation) : nil
        } catch {
            markFailed(for: newEngine, generation: generation)
            return nil
        }
    }

    /// 標記指定 engine 失效並丟棄；舊 engine 的遲到 handler
    /// （identity 不符）不可誤殺已重建的新 engine。
    /// 第5輪 P0：engine 被系統停掉/reset 失敗時，在途播放
    /// 確定沒震完——結案回報：訊號經 signalFailureHandler
    /// 撤銷該通道 latch 待重播、警告震作廢退避下一幀重播，
    /// isReady 同步失效。舊版只清 player，completion/看門狗
    /// 因 player 已清永不回報，latch 假送達。
    /// reportInFlight=false 僅供 playWithRecovery 中間重試：
    /// P0 在途遺失——此時不清 currentPlayer/kind/世代，
    /// 保留未確認在途供重試 play 截斷回報/同種類接管，
    /// 最終失敗由 playWithRecovery 結案回報；舊版清
    /// player 後 completion/看門狗身分不符永不回報。
    private func markFailed(for candidate: CHHapticEngine,
                            generation: Int? = nil,
                            reportInFlight: Bool = true) {
        lock.lock()
        guard engine === candidate,
              generation == nil || generation == engineGeneration
        else { lock.unlock(); return }
        engine = nil
        engineFailed = true
        engineVerified = false
        lastVerifiedAt = nil
        var unconfirmedKind: WarningSignalKind?
        var playerToStop: CHHapticAdvancedPatternPlayer?
        if reportInFlight, playbackGeneration > 0,
           playbackCompletedGeneration != playbackGeneration {
            playbackCompletedGeneration = playbackGeneration
            unconfirmedKind = currentPlaybackSignalKind
            currentPlaybackSignalKind = nil
            signalPlaybackEndsAt = .distantPast
            playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
            playerToStop = currentPlayer
            currentPlayer = nil
            if unconfirmedKind == nil { gate.invalidateLastFire() }
            if let unconfirmedKind {
                setLastSignalFailureAtLocked(.distantPast,
                                             for: unconfirmedKind)
            }
        }
        // reportInFlight=false：刻意保留在途狀態（見上），
        // 不在此清 currentPlayer。
        scheduleRecoveryLocked()
        let handler = failureHandler
        let signalHandler = signalFailureHandler
        lock.unlock()
        try? playerToStop?.stop(atTime: CHHapticTimeImmediate)
        if let unconfirmedKind {
            endBackgroundTaskIfNeeded()
            DispatchQueue.main.async { signalHandler?(unconfirmedKind) }
        }
        handler?()
    }

    /// 連 engine 都建不出來時的失效標記（無 identity 可比對）。
    private func markFailedWithoutEngine(generation: Int? = nil) {
        lock.lock()
        guard generation == nil || generation == engineGeneration
        else { lock.unlock(); return }
        engine = nil
        engineFailed = true
        engineVerified = false
        lastVerifiedAt = nil
        // 同 markFailed：在途訊號結案回報，不假送達。
        var unconfirmedKind: WarningSignalKind?
        if playbackGeneration > 0,
           playbackCompletedGeneration != playbackGeneration {
            playbackCompletedGeneration = playbackGeneration
            unconfirmedKind = currentPlaybackSignalKind
            currentPlaybackSignalKind = nil
            signalPlaybackEndsAt = .distantPast
            playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
            currentPlayer = nil
            if unconfirmedKind == nil { gate.invalidateLastFire() }
            if let unconfirmedKind {
                setLastSignalFailureAtLocked(.distantPast,
                                             for: unconfirmedKind)
            }
        }
        scheduleRecoveryLocked()
        let handler = failureHandler
        let signalHandler = signalFailureHandler
        lock.unlock()
        if let unconfirmedKind {
            endBackgroundTaskIfNeeded()
            DispatchQueue.main.async { signalHandler?(unconfirmedKind) }
        }
        handler?()
    }

    private func clearFailure(for candidate: CHHapticEngine,
                              generation: Int? = nil) {
        lock.lock()
        let generationMatches = generation == nil
            || generation == engineGeneration
        // 認領：rebuild 啟動期間 stoppedHandler 先把 engine 清掉，
        // 但啟動/播放實際成功且世代仍最新時，把 engine 裝回來，
        // 不讓「播成功但 isReady 永遠 false」。
        if generationMatches, !explicitlyStopped,
           engine === candidate || engine == nil {
            engine = candidate
            engineFailed = false
            engineVerified = true
            lastVerifiedAt = Date()
            recoveryAttempts = 0
            recoveryWork?.cancel(); recoveryWork = nil
            selfHealAttempts = 0
            selfHealWork?.cancel(); selfHealWork = nil
        }
        lock.unlock()
    }

    /// 自癒重建排程（P1-2/P1-5，lock 持有時呼叫）：engine 被
    /// 系統停掉/播放失敗後主動退避重建（1/2/4 秒、最多 3 次、
    /// latch 同時只排一個），不等下一聲警告才恢復、也不逐幀
    /// 重建。意圖不在（從未 prepare）不排；立即重建成功時
    /// clearFailure 會取消排程。背景中重建失敗耗盡次數後，
    /// 回前景 start 的 prepare() 重置次數再試。
    private func scheduleRecoveryLocked() {
        guard wantEngine, !explicitlyStopped, !stopPending,
              recoveryWork == nil, recoveryAttempts < 3 else { return }
        recoveryAttempts += 1
        let delay = pow(2.0, Double(recoveryAttempts - 1))
        // 世代守衛：排程後 stop（即使再 prepare）不復活；
        // rebuild 以 playLock 與播放/stop 序列化。
        let lifecycle = lifecycleGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.recoveryWork = nil
            let shouldRebuild = self.wantEngine
                && !self.explicitlyStopped && !self.stopPending
                && self.lifecycleGeneration == lifecycle
                && (self.engine == nil || self.engineFailed)
            self.lock.unlock()
            if shouldRebuild {
                self.playLock.lock()
                _ = self.rebuildEngine(expectedLifecycle: lifecycle)
                self.playLock.unlock()
            }
        }
        recoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay,
                                      execute: work)
    }

    private func events(level: WarningLevel, direction: String?) -> [CHHapticEvent] {
        let intensity: Float = level == .danger ? 1.0 : 0.5
        // danger 節奏真的加快（不只強度）：間隔縮短但三種方向
        // 編碼形狀不變，使用者不需重新學習。
        let danger = level == .danger
        switch direction {
        case "left":   // 兩下短
            return [transient(at: 0, intensity: intensity),
                    transient(at: danger ? 0.12 : 0.18,
                              intensity: intensity)]
        case "right":  // 一下長
            return [continuous(at: 0, duration: danger ? 0.28 : 0.35,
                               intensity: intensity, sharpness: 0.5)]
        default:       // 停下：三下急
            let gap = danger ? 0.09 : 0.12
            return [transient(at: 0, intensity: intensity),
                    transient(at: gap, intensity: intensity),
                    transient(at: gap * 2, intensity: intensity)]
        }
    }

    private func play(on engine: CHHapticEngine, generation: Int,
                      lifecycle: Int,
                      events: [CHHapticEvent],
                      signalKind: WarningSignalKind? = nil) -> Bool {
        var createdPlayer: CHHapticAdvancedPatternPlayer?
        var truncatedKind: WarningSignalKind?
        // pattern 總長（transient duration 為 0，補 0.05 尾巴）：
        // 訊號結束時刻與送達看門狗都以此計。
        let duration = (events.map { $0.relativeTime + $0.duration }
            .max() ?? 0) + 0.05
        do {
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makeAdvancedPlayer(with: pattern)
            createdPlayer = player
            // 第5輪原子安裝：世代/kind/player/訊號結束時刻/
            // 舊 player 在同一段 lock 內換裝（舊版分兩段，
            // 中間 kind 已是新訊號、player 還是舊的，舊
            // completion 讀共享 kind 會回報錯種類）。種類另
            // 由 completion/看門狗閉包捕捉，不讀共享狀態。
            lock.lock()
            // P0 停止競態安裝守衛：stop 已發生（即使隨後
            // prepare 重啟）或 engine 已被取代/失效時不安裝、
            // 不截斷在途訊號、不 start 復活；結案交給
            // teardown（stop 路徑）或 playWithRecovery 重建。
            guard !explicitlyStopped,
                  lifecycle == lifecycleGeneration,
                  self.engine === engine,
                  generation == engineGeneration, !engineFailed else {
                lock.unlock()
                return false
            }
            playbackGeneration += 1
            let playbackGen = playbackGeneration
            let previous = currentPlayer
            if playbackCompletedGeneration != playbackGen - 1 {
                truncatedKind = currentPlaybackSignalKind
            }
            currentPlayer = player
            currentPlaybackSignalKind = signalKind
            signalPlaybackEndsAt = signalKind != nil
                ? Date().addingTimeInterval(duration) : .distantPast
            lock.unlock()
            // 播完驗證（P0-2 送達確認）：completion 無錯誤才
            // 算真的震出並刷新驗證；錯誤代表排程成功但實際
            // 沒響——警告震作廢退避待下一幀重播、訊號回報
            // 上層重播該通道，並標記失效自癒。已被新 pattern
            // 取代的舊 player 其 completion（被 stop）不誤殺
            // 目前 engine、也不回報（截斷回報由新 play 負責）。
            player.completionHandler = { [weak self, weak engine,
                                          weak player] error in
                guard let self, let engine, let player else { return }
                self.lock.lock()
                let isCurrent = self.currentPlayer === player
                    && self.playbackGeneration == playbackGen
                var shouldTeardown = false
                let wasStopPending = self.stopPending
                if isCurrent {
                    self.currentPlayer = nil
                    self.playbackWatchdogWork?.cancel()
                    self.playbackWatchdogWork = nil
                    self.playbackCompletedGeneration = playbackGen
                    self.currentPlaybackSignalKind = nil
                    if error != nil, signalKind == nil {
                        self.gate.invalidateLastFire()
                    }
                    if let signalKind, error != nil {
                        self.setLastSignalFailureAtLocked(
                            .distantPast, for: signalKind)
                    }
                    shouldTeardown = error == nil && self.stopPending
                }
                let handler = self.signalFailureHandler
                self.lock.unlock()
                guard isCurrent else { return }
                if error == nil {
                    self.clearFailure(for: engine, generation: generation)
                    if signalKind != nil, !shouldTeardown {
                        self.endBackgroundTaskIfNeeded()
                    }
                    // 背景暫停震確認播完立即 teardown 結案；
                    // prepare 已重啟取消延遲停止則不誤殺，
                    // 只結束本訊號的 bg task。
                    if shouldTeardown,
                       !self.teardownNow(requireStopPending: true),
                       signalKind != nil {
                        self.endBackgroundTaskIfNeeded()
                    }
                } else {
                    if let signalKind {
                        DispatchQueue.main.async { handler?(signalKind) }
                        // stopPending 時 bg task 留給延遲 teardown。
                        if !wasStopPending {
                            self.endBackgroundTaskIfNeeded()
                        }
                    }
                    self.markFailed(for: engine, generation: generation)
                }
            }
            // 新 pattern 先停舊 pattern：升級/換向立即震不可與
            // 上一發重疊，方向節奏才可分辨。被截斷的舊訊號
            // （種類不同者）回報未送達撤 latch，不假送達；
            // 同種類重播取代舊者不回報（新者接管送達）。
            try? previous?.stop(atTime: CHHapticTimeImmediate)
            try engine.start()
            try player.start(atTime: CHHapticTimeImmediate)
            // 送達看門狗（P0-2）：pattern 長 + 0.6 秒內無
            // completion（engine 靜默死亡未必有錯誤回呼）
            // 判定沒響，同 completion 錯誤路徑重播/回報。
            // 第5輪：stopPending 背景暫停震看門狗照常結案
            // （舊版排除 stopPending，被 suspend 截斷永不
            // 回報）；已被新播放/明確停止取代者不誤判。
            let watchdog = DispatchWorkItem { [weak self, weak engine,
                                              weak player] in
                guard let self, let engine, let player else { return }
                self.lock.lock()
                let isCurrent = self.currentPlayer === player
                    && self.playbackGeneration == playbackGen
                    && self.playbackCompletedGeneration != playbackGen
                    && (!self.explicitlyStopped
                        || (self.stopPending && signalKind != nil))
                if isCurrent {
                    self.currentPlayer = nil
                    self.currentPlaybackSignalKind = nil
                    self.playbackCompletedGeneration = playbackGen
                    if signalKind == nil { self.gate.invalidateLastFire() }
                    if let signalKind {
                        self.setLastSignalFailureAtLocked(
                            .distantPast, for: signalKind)
                    }
                }
                let handler = self.signalFailureHandler
                let wasStopPending = self.stopPending
                self.lock.unlock()
                guard isCurrent else { return }
                try? player.stop(atTime: CHHapticTimeImmediate)
                if let signalKind {
                    DispatchQueue.main.async { handler?(signalKind) }
                    if !wasStopPending {
                        self.endBackgroundTaskIfNeeded()
                    }
                }
                self.markFailed(for: engine, generation: generation)
            }
            lock.lock()
            // 安裝看門狗前確認仍是本世代（start 期間可能被
            // stop/mute 結案，舊看門狗不可蓋掉新播放的）。
            if playbackGeneration == playbackGen,
               currentPlayer === player {
                playbackWatchdogWork?.cancel()
                playbackWatchdogWork = watchdog
            }
            lock.unlock()
            DispatchQueue.main.asyncAfter(
                deadline: .now() + duration + 0.6, execute: watchdog)
            if let truncatedKind, truncatedKind != signalKind {
                lock.lock()
                setLastSignalFailureAtLocked(.distantPast,
                                             for: truncatedKind)
                let handler = signalFailureHandler
                lock.unlock()
                DispatchQueue.main.async { handler?(truncatedKind) }
                if signalKind == nil { endBackgroundTaskIfNeeded() }
            }
            return true
        } catch {
            lock.lock()
            if let createdPlayer, currentPlayer === createdPlayer {
                // 啟動失敗的 player 不留作 current（completion
                // 身分檢查靠它，殘留會擋下一次的驗證更新）。
                currentPlayer = nil
                currentPlaybackSignalKind = nil
                signalPlaybackEndsAt = .distantPast
                playbackWatchdogWork?.cancel()
                playbackWatchdogWork = nil
            }
            let handler = signalFailureHandler
            // P0：新播放截斷舊訊號卻失敗，舊訊號必回報撤銷
            // latch——同種類亦然（成功接管才可不回報；本次
            // 回 false 上層不 latch 新者，舊 latch 不可殘留
            // 假送達）。回報冪等，handler 接收端已約定。
            if let truncatedKind {
                setLastSignalFailureAtLocked(.distantPast,
                                             for: truncatedKind)
            }
            lock.unlock()
            if let truncatedKind {
                DispatchQueue.main.async { handler?(truncatedKind) }
                if signalKind == nil { endBackgroundTaskIfNeeded() }
            }
            return false   // 由 playWithRecovery 標記失效/重建/回報，不在此吞掉
        }
    }

    private func transient(at time: TimeInterval, intensity: Float,
                           sharpness: Float = 0.7) -> CHHapticEvent {
        CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ],
            relativeTime: time)
    }

    private func continuous(at time: TimeInterval, duration: TimeInterval,
                            intensity: Float, sharpness: Float) -> CHHapticEvent {
        CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ],
            relativeTime: time, duration: duration)
    }
}
