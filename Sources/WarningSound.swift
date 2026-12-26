import AVFoundation
import Foundation
import UIKit

/// P1：警告重複節奏（聲音與震動共用同一套規則，兩通道節奏一致，
/// 使用者不會聽到聲音退避了、震動還在轟炸，或反之）。
///
/// 舊版問題：固定間隔（聲音 danger 0.6s／caution 1.2s、震動 0.8s）
/// 無限重複，靜止障礙前站著就一直響到警告疲勞、使用者索性靜音；
/// 且冷卻一視同仁，caution 剛響完就升級 danger 也要等冷卻走完，
/// 最需要立即出聲的時刻反而被抑制。
///
/// 規則：
/// - 同等級＋同方向連續重複：前兩次維持基本間隔，之後間隔逐次
///   加倍到上限（提醒還在，但不轟炸）。danger 上限短、caution
///   上限長——danger 退避不可退到讓人以為已解除。
/// - 升級（caution→danger）：立即發聲，不等退避/冷卻（僅保留
///   0.25s 絕對下限防等級抖動造成機關槍；danger 上游已有 0.9s
///   停留遲滯，正常不會抖）。
/// - 換方向（含改為 stop）：立即發聲——新指令與舊指令不同，
///   等退避等於叫人照舊方向走。方向上游有 1.5s 鎖＋3 幀確認，
///   不會單幀翻向洗版；同樣受 0.25s 下限保護。
/// - 新一集警告（距上次呼叫 >2s，或呼叫端在警告解除時 reset）：
///   立即發聲且退避計數歸零，不沿用上一集的長間隔。
/// - 播放失敗不記為已發聲（recordFailure 只設 0.8s 重試節流），
///   下一幀到節流後立刻重試，不被退避吞掉；但 engine 全壞時
///   也不可每幀重建洗版。
struct AlertRepeatGate {
    private let baseCaution: TimeInterval
    private let baseDanger: TimeInterval
    private let capCaution: TimeInterval
    private let capDanger: TimeInterval

    private var lastLevel: WarningLevel?
    private var lastDirection: String?
    private var lastFiredAt: Date = .distantPast
    private var lastSeenAt: Date = .distantPast
    private var lastFailureAt: Date = .distantPast
    /// 同等級＋同方向已連續發聲次數（退避指數來源）。
    private var repeatCount = 0

    init(baseCaution: TimeInterval = 1.2, baseDanger: TimeInterval = 0.6,
         capCaution: TimeInterval = 6.0, capDanger: TimeInterval = 2.4) {
        self.baseCaution = baseCaution
        self.baseDanger = baseDanger
        self.capCaution = capCaution
        self.capDanger = capDanger
    }

    /// 本幀是否該發聲。mutating：更新 lastSeenAt 供「新一集」判斷，
    /// 呼叫端每幀都要呼叫（警告持續期間），不可只在想發聲時才問。
    /// 回 true 後呼叫端必須 recordFire（成功）或 recordFailure（失敗）。
    mutating func shouldFire(level: WarningLevel, direction: String?,
                             now: Date = Date()) -> Bool {
        let dir = direction ?? "stop"
        // 新一集：警告曾解除（呼叫中斷 >2s）。退避計數與失敗節流
        // 一併歸零，立即發聲。
        if now.timeIntervalSince(lastSeenAt) > 2.0 {
            lastLevel = nil
            lastDirection = nil
            repeatCount = 0
            lastFailureAt = .distantPast
        }
        lastSeenAt = now

        guard let firedLevel = lastLevel, let firedDirection = lastDirection else {
            // 本集尚未成功發聲過（首次，或先前全失敗）：只受失敗
            // 重試節流把關，不受退避把關。第5輪：reset() 保留
            // lastFiredAt 作絕對下限——上層無警告分支逐幀
            // resetGate、警告一幀有下一幀無地抖動時，caution
            // 至少間隔 0.8 秒、danger 0.25 秒，不機關槍轟炸；
            // 真正新一集（距上次發聲已久）不受影響。
            let minInterval: TimeInterval = level == .danger ? 0.25 : 0.8
            return now.timeIntervalSince(lastFailureAt) >= 0.8
                && now.timeIntervalSince(lastFiredAt) >= minInterval
        }
        let sinceFired = now.timeIntervalSince(lastFiredAt)
        // 升級或換向：立即（0.25s 下限防抖動機關槍）。失敗節流
        // 只縮短到 0.25s 不完全放行：首次升級立即試，engine
        // 全壞時重試不至於每幀重建洗版。
        if level > firedLevel || dir != firedDirection {
            return sinceFired >= 0.25
                && now.timeIntervalSince(lastFailureAt) >= 0.25
        }
        // 同方向：退避間隔。降級（danger→caution）不立即補響
        // 較弱的一聲，但也不沿用 danger 的退避計數（否則 caution
        // 提醒可被拖到 6s），以 caution 基本間隔計、計數重起。
        let effectiveRepeats = level == firedLevel ? repeatCount : 1
        return sinceFired >= interval(level: level, repeats: effectiveRepeats)
            && now.timeIntervalSince(lastFailureAt) >= 0.8
    }

    mutating func recordFire(level: WarningLevel, direction: String?,
                             now: Date = Date()) {
        let dir = direction ?? "stop"
        if level == lastLevel, dir == lastDirection {
            repeatCount += 1
        } else {
            repeatCount = 1
        }
        lastLevel = level
        lastDirection = dir
        lastFiredAt = now
        lastSeenAt = now
    }

    /// 播放確定失敗：不更新 lastLevel/lastFiredAt（下次仍視為
    /// 未發聲、優先重試），只節流重試頻率。
    mutating func recordFailure(now: Date = Date()) {
        lastFailureAt = now
        lastSeenAt = now
    }

    /// 送達確認失敗（第4輪C P0-2）：排程/start 成功只證明已排入，
    /// dataPlayedBack/completion 未到或出錯代表那一聲實際沒響。
    /// 作廢上一發的退避紀錄，讓下一幀立即重播，不等退避間隔
    /// （danger 退避可達 2.4 秒，遺失的一聲不可等那麼久）；
    /// 保留 0.25 秒重試下限，通道全壞時不逐幀重建洗版。
    mutating func invalidateLastFire(now: Date = Date()) {
        lastLevel = nil
        lastDirection = nil
        repeatCount = 0
        lastFiredAt = .distantPast
        lastFailureAt = now.addingTimeInterval(-0.55)
        lastSeenAt = now
    }

    /// 警告解除/暫停/停止時呼叫：下一集警告立即發聲。
    /// 第5輪：刻意保留 lastFiredAt（見 shouldFire 絕對下限），
    /// 逐幀 reset 不可把 caution 變成逐幀機關槍；距上次發聲
    /// 超過下限後下一集照常立即發聲。送達確認失敗走
    /// invalidateLastFire（清 lastFiredAt 立即重播），不受此限。
    mutating func reset() {
        lastLevel = nil
        lastDirection = nil
        repeatCount = 0
        lastSeenAt = .distantPast
        lastFailureAt = .distantPast
    }

    private func interval(level: WarningLevel, repeats: Int) -> TimeInterval {
        let base = level == .danger ? baseDanger : baseCaution
        let cap = level == .danger ? capDanger : capCaution
        // 已發 1–2 次：基本間隔；第 3 次起逐次加倍到上限。
        // caution：1.2, 1.2, 2.4, 4.8, 6, 6…；danger：0.6, 0.6, 1.2, 2.4, 2.4…
        guard repeats > 2 else { return base }
        let doublings = min(repeats - 2, 4)
        return min(cap, base * pow(2.0, Double(doublings)))
    }
}

/// 暫停/恢復訊號種類（聲音與震動共用）：送達確認失敗時
/// 通道以此回報上層，上層只重播失敗的那個通道/那種訊號，
/// 不把已送達的另一通道一起重發（第4輪C P0-2）。
enum WarningSignalKind {
    case paused
    case resumed
}

/// P1：警告聲音通道。取代 WarningEngine 內的系統音效
/// （AudioServicesPlaySystemSound 1054/1057）與合成雙聲
/// （playTonePair，ambient session）——接線 patch 見交付回報，
/// 本檔不自行假設 WarningEngine 已改接。
///
/// 修的三件事：
/// 1. 無聲死亡：系統音效不設 AVAudioSession，側邊靜音開關或
///    音量 0 時警告聲直接消失且無任何降級提示。本類別在
///    prepare() 設定 `.playback` session（不受靜音開關影響，
///    安全警告不該被靜音開關吃掉）＋ `.duckOthers`（壓低音樂，
///    不打斷）；音量 0／過低、session 啟動失敗、音訊中斷時
///    degradationReason 明示，呼叫端必須併入 degraded 清單，
///    不可給綠、不可假裝聽得到。iOS 無公開 API 可讀靜音開關
///    狀態——用 .playback 繞過它，而不是假裝偵測得到；
///    音量 0 則無法繞過（不做 MPVolumeView 私自拉音量），
///    只能誠實降級＋靠震動。
/// 2. 方向編碼：舊系統音無方向，低頭的人聽不出往哪閃。
///    pan 編碼閃避方向：往左閃避聲偏左（-0.85）、往右偏右
///    （+0.85）、停下置中；以等功率增益直接烘進立體聲 buffer，
///    不靠 mixer pan 的實作細節。等級另以音高＋節奏編碼
///    （caution 單聲 880Hz、danger 雙聲 1320Hz）作冗餘。
///    誠實限制：手機喇叭聲道間距小、單喇叭裝置 pan 會塌陷
///    成置中，耳機才有完整方向感；方向同時由震動節奏編碼
///    （左兩短/右一長/停三急），兩通道互為備援，文案不可
///    宣稱喇叭也能分辨左右。
/// 3. 重複節奏：AlertRepeatGate 退避＋升級/換向立即發聲
///    （見上），取代固定 0.6/1.2s 無限重複。
@MainActor
final class WarningSound {
    /// 音量低於此值視為聽不到（0 = 確定無聲）；低於 lowVolume
    /// 視為過低降級（街道噪音下不可靠），但仍嘗試播放。
    private static let silentVolume: Float = 0.01
    private static let lowVolume: Float = 0.20
    /// engine 驗證有效期：靜默死亡未必有通知，過期驗證不假就緒；
    /// 上層 watchdog prepare 會重新驗證（prepare 冪等見下）。
    private static let verificationTTL: TimeInterval = 90

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var gate = AlertRepeatGate()
    private var sessionActive = false
    /// v1.74 setCategory 只設一次（每聲 setCategory+setActive
    /// 同步 IPC 卡主執行緒 publish/WebBridge；Howard 實測
    /// 不發報警聲就不卡）。media services reset 後才重設。
    private var categoryConfigured = false
    /// v1.74 最後一聲警告活動時刻：deactivate 改閒置釋放
    /// （最後一聲後 9 秒），caution 間隔 1.2s/退避上限 6s、
    /// danger 2.4s 皆 <9s，警告期間 session 不再每聲
    /// toggle；warn 進 play 先 cancel 舊排程再重排。
    private var lastWarnActivityAt: Date = .distantPast
    private static let idleDeactivateSeconds: TimeInterval = 9
    /// v1.74 tone buffer 快取：警告 6 組（caution/danger x
    /// 左/中/右 pan）+ 暫停/恢復訊號 2 組，整組快取不再
    /// 每聲在主執行緒逐 sample 合成。組內每段獨立 buffer
    /// 實例（danger 雙聲同頻率不可在同一佇列排同一實例
    /// 兩次）；跨聲重用整組（play 前 player.stop 清舊
    /// 排程）。MainActor 保護。
    private struct ToneKey: Hashable {
        var frequency: Double
        var seconds: Double
    }
    private struct ToneGroupKey: Hashable {
        var tones: [ToneKey]
        var pan: Float
    }
    private var toneBufferCache: [ToneGroupKey: [AVAudioPCMBuffer]] = [:]
    private var cachedFormat: AVAudioFormat?
    /// session 類別已設定且 engine 已驗證可跑（duck 只在播放時啟用）
    private var sessionConfigured = false
    private var deactivateWork: DispatchWorkItem?
    private var interrupted = false
    private var observersInstalled = false
    nonisolated(unsafe) private var volumeObservation: NSKeyValueObservation?
    /// 使用者意圖：prepare/play 後為 true、stop 後為 false。中斷/
    /// 路由/media reset 的自癒只在意圖仍在時重啟，不在使用者已
    /// 停止後擅自 duck 音樂（P1-2/P1-3）。
    private var wantActive = false
    /// 明確停止閂鎖：stop() 後 warn/signal 不可自行復活通道
    /// （擅自 duck/出聲）；只有 prepare() 明確重新啟動才解除。
    private var explicitlyStopped = false
    /// 中斷開始前 session 是否 active：待命（已釋放 duck）時被
    /// 其他 App 中斷，結束後不可無故啟用 session duck 音樂。
    private var sessionWasActiveAtInterruption = false
    /// 播放完成驗證：scheduleBuffer 的 dataPlayedBack 回呼才算
    /// 真的播出；世代號防舊播放的遲到回呼/看門狗誤判新播放。
    private var playbackGeneration = 0
    private var playbackCompletedGeneration = 0
    private var playbackWatchdogWork: DispatchWorkItem?
    /// 在途播放種類（第4輪C P0-2）：nil = 一般警告聲；
    /// 非 nil = 暫停/恢復訊號。送達確認失敗（看門狗逾時/
    /// 中斷截斷/media reset）時警告聲作廢退避待下一幀重播，
    /// 訊號經 onSignalDeliveryFailure 回報上層重播該通道，
    /// 不可只因 schedule 成功就 latch 已送達。
    private var playbackSignalKind: WarningSignalKind?
    /// block 型 observer token 必須保存，否則無法移除、永久洩漏。
    nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []
    /// engine 最近一次驗證可跑時刻（P1-4）：prepare/play/自癒成功
    /// 時更新；已知失效事件（中斷/路由/config 變化/播放失敗）
    /// 清除 sessionConfigured，isReady 不沿用過期驗證假就緒。
    private var engineVerifiedAt: Date?
    /// 暫停/恢復訊號播放結束時刻（P0-3）：stop() 在此之前呼叫
    /// （切背景先 signalPaused 再 stop）不可同步截斷訊號，
    /// 延遲 teardown 到訊號播完。
    private var signalPlaybackEndsAt: Date = .distantPast
    private var deferredStopWork: DispatchWorkItem?
    private var stopPending = false
    /// 暫停/恢復訊號的 background task：切背景時保住訊號播完
    /// 與延遲 teardown 執行，不被系統立刻 suspend 截斷。
    /// nonisolated(unsafe)：到期 handler 不保證在主執行緒，
    /// 必須能在 handler 內同步 endBackgroundTask。
    nonisolated(unsafe) private var backgroundTask:
        UIBackgroundTaskIdentifier = .invalid
    /// 第5輪：background task 原子 claim——到期 handler（任意
    /// 執行緒）與主執行緒 endBackgroundTaskIfNeeded 競態時只有
    /// claim 到 id 的一方能 end，杜絕 double-end；世代號防舊
    /// task 的遲到到期 handler 誤 claim 新 task。
    /// lock 本身為 Sendable 的 let，plain nonisolated 即可
    /// （第5輪編譯 P0，不需 unsafe）；task id/世代為任意
    /// 執行緒以 lock 保護的可變狀態，維持 nonisolated(unsafe)。
    nonisolated private let backgroundTaskLock = NSLock()
    nonisolated(unsafe) private var backgroundTaskGeneration = 0
    /// 快取的 UIApplication 實例（第5輪編譯 P0）：.shared 為
    /// MainActor 隔離，nonisolated 的 endBackgroundTaskIfNeeded
    /// （含 deinit 任意執行緒、到期 handler）不可直接存取，
    /// 也不可 assumeIsolated（不保證在主執行緒）。init 在
    /// MainActor 讀一次 .shared 快取；begin/endBackgroundTask
    /// 本身 nonisolated，經快取實例任意執行緒同步呼叫合法，
    /// 到期 handler 同步 end 語意不變。UIApplication 非
    /// Sendable，故 nonisolated(unsafe) let（唯讀、單例）。
    nonisolated(unsafe) private let application: UIApplication
    /// beginBackgroundTask 回 .invalid（系統未給 keepalive）：
    /// 訊號仍嘗試播放（前景可能送達、completion 確認），但
    /// 切背景可能被 suspend 截斷，誠實降級呈現（併入
    /// degradationReason 擋綠 + onDegradationChange 回報），
    /// 不假裝已保住。下次 begin 成功或 teardown 清除。
    private var backgroundTaskUnavailable = false
    /// duck 釋放重試耗盡仍失敗（session 仍 active 壓著音樂）：
    /// 誠實降級呈現，下次 play/stop 再釋放，不假裝已釋放。
    private var duckReleaseFailed = false
    /// 中斷開始時在途的訊號種類：中斷結束自癒判定用（舊版清
    /// signalPlaybackEndsAt 後自癒條件永不成立）。
    private var interruptedSignalKind: WarningSignalKind?
    /// isReady 過期/失效自癒 latch + 退避（第5輪）：isReady
    /// 被逐幀讀取時只排一個延遲 prepare，不逐幀重建/duck。
    private var selfHealWork: DispatchWorkItem?
    private var selfHealAttempts = 0
    /// 自癒重試 latch + 次數（P1-5）：同時只排一個、退避上限，
    /// 成功/手動 prepare 時重置，不每幀重建洗版。
    private var recoveryWork: DispatchWorkItem?
    private var recoveryAttempts = 0
    /// 訊號播放失敗節流（P1-5，第5輪逐種類）：上層未送達會
    /// 逐幀重試，0.8 秒內不重複撞壞掉的 session/engine；
    /// paused 失敗不可連帶節流 resumed（恢復 latch 遺失），
    /// 反之亦然。送達確認失敗時清除該種類節流，允許立即重播。
    private var lastPausedSignalFailureAt: Date = .distantPast
    private var lastResumedSignalFailureAt: Date = .distantPast

    private func lastSignalFailureAt(for kind: WarningSignalKind) -> Date {
        kind == .paused ? lastPausedSignalFailureAt
            : lastResumedSignalFailureAt
    }
    private func setLastSignalFailureAt(_ date: Date,
                                        for kind: WarningSignalKind) {
        if kind == .paused { lastPausedSignalFailureAt = date }
        else { lastResumedSignalFailureAt = date }
    }

    /// 降級狀態變化（音量/中斷/路由）時通知呼叫端重繪；
    /// WarningEngine 每幀 publish 本來就會讀 degradationReason，
    /// 此 callback 只補「無新幀時」的那一次更新，接收端須冪等。
    var onDegradationChange: (() -> Void)?

    /// 暫停/恢復訊號送達確認失敗（排程成功但實際沒播出/
    /// 被中斷截斷）：上層須撤銷該通道的已送達紀錄並重播，
    /// 不可 latch 已通知（第4輪C P0-2）。主執行緒回呼。
    var onSignalDeliveryFailure: ((WarningSignalKind) -> Void)?

    /// @MainActor 類別 init 隔離至主執行緒：在此讀一次
    /// UIApplication.shared 快取供 nonisolated 路徑使用
    /// （見 application 宣告）。唯一建立點 WarningEngine
    /// （@MainActor）屬性初始化，簽名不變、不需改呼叫端。
    init() {
        application = UIApplication.shared
    }

    var outputVolume: Float { AVAudioSession.sharedInstance().outputVolume }

    /// nil = 聲音通道可用；非 nil = 誠實降級原因，呼叫端必須
    /// 併入 degraded 清單（擋綠）並在警告中明示。
    var degradationReason: String? {
        // 第5輪自癒：驗證過期/session 未配置但意圖仍在時，
        // 排退避 prepare 重新驗證（latch 防逐幀重建），
        // isReady 不永遠卡在過期假死、也不假就緒。
        scheduleSelfHealIfNeeded()
        if interrupted { return "警告聲音被中斷（來電/其他 App），請靠震動與畫面" }
        if duckReleaseFailed {
            return "警告聲音釋放失敗，音樂可能被壓低，請靠震動與畫面"
        }
        if stopPending || !wantActive || !sessionConfigured {
            return "警告聲音未啟動，請靠震動與畫面"
        }
        if backgroundTaskUnavailable {
            return "警告聲音背景保活申請失敗，切背景訊號可能被截斷，請靠震動與畫面"
        }
        // isReady 不假就緒（P1-4）：prepare/play/自癒實際建 engine
        // 並 start 驗證成功才有 engineVerifiedAt；已知失效事件
        // （中斷/路由/engine config 變化/media reset/播放失敗）
        // 會清 sessionConfigured 與驗證紀錄，誠實降級直到自癒
        // 或下次播放重新驗證。duck 釋放期間 session 非 active、
        // engine 可能暫停屬正常待命（play 會重啟），不以
        // sessionActive/isRunning 誤判為失效。
        if engine == nil || player == nil || engineVerifiedAt == nil {
            return "警告聲音引擎未就緒，請靠震動與畫面"
        }
        if let verifiedAt = engineVerifiedAt,
           Date().timeIntervalSince(verifiedAt) > Self.verificationTTL {
            return "警告聲音引擎驗證已過期，請靠震動與畫面"
        }
        if outputVolume < Self.silentVolume {
            return "音量為 0，警告聲聽不到，請調高音量或靠震動"
        }
        if outputVolume < Self.lowVolume {
            return "音量過低，警告聲可能聽不到"
        }
        return nil
    }

    /// 聲音真的播得出來且音量足夠才算可用（對齊 Haptics.isReady 語意）。
    var isReady: Bool { degradationReason == nil }

    /// 設定 session 並啟動；已啟動時重試啟動（中斷結束/偶發失敗
    /// 後靠 start() 再呼叫重試，對齊 haptics.prepare 的重試語意）。
    /// 失敗不 throw、不假裝：sessionActive=false，降級原因明示。
    func prepare() {
        installObserversIfNeeded()
        // 冪等：已驗證且未過期/未中斷時不重複啟用 session——
        // 上層 watchdog 因音量低等原因每 10 秒 prepare，不可
        // 每 10 秒 duck 一次使用者音樂。驗證過期才重新驗證。
        if wantActive, !explicitlyStopped, !stopPending, !interrupted,
           sessionConfigured, engine != nil, player != nil,
           let verifiedAt = engineVerifiedAt,
           Date().timeIntervalSince(verifiedAt) <= Self.verificationTTL {
            return
        }
        wantActive = true
        explicitlyStopped = false
        recoveryAttempts = 0
        recoveryWork?.cancel(); recoveryWork = nil
        selfHealWork?.cancel(); selfHealWork = nil
        // 延遲 teardown 進行中（暫停訊號未播完）就重新啟動：
        // 取消 teardown，engine/session 沿用，不截斷訊號也不誤停。
        deferredStopWork?.cancel(); deferredStopWork = nil
        stopPending = false
        activateSession()
        // 預建並啟動 engine 驗證真的可播（isReady 誠實），
        // 驗證後釋放 session，不整段偵測 duck 使用者音樂（P1-3）。
        // 暫停訊號還在播時釋放延到訊號結束，不截斷（P0-3）。
        if sessionActive, ensureEngine() {
            sessionConfigured = true
            engineVerifiedAt = Date()
            selfHealAttempts = 0
            let signalRemaining = signalPlaybackEndsAt.timeIntervalSinceNow
            scheduleDeactivate(after: idleDeactivateDelay(
                minimum: max(0.1, signalRemaining + 0.4)))
        } else {
            sessionConfigured = false
            engineVerifiedAt = nil
            // 驗證失敗也要釋放已啟用的 session（P1-3 duck 釋放）：
            // 否則音樂被永久壓低、通道卻不可用。
            if sessionActive { scheduleDeactivate(after: 0.1) }
            // 第5輪：prepare 失敗排退避自癒（中斷中除外，
            // 中斷結束 handler 會 recover），不只等 watchdog。
            if !interrupted { scheduleRecoveryRetry() }
        }
        onDegradationChange?()
    }

    /// isReady/degradationReason 讀取時觸發的自癒排程（第5輪）：
    /// 意圖仍在、未停止/未中斷、且驗證過期或 session 未配置時，
    /// 以 1/2/4/8…30 秒退避排一次 prepare 重新驗證；latch
    /// 保證逐幀讀取只排一個。prepare 成功重置退避。
    private func scheduleSelfHealIfNeeded() {
        guard wantActive, !explicitlyStopped, !stopPending,
              !interrupted, selfHealWork == nil else { return }
        let expired = engineVerifiedAt.map {
            Date().timeIntervalSince($0) > Self.verificationTTL
        } ?? true
        guard expired || !sessionConfigured || engine == nil
                || player == nil || duckReleaseFailed else { return }
        selfHealAttempts += 1
        let delay = min(30.0, pow(2.0, Double(min(selfHealAttempts, 5) - 1)))
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.selfHealWork = nil
                guard self.wantActive, !self.explicitlyStopped,
                      !self.stopPending, !self.interrupted else { return }
                // duck 釋放耗盡失敗：只重試釋放，不 prepare
                // 重新 duck 音樂掩蓋殘留。
                if self.duckReleaseFailed, self.sessionActive,
                   self.sessionConfigured {
                    self.scheduleDeactivate(after: 0.1)
                } else {
                    self.prepare()
                }
            }
        }
        selfHealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay,
                                      execute: work)
    }

    private func ensureEngine() -> Bool {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100,
                                         channels: 2) else { return false }
        if engine == nil || player == nil || player?.engine !== engine {
            player?.stop()
            engine?.stop()
            let newEngine = AVAudioEngine()
            let newPlayer = AVAudioPlayerNode()
            newEngine.attach(newPlayer)
            newEngine.connect(newPlayer, to: newEngine.mainMixerNode,
                              format: format)
            engine = newEngine
            player = newPlayer
        }
        guard let engine, let player, player.engine === engine else {
            return false
        }
        // 輸出路由健全性：取樣率 0/聲道 0 = 無可用輸出，start
        // 成功也不代表播得出來，不可假驗證。
        let outputFormat = engine.outputNode.outputFormat(forBus: 0)
        guard outputFormat.sampleRate > 0,
              outputFormat.channelCount > 0 else { return false }
        do {
            if !engine.isRunning { try engine.start() }
            return engine.isRunning
        } catch { return false }
    }

    /// v1.74 閒置釋放延遲：至少 minimum，且不早於最後一聲
    /// 警告後 idleDeactivateSeconds（prepare/recover 驗證
    /// 啟用不可把警告期間的 session 提早釋放造成 toggle；
    /// 無警告活動時維持原本短延遲，不無故 duck 音樂）。
    private func idleDeactivateDelay(
        minimum: TimeInterval) -> TimeInterval {
        max(minimum, lastWarnActivityAt
            .addingTimeInterval(Self.idleDeactivateSeconds)
            .timeIntervalSinceNow)
    }

    /// 播放後釋放 session（音樂恢復），下次播放再啟用 duck。
    /// v1.74 警告聲改閒置 9 秒才釋放（見 lastWarnActivityAt），
    /// 暫停/恢復訊號與驗證啟用維持短延遲。
    /// P1-3：釋放失敗不假裝已釋放——保留 sessionActive 並重試
    /// 一次，duck 不可無聲地永久壓住使用者音樂。暫停/恢復訊號
    /// 還在播時延後釋放，不截斷訊號（P0-3）。
    private func scheduleDeactivate(after delay: TimeInterval,
                                    retryCount: Int = 0) {
        deactivateWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let signalRemaining =
                    self.signalPlaybackEndsAt.timeIntervalSinceNow
                if signalRemaining > 0 {
                    // 延後釋放保留重試次數，不重置退避。
                    self.scheduleDeactivate(
                        after: signalRemaining + 0.4,
                        retryCount: retryCount)
                    return
                }
                guard self.sessionActive else {
                    self.duckReleaseFailed = false
                    self.endBackgroundTaskIfNeeded()
                    return
                }
                do {
                    try AVAudioSession.sharedInstance()
                        .setActive(false,
                                   options: .notifyOthersOnDeactivation)
                    self.sessionActive = false
                    self.duckReleaseFailed = false
                    // 釋放成功才結束 background task：先結束的話
                    // App 可能在釋放/重試前被 suspend，duck 殘留。
                    self.endBackgroundTaskIfNeeded()
                } catch {
                    // 第5輪 duck 殘留：退避重試至多 5 次
                    // （1/2/4/8/16 秒），期間 background task
                    // 不結束保住重試執行；耗盡仍失敗標
                    // duckReleaseFailed 誠實降級、sessionActive
                    // 維持 true，下次 play/stop 再釋放。
                    if retryCount < 5 {
                        self.scheduleDeactivate(
                            after: pow(2.0, Double(retryCount)),
                            retryCount: retryCount + 1)
                    } else {
                        self.duckReleaseFailed = true
                        self.endBackgroundTaskIfNeeded()
                        self.onDegradationChange?()
                    }
                }
            }
        }
        deactivateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 停止偵測時呼叫：停 engine、釋放 session（讓音樂恢復原
    /// 音量）、退避歸零。使用者主動停止不發任何聲音。
    /// P0-3 例外：暫停/恢復訊號剛發出還在播（切背景路徑先
    /// signalPaused 再 stop）時不可同步 player/engine stop 把
    /// 訊號截斷——那正是通知使用者「警告已暫停」的唯一聲音。
    /// 此時標 stopPending（isReady 誠實 false）、延遲 teardown
    /// 到訊號播完；期間 prepare/play 重新啟動會取消延遲 teardown。
    /// 一般警告聲不延遲：使用者主動停止就立即安靜。
    /// immediately=true：使用者主動關閉聲音通道（soundOn off）
    /// 時立即截斷在播訊號，不延遲；被截斷訊號經
    /// onSignalDeliveryFailure 回報撤銷送達紀錄，通道重開後
    /// 上層只補發該通道。預設 false = 切背景路徑，暫停訊號
    /// 完整播完才 teardown（簽名相容，既有 stop() 不變）。
    func stop(immediately: Bool = false) {
        wantActive = false
        explicitlyStopped = true
        gate.reset()
        recoveryWork?.cancel(); recoveryWork = nil
        selfHealWork?.cancel(); selfHealWork = nil
        let signalRemaining = signalPlaybackEndsAt.timeIntervalSinceNow
        if !immediately, signalRemaining > 0.05, engine != nil,
           playbackSignalKind != nil,
           playbackCompletedGeneration != playbackGeneration {
            // 第5輪 P0：延遲 teardown 期間保留送達確認——舊版
            // stop() 先遞增世代+取消看門狗，訊號實際被系統
            // 截斷也永不回報、latch 假送達。現在 completion/
            // 看門狗照常驗證（看門狗允許 stopPending 訊號），
            // 播完 completion 立即 teardown；teardown 延到
            // 訊號長+0.65 秒確認窗後，未確認即回報失敗。
            stopPending = true
            sessionConfigured = false
            engineVerifiedAt = nil
            deactivateWork?.cancel(); deactivateWork = nil
            deferredStopWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.stopPending else { return }
                    self.teardownNow()
                }
            }
            deferredStopWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + signalRemaining + 0.65, execute: work)
            return
        }
        teardownNow()
    }

    /// 立即停 engine 並釋放 session（duck 釋放，P1-3）。
    /// 第5輪：在途訊號未經 dataPlayedBack 確認就 teardown
    /// （立即停止/到期/確認窗逾時）= 未送達，回報上層撤銷
    /// 該通道 latch，不假送達；session 釋放失敗不假裝已
    /// 釋放，排退避重試並保留 background task 保住重試。
    private func teardownNow() {
        let unconfirmedKind: WarningSignalKind? =
            (playbackCompletedGeneration != playbackGeneration)
            ? playbackSignalKind : nil
        playbackGeneration += 1
        playbackCompletedGeneration = playbackGeneration
        playbackSignalKind = nil
        playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
        deferredStopWork?.cancel(); deferredStopWork = nil
        deactivateWork?.cancel(); deactivateWork = nil
        stopPending = false
        signalPlaybackEndsAt = .distantPast
        player?.stop()
        engine?.stop()
        sessionConfigured = false
        engineVerifiedAt = nil
        // 通道結案：bg 保活失敗降級一併清除，下次啟動重新申請判定。
        backgroundTaskUnavailable = false
        if sessionActive {
            do {
                try AVAudioSession.sharedInstance()
                    .setActive(false,
                               options: .notifyOthersOnDeactivation)
                sessionActive = false
                duckReleaseFailed = false
                endBackgroundTaskIfNeeded()
            } catch {
                // duck 殘留：sessionActive 維持 true，退避
                // 重試釋放（scheduleDeactivate 成功/耗盡才
                // 結束 background task）。
                scheduleDeactivate(after: 1.0, retryCount: 1)
            }
        } else {
            endBackgroundTaskIfNeeded()
        }
        if let unconfirmedKind {
            setLastSignalFailureAt(.distantPast, for: unconfirmedKind)
            onSignalDeliveryFailure?(unconfirmedKind)
        }
    }

    /// 暫停/恢復訊號開始前申請 background task（P0-3）：切背景
    /// 瞬間系統可能立刻 suspend，沒保住訊號就播不完。訊號結束
    /// （deactivate/teardown）或到期時結束 task，不長期佔用。
    /// 回傳是否已保住（已有 task 或本次申請成功）；回 .invalid
    /// = 系統未給 keepalive，標 backgroundTaskUnavailable 誠實
    /// 降級並回報（訊號仍嘗試播放、送達由 completion 確認，
    /// 不因保活失敗就放棄發聲、也不假裝已保住）。
    @discardableResult
    private func beginBackgroundTaskIfNeeded() -> Bool {
        // 持鎖跨 begin+assign：到期 handler 不可能在 id 寫入
        // 前 claim 到 .invalid 而遺漏結束（handler 非常規
        // 同步呼叫，不會死鎖）。經快取實例呼叫，不碰 .shared。
        backgroundTaskLock.lock()
        guard backgroundTask == .invalid else {
            backgroundTaskLock.unlock()
            backgroundTaskUnavailable = false
            return true
        }
        backgroundTaskGeneration += 1
        let generation = backgroundTaskGeneration
        backgroundTask = application.beginBackgroundTask(
            withName: "pedestrian.pause-signal") { [weak self] in
            // 到期：原子 claim 本世代 task 後同步 end（系統
            // 要求，經快取實例任意執行緒呼叫），再回主執行緒
            // teardown 並回報未確認訊號；已被主執行緒 claim
            // 結束者 claim 回 .invalid，不 double-end；新世代
            // task 不被舊 handler 誤殺。
            guard let self else { return }
            let task = self.claimBackgroundTask(generation: generation)
            if task != .invalid {
                self.application.endBackgroundTask(task)
            }
            Task { @MainActor in
                if self.stopPending { self.teardownNow() }
                else { self.failInFlightPlaybackIfNeeded() }
            }
        }
        let granted = backgroundTask != .invalid
        backgroundTaskLock.unlock()
        // 降級回報在鎖外（callback 不可與 claim 競態/重入死鎖）；
        // 只在狀態轉變時通知，避免逐次重試洗版。
        if granted {
            backgroundTaskUnavailable = false
        } else if !backgroundTaskUnavailable {
            backgroundTaskUnavailable = true
            onDegradationChange?()
        }
        return granted
    }

    /// 原子取出並作廢目前 background task（generation 非 nil
    /// 時須世代相符才 claim）；只有 claim 到有效 id 的一方
    /// 可以 endBackgroundTask，杜絕 double-end 競態。
    nonisolated private func claimBackgroundTask(
        generation: Int? = nil) -> UIBackgroundTaskIdentifier {
        backgroundTaskLock.lock(); defer { backgroundTaskLock.unlock() }
        if let generation, generation != backgroundTaskGeneration {
            return .invalid
        }
        let task = backgroundTask
        backgroundTask = .invalid
        return task
    }

    /// nonisolated（deinit/到期 handler 任意執行緒）：經快取
    /// 實例同步 end，不存取 MainActor 隔離的 .shared、
    /// 不 assumeIsolated。
    nonisolated private func endBackgroundTaskIfNeeded() {
        let task = claimBackgroundTask()
        if task != .invalid {
            application.endBackgroundTask(task)
        }
    }

    /// 警告解除時呼叫：下一集警告立即發聲，不沿用退避間隔。
    func resetGate() { gate.reset() }

    /// 使用者按靜音當下立即截斷正在播的警告聲（P1）：靜音
    /// 只擋之後的 warn 不夠，正在響的那一聲（danger 雙聲
    /// 約 0.31 秒）會播完，與使用者動作相悖。不設
    /// explicitlyStopped——取消靜音後通道照常可用，不需
    /// prepare 重新武裝；退避歸零，取消靜音後立即響。
    /// 暫停/恢復訊號同樣截斷（使用者主動靜音）；第5輪：
    /// 被截斷訊號回報未送達撤銷該通道 latch——上層以
    /// mutedUntil 把關，靜音期間不重播、取消靜音後只補發
    /// 該通道，不假送達也不在靜音中轟炸。
    func muteCurrentPlayback() {
        let truncatedKind: WarningSignalKind? =
            (playbackCompletedGeneration != playbackGeneration)
            ? playbackSignalKind : nil
        playbackGeneration += 1   // 作廢在途完成回呼/看門狗
        playbackCompletedGeneration = playbackGeneration
        playbackSignalKind = nil
        playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
        signalPlaybackEndsAt = .distantPast
        player?.stop()
        gate.reset()
        // duck 釋放完成才結束 background task（舊版先結束
        // task 再排釋放，suspend 後 duck 殘留）；session
        // 本就未 active 時 scheduleDeactivate 直接結束 task。
        scheduleDeactivate(after: 0.1)
        if let truncatedKind {
            setLastSignalFailureAt(.distantPast, for: truncatedKind)
            // 非同步回報避免上層在 mute 呼叫中重入 play。
            let handler = onSignalDeliveryFailure
            DispatchQueue.main.async { handler?(truncatedKind) }
        }
    }

    /// 警告聲。回傳 false = 本次確定沒響/聽不到（音量 0、session
    /// 失敗、中斷、engine 啟動失敗），呼叫端必須當場降級提示；
    /// 退避中不算失效，回 true（對齊 Haptics.warn 語意）。
    /// 音量過低但非 0：照播並回 true，降級由 degradationReason 呈現。
    @discardableResult
    func warn(level: WarningLevel, direction: String?) -> Bool {
        guard level >= .caution else { return true }
        guard !explicitlyStopped else { return false }
        guard gate.shouldFire(level: level, direction: direction) else {
            return true   // 退避中：不是失效
        }
        // 音量 0 先擋：播了也聽不到，且不可記為已發聲——使用者
        // 調高音量後下一幀要立即響，不等退避。
        guard outputVolume >= Self.silentVolume else {
            gate.recordFailure()
            return false
        }
        let pan: Float
        switch direction {
        case "left": pan = -0.85
        case "right": pan = 0.85
        default: pan = 0
        }
        let tones: [(frequency: Double, seconds: Double)]
        if level == .danger {
            tones = [(1320, 0.09), (0, 0.05), (1320, 0.09)]   // danger 節奏更快（第5輪）
        } else {
            tones = [(880, 0.18)]
        }
        if play(tones: tones, pan: pan) {
            gate.recordFire(level: level, direction: direction)
            return true
        }
        gate.recordFailure()
        return false
    }

    /// P0 #9 轉入暫停/未就緒：低音雙聲 330→247Hz、置中。
    /// 只由狀態轉換呼叫一次，不吃警告退避；同時退避歸零，
    /// 恢復後的第一聲警告立即響。回 false = 沒響，靠震動＋橫幅。
    @discardableResult
    func signalPaused() -> Bool {
        gate.reset()
        return playSignal(tones: [(330, 0.20), (0, 0.08), (247, 0.20)], kind: .paused)
    }

    /// P0 #9 恢復偵測：上升雙聲 440→660Hz、置中（與暫停對比）。
    @discardableResult
    func signalResumed() -> Bool {
        gate.reset()
        return playSignal(tones: [(440, 0.20), (0, 0.08), (660, 0.20)], kind: .resumed)
    }

    /// 暫停/恢復訊號共用路徑（P0-3/P1-5）：先申請 background
    /// task 保住切背景時播完；失敗節流 0.8 秒（上層未送達會
    /// 逐幀重試，不可逐幀重建 session/engine 洗版），節流期間
    /// 回 false 誠實未送達，上層 latch 邏輯稍後仍會補發。
    private func playSignal(
        tones: [(frequency: Double, seconds: Double)],
        kind: WarningSignalKind) -> Bool {
        guard !explicitlyStopped else { return false }
        guard outputVolume >= Self.silentVolume else { return false }
        guard Date().timeIntervalSince(
            lastSignalFailureAt(for: kind)) >= 0.8 else {
            return false
        }
        let keepaliveGranted = beginBackgroundTaskIfNeeded()
        if play(tones: tones, pan: 0, isSignal: true, signalKind: kind) {
            // P0 背景保活失敗假送達：非前景且 keepalive 未
            // 取得時，App 可能在播完/completion/看門狗執行
            // 前被 suspend，排程成功不證明送達——回 false
            // 不讓上層 latch，訊號仍嘗試播放、回前景補發。
            // 前景則 completion/看門狗可撤銷暫定 latch。
            if !keepaliveGranted,
               application.applicationState != .active {
                setLastSignalFailureAt(Date(), for: kind)
                return false
            }
            setLastSignalFailureAt(.distantPast, for: kind)
            return true
        }
        setLastSignalFailureAt(Date(), for: kind)
        // play 失敗路徑已排 duck 釋放（完成時結束 bg task）；
        // session 未 active 才直接結束，不截斷釋放重試。
        if !sessionActive { endBackgroundTaskIfNeeded() }
        return false
    }

    // MARK: - Session

    /// 在途訊號被中斷/media reset 截斷（P0-2）：排程成功不算
    /// 送達，回報上層重播該通道；一般警告聲作廢退避，
    /// 中斷結束後下一幀重播。已確認播完者不回報。
    private func failInFlightPlaybackIfNeeded() {
        guard playbackGeneration > 0,
              playbackCompletedGeneration != playbackGeneration
        else { return }
        // 標記本世代已結案：teardown/看門狗之後不再重複回報。
        playbackCompletedGeneration = playbackGeneration
        signalPlaybackEndsAt = .distantPast
        if let kind = playbackSignalKind {
            playbackSignalKind = nil
            setLastSignalFailureAt(.distantPast, for: kind)
            onSignalDeliveryFailure?(kind)
        } else {
            gate.invalidateLastFire()
        }
        playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
    }

    private func activateSession() {
        // v1.74 已 active 不重複 setCategory/setActive 同步
        // IPC（閒置釋放窗內每聲都走這裡，舊版每聲完整
        // toggle 卡主執行緒）。
        if sessionActive { interrupted = false; return }
        let session = AVAudioSession.sharedInstance()
        do {
            // .playback：不受側邊靜音開關影響（舊 ambient/系統音
            // 會被靜音開關吃掉且無提示）。v2.00 Howard：
            // mixWithOthers 讓 YouTube PiP 等其他 App 音訊不被
            // 打斷；duckOthers 保留，警告時壓低其他音訊讓警告
            // 突出，stop() 釋放後自動恢復。
            // v1.74 category 只設一次（media reset 後重設）；
            // setCategory 成功但 setActive 失敗時下次只重試
            // setActive。
            // v2.00：latch 前核對現行 category/options，被外部
            // 路徑改掉就重設，不以不可混音 category 啟用打斷
            // YouTube PiP 且永不自癒。
            if !categoryConfigured
                || session.category != .playback
                || !session.categoryOptions.contains(.mixWithOthers)
                || !session.categoryOptions.contains(.duckOthers)
                || !session.categoryOptions
                    .contains(.allowBluetoothA2DP) {
                // v2.02：加 allowBluetoothA2DP 明示警告音可走
                // 藍牙 A2DP 高音質輸出；不用 allowBluetooth
                // （HFP 通話模式：音質降通話級且可能切路由/
                // 佔麥克風通道）。本 App 純播放無錄音，A2DP
                // 已是 playback 預設路由，顯式宣告防 category
                // 被外部改寫後藍牙路由遺失，自癒檢查同步涵蓋。
                try session.setCategory(
                    .playback, mode: .default,
                    options: [.mixWithOthers, .duckOthers,
                              .allowBluetoothA2DP])
                categoryConfigured = true
            }
            try session.setActive(true)
            sessionActive = true
            duckReleaseFailed = false
            interrupted = false
        } catch {
            sessionActive = false
            // 中斷期間啟動失敗屬預期；interrupted 旗標由通知維護，
            // 降級原因據此明示，不在此吞掉假裝可用。
        }
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        // 音量變化（使用者調音量/換路由）：即時更新降級狀態，
        // 不等下一聲警告才發現聽不到。
        volumeObservation = session.observe(\.outputVolume, options: [.new]) {
            [weak self] _, _ in
            Task { @MainActor in self?.onDegradationChange?() }
        }
        observerTokens.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                           object: session, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey]
                        as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw)
                else { return }
                switch type {
                case .began:
                    self.interrupted = true
                    self.sessionWasActiveAtInterruption = self.sessionActive
                    // 第5輪：先記在途訊號種類再結案回報，中斷
                    // 結束自癒判定才成立（舊版清 signalPlayback-
                    // EndsAt 後 ended 的自癒條件永遠 false，
                    // 待命訊號被中斷後通道永不自癒）。
                    self.interruptedSignalKind =
                        (self.playbackCompletedGeneration
                            != self.playbackGeneration)
                        ? self.playbackSignalKind : nil
                    self.sessionActive = false
                    self.sessionConfigured = false
                    self.engineVerifiedAt = nil
                    self.failInFlightPlaybackIfNeeded()
                    self.player?.stop()
                    self.engine?.stop()
                    if self.stopPending {
                        // 背景暫停訊號已被中斷截斷且已回報：
                        // 立即 teardown 結案，不等延遲工作在
                        // suspend 後永不執行、duck/bg 殘留。
                        self.teardownNow()
                    } else {
                        self.endBackgroundTaskIfNeeded()
                    }
                case .ended:
                    self.interrupted = false
                    // P1-2 中斷自癒：意圖仍在就主動重啟 session +
                    // engine 驗證，不等下一聲警告才發現通道已死、
                    // 也不因 shouldResume 缺席就永久降級（安全通道
                    // 值得主動恢復；啟動失敗走退避重試 latch）。
                    // 使用者已停止（wantActive=false）不擅自重啟。
                    if self.wantActive, !self.stopPending,
                       self.sessionWasActiveAtInterruption
                        || self.interruptedSignalKind != nil {
                        self.recoverChannel()
                    } else if self.wantActive, !self.stopPending {
                        // 待命期間的中斷：只作廢驗證誠實降級，
                        // 不啟用 session 無故 duck；下次播放/
                        // watchdog prepare 重新驗證。
                        self.sessionConfigured = false
                        self.engineVerifiedAt = nil
                    }
                    self.sessionWasActiveAtInterruption = false
                    self.interruptedSignalKind = nil
                @unknown default:
                    break
                }
                self.onDegradationChange?()
            }
        })
        // 路由變化（插拔耳機/藍牙斷線，P1-2）：engine 可能已被
        // 系統停掉，舊驗證作廢並自癒重驗，不沿用假 ready。
        // 注意拔耳機後聲音改由喇叭出、pan 方向感消失，文案已明示。
        observerTokens.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                           object: session, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 只對裝置路由真的變了自癒；categoryChange 是我們
                // 自己 setCategory/deactivate 觸發的，跟著自癒會
                // 啟用→釋放→再啟用無限迴圈 duck。
                let reasonRaw = note.userInfo?[
                    AVAudioSessionRouteChangeReasonKey] as? UInt
                let reason = reasonRaw.flatMap {
                    AVAudioSession.RouteChangeReason(rawValue: $0)
                }
                switch reason {
                case .oldDeviceUnavailable, .newDeviceAvailable,
                     .routeConfigurationChange, .noSuitableRouteForCategory:
                    if self.wantActive, !self.stopPending,
                       !self.interrupted {
                        self.sessionConfigured = false
                        self.engineVerifiedAt = nil
                        // 待命（duck 已釋放）時插拔耳機不可啟用
                        // session duck 音樂；作廢驗證即可，下次
                        // 播放/watchdog prepare 重新驗證。
                        if self.sessionActive
                            || self.signalPlaybackEndsAt > Date() {
                            self.recoverChannel()
                        }
                    }
                default:
                    break
                }
                self.onDegradationChange?()
            }
        })
        // Engine config 變化（路由/取樣率改變時系統停掉 engine
        // 並發此通知）：不觀察的話 engine 已死、isReady 還假裝
        // 可用。自癒重啟並重新驗證（P1-2/P1-4）。
        observerTokens.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let changed = note.object as? AVAudioEngine,
                      changed === self.engine else { return }
                // 第5輪：config 變化代表系統已停 engine，在途
                // 播放確定被截斷——立即結案回報該通道未送達
                // （含 stopPending 背景暫停訊號），不等看門狗；
                // 一般警告聲作廢退避待下一幀重播。
                let wasSignalInFlight = self.playbackSignalKind != nil
                    && self.playbackCompletedGeneration
                        != self.playbackGeneration
                self.failInFlightPlaybackIfNeeded()
                if self.stopPending {
                    self.teardownNow()
                } else if self.wantActive, !self.interrupted {
                    self.sessionConfigured = false
                    self.engineVerifiedAt = nil
                    if self.sessionActive || wasSignalInFlight {
                        self.recoverChannel()
                    }
                }
                self.onDegradationChange?()
            }
        })
        // Media services 重置：舊 engine/player 全部作廢重建；
        // 意圖仍在才重新啟動 session（已停止不擅自 duck，P1-3），
        // 不可沿用死物件假裝可用。
        observerTokens.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasActive = self.sessionActive
                    || self.signalPlaybackEndsAt > Date()
                self.player?.stop()
                self.engine?.stop()
                self.player = nil
                self.engine = nil
                self.sessionActive = false
                // v1.74 media reset 後 category 須重設一次。
                self.categoryConfigured = false
                self.sessionConfigured = false
                self.engineVerifiedAt = nil
                self.failInFlightPlaybackIfNeeded()
                if self.stopPending {
                    self.teardownNow()
                } else if self.wantActive, wasActive {
                    self.recoverChannel()
                }
                self.onDegradationChange?()
            }
        })
    }

    deinit {
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
        volumeObservation?.invalidate()
        endBackgroundTaskIfNeeded()   // 原子 claim，不 double-end
    }

    /// 通道自癒（P1-2）：重新啟用 session + 驗證 engine，成功
    /// 恢復 isReady 並釋放 duck；失敗排退避重試（P1-5 latch：
    /// 同時只排一個、最多 3 次 1/2/4 秒，成功或 prepare 重置）。
    /// 期間 degradationReason 誠實降級，不假裝已恢復。
    private func recoverChannel() {
        guard wantActive, !explicitlyStopped, !stopPending,
              !interrupted else { return }
        activateSession()
        if sessionActive, ensureEngine() {
            sessionConfigured = true
            engineVerifiedAt = Date()
            recoveryAttempts = 0
            selfHealAttempts = 0
            recoveryWork?.cancel(); recoveryWork = nil
            let signalRemaining = signalPlaybackEndsAt.timeIntervalSinceNow
            scheduleDeactivate(after: idleDeactivateDelay(
                minimum: max(0.1, signalRemaining + 0.4)))
        } else {
            sessionConfigured = false
            engineVerifiedAt = nil
            if sessionActive { scheduleDeactivate(after: 0.1) }
            scheduleRecoveryRetry()
        }
        onDegradationChange?()
    }

    private func scheduleRecoveryRetry() {
        guard recoveryWork == nil, recoveryAttempts < 3 else { return }
        recoveryAttempts += 1
        let delay = pow(2.0, Double(recoveryAttempts - 1))   // 1, 2, 4 秒
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recoveryWork = nil
                // 中斷中不消耗重試：中斷結束 handler 自癒；
                // 已停止不復活。退避耗盡後 isReady 自癒
                // （scheduleSelfHealIfNeeded）以更長退避再試，
                // 通道不永久假死。
                guard !self.interrupted else { return }
                self.recoverChannel()
            }
        }
        recoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - 合成播放

    /// 播放一串音（frequency 0 = 靜音間隔），pan 烘進立體聲增益。
    /// 先 stop player 清掉排隊中的舊聲：升級/換向的立即發聲
    /// 不可排在上一聲後面等。
    private func play(tones: [(frequency: Double, seconds: Double)],
                      pan: Float, isSignal: Bool = false,
                      signalKind: WarningSignalKind? = nil) -> Bool {
        // 明確停止後不復活：warn/signal 遲到呼叫誠實回 false，
        // 不擅自啟用 session duck/出聲（prepare 才解除閂鎖）。
        guard !explicitlyStopped else { return false }
        // 新播放代表意圖恢復：取消延遲 teardown（P0-3 期間重啟）。
        wantActive = true
        deferredStopWork?.cancel(); deferredStopWork = nil
        stopPending = false
        // v1.74 warn 取消閒置釋放排程，播完重排 +9s。
        deactivateWork?.cancel()
        if !isSignal { lastWarnActivityAt = Date() }
        if !sessionActive { activateSession() }
        // 任一失敗路徑都清驗證 + 釋放 duck + 通知降級（P1-3/P1-4）：
        // 不可 session 啟用失敗/engine 死掉還留著舊 isReady，
        // 更不可失敗後 session 仍 active 永久 duck 音樂。
        func fail() -> Bool {
            sessionConfigured = false
            engineVerifiedAt = nil
            // v1.74 警告播放失敗也走閒置釋放：gate 0.8s 後
            // 重試，不因 0.1s 釋放每重試 toggle 一次 session。
            if sessionActive {
                scheduleDeactivate(after: idleDeactivateDelay(
                    minimum: 0.1))
            }
            onDegradationChange?()
            return false
        }
        guard sessionActive, !interrupted else { return fail() }
        if cachedFormat == nil {
            cachedFormat = AVAudioFormat(
                standardFormatWithSampleRate: 44_100, channels: 2)
        }
        guard let format = cachedFormat else { return fail() }
        guard ensureEngine(), let engine, let player else { return fail() }
        sessionConfigured = true
        engineVerifiedAt = Date()
        recoveryAttempts = 0
        // 第5輪 play 競態/截斷：新播放截斷未確認的舊訊號時，
        // 舊訊號不可假送達——記下種類，排程成功後非同步回報
        // 撤銷該通道 latch（非同步防上層重入 play 亂世代）。
        let truncatedKind: WarningSignalKind? =
            (playbackCompletedGeneration != playbackGeneration)
            ? playbackSignalKind : nil
        player.stop()
        playbackGeneration += 1
        playbackSignalKind = signalKind
        let generation = playbackGeneration
        playbackWatchdogWork?.cancel(); playbackWatchdogWork = nil
        guard let buffers = cachedToneBuffers(
            format: format, tones: tones, pan: pan) else {
            // 合成失敗比照排程不完整結案：作廢世代、被截斷
            // 舊訊號回報未送達，不假送達。
            playbackGeneration += 1
            playbackCompletedGeneration = playbackGeneration
            playbackSignalKind = nil
            signalPlaybackEndsAt = .distantPast
            if let truncatedKind {
                setLastSignalFailureAt(.distantPast, for: truncatedKind)
                let handler = onSignalDeliveryFailure
                DispatchQueue.main.async { handler?(truncatedKind) }
            }
            return fail()
        }
        var scheduled = 0
        for (index, buffer) in buffers.enumerated() {
            if index == tones.count - 1 {
                // 最後一段以 dataPlayedBack 回呼驗證真的播出：
                // schedule 成功不等於有聲音（路由/engine 靜默
                // 死亡時 buffer 可能永遠不播）。
                player.scheduleBuffer(
                    buffer, completionCallbackType: .dataPlayedBack
                ) { [weak self] _ in
                    Task { @MainActor in
                        guard let self,
                              self.playbackGeneration == generation
                        else { return }
                        self.playbackCompletedGeneration = generation
                        self.playbackSignalKind = nil
                        self.engineVerifiedAt = Date()
                        self.selfHealAttempts = 0
                        self.playbackWatchdogWork?.cancel()
                        self.playbackWatchdogWork = nil
                        // 背景暫停訊號確認播完：立即 teardown
                        // 結案（釋放 duck/結束 bg task），不等
                        // 確認窗到期、也不被 suspend 拖住。
                        if self.stopPending { self.teardownNow() }
                    }
                }
            } else {
                player.scheduleBuffer(buffer)
            }
            scheduled += 1
        }
        // 任一段排程失敗 = 訊號不完整（例：雙聲只剩一聲），
        // 不可記為已送達。第5輪：清掉已排入的殘段與在途
        // 種類，否則殘段下次 play 前可能播出、或中斷結案
        // 把已回 false 的訊號再回報一次（雙重結案）。
        guard scheduled == tones.count else {
            player.stop()
            playbackGeneration += 1
            playbackCompletedGeneration = playbackGeneration
            playbackSignalKind = nil
            signalPlaybackEndsAt = .distantPast
            if let truncatedKind {
                setLastSignalFailureAt(.distantPast, for: truncatedKind)
                let handler = onSignalDeliveryFailure
                DispatchQueue.main.async { handler?(truncatedKind) }
            }
            return fail()
        }
        player.play()
        // engine 排程後靜默死亡：play 後未 running 即確定沒響，
        // 誠實回 false 待上層重播，不 latch 假送達等看門狗。
        guard engine.isRunning else {
            player.stop()
            playbackGeneration += 1
            playbackCompletedGeneration = playbackGeneration
            playbackSignalKind = nil
            signalPlaybackEndsAt = .distantPast
            // P0：新播放已截斷未確認舊訊號卻失敗，舊訊號
            // 送達紀錄必須撤銷回報（同種類亦然：本次回
            // false 上層不 latch 新者，舊 latch 不可殘留
            // 假送達），比照排程失敗路徑非同步回報。
            if let truncatedKind {
                setLastSignalFailureAt(.distantPast, for: truncatedKind)
                let handler = onSignalDeliveryFailure
                DispatchQueue.main.async { handler?(truncatedKind) }
            }
            return fail()
        }
        // 播放完成看門狗：音長 + 0.6 秒內無 dataPlayedBack 回呼
        // 且未被新播放/停止取代，判定靜默死亡：作廢驗證、誠實
        // 降級並自癒，不沿用假 ready。
        let totalForWatchdog = tones.reduce(0) { $0 + $1.seconds }
        let watchdog = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                // 第5輪：stopPending 的背景暫停訊號看門狗照常
                // 結案回報（舊版 guard 排除 stopPending，訊號
                // 被 suspend 截斷永不回報、latch 假送達）。
                guard let self,
                      self.playbackGeneration == generation,
                      self.playbackCompletedGeneration != generation,
                      (self.wantActive && !self.explicitlyStopped)
                        || (self.stopPending
                            && self.playbackSignalKind != nil)
                else { return }
                self.playbackCompletedGeneration = generation
                self.sessionConfigured = false
                self.engineVerifiedAt = nil
                // 送達確認失敗重播（P0-2）：警告聲作廢退避，
                // 下一幀立即重播，不等退避間隔；暫停/恢復
                // 訊號回報上層撤銷該通道送達紀錄後重播，
                // 不可 latch 已通知卻實際沒響。
                if let kind = self.playbackSignalKind {
                    self.playbackSignalKind = nil
                    self.setLastSignalFailureAt(.distantPast, for: kind)
                    self.onSignalDeliveryFailure?(kind)
                } else {
                    self.gate.invalidateLastFire()
                }
                self.onDegradationChange?()
                // stopPending：延遲 teardown 隨後結案釋放，
                // 不自癒復活已停止通道；bg task 留給 teardown。
                if !self.interrupted, !self.stopPending,
                   !self.explicitlyStopped {
                    self.recoverChannel()
                }
            }
        }
        playbackWatchdogWork = watchdog
        DispatchQueue.main.asyncAfter(
            deadline: .now() + totalForWatchdog + 0.6, execute: watchdog)
        let total = tones.reduce(0) { $0 + $1.seconds }
        if isSignal {
            signalPlaybackEndsAt = Date().addingTimeInterval(total)
        } else {
            // 一般警告聲已取代訊號（player.stop 截斷舊聲），
            // 訊號結束時刻作廢，duck/stop 不再為它延遲。
            // bg task 不在此先結束：duck 釋放完成時才結束，
            // 防 suspend 截斷釋放造成 duck 殘留。
            signalPlaybackEndsAt = .distantPast
        }
        // v1.74 警告聲：最後一聲播完後閒置 9 秒才釋放
        // duck（舊版 total+0.4，caution 1.2s 間隔每聲完整
        // setCategory/setActive/engine toggle 卡主執行緒）。
        // 暫停/恢復訊號維持 total+0.4 短釋放，不在暫停後
        // 無故 duck 音樂 9 秒；stop/teardown 仍立即釋放。
        if isSignal {
            scheduleDeactivate(after: total + 0.4)
        } else {
            lastWarnActivityAt = Date().addingTimeInterval(total)
            scheduleDeactivate(
                after: total + Self.idleDeactivateSeconds)
        }
        if let truncatedKind, truncatedKind != signalKind {
            setLastSignalFailureAt(.distantPast, for: truncatedKind)
            let handler = onSignalDeliveryFailure
            DispatchQueue.main.async { handler?(truncatedKind) }
        }
        return true
    }

    /// v1.74 tone buffer 整組快取入口（MainActor）：同
    /// (音序,pan) 只合成一次。任一段合成失敗整組不快取
    /// 回 nil（呼叫端 fail，不排殘段）。合成公式/增益不變。
    private func cachedToneBuffers(
        format: AVAudioFormat,
        tones: [(frequency: Double, seconds: Double)],
        pan: Float) -> [AVAudioPCMBuffer]? {
        let key = ToneGroupKey(
            tones: tones.map {
                ToneKey(frequency: $0.frequency, seconds: $0.seconds)
            }, pan: pan)
        if let cached = toneBufferCache[key] { return cached }
        var buffers: [AVAudioPCMBuffer] = []
        for tone in tones {
            guard let buffer = Self.toneBuffer(
                format: format, frequency: tone.frequency,
                seconds: tone.seconds, pan: pan) else { return nil }
            buffers.append(buffer)
        }
        toneBufferCache[key] = buffers
        return buffers
    }

    /// 立體聲單聲 buffer：基音加弱二次諧波（小喇叭較聽得見）、
    /// 頭尾 10ms 淡入淡出防爆音；pan 以等功率定律分配左右增益
    /// （pan -1 全左、0 置中、+1 全右，置中時左右各 0.707）。
    /// frequency 0 = 靜音間隔。
    private static func toneBuffer(format: AVAudioFormat, frequency: Double,
                                   seconds: Double,
                                   pan: Float) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(format.sampleRate * seconds)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: frames),
              let channels = buffer.floatChannelData,
              format.channelCount == 2 else { return nil }
        buffer.frameLength = frames
        let clampedPan = min(1, max(-1, pan))
        let angle = (Double(clampedPan) + 1) * .pi / 4   // 0…π/2
        let leftGain = Float(cos(angle))
        let rightGain = Float(sin(angle))
        let fade = Int(format.sampleRate * 0.01)
        for i in 0..<Int(frames) {
            var sample = 0.0
            if frequency > 0 {
                let t = Double(i) / format.sampleRate
                sample = sin(2 * .pi * frequency * t)
                    + 0.3 * sin(4 * .pi * frequency * t)
                sample *= 0.45
                let edge = min(i, Int(frames) - 1 - i)
                if edge < fade { sample *= Double(edge) / Double(fade) }
            }
            channels[0][i] = Float(sample) * leftGain
            channels[1][i] = Float(sample) * rightGain
        }
        return buffer
    }
}
