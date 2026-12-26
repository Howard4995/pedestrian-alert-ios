import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// 相機管線：後鏡頭 → AVCaptureVideoDataOutput → 偵測器。
///
/// 視訊通話型 PiP 背景相機（見 PiPController.swift）：上層以
/// setMultitaskingCameraAccess(enabled:) 明示啟用多工相機後，
/// 切出 App 串流可在 PiP 下續跑、偵測照常，背景通知不停止
/// 串流、不撤銷 ready；主預覽與 PiP 預覽可同時掛載同一
/// session（attachPreviewLayer registry）。v2.01 起物理旗標
/// 每次偵測啟動都啟用（supported 時），讓系統在 App 上呈現
/// 其他 App 的 PiP 視窗（如 YouTube）時相機可繼續運作、不
/// 把該 PiP 影片軌黑掉；但「旗標啟用」與「背景續跑資格」
/// 解耦——背景放行另須 backgroundContinuation 意圖（只由
/// 自家 PiP 開啟路徑給，見 multitaskingBackgroundContinuationDesired），
/// 外部 PiP 共存啟用不放行背景 launch/prepare/watchdog，
/// 切背景照舊 fail-closed 暫停。未啟用（預設）或裝置不
/// 支援時同樣前景專用。實際旗標在 startRunning 前套用並
/// 讀回，背景閘門同時查意圖、續跑許可與旗標實際值，任一
/// 不符即 fail-closed。即使已啟用，系統
/// 若仍中斷（來電/其他 App 占用/PiP 未實際保住相機）一律
/// 誠實回報 interrupted，恢復 launch 後重套全部預覽
/// connection 並等合格首幀才 ready，不假裝續跑。
///
/// 狀態機（P0 #8 恢復路徑）：idle → awaitingAuthorization → starting → running，
/// 運行中可進 interrupted（等 InterruptionEnded 或手動重啟）/ failed（等手動
/// 停止後重新啟動，或 prepare() 在 desiredRunning 下重試成功自動 launch）。
/// 所有狀態轉移、session 組裝、start/stopRunning 都在同一條 serial queue 上；
/// desiredRunning/generation 由 lock 保護、在 start()/stop() 呼叫當下同步變更，
/// 讓非同步回呼（授權對話框、通知、延遲重啟、主執行緒 emit）能立刻辨識過期。
///
/// 中斷旗標（onInterruption）清除來源不只 InterruptionEnded，否則三條路徑
/// 永久卡死（授權拒絕→到設定開啟、切背景、runtime error 都不會補發 Ended）：
/// 1. 任何 launch 後收到本 epoch 合格首幀（PTS 在 launch floor
///    之後、年齡 ≤0.35 秒、FOV 已驗證）才 emit(false) 並
///    readiness=true；只驗 session.isRunning 是首幀前假 ready，
///    launch 前擷取的緩衝舊幀冒充首幀同樣是假 ready（第5輪 P0）
/// 2. stop() emit(false) 重置旗標（引擎此時未運行，不構成假安全）
/// 3. InterruptionEnded 時重新 launch、等合格首幀後才 emit(false)
/// 反之 desiredRunning 為 false 或通知世代已換時的中斷/錯誤
/// 通知一律忽略，不 latch 旗標。所有 launch 路徑統一過授權/
/// 系統中斷 latch/背景閘門（watchdog/錯誤重啟不可繞過）。
/// 中斷期間必須回報 not-ready 給 WarningEngine 誠實降級，
/// 禁止假裝還在看；系統中斷 latch 帶退避探測，不永久卡死。
///
/// 相機/效能：starting/running 才停用 idle timer（行走中自動
/// 鎖屏會停掉串流），中斷/失敗/stop 時還原原值；preset/輸出
/// 格式/旋轉/防手震/變焦/裝置身分逐項驗證實際生效值，失敗
/// 整組回滾並誠實 failed，configured 每次 launch 前驗證完整
/// 性、失效拆組重組，FOV 在 commit/launch 後 format 定版才
/// 重讀且逐幀驗證，未知狀態回報供降級、不假裝相符；預覽
/// 凍結幀經 onPreviewInterrupted 通知上層遮罩（中斷/錯誤/
/// 啟動中/停止皆 true，只有合格首幀驗證後才 false）。所有
/// 年齡/節流/冷卻用單調時鐘，不用 wall-clock。
final class CameraSession: NSObject {
    /// 硬體 FOV 驗證狀態（第5輪 P1）：nil/未知不可被上層當「相符」。
    /// verified = 裝置身分、變焦 1.0、防手震關閉（preferred+active）、
    /// scale/crop 1.0、未鏡像、旋轉 90°、activeFormat 尺寸與
    /// videoFieldOfView 全部讀回驗證通過；unknown = 任一項無法驗證，
    /// 上層必須降級（擋方向/不給綠），且本類別在 unknown 期間
    /// 不交付合格幀、不宣稱 ready（fail-closed，不假裝相符）。
    enum FieldOfViewStatus: Equatable {
        case verified(Double)
        case unknown(String)
    }

    /// 預覽 connection 驗證聚合狀態（主執行緒回呼/公開查詢）：
    /// allVerified 只在至少一層已登錄且逐層旋轉/防手震/鏡像/
    /// scale 全部讀回通過時為 true；無登錄層或任一層失敗皆
    /// false 並附 reason，上層必須維持該預覽遮罩，不得把
    /// 未驗證幾何冒充即時畫面。逐層結果另以
    /// isPreviewConfigurationVerified(for:) 查詢。
    struct PreviewConfigurationStatus {
        let allVerified: Bool
        let verifiedCount: Int
        let totalCount: Int
        let reason: String?
    }

    /// 每幀時間戳資訊（第5輪 P0/P1）：gyro 同步與圖齡必須以幀
    /// PTS（host clock，與 CMDeviceMotion.timestamp 同基準）對齊，
    /// 不可用接收時刻洗白舊幀。generation = 使用者 start/stop 世代，
    /// launchEpoch = 本世代內每次 launch 的序號（watchdog/格式/
    /// 錯誤重啟不換 generation、但換 epoch，舊 epoch 幀一律丟棄）。
    struct FrameInfo {
        let pts: CMTime
        let ptsSeconds: Double
        let generation: Int
        let launchEpoch: Int
        let receivedUptime: TimeInterval
    }

    /// 相容既有 PreviewOverlay 的直接掛載點。警告（第5輪 P1）：
    /// 外部直接改 session/connection 會與 camera queue 競態，
    /// 且 pinch zoom/防手震/旋轉改動會使 FOV 失效——整合時改用
    /// attachPreviewLayer/detachPreviewLayer，本屬性僅供相容保留。
    /// 外部改動仍會被 launch 前 intact 驗證與逐幀 FOV 驗證抓到
    /// 並降級/重組，不會靜默沿用錯幾何。
    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    /// serial：狀態機 + session 組裝/啟停 + 幀 delegate 共用，杜絕競態。
    private let queue = DispatchQueue(label: "camera.session", qos: .userInitiated)

    /// 每幀回呼（背景 queue）。實作端自行節流，不要在這裡阻塞。
    /// 只交付本 launchEpoch、PTS 新鮮且 FOV 已驗證的合格幀。
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// 帶 generation/launchEpoch/PTS 的幀回呼（背景 queue）。
    /// 整合時以此取代 onFrame：以 info.ptsSeconds 對齊 gyro
    /// 樣本（motion sample 以 data.timestamp 蓋章）、以
    /// (generation, launchEpoch) 綁定發布世代。設定此回呼後
    /// onFrame 不再被呼叫（互斥交付，不重複推論同一幀）。
    var onFrameStamped: ((CVPixelBuffer, FrameInfo) -> Void)?
    /// session 中斷/恢復回呼（主執行緒），供 safetyGate 降級。
    var onInterruption: ((_ interrupted: Bool, _ reason: String?) -> Void)?
    /// 預覽凍結回呼（主執行緒）：true = 預覽可能凍結在最後一幀
    /// （中斷/錯誤/啟動中/已停止），上層必須遮罩或壓暗，不得冒充即時
    /// 畫面；false 只在合格首幀驗證後發出（P0-1）。上層初始
    /// 狀態應視為 true（先遮罩），收到 false 才顯示即時預覽。
    var onPreviewInterrupted: ((_ frozen: Bool, _ reason: String?) -> Void)?
    /// 鏡頭硬體長邊 FOV（度，activeFormat.videoFieldOfView）。
    /// nil = FOV 未知/已失效，上層須清掉舊值並降級，不可把
    /// nil 當相符（第5輪 P1：舊下游 `?? false` 假裝相符，
    /// 整合時改讀 onFieldOfViewStatus / fieldOfViewStatus）。
    var onFieldOfView: ((Double?) -> Void)?
    /// FOV 驗證狀態回呼（主執行緒）：verified 才可比對設定 FOV，
    /// unknown 必須降級。每個 generation/launchEpoch 都重報，
    /// 不因值相同被去重吞掉。
    var onFieldOfViewStatus: ((FieldOfViewStatus) -> Void)?
    /// ready 狀態回呼（主執行緒）：launch 當下先 false，合格首幀
    /// （本 epoch、PTS 在 launch floor 之後、FOV 已驗證）才 true；
    /// 中斷/錯誤/格式異常/停止立即 false。參數依序為
    /// (ready, reason, generation, launchEpoch)。整合時
    /// cameraReady/gateReady 應併入此狀態，不只看 onInterruption
    /// （正常啟動期間 onInterruption 為 false 但尚未 ready）。
    var onReadinessChanged: ((Bool, String?, Int, Int) -> Void)?
    /// 預覽驗證狀態回呼（主執行緒）：configureAll/attach/
    /// detach/teardown 後逐層驗證聚合結果，失敗附 reason；
    /// 失敗時同時以 onPreviewInterrupted(true) 要求遮罩，
    /// 全部通過且已有合格幀才解除遮罩。設定回呼後可經
    /// replayState() 補收目前狀態。
    var onPreviewConfigurationChanged:
        ((PreviewConfigurationStatus) -> Void)?
    /// 多工相機狀態回呼（主執行緒）：setMultitaskingCameraAccess
    /// 執行完成、launch 旗標不一致、stop 清除意圖後旗標仍
    /// 未關閉等矛盾發生時通知；欄位語意見
    /// MultitaskingCameraAccessStatus，enabled 為讀回真值，
    /// recoveryPending/flagMismatch 明示未恢復/不一致，
    /// 不以意圖冒充實際生效。
    var onMultitaskingCameraAccessChanged:
        ((MultitaskingCameraAccessStatus) -> Void)?

    /// 首幀驗證狀態（queue 存取）：launch 後無合格幀視為卡死，
    /// 逾時先延長等待（慢裝置），再有預算地重啟（見
    /// scheduleFirstFrameTimeoutLocked），不死亡循環。
    private var awaitingFirstFrameGeneration: Int?
    /// 目前 launch 序號（queue）+ lock 鏡像（通知/公開屬性讀取）。
    /// 每次 launchLocked 真正執行都遞增；首幀逾時閉包、幀綁定、
    /// FOV 去重、expected-stop 驗證都以 epoch 辨識過期，
    /// 同 generation 內重啟的舊閉包/舊幀不可作用到新 launch。
    private var launchEpoch = 0
    /// 本 epoch 可接受幀的 PTS 下限（host clock 秒，queue）：
    /// startRunning 前一刻的 host time。PTS ≤ floor 的幀是
    /// launch 前擷取的殘留/緩衝幀，一律丟棄——即使它在 launch
    /// 後才送達 delegate、到達時刻新鮮，也不可冒充首幀
    /// （第5輪 P0：舊版只驗 generation+1.2 秒 PTS 窗，
    /// 同世代重啟或 stop→start 的緩衝幀可假 ready/假 clear）。
    private var launchFloorPtsSeconds: Double = -.infinity
    /// 首幀最終期限（單調時鐘，queue）：watchdog 在此之前不疊加
    /// 重啟，逾時閉包自己處理延長/重啟。
    private var firstFrameDeadlineUptime: TimeInterval = -.infinity
    /// 連續首幀逾時次數（queue）：逾時門檻逐次放寬（退避），
    /// 合格首幀/手動 start 重置。慢裝置不會被固定 2 秒反覆
    /// 殺掉重啟、永遠等不到第一幀。
    private var consecutiveFirstFrameTimeouts = 0
    private var frameFormatRejected = false
    /// 目前中斷是否由格式異常造成（queue）：只有這種中斷可在合格幀
    /// 到達時自動清除；系統中斷不可被殘留幀洗掉（P1-1）。
    /// 格式恢復幀另須 PTS > formatFloorPtsSeconds（異常發生後
    /// 擷取），異常前的緩衝合格幀不可洗掉格式中斷（第5輪 P0：
    /// 舊版 formatInterrupted 例外讓任何殘留幀都可恢復）。
    private var formatInterrupted = false
    private var formatFloorPtsSeconds: Double = -.infinity
    /// 格式異常 episode 序號（queue）：延遲恢復閉包以此辨識過期，
    /// 合格幀先到（暫時性格式翻轉）就取消拆組重啟。
    private var formatEpisode = 0
    /// 系統中斷（被占用/背景/系統壓力，queue）：此期間 watchdog/
    /// 首幀逾時/排程重啟不可硬闖 launch 與系統對撞、燒光重啟預算；
    /// 只等 InterruptionEnded 或使用者手動重新 start 才恢復。
    /// 第5輪 P1 latch 永不清防護：runtime error 被占用不會補發
    /// InterruptionEnded、通知也可能遺失——latch 帶單調時鐘
    /// 起點與退避探測延遲，逾期後 watchdog/prepare/重啟路徑
    /// 可有預算地探測 launch 一次，仍被占用就重新 latch 並
    /// 拉長退避（10→20→40→60 秒），不永久卡死也不緊迴圈硬搶。
    private var systemInterrupted = false
    private var systemInterruptedSinceUptime: TimeInterval = -.infinity
    private var systemInterruptedRetryDelay: TimeInterval = 10
    private var consecutiveSystemLatches = 0
    /// 最近合格幀 PTS 秒數（queue）：PTS 不前進/過舊 = 凍結或
    /// 重播舊幀，到達時刻新鮮也不算合格（假 ready 防護）。
    private var lastFramePtsSeconds: Double?
    /// 合格幀持續流動起點（單調時鐘，queue）：重啟預算只在
    /// 真的穩定跑滿 15 秒後重置，不因「啟動→一幀→錯誤」重置。
    private var runningSinceUptime: TimeInterval?
    /// 我們自己 stopRunning 的預期停止（queue）：pending 計數 +
    /// 單調期限 + 當時 epoch。DidStopRunning 消耗一個 pending；
    /// 若消耗時狀態是 starting/running（可能是真停止被掩蓋），
    /// 排 0.6 秒後複查，仍未跑就誠實回報並有預算重啟——
    /// 預期停止窗不可永久掩蓋真停止（第5輪 P1）。
    private var expectedStopPendingCount = 0
    private var expectedStopDeadlineUptime: TimeInterval = -.infinity
    /// 最近一次 launch 時刻（單調時鐘，queue）：節流/寬限用。
    /// 所有年齡/期限一律單調時鐘（systemUptime/host clock），
    /// 不用 wall-clock Date——系統時間調整不可洗白幀齡或
    /// 讓節流/冷卻失效（第5輪 P1）。
    private var lastLaunchUptime: TimeInterval = -.infinity
    /// 最近一次 watchdog 重啟時刻（單調時鐘，queue）。
    private var lastWatchdogRestartUptime: TimeInterval = -.infinity
    /// 延遲重啟 latch（queue）：節流/冷卻重試同時只排一個，
    /// 不因多路徑（錯誤/看門狗/首幀逾時）疊排洗版（P1-5）。
    private var restartScheduledGeneration: Int?
    /// 已組裝裝置身分（queue）：uniqueID+position+deviceType
    /// 全驗，換成前鏡頭/超廣角/另一顆廣角都不可沿用舊組裝
    /// 與舊 FOV（尺寸相同、幾何不同）。
    private var configuredDeviceUniqueID: String?
    /// FOV 狀態去重鍵（queue）：generation+launchEpoch+狀態，
    /// 同值換世代/換 epoch 必須重報；回呼未設定時不記去重，
    /// 之後設定回呼可經 replayState() 補收。
    private var lastEmittedFovKey: String?
    /// 上次 emit 的中斷狀態鍵（queue）：同世代/epoch/原因的
    /// 重複 emit(true) 去重，避免上層反覆 bump generation、
    /// 清軌跡洗版；狀態或原因一變就照常發。
    private var lastEmittedInterruptionKey: String?
    /// 弱引用預覽層登錄項（queue）：主預覽與 PiP 預覽可同時
    /// 掛同一 session，各自持有 connection 與驗證結果；
    /// layer 被上層釋放後登錄項失效，下次操作時清除。
    private final class WeakPreviewLayer {
        weak var layer: AVCaptureVideoPreviewLayer?
        var configurationVerified = false
        init(_ layer: AVCaptureVideoPreviewLayer) { self.layer = layer }
    }
    /// 經 attachPreviewLayer 掛載的預覽層 registry（queue，
    /// weak）：launch/組裝/中斷恢復/前景背景轉場後在 queue 上
    /// 逐層重套旋轉/防手震/鏡像/scale，不與主執行緒
    /// updateUIView 競態改 connection。detach 只移除該層。
    private var previewLayers: [ObjectIdentifier: WeakPreviewLayer] = [:]
    /// 全部已登錄預覽層皆驗證通過才 true（queue；無登錄層
    /// 為 false，與舊單層語意一致）。任一層未驗證即 false，
    /// 上層不得把該層畫面冒充即時預覽。
    private var previewConfigurationVerifiedLocked: Bool {
        let live = previewLayers.values.filter { $0.layer != nil }
        return !live.isEmpty && live.allSatisfy { $0.configurationVerified }
    }
    /// 多工相機物理旗標意圖（queue）：setMultitaskingCameraAccess
    /// 設定，預設 false；v2.01 起每次偵測啟動啟用供外部 PiP
    /// 共存。實際旗標由 launchLocked 在 startRunning 前套用
    /// 並讀回；stop() 清除意圖並嘗試關閉實際旗標。背景閘門
    /// 不只查此意圖，另須下方背景續跑許可（解耦）。
    private var multitaskingCameraAccessDesired = false
    /// 背景續跑許可意圖（queue，v2.01 解耦）：物理旗標
    /// （multitaskingCameraAccessDesired）每次偵測啟動都
    /// 啟用供外部 PiP 共存，但只有自家 PiP 路徑
    /// （setMultitaskingCameraAccess backgroundContinuation:
    /// true 且旗標讀回啟用）才設此許可；背景/inactive 的
    /// launch/prepare/watchdog 閘門查此許可而非只查旗標，
    /// 旗標常開不誤判背景可續跑。teardown 經
    /// revokeMultitaskingBackgroundContinuation 即時撤銷
    /// （物理旗標可延至停止才停用，許可不延），stop() 一併
    /// 清除。預設 false，fail-closed。
    private var multitaskingBackgroundContinuationDesired = false
    /// 多工切換節流/合併（queue）：物理切換（停串流/旗標
    /// 實際改變）後 0.35 秒內的後續請求合併為最新意圖，
    /// 只執行一次 stop->set->relaunch，全部 completion 以
    /// 最終真值回報（coalesced 明示）；同值冪等請求不節流。
    /// stop() 遞增 requestEpoch 並取消待執行合併請求，
    /// 免停止後遲到啟用復活背景意圖。
    private var lastMultitaskingSwitchUptime: TimeInterval = -.infinity
    private var pendingMultitaskingEnabled: Bool?
    private var pendingMultitaskingBackgroundContinuation = false
    private var pendingMultitaskingCompletions:
        [((MultitaskingCameraAccessStatus) -> Void)?] = []
    private var pendingMultitaskingSupersededCount = 0
    private var multitaskingFlushScheduled = false
    private var multitaskingRequestEpoch = 0
    /// 預覽驗證回報去重鍵（queue）：世代/epoch/聚合結果/
    /// reason 任一改變才重報，configureAll 反覆呼叫不洗版；
    /// 回呼未設定時不記鍵，replayState 可補收。
    private var lastEmittedPreviewKey: String?

    /// 明確狀態機；只在 queue 上存取。
    private enum State {
        case idle
        case awaitingAuthorization
        case starting
        case running
        case interrupted(String)
        case failed(String)
    }
    private var state: State = .idle
    private var configured = false
    /// runtime error 自動重啟預算：30 秒窗內最多 3 次、間隔
    /// 退避 1/2/4 秒，防錯誤迴圈；使用者明確 start() 時重置
    /// （手動恢復永遠可用）。
    private var restartAttempts = 0
    private var lastRestartUptime: TimeInterval = -.infinity

    /// 使用者意圖 + 世代號；start()/stop() 同步變更（不等 queue 排空），
    /// 授權對話框期間按停止，授予回呼比對 generation 不符即整段丟棄，
    /// 相機不會自己打開。start/stop/prepare 須由同一執行緒序列呼叫
    /// （WarningEngine 為 @MainActor，符合）。
    private let intentLock = NSLock()
    private var desiredRunning = false
    private var generation = 0
    /// 首幀已驗證的世代/epoch + 最近合格幀 PTS 與接收時刻
    /// （intentLock 保護，isSessionRunning 在主執行緒讀、
    /// 幀 delegate 在 queue 寫）。世代或 epoch 不符（stop/
    /// start/同世代重啟後）自動失效，不沿用上一輪的驗證；
    /// 年齡以 PTS 年齡與接收年齡取大者，接收時刻不可洗白
    /// 舊幀（第5輪 P0）。
    private var verifiedFrameGeneration: Int?
    private var verifiedLaunchEpoch: Int?
    private var currentLaunchEpochMirror = 0
    private var lastQualifiedFramePtsSeconds: Double = -.infinity
    private var lastQualifiedFrameReceivedUptime: TimeInterval = -.infinity
    /// 目前 FOV 驗證狀態（intentLock 鏡像，公開屬性讀取）。
    private var fieldOfViewStatusMirror: FieldOfViewStatus =
        .unknown("相機尚未組裝")
    /// App 狀態鏡像（intentLock，通知更新）：background 與
    /// inactive 原則上不可 launch，例外有二——授權未決定期間
    /// 的 inactive（授權對話框本身造成），以及多工相機已
    /// 啟用且裝置支援時的 PiP 背景維持/恢復（見 launchLocked
    /// 閘門）。未啟用多工時背景維持 fail-closed。
    private var appStateMirror: UIApplication.State = .active
    /// 多工相機支援/實際啟用鏡像（intentLock，queue/init
    /// 更新）：公開屬性讀鏡像，不直接碰 session 免跨 queue
    /// 競態；enabled 為最近一次 queue 讀回的真值，非意圖。
    private var multitaskingSupportedMirror = false
    private var multitaskingEnabledMirror = false
    /// 多工意圖鏡像（intentLock）：stop() 同步清除，公開
    /// 查詢不等待 queue；queue 本體由
    /// setMultitaskingDesiredLocked 同步更新兩者。
    private var multitaskingDesiredMirror = false
    /// 預覽逐層/聚合驗證鏡像（intentLock，queue 更新）：
    /// 公開同步查詢讀鏡像（最近一次驗證真值），權威逐層
    /// 查詢另有 queue 版 previewConfigurationVerified(for:)。
    private var previewVerifiedMirror: [ObjectIdentifier: Bool] = [:]
    private var previewStatusMirror = PreviewConfigurationStatus(
        allVerified: false, verifiedCount: 0, totalCount: 0,
        reason: "尚未掛載預覽層")
    /// idle timer 持有狀態（intentLock 保護，實際設定在主執行緒）：
    /// 偵測期間停用自動鎖屏，停止時還原進場前的值，不覆蓋其他功能。
    private var idleTimerHeld = false
    private var idleTimerPreviousValue = false

    /// 目前 FOV 驗證狀態；unknown 必須降級，不可當相符。
    var fieldOfViewStatus: FieldOfViewStatus {
        intentLock.lock()
        defer { intentLock.unlock() }
        return fieldOfViewStatusMirror
    }

    /// 目前使用者世代（start/stop 遞增）。
    var currentGeneration: Int { currentIntent().generation }

    /// 目前 launch epoch（同世代內每次 launch 遞增）。
    var currentLaunchEpoch: Int {
        intentLock.lock()
        defer { intentLock.unlock() }
        return currentLaunchEpochMirror
    }

    /// 是否真的 ready：本世代本 epoch 已收到合格首幀、且最近
    /// 合格幀 PTS 年齡與接收年齡皆 < 0.7 秒。launch 當下、
    /// 首幀前、串流卡死、FOV 未知時皆 false（誠實降級）。
    var isReady: Bool {
        intentLock.lock()
        defer { intentLock.unlock() }
        return desiredRunning
            && verifiedFrameGeneration == generation
            && verifiedLaunchEpoch == currentLaunchEpochMirror
            && hostNowSeconds() - lastQualifiedFramePtsSeconds < 0.7
            && uptimeNow() - lastQualifiedFrameReceivedUptime < 0.7
    }

    /// session 是否真的在跑且有合格幀（P0-1/P1-4 誠實 ready）：
    /// isReady 之外再驗 session.isRunning。只看 isRunning 會在
    /// 首幀前/串流卡死/格式異常時假 ready；UI 不可用使用者
    /// 意圖冒充開啟。
    var isSessionRunning: Bool {
        session.isRunning && isReady
    }

    /// 裝置是否支援多工相機存取（鏡像，init/queue 更新）。
    /// false 時 setMultitaskingCameraAccess(true) 不會設定
    /// 旗標、背景維持 fail-closed，PiP 只能顯示暫停卡片。
    var isMultitaskingCameraAccessSupported: Bool {
        intentLock.lock()
        defer { intentLock.unlock() }
        return multitaskingSupportedMirror
    }

    /// 多工相機旗標實際生效值（鏡像，最近一次 queue 讀回
    /// session.isMultitaskingCameraAccessEnabled）。與意圖
    /// 不符時以此為準；背景串流是否真的續跑仍以 isReady/
    /// onInterruption 為準，本值不構成 ready 保證。
    var isMultitaskingCameraAccessEnabled: Bool {
        intentLock.lock()
        defer { intentLock.unlock() }
        return multitaskingEnabledMirror
    }

    /// 多工相機意圖（鏡像）：與 isMultitaskingCameraAccessEnabled
    /// （實際旗標）分開查詢，兩者不一致即 flagMismatch 矛盾，
    /// 背景閘門 fail-closed。stop() 清除意圖並嘗試關閉實際
    /// 旗標；停止後要再啟用須重新呼叫
    /// setMultitaskingCameraAccess(enabled: true)（可在
    /// start() 前呼叫），不沿用上一輪意圖。
    var isMultitaskingCameraAccessDesired: Bool {
        intentLock.lock()
        defer { intentLock.unlock() }
        return multitaskingDesiredMirror
    }

    /// 預覽驗證聚合狀態（鏡像，最近一次逐層驗證真值）。
    var previewConfigurationStatus: PreviewConfigurationStatus {
        intentLock.lock()
        defer { intentLock.unlock() }
        return previewStatusMirror
    }

    /// 全部已登錄預覽層是否驗證通過（鏡像）；false（含無
    /// 登錄層）時上層必須維持預覽遮罩。
    var isPreviewConfigurationVerified: Bool {
        previewConfigurationStatus.allVerified
    }

    /// 單一預覽層是否驗證通過（鏡像，最近一次驗證真值）；
    /// 未登錄/已卸載/驗證失敗皆 false。
    func isPreviewConfigurationVerified(
        for layer: AVCaptureVideoPreviewLayer) -> Bool {
        intentLock.lock()
        defer { intentLock.unlock() }
        return previewVerifiedMirror[ObjectIdentifier(layer)] ?? false
    }

    /// 單一預覽層驗證查詢（queue 權威版，completion 回主
    /// 執行緒）：在 camera queue 上確認該層仍登錄且最近
    /// 一次 connection 驗證通過；不重新設定 connection。
    func previewConfigurationVerified(
        for layer: AVCaptureVideoPreviewLayer,
        completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.prunePreviewLayersLocked()
            let box = self.previewLayers[ObjectIdentifier(layer)]
            let verified = box?.layer === layer
                && (box?.configurationVerified ?? false)
            DispatchQueue.main.async { completion(verified) }
        }
    }

    // MARK: - 單調時鐘

    private func uptimeNow() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// Host clock 秒（與幀 PTS、CMDeviceMotion.timestamp 同基準）。
    private func hostNowSeconds() -> Double {
        CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
    }

    /// 合格幀到達：標記本世代/本 epoch 已驗證並刷新幀時刻。
    /// 時刻以幀 PTS 為準，接收時刻只作第二道年齡檢查。
    private func markFrameVerified(generation gen: Int, epoch: Int,
                                   ptsSeconds: Double) {
        intentLock.lock()
        verifiedFrameGeneration = gen
        verifiedLaunchEpoch = epoch
        lastQualifiedFramePtsSeconds = ptsSeconds
        lastQualifiedFrameReceivedUptime = uptimeNow()
        intentLock.unlock()
    }

    /// 中斷/錯誤/格式異常/停止/新 launch：立即撤銷驗證，
    /// isReady/isSessionRunning 不等下一幀就誠實變 false。
    private func invalidateFrameVerification() {
        intentLock.lock()
        verifiedFrameGeneration = nil
        verifiedLaunchEpoch = nil
        lastQualifiedFramePtsSeconds = -.infinity
        lastQualifiedFrameReceivedUptime = -.infinity
        intentLock.unlock()
    }

    /// 最近合格幀真年齡（PTS 年齡與接收年齡取大者；無合格幀
    /// inf）：預覽凍結判定以此為準（串流真幀），不可用偵測
    /// state 年齡冒充——偵測慢/停擺時預覽仍可能是即時畫面，
    /// 反之串流凍結時舊 state 年齡亦不可洗白。intentLock
    /// 保護，任意執行緒可讀。
    func lastQualifiedFrameAge() -> TimeInterval {
        intentLock.lock()
        let pts = lastQualifiedFramePtsSeconds
        let received = lastQualifiedFrameReceivedUptime
        intentLock.unlock()
        return max(hostNowSeconds() - pts, uptimeNow() - received)
    }

    /// 最近合格幀年齡毫秒（無合格幀回大值，fail-closed 判凍結）。
    var lastQualifiedFrameAgeMs: Int {
        let age = lastQualifiedFrameAge()
        guard age.isFinite else { return Int.max / 2 }
        return max(0, Int(min(age, 86_400) * 1000))
    }

    private func lastQualifiedFramePts() -> Double {
        intentLock.lock()
        defer { intentLock.unlock() }
        return lastQualifiedFramePtsSeconds
    }

    /// @MainActor init（第5輪編譯 P0）：init 內讀
    /// UIApplication.shared.applicationState（MainActor 隔離），
    /// 不可在 nonisolated init 存取。唯一建立點為
    /// WarningEngine（@MainActor）屬性初始化 `let camera =
    /// CameraSession()`，與既有 @MainActor WarningSound()
    /// 同模式，不需改呼叫端；類別本體維持 nonisolated
    /// （狀態機在 camera queue + lock，不整類標 MainActor）。
    @MainActor
    override init() {
        super.init()
        // v2.00：純 video 無錄音，禁止相機自動改 App audio
        // session category（預設 true 可能改掉 mixWithOthers
        // 打斷 YouTube PiP）。
        session.automaticallyConfiguresApplicationAudioSession = false
        // v2.02 Howard 查證（Apple 論壇 744216 / 實機 PR
        // 證據 iOS 27.2.1）：iOS 18 起手作 AVAudioSession
        // .mixWithOthers 不夠，capture session 啟動仍會中斷
        // 其他 App 音訊（YouTube PiP），除非此旗標開啟明示
        // 相機音訊與他人混音。預設 false，全 repo 原缺此項；
        // 在 init、session start 前與 automatically=false
        // 同處設定，兩者保留並存（前者不讓相機改 category，
        // 後者明示混音意圖），WarningSound 的
        // mixWithOthers+duckOthers 不動。
        session.configuresApplicationAudioSessionToMixWithOthers = true
        // 觀察者在 init 就裝（不等 prepare 成功）：prepare 失敗/未組裝時
        // 的通知也要進狀態機判斷，而不是默默遺失或 latch 旗標。
        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionInterrupted(_:)),
            name: .AVCaptureSessionWasInterrupted, object: session)
        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionInterruptionEnded(_:)),
            name: .AVCaptureSessionInterruptionEnded, object: session)
        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionRuntimeError(_:)),
            name: .AVCaptureSessionRuntimeError, object: session)
        // 非預期停止（無中斷/錯誤通知）也要抓：否則預覽凍結最後一幀、
        // 偵測無新幀，只能等上層 watchdog 才發現。
        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionDidStopRunning(_:)),
            name: .AVCaptureSessionDidStopRunning, object: session)
        // 前景狀態：背景原則不可 launch，多工相機已啟用且
        // 支援時 PiP 背景可維持/恢復（launchLocked 閘門）。
        // 以通知維護 lock 鏡像，queue 上不直接讀 UIKit 狀態。
        // init 為 @MainActor（編譯器強制，見上），初始值在此
        // 同步讀一次（背景建立也不誤判前景），之後靠通知更新。
        appStateMirror = UIApplication.shared.applicationState
        // 多工支援/啟用鏡像初始值：session 尚未運行，在此
        // 同步讀一次供公開屬性與上層 PiP 開關判斷，之後由
        // queue 上的設定/launch 路徑更新。
        refreshMultitaskingMirrorLocked()
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func appDidEnterBackground() {
        setAppStateMirror(.background)
        // 視訊通話型 PiP：多工相機已啟用、旗標實際生效且
        // 串流運行中時，背景通知不停止串流、不撤銷 ready、
        // 不 emit 中斷，偵測在 PiP 下照常；在此重套全部預覽
        // connection，確保 PiP 層轉場後旋轉/鏡像仍正確。
        // 系統若仍中斷（PiP 未實際保住相機/被占用），由
        // sessionInterrupted 誠實回報，不在此假裝續跑。
        // 未啟用多工時維持現行 fail-closed：不在此主動
        // stopRunning（免吞掉系統 InterruptionEnded 恢復
        // 路徑），由系統中斷通知撤銷 ready，launch/prepare/
        // watchdog 閘門擋下背景重啟。
        queue.async { [weak self] in
            guard let self,
                  self.multitaskingCameraAccessPermittedLocked(),
                  self.session.isMultitaskingCameraAccessEnabled,
                  self.session.isRunning else { return }
            self.configureAllPreviewConnectionsLocked()
        }
    }

    @objc private func appWillEnterForeground() {
        // 回前景途中先是 inactive，didBecomeActive 才 active；
        // 此空窗不可 launch（授權未決定期間除外）。
        setAppStateMirror(.inactive)
    }

    @objc private func appWillResignActive() {
        setAppStateMirror(.inactive)
    }

    @objc private func appDidBecomeActive() {
        setAppStateMirror(.active)
        // 回前景（含 PiP 收回主預覽）：串流若在 PiP 下未中斷
        // 不會重 launch，在此重套全部預覽 connection，防轉場
        // 期間系統重置旋轉/鏡像後主預覽幾何悄悄漂移。
        queue.async { [weak self] in
            self?.configureAllPreviewConnectionsLocked()
        }
    }

    private func setAppStateMirror(_ state: UIApplication.State) {
        intentLock.lock()
        appStateMirror = state
        intentLock.unlock()
    }

    private func appStateSnapshot() -> UIApplication.State {
        intentLock.lock()
        defer { intentLock.unlock() }
        return appStateMirror
    }

    private func isAppInBackground() -> Bool {
        appStateSnapshot() == .background
    }

    /// 讀回 session 多工相機真值並更新鏡像（queue 上呼叫；
    /// init 在主執行緒、session 未運行時亦可）。回報與閘門
    /// 一律以此讀回為準，不以意圖冒充實際生效。
    @discardableResult
    private func refreshMultitaskingMirrorLocked()
        -> (supported: Bool, enabled: Bool) {
        let supported = session.isMultitaskingCameraAccessSupported
        let enabled = session.isMultitaskingCameraAccessEnabled
        intentLock.lock()
        multitaskingSupportedMirror = supported
        multitaskingEnabledMirror = enabled
        intentLock.unlock()
        return (supported, enabled)
    }

    /// 背景/inactive 是否可維持/恢復串流（queue）：多工意圖
    /// 已啟用、背景續跑許可已給（自家 PiP 路徑，v2.01 解耦：
    /// 外部 PiP 共存只開物理旗標、不給許可）、裝置支援、且
    /// 旗標實際值讀回為 true 四者皆備才放行。意圖 true 但
    /// 實際旗標 false（設定未生效/被系統或外部重置/stop
    /// 已清除）一律 fail-closed，不以意圖冒充生效；恢復須
    /// 重新 setMultitaskingCameraAccess(true) 套用旗標並
    /// 觸發 relaunch，或回前景啟動。外部直接改 session
    /// 旗標但意圖/許可未啟用同樣不放行。
    private func multitaskingCameraAccessPermittedLocked() -> Bool {
        let actual = refreshMultitaskingMirrorLocked()
        return multitaskingCameraAccessDesired
            && multitaskingBackgroundContinuationDesired
            && actual.supported && actual.enabled
    }

    /// 同步更新多工意圖本體與鏡像（queue 呼叫）；續跑許可
    /// 與物理意圖分開寫入，許可只在要求續跑且旗標讀回
    /// 啟用時由呼叫端傳 true，其餘一律 false。
    private func setMultitaskingDesiredLocked(
        _ desired: Bool, backgroundContinuation: Bool) {
        multitaskingCameraAccessDesired = desired
        multitaskingBackgroundContinuationDesired =
            desired && backgroundContinuation
        intentLock.lock()
        multitaskingDesiredMirror = desired
        intentLock.unlock()
    }

    /// 套用多工旗標並讀回真值（queue，session 未運行時
    /// 呼叫）：讀回與要求不符時再套用一次（停用時實際旗標
    /// 仍 true 的矛盾在此嘗試關閉），仍不符回傳實際值由
    /// 呼叫端以 flagMismatch 誠實回報/中斷降級，不假裝成功。
    @discardableResult
    private func applyMultitaskingFlagLocked(_ enabled: Bool)
        -> (supported: Bool, enabled: Bool) {
        if enabled, !session.isMultitaskingCameraAccessSupported {
            return refreshMultitaskingMirrorLocked()
        }
        session.isMultitaskingCameraAccessEnabled = enabled
        var actual = refreshMultitaskingMirrorLocked()
        if actual.enabled != enabled {
            session.isMultitaskingCameraAccessEnabled = enabled
            actual = refreshMultitaskingMirrorLocked()
        }
        return actual
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        // 未 stop 就釋放也要還原 idle timer，否則螢幕永不自動鎖定。
        intentLock.lock()
        let held = idleTimerHeld
        let previous = idleTimerPreviousValue
        idleTimerHeld = false
        intentLock.unlock()
        if held {
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = previous
            }
        }
    }

    // MARK: - 意圖（lock 保護，同步變更）

    private func setIntent(desired: Bool) -> Int {
        intentLock.lock()
        desiredRunning = desired
        generation += 1
        let gen = generation
        intentLock.unlock()
        return gen
    }

    private func currentIntent() -> (desired: Bool, generation: Int) {
        intentLock.lock()
        defer { intentLock.unlock() }
        return (desiredRunning, generation)
    }

    /// 世代仍為最新且使用者仍想運行，非同步回呼才可作用。
    private func isCurrent(_ gen: Int) -> Bool {
        let intent = currentIntent()
        return intent.desired && intent.generation == gen
    }

    /// 旗標回報（主執行緒）：執行當下再比對 generation，過期 emit 丟棄，
    /// 避免舊的 false 蓋掉新世代的 true（假安全）或反之卡死。
    /// 預覽凍結預設跟隨 interrupted；stop() 重置旗標時例外傳
    /// previewFrozen: true——串流已停、預覽是凍結幀，不可解除遮罩。
    private func emit(interrupted: Bool, reason: String?, generation gen: Int,
                      previewFrozen: Bool? = nil) {
        // 過期世代的 emit 連副作用一起丟棄：舊 emit(true) 不可
        // 撤銷新世代已驗證的幀，舊 emit(false) 不可持有 idle timer。
        guard currentIntent().generation == gen else { return }
        let frozen = previewFrozen ?? interrupted
        // 同世代/epoch/狀態/原因的重複 emit 去重（queue 存取）：
        // watchdog/多路徑反覆回報同一中斷時，上層不必反覆
        // bump generation 清軌跡。副作用（撤銷驗證/idle timer）
        // 仍照常執行，去重的只是回呼本身。
        let emitKey = "\(gen)|\(launchEpoch)|\(interrupted)|\(frozen)|\(reason ?? "")"
        let duplicate = lastEmittedInterruptionKey == emitKey
        lastEmittedInterruptionKey = emitKey
        // P1-9 idle timer 跟隨真實狀態，不只跟隨意圖：中斷/失敗
        // （授權被拒、組裝失敗、預算耗盡…）釋放，螢幕可正常鎖定，
        // 不因偵測根本沒在跑還永久亮屏；恢復（首幀驗證 emit
        // false）重新持有。stop() 的 emit(false) 因 desired=false
        // 會被 disableIdleTimer 的 isCurrent 檢查擋下，不誤持有。
        if interrupted {
            invalidateFrameVerification()
            restoreIdleTimer(generation: gen)
        } else {
            disableIdleTimer(generation: gen)
        }
        if interrupted {
            emitReadinessLocked(ready: false, reason: reason, generation: gen)
        }
        guard !duplicate else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentIntent().generation == gen else { return }
            self.onInterruption?(interrupted, reason)
            self.onPreviewInterrupted?(frozen, reason)
        }
    }

    /// ready 狀態回報（主執行緒，queue 呼叫）：launch/中斷先
    /// false，合格首幀才 true。世代不符的遲到回報丟棄。
    private func emitReadinessLocked(ready: Bool, reason: String?,
                                     generation gen: Int) {
        let epoch = launchEpoch
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentIntent().generation == gen else { return }
            self.onReadinessChanged?(ready, reason, gen, epoch)
        }
    }

    /// 回呼設定完成後補收目前狀態（整合點）：onInterruption/
    /// onPreviewInterrupted/onFieldOfViewStatus/onReadinessChanged
    /// 任一在狀態已發出後才設定，都可呼叫此函式取得現況，
    /// 不必等下一次狀態變化。只回報、不改變狀態機。
    func replayState() {
        let gen = currentIntent().generation
        queue.async { [weak self] in
            guard let self, self.currentIntent().generation == gen else { return }
            let interrupted: Bool
            let reason: String?
            switch self.state {
            case .running:
                interrupted = false; reason = nil
            case .interrupted(let r), .failed(let r):
                interrupted = true; reason = r
            case .idle:
                interrupted = false; reason = nil
            case .awaitingAuthorization:
                interrupted = true; reason = "等待相機授權"
            case .starting:
                interrupted = true; reason = "相機啟動中"
            }
            let frozen = !self.isReady
            let ready = self.isReady
            let epoch = self.launchEpoch
            let fovStatus = self.fieldOfViewStatus
            let previewStatus = self.previewConfigurationStatus
            let multitaskingStatus =
                self.makeMultitaskingStatusLocked(requested: nil)
            // 補收後清去重鍵，後續同狀態 emit 仍可送達新回呼。
            self.lastEmittedInterruptionKey = nil
            self.lastEmittedFovKey = nil
            self.lastEmittedPreviewKey = nil
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentIntent().generation == gen else { return }
                self.onInterruption?(interrupted, reason)
                self.onPreviewInterrupted?(frozen, reason)
                self.onReadinessChanged?(ready, reason, gen, epoch)
                self.onFieldOfViewStatus?(fovStatus)
                switch fovStatus {
                case .verified(let fov): self.onFieldOfView?(fov)
                case .unknown: self.onFieldOfView?(nil)
                }
                self.onPreviewConfigurationChanged?(previewStatus)
                self.onMultitaskingCameraAccessChanged?(
                    multitaskingStatus)
            }
        }
    }

    /// 只通知預覽凍結、不動 safetyGate 旗標（例：啟動中串流尚未驗證，
    /// 預覽還是舊幀，但正常啟動不該觸發暫停訊號）。
    private func emitPreviewFrozen(_ frozen: Bool, reason: String?, generation gen: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentIntent().generation == gen else { return }
            self.onPreviewInterrupted?(frozen, reason)
        }
    }

    // MARK: - Idle timer（偵測期間停用自動鎖屏）

    /// 行走偵測中自動鎖屏會停掉相機串流：start 意圖成立即停用。
    /// 主執行緒設定 + 世代檢查，start 後立刻 stop 的過期 disable 丟棄；
    /// 只在第一次持有時記原值，重複 start 不覆蓋。
    private func disableIdleTimer(generation gen: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            self.intentLock.lock()
            if !self.idleTimerHeld {
                self.idleTimerHeld = true
                self.idleTimerPreviousValue = UIApplication.shared.isIdleTimerDisabled
            }
            self.intentLock.unlock()
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    /// 停止時還原原值，不得讓螢幕永久不鎖。緊接著重新 start 時
    /// 世代不符直接丟棄，由新世代繼續持有（原值不被覆蓋）。
    private func restoreIdleTimer(generation gen: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentIntent().generation == gen else { return }
            self.intentLock.lock()
            let held = self.idleTimerHeld
            let previous = self.idleTimerPreviousValue
            self.idleTimerHeld = false
            self.intentLock.unlock()
            if held { UIApplication.shared.isIdleTimerDisabled = previous }
        }
    }

    // MARK: - 公開 API

    /// setMultitaskingCameraAccess 回報真值（主執行緒
    /// completion / onMultitaskingCameraAccessChanged）：
    /// supported = 裝置是否支援；enabled = 讀回的 session
    /// 實際旗標（非意圖）；restarted = 本次是否真的停串流
    /// 並 relaunch 進入 starting/running（只停未恢復為
    /// false，不冒充重啟成功）；relaunched = 是否已嘗試
    /// 恢復 launch 且串流已進入啟動/運行（首幀驗證前
    /// recoveryPending 仍為 true）；stoppedStream = 本次
    /// 是否停掉原本運行中的串流；recoveryPending = 意圖
    /// 運行但尚未取得合格幀（未 relaunch/launch 被閘門擋/
    /// 等首幀/等授權/等系統釋放），enabled=true 不等於
    /// 已恢復；flagMismatch = 要求/意圖與實際旗標不一致
    /// （例：停用後實際仍 true、啟用未生效），背景閘門
    /// fail-closed；coalesced = 本次請求經快速切換合併，
    /// 回報的是最終執行意圖的真值；reason = 未恢復/矛盾
    /// 的誠實說明，全部相符且已恢復（或未要求運行）為 nil。
    struct MultitaskingCameraAccessStatus {
        let supported: Bool
        let enabled: Bool
        let restarted: Bool
        let relaunched: Bool
        let stoppedStream: Bool
        let recoveryPending: Bool
        let flagMismatch: Bool
        let coalesced: Bool
        let reason: String?

        init(supported: Bool, enabled: Bool, restarted: Bool,
             relaunched: Bool = false, stoppedStream: Bool = false,
             recoveryPending: Bool = false,
             flagMismatch: Bool = false, coalesced: Bool = false,
             reason: String? = nil) {
            self.supported = supported
            self.enabled = enabled
            self.restarted = restarted
            self.relaunched = relaunched
            self.stoppedStream = stoppedStream
            self.recoveryPending = recoveryPending
            self.flagMismatch = flagMismatch
            self.coalesced = coalesced
            self.reason = reason
        }
    }

    /// 目前狀態的誠實說明（queue），供未恢復回報。
    private func stateReasonLocked() -> String? {
        switch state {
        case .idle: return "相機尚未啟動"
        case .awaitingAuthorization: return "等待相機授權"
        case .starting: return "相機啟動中，等待合格首幀"
        case .running:
            return isReady ? nil : "相機運行中，等待合格畫面"
        case .interrupted(let reason), .failed(let reason):
            return reason
        }
    }

    /// 組裝多工狀態真值（queue）：一律讀回實際旗標，
    /// recoveryPending/flagMismatch/reason 由當下意圖、狀態
    /// 與讀回值推導，不以要求冒充結果。
    private func makeMultitaskingStatusLocked(
        requested: Bool?, restarted: Bool = false,
        relaunched: Bool = false, stoppedStream: Bool = false,
        coalesced: Bool = false,
        reasonOverride: String? = nil)
        -> MultitaskingCameraAccessStatus {
        let actual = refreshMultitaskingMirrorLocked()
        let intent = currentIntent()
        let mismatch = (requested.map { $0 != actual.enabled }
            ?? false)
            || multitaskingCameraAccessDesired != actual.enabled
        let pending = intent.desired && !isReady
        let reason: String?
        if let reasonOverride {
            reason = reasonOverride
        } else if mismatch {
            let wanted = requested ?? multitaskingCameraAccessDesired
            reason = "多工相機旗標不一致（要求\(wanted ? "啟用" : "停用")，"
                + "實際\(actual.enabled ? "啟用" : "停用")），"
                + "背景續跑不可用"
        } else if pending {
            let base = stateReasonLocked() ?? "串流尚未恢復"
            reason = actual.enabled
                ? "多工相機已啟用但串流尚未恢復：\(base)"
                : "串流尚未恢復：\(base)"
        } else {
            reason = nil
        }
        return MultitaskingCameraAccessStatus(
            supported: actual.supported, enabled: actual.enabled,
            restarted: restarted, relaunched: relaunched,
            stoppedStream: stoppedStream, recoveryPending: pending,
            flagMismatch: mismatch, coalesced: coalesced,
            reason: reason)
    }

    /// 多工狀態通知（queue 呼叫，主執行緒回呼）：供未直接
    /// 呼叫 set 的上層觀察矛盾/未恢復，不只靠 completion。
    private func notifyMultitaskingStatusLocked(
        _ status: MultitaskingCameraAccessStatus) {
        DispatchQueue.main.async { [weak self] in
            self?.onMultitaskingCameraAccessChanged?(status)
        }
    }

    /// 啟用後串流處於 interrupted/failed/idle 且意圖運行時
    /// 的恢復嘗試（queue）：經 attemptRestartLocked 的預算/
    /// 節流/系統中斷 latch 把關，不繞閘門硬闖；回傳是否已
    /// 進入 starting/running。latch 未逾期/預算耗盡/授權
    /// 未決時不 launch，呼叫端以 recoveryPending+reason
    /// 誠實回報「enabled 但未恢復」。running/starting 已在
    /// 恢復路上、awaitingAuthorization 交授權回呼，皆不
    /// 重複 launch。
    private func attemptRecoveryAfterMultitaskingLocked() -> Bool {
        let intent = currentIntent()
        guard intent.desired else { return false }
        switch state {
        case .running, .starting, .awaitingAuthorization:
            return false
        case .idle, .interrupted, .failed:
            break
        }
        attemptRestartLocked(generation: intent.generation)
        switch state {
        case .starting, .running:
            return session.isRunning
        case .idle, .awaitingAuthorization, .interrupted, .failed:
            return false
        }
    }

    /// 啟用/停用視訊通話型 PiP 多工相機存取（camera queue
    /// 上執行，completion 回主執行緒）。`backgroundContinuation`
    /// （預設 true，自家 PiP 路徑）決定是否同時給背景續跑
    /// 許可；v2.01 外部 PiP 共存啟用傳 false——只開物理
    /// 旗標，背景閘門不放行。建議在 start() 前
    /// 設定（例：PiP willStart 時）：未運行時直接在
    /// startRunning 前套用旗標，無串流空窗；運行中切換依
    /// Apple 要求 stop -> set -> relaunch，期間 emit
    /// interrupted 並撤銷 ready，等合格首幀才恢復，不假裝
    /// 無縫。啟用後若串流處於 interrupted/failed/idle 且
    /// 意圖運行，主動經有預算路徑 relaunch；無法恢復時
    /// status.recoveryPending=true 並附 reason，不只回報
    /// enabled。停用後實際旗標仍 true 時重試關閉，仍失敗
    /// 以 flagMismatch 回報矛盾且背景閘門 fail-closed。
    /// 快速切換（物理切換後 0.35 秒內）合併為最新意圖只
    /// 執行一次，全部 completion 以最終真值回報；同值
    /// 冪等請求立即回報不節流。裝置不支援時不設定旗標、
    /// 意圖強制關閉，背景維持 fail-closed。stop() 清除
    /// 意圖並取消待執行合併請求，停止後須重新啟用。
    func setMultitaskingCameraAccess(
        enabled: Bool,
        backgroundContinuation: Bool = true,
        completion: ((MultitaskingCameraAccessStatus) -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async {
                    completion?(MultitaskingCameraAccessStatus(
                        supported: false, enabled: false,
                        restarted: false, recoveryPending: false,
                        flagMismatch: enabled,
                        reason: "相機工作階段已釋放"))
                }
                return
            }
            self.registerMultitaskingRequestLocked(
                enabled: enabled,
                backgroundContinuation: backgroundContinuation,
                completion: completion)
        }
    }

    /// 多工請求登錄/合併節流（queue）：同值冪等（意圖與
    /// 實際旗標皆已相符、且無待恢復串流）立即執行回報；
    /// 距上次物理切換不足 0.35 秒的請求合併為最新意圖，
    /// 到期只執行一次；其餘立即執行。
    private func registerMultitaskingRequestLocked(
        enabled: Bool, backgroundContinuation: Bool,
        completion: ((MultitaskingCameraAccessStatus) -> Void)?) {
        let actual = refreshMultitaskingMirrorLocked()
        let needsRecovery = enabled && currentIntent().desired
            && !isReady
            && { () -> Bool in
                switch state {
                case .idle, .interrupted, .failed: return true
                case .running, .starting, .awaitingAuthorization:
                    return false
                }
            }()
        let idempotent = actual.enabled == enabled
            && multitaskingCameraAccessDesired == enabled
            && multitaskingBackgroundContinuationDesired
                == (enabled && backgroundContinuation)
            && !needsRecovery
        if pendingMultitaskingEnabled == nil,
           idempotent || uptimeNow() - lastMultitaskingSwitchUptime
               >= 0.35 {
            executeMultitaskingRequestLocked(
                enabled: enabled,
                backgroundContinuation: backgroundContinuation,
                coalesced: false, completions: [completion])
            return
        }
        if pendingMultitaskingEnabled != nil {
            pendingMultitaskingSupersededCount += 1
        }
        pendingMultitaskingEnabled = enabled
        pendingMultitaskingBackgroundContinuation =
            backgroundContinuation
        pendingMultitaskingCompletions.append(completion)
        scheduleMultitaskingFlushLocked()
    }

    private func scheduleMultitaskingFlushLocked() {
        guard !multitaskingFlushScheduled else { return }
        multitaskingFlushScheduled = true
        let delay = max(0.05, 0.35
            - (uptimeNow() - lastMultitaskingSwitchUptime))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.multitaskingFlushScheduled = false
            guard let enabled = self.pendingMultitaskingEnabled
            else { return }
            // 節流窗未滿（stop 後新請求借用舊排程等）：再排。
            if self.uptimeNow() - self.lastMultitaskingSwitchUptime
                < 0.35 {
                self.scheduleMultitaskingFlushLocked()
                return
            }
            let completions = self.pendingMultitaskingCompletions
            let coalesced = completions.count > 1
                || self.pendingMultitaskingSupersededCount > 0
            let backgroundContinuation =
                self.pendingMultitaskingBackgroundContinuation
            self.pendingMultitaskingEnabled = nil
            self.pendingMultitaskingBackgroundContinuation = false
            self.pendingMultitaskingCompletions = []
            self.pendingMultitaskingSupersededCount = 0
            self.executeMultitaskingRequestLocked(
                enabled: enabled,
                backgroundContinuation: backgroundContinuation,
                coalesced: coalesced, completions: completions)
        }
    }

    /// 執行多工請求並回報全部 completion（queue）：物理
    /// 切換（停串流或旗標實際改變）才更新節流時鐘。
    private func executeMultitaskingRequestLocked(
        enabled: Bool, backgroundContinuation: Bool,
        coalesced: Bool,
        completions: [((MultitaskingCameraAccessStatus) -> Void)?]) {
        let flagBefore = session.isMultitaskingCameraAccessEnabled
        let status = setMultitaskingCameraAccessLocked(
            enabled: enabled,
            backgroundContinuation: backgroundContinuation,
            coalesced: coalesced)
        if status.stoppedStream || status.enabled != flagBefore {
            lastMultitaskingSwitchUptime = uptimeNow()
        }
        // v2.02 診斷：把多工相機 supported/enabled 讀回真值
        // （status 即 refreshMultitaskingMirrorLocked 讀回，
        // 非意圖）連同混音旗標讀回寫進既有診斷 log，真機
        // 啟動偵測後開診斷 log 即可確認旗標是否真生效
        // （supported 條件 iOS 18+ voip 已宣告，entitlement
        // 非必需；supported=false 即裝置/條件不支援）。
        // 只記 log，不進警告/雷達/偵測判定；同值重複由
        // WebDiagnostics 去重，不刷屏。
        let diag = "multitasking diag supported=\(status.supported)"
            + " enabled=\(status.enabled) requested=\(enabled)"
            + " mixConfigures="
            + "\(session.configuresApplicationAudioSessionToMixWithOthers)"
            + " autoConfigures="
            + "\(session.automaticallyConfiguresApplicationAudioSession)"
            + " flagMismatch=\(status.flagMismatch)"
        Task { @MainActor in WebDiagnostics.shared.log(diag) }
        notifyMultitaskingStatusLocked(status)
        for completion in completions {
            DispatchQueue.main.async { completion?(status) }
        }
    }

    /// 多工旗標設定本體（queue）：支援才設定，設定後一律
    /// 讀回真值回報；意圖只在「要求啟用且讀回確實啟用」時
    /// 為 true。任何靜默停串流路徑都撤銷 ready 並回報
    /// interrupted/readiness false，不留假 ready。
    private func setMultitaskingCameraAccessLocked(
        enabled: Bool, backgroundContinuation: Bool,
        coalesced: Bool)
        -> MultitaskingCameraAccessStatus {
        guard session.isMultitaskingCameraAccessSupported else {
            setMultitaskingDesiredLocked(
                false, backgroundContinuation: false)
            let stopped = false
            if session.isMultitaskingCameraAccessEnabled {
                // 不支援卻實際啟用：矛盾，嘗試關閉；運行中
                // 須先停串流，意圖運行時誠實中斷並恢復。
                if session.isRunning {
                    let intent = currentIntent()
                    if intent.desired {
                        let reason = "多工相機旗標矛盾，重新啟動相機中"
                        state = .interrupted(reason)
                        emit(interrupted: true, reason: reason,
                             generation: intent.generation)
                    }
                    awaitingFirstFrameGeneration = nil
                    firstFrameDeadlineUptime = -.infinity
                    runningSinceUptime = nil
                    stopRunningExpectedLocked()
                    applyMultitaskingFlagLocked(false)
                    let relaunched = intent.desired
                        ? attemptRecoveryAfterMultitaskingLocked()
                        : false
                    return makeMultitaskingStatusLocked(
                        requested: enabled, restarted: relaunched,
                        relaunched: relaunched, stoppedStream: true,
                        coalesced: coalesced)
                }
                applyMultitaskingFlagLocked(false)
            }
            return makeMultitaskingStatusLocked(
                requested: enabled, stoppedStream: stopped,
                coalesced: coalesced)
        }
        if session.isMultitaskingCameraAccessEnabled == enabled {
            setMultitaskingDesiredLocked(
                enabled, backgroundContinuation: backgroundContinuation)
            // 旗標已相符但串流未恢復（interrupted/failed/
            // idle 且意圖運行）：啟用時主動 relaunch，不只
            // 回報 enabled 假裝已恢復。
            let relaunched = enabled
                ? attemptRecoveryAfterMultitaskingLocked() : false
            return makeMultitaskingStatusLocked(
                requested: enabled, relaunched: relaunched,
                coalesced: coalesced)
        }
        guard session.isRunning else {
            // 未運行：startRunning 前設定，符合 Apple 要求。
            // 停用後實際仍 true 時 apply 內重試關閉，仍失敗
            // 由 status.flagMismatch 回報矛盾。
            let actual = applyMultitaskingFlagLocked(enabled)
            setMultitaskingDesiredLocked(
                enabled && actual.enabled,
                backgroundContinuation: backgroundContinuation
                    && actual.enabled)
            var relaunched = false
            if enabled, actual.enabled {
                relaunched = attemptRecoveryAfterMultitaskingLocked()
            } else if enabled, !actual.enabled,
                      appStateSnapshot() == .active {
                // 啟用未生效但前景串流可恢復：意圖已修正為
                // false，經有預算路徑恢復前景串流，多工矛盾
                // 仍由 flagMismatch/reason 明示。
                relaunched = attemptRecoveryAfterMultitaskingLocked()
            }
            return makeMultitaskingStatusLocked(
                requested: enabled, relaunched: relaunched,
                coalesced: coalesced)
        }
        // 運行中切換：旗標須在 startRunning 前設定，故先停
        // 串流、設定、再依意圖 relaunch。只要意圖運行且非
        // 等待授權，無論原狀態 running/starting/interrupted/
        // failed/idle 都必須 relaunch——串流是我們停的，
        // 不可靜默停掉後只回報 restarted。等待授權交授權
        // 回呼 launch；意圖未運行則停後維持 idle。
        let intent = currentIntent()
        let awaitingAuthorization: Bool
        if case .awaitingAuthorization = state {
            awaitingAuthorization = true
        } else {
            awaitingAuthorization = false
        }
        let shouldRelaunch = intent.desired && !awaitingAuthorization
        if intent.desired {
            let reason = "切換多工相機存取，重新啟動相機中"
            state = awaitingAuthorization
                ? .awaitingAuthorization : .interrupted(reason)
            emit(interrupted: true,
                 reason: awaitingAuthorization
                    ? "等待相機授權" : reason,
                 generation: intent.generation)
        } else {
            invalidateFrameVerification()
            emitReadinessLocked(ready: false, reason: nil,
                                generation: intent.generation)
            emitPreviewFrozen(true, reason: nil,
                              generation: intent.generation)
        }
        // 作廢首幀等待，免舊逾時閉包誤殺 relaunch，也免
        // launchLocked 的 starting 去重擋下本次重啟。
        awaitingFirstFrameGeneration = nil
        firstFrameDeadlineUptime = -.infinity
        runningSinceUptime = nil
        stopRunningExpectedLocked()
        let actual = applyMultitaskingFlagLocked(enabled)
        setMultitaskingDesiredLocked(
            enabled && actual.enabled,
            backgroundContinuation: backgroundContinuation
                && actual.enabled)
        var relaunched = false
        if shouldRelaunch {
            // 旗標不一致（啟用未生效/停用仍 true）由
            // launchLocked 統一中斷降級/排程恢復；背景停用
            // 後 relaunch 被背景閘門擋下誠實中斷。
            launchLocked(generation: intent.generation)
            switch state {
            case .starting, .running:
                relaunched = session.isRunning
            case .idle, .awaitingAuthorization, .interrupted,
                 .failed:
                relaunched = false
            }
        } else if !intent.desired {
            state = .idle
        }
        return makeMultitaskingStatusLocked(
            requested: enabled, restarted: relaunched,
            relaunched: relaunched, stoppedStream: true,
            coalesced: coalesced)
    }

    /// 即時撤銷背景續跑許可（v2.01 解耦）：自家 PiP
    /// teardown（關開關/失敗/收起）呼叫，物理旗標可延至
    /// 停止偵測才停用（外部 PiP 共存、避免運行中切旗標
    /// 凍結串流），但許可不延——排入 camera queue 後背景
    /// launch/prepare/watchdog 閘門立即 fail-closed。
    /// 待執行合併請求若是啟用，改為不給許可的共存啟用，
    /// 遲到 flush 不復活許可。物理意圖/旗標不動。
    func revokeMultitaskingBackgroundContinuation() {
        queue.async { [weak self] in
            guard let self else { return }
            self.multitaskingBackgroundContinuationDesired = false
            if self.pendingMultitaskingEnabled == true {
                self.pendingMultitaskingBackgroundContinuation = false
            }
        }
    }

    /// 預組裝（啟動前暖機）。失敗只記錄狀態、不 latch configured，
    /// 授權後/裝置恢復時下次 prepare 或 start 的 launch 會重試。
    /// 若使用者意圖仍是運行、且先前處於 failed（例：去設定開啟授權後
    /// 回來觸發 prepare），組裝成功即經有預算重啟恢復，不必停再啟
    /// （第5輪 P1：prepare 直達 launchLocked 繞過重啟預算/節流）。
    /// 系統中斷 latch 未逾期時不拆組/重組與系統對撞；逾期且仍想
    /// 運行時經 attemptRestartLocked 探測一次（latch 永不清防護）。
    /// 背景/inactive 僅在多工相機已啟用且支援時可經 prepare
    /// 維持/恢復（PiP），未啟用維持 fail-closed 不探測。
    func prepare() {
        // 呼叫當下捕捉世代：prepare 排隊期間若已 start() 換世代，
        // launch 交給 startLocked，不可在此先 launch 一次造成
        // 雙重 launch（首幀逾時閉包疊排、狀態互相覆寫）。
        let postedGeneration = currentIntent().generation
        queue.async { [weak self] in
            guard let self else { return }
            let intent = self.currentIntent()
            // 非前景且想運行：不探測/不 relaunch/不經 prepare
            // 恢復（inactive 空窗含授權已決後）；例外有二——
            // 授權未決定期間的 inactive（交授權回呼 launch
            // 閘門），以及多工相機已啟用且支援時的 PiP 背景
            // 維持/恢復。未想運行時的暖機組裝不
            // startRunning，照常。
            if intent.desired,
               self.appStateSnapshot() != .active,
               !self.multitaskingCameraAccessPermittedLocked(),
               !(self.appStateSnapshot() == .inactive
                 && AVCaptureDevice.authorizationStatus(for: .video)
                    == .notDetermined) {
                return
            }
            if self.systemInterrupted {
                guard intent.desired,
                      intent.generation == postedGeneration,
                      self.systemInterruptedRetryDueLocked()
                else { return }
                self.attemptRestartLocked(generation: intent.generation)
                return
            }
            let wasRunningOrStarting: Bool
            switch self.state {
            case .running, .starting: wasRunningOrStarting = true
            case .idle, .awaitingAuthorization, .interrupted, .failed:
                wasRunningOrStarting = false
            }
            let result = self.prepareLocked()
            guard result.ok else { return }
            if !intent.desired {
                // 暖機：回報目前 FOV 驗證狀態供上層預先降級判斷；
                // launch 後會以定版 format 再重讀重報。
                self.emitFieldOfViewStatusLocked(
                    self.evaluateFieldOfViewLocked(),
                    generation: intent.generation)
                return
            }
            guard intent.generation == postedGeneration else { return }
            if wasRunningOrStarting, result.rebuilt {
                // prepare 驗證發現組裝失效並拆組重建，串流已被
                // teardown 停掉：必須 relaunch，不可停在
                // running/starting 假狀態等 watchdog 才發現。
                self.launchLocked(generation: intent.generation)
            } else if case .failed = self.state,
                      AVCaptureDevice.authorizationStatus(for: .video)
                        == .authorized {
                self.attemptRestartLocked(generation: intent.generation)
            }
        }
    }

    func start() {
        let gen = setIntent(desired: true)
        // idle timer 跟隨真實狀態（第5輪 P1）：不在意圖成立時
        // 就持有（授權對話框/被拒期間不該永久亮屏），launch
        // 進 starting 時才持有，首幀驗證後維持，中斷/失敗釋放。
        queue.async { [weak self] in self?.startLocked(generation: gen) }
    }

    /// 上層 watchdog 呼叫：仍想運行但無發布時節流重啟（P1）。
    /// 不可繞授權/狀態機（第5輪 P1）：授權對話框期間或授權被拒
    /// 不啟動；awaitingAuthorization/starting（首幀期限未到）/
    /// 格式 episode 處理中/已排程冷卻時不疊加；failed/idle 只經
    /// attemptRestartLocked 的預算/節流/冷卻恢復，不先停串流
    /// 或重複 emit 洗版；系統中斷 latch 未逾期不硬闖，逾期
    /// 才有預算探測一次。合格幀仍新鮮（卡的是下游推論）不重啟。
    /// 背景/inactive 僅多工相機已啟用且支援時可重啟（PiP
    /// 維持/恢復），未啟用維持 fail-closed。
    func restartIfStalled() {
        let intent = currentIntent()
        guard intent.desired else { return }
        queue.async { [weak self] in
            guard let self, self.isCurrent(intent.generation) else { return }
            // watchdog 不在 inactive/background 重啟相機，
            // 唯一例外是多工相機已啟用且支援時的 PiP 背景
            // 維持/恢復（仍經 launchLocked 統一閘門）。
            guard self.appStateSnapshot() == .active
                    || self.multitaskingCameraAccessPermittedLocked()
            else { return }
            let gen = intent.generation
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                break
            case .notDetermined:
                // 對話框還開著：等使用者決定，不啟動、不重複請求。
                // 背景/inactive 不請求授權（對話框無法呈現）；
                // PiP 背景恢復以已授權為前提，未授權等回前景。
                if case .awaitingAuthorization = self.state { return }
                guard self.appStateSnapshot() == .active else { return }
                self.requestAuthorizationLocked(generation: gen)
                return
            default:
                let reason = "相機授權被拒絕，請到設定開啟後停止再重新啟動"
                if case .failed(let current) = self.state,
                   current == reason { return }
                self.state = .failed(reason)
                self.emit(interrupted: true, reason: reason, generation: gen)
                return
            }
            if case .awaitingAuthorization = self.state { return }
            // 格式 episode 有自己的寬限/拆組計時，watchdog 不疊加。
            if self.formatInterrupted || self.frameFormatRejected { return }
            // 已排程冷卻/延遲重啟：不疊加 watchdog 重啟。
            if self.restartScheduledGeneration == gen { return }
            // 系統中斷 latch 未逾期不硬闖；逾期交 attemptRestart
            // 探測（預算/退避在該路徑把關）。
            if self.systemInterrupted,
               !self.systemInterruptedRetryDueLocked() { return }
            // 幀還新鮮：相機沒卡，重啟只會製造中斷。
            if self.lastQualifiedFrameAge() < 0.7 { return }
            // 首幀期限（含慢裝置延長）未到：逾時閉包會處理。
            if self.awaitingFirstFrameGeneration == gen,
               self.uptimeNow() < self.firstFrameDeadlineUptime { return }
            let now = self.uptimeNow()
            guard now - self.lastWatchdogRestartUptime >= 5 else { return }
            switch self.state {
            case .starting:
                // starting 由首幀逾時閉包擁有；期限已過但閉包
                // 尚未跑（queue 忙）時也不疊加，等它處理。
                return
            case .failed, .idle:
                // 只經預算路徑恢復，不先停串流/emit。
                self.lastWatchdogRestartUptime = now
                self.attemptRestartLocked(generation: gen)
            case .running, .interrupted:
                // 預算已耗盡且冷卻未到：只確保冷卻排程存在，
                // 不停串流、不重複 emit failed 洗版上層。
                if self.restartBudgetExhaustedLocked() {
                    self.scheduleCooldownRestartLocked(generation: gen)
                    return
                }
                self.lastWatchdogRestartUptime = now
                // 先標中斷再停串流：DidStopRunning 通知看到非
                // running 狀態不重複 latch，旗標誠實反映空窗。
                let reason = "相機無新畫面，嘗試重啟中"
                self.state = .interrupted(reason)
                self.emit(interrupted: true, reason: reason, generation: gen)
                self.stopRunningExpectedLocked()
                self.attemptRestartLocked(generation: gen)
            case .awaitingAuthorization:
                return
            }
        }
    }

    /// 自家 stopRunning：先記 pending 預期停止，DidStopRunning
    /// 通知據此消耗辨識，不誤報非預期停止（queue 上呼叫）。
    /// 只在真的有在跑時記 pending，避免無通知可消耗的殘留
    /// pending 之後掩蓋真停止。真的停串流當下立即撤銷
    /// ready 驗證：靜默停止（set 切換/teardown/watchdog 等）
    /// 不可留 isReady=true 的假安全空窗；恢復一律經新
    /// launch epoch 等合格首幀重新驗證。
    private func stopRunningExpectedLocked() {
        guard session.isRunning else { return }
        invalidateFrameVerification()
        expectedStopPendingCount += 1
        expectedStopDeadlineUptime = uptimeNow() + 1.5
        session.stopRunning()
    }

    /// 停止偵測並清除多工相機意圖（明示語意）：stop 後
    /// isMultitaskingCameraAccessDesired 同步為 false，
    /// queue 上取消待執行合併切換、停串流後嘗試關閉實際
    /// 旗標；實際旗標仍 true 時以
    /// onMultitaskingCameraAccessChanged 回報 flagMismatch
    /// 矛盾，背景閘門因意圖已清 fail-closed，下次 launch
    /// 旗標不一致亦中斷降級。停止後要再背景續跑，須重新
    /// setMultitaskingCameraAccess(enabled: true)（可在
    /// start() 前呼叫），不沿用上一輪意圖。
    func stop() {
        let gen = setIntent(desired: false)
        invalidateFrameVerification()
        intentLock.lock()
        multitaskingDesiredMirror = false
        intentLock.unlock()
        restoreIdleTimer(generation: gen)
        queue.async { [weak self] in
            guard let self else { return }
            self.multitaskingRequestEpoch += 1
            let cancelledCompletions =
                self.pendingMultitaskingCompletions
            let hadPending = self.pendingMultitaskingEnabled != nil
            self.pendingMultitaskingEnabled = nil
            self.pendingMultitaskingBackgroundContinuation = false
            self.pendingMultitaskingCompletions = []
            self.pendingMultitaskingSupersededCount = 0
            self.setMultitaskingDesiredLocked(
                false, backgroundContinuation: false)
            self.state = .idle
            self.clearSystemInterruptedLocked(resetBackoff: true)
            self.lastFramePtsSeconds = nil
            self.runningSinceUptime = nil
            self.awaitingFirstFrameGeneration = nil
            self.firstFrameDeadlineUptime = -.infinity
            self.frameFormatRejected = false
            self.formatInterrupted = false
            self.formatFloorPtsSeconds = -.infinity
            self.formatEpisode += 1   // 作廢排程中的格式恢復
            self.restartScheduledGeneration = nil
            self.consecutiveFirstFrameTimeouts = 0
            let stoppedStreamOnStop = self.session.isRunning
            self.stopRunningExpectedLocked()
            // 意圖已清，實際旗標一併關閉（重試一次）；仍
            // true 為矛盾，通知上層且不假裝已停用。
            let actualAfterStop =
                self.applyMultitaskingFlagLocked(false)
            if hadPending || actualAfterStop.enabled {
                let status = self.makeMultitaskingStatusLocked(
                    requested: false,
                    stoppedStream: stoppedStreamOnStop,
                    coalesced: cancelledCompletions.count > 1,
                    reasonOverride: actualAfterStop.enabled
                        ? "已停止且多工意圖已清除，但實際旗標仍啟用，"
                            + "背景閘門已 fail-closed"
                        : "已停止，多工相機意圖已清除，待執行切換已取消")
                self.notifyMultitaskingStatusLocked(status)
                for completion in cancelledCompletions {
                    DispatchQueue.main.async { completion?(status) }
                }
            }
            self.emitReadinessLocked(ready: false, reason: nil,
                                     generation: gen)
            // 重置中斷旗標：切背景/手動停止後旗標不得殘留到下次啟動。
            // 引擎 isRunning 為 false 時 cameraReady 仍為 false，非假安全；
            // 若緊接著 start() 換了世代，這個 emit 會被 generation 檢查丟棄，
            // 由新世代 launch 的結果決定旗標。預覽此時凍結最後一幀，
            // previewFrozen 維持 true，上層不可解除遮罩冒充即時畫面。
            self.emit(interrupted: false, reason: nil, generation: gen,
                      previewFrozen: true)
        }
    }

    // MARK: - 預覽掛載（queue 上設定 connection，避免競態）

    /// 掛載預覽層（整合點，取代外部直接設 session/connection）：
    /// 主預覽與 PiP 預覽可同時掛載同一 session（registry
    /// 集合，weak 持有），在 camera queue 上 assign session
    /// 並逐層設定/驗證 preview connection 的旋轉 90°、
    /// 防手震關閉、未鏡像、scale/crop 1.0；completion 回報
    /// 該層驗證結果，false 時上層必須維持該層預覽遮罩
    /// （預覽幾何與偵測不一致不可冒充即時畫面）。重複
    /// attach 同一層只更新該層設定，不重複登錄、也不影響
    /// 其他層。launch/組裝/中斷恢復/前景背景轉場後會自動
    /// 逐層重套設定（系統可能重置 connection）。
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer,
                            completion: ((Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.prunePreviewLayersLocked()
            let key = ObjectIdentifier(layer)
            if self.previewLayers[key]?.layer !== layer {
                self.previewLayers[key] = WeakPreviewLayer(layer)
            }
            if layer.session !== self.session {
                layer.session = self.session
            }
            let verified = self.configurePreviewConnectionLocked(layer)
            self.publishPreviewConfigurationLocked()
            DispatchQueue.main.async { completion?(verified) }
        }
    }

    /// 卸載預覽層：只移除該層登錄並放開其 preview
    /// connection，其他層（主預覽/PiP）與 session 本身
    /// 不受影響（關閉 PiP 小窗不停偵測、不動主預覽）。
    func detachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        queue.async { [weak self] in
            guard let self else { return }
            self.previewLayers.removeValue(
                forKey: ObjectIdentifier(layer))
            self.prunePreviewLayersLocked()
            if layer.session === self.session {
                layer.session = nil
            }
            self.publishPreviewConfigurationLocked()
        }
    }

    /// 清除已被上層釋放的登錄項（queue）：weak layer 為 nil
    /// 者移除，免 ObjectIdentifier 重用時誤認新層、也免
    /// 驗證聚合被死層拖住。
    private func prunePreviewLayersLocked() {
        previewLayers = previewLayers.filter { $0.value.layer != nil }
        intentLock.lock()
        previewVerifiedMirror = previewVerifiedMirror.filter {
            previewLayers[$0.key] != nil
        }
        intentLock.unlock()
    }

    /// 發布預覽驗證聚合狀態（queue）：更新逐層/聚合鏡像，
    /// 經 onPreviewConfigurationChanged 通知上層。逐層幾何
    /// 驗證失敗只遮罩該層（主預覽看自己的 attach 結果、
    /// PiP 資格看 pipPreviewAttachVerified），絕不經
    /// onPreviewInterrupted 拖垮主預覽/cameraReady——PiP 層
    /// connection 尚未存在/驗證失敗時串流與主預覽仍即時，
    /// 全域 previewFrozen latch 會把 cameraReady 一併打死
    /// 且去重後無路徑解除（真機開 PiP 即凍結）。全域凍結
    /// 只由串流層事件（中斷/啟動中/停止）宣告；全部通過
    /// 且已有合格幀時在此解除，解除不受去重鍵阻擋（ready
    /// 當下重評估亦走此路，見 captureOutput 首幀路徑）。
    /// 去重鍵含世代/epoch/聚合/reason，只去重組態回呼，
    /// 同狀態反覆 configureAll 不洗版。
    @discardableResult
    private func publishPreviewConfigurationLocked()
        -> PreviewConfigurationStatus {
        prunePreviewLayersLocked()
        let live = Array(previewLayers.values)
        let verifiedCount = live.filter {
            $0.configurationVerified
        }.count
        let totalCount = live.count
        let allVerified = totalCount > 0
            && verifiedCount == totalCount
        let reason: String?
        if totalCount == 0 {
            reason = "尚未掛載預覽層"
        } else if allVerified {
            reason = nil
        } else {
            reason = "預覽幾何驗證失敗（\(verifiedCount)/\(totalCount) "
                + "層通過），預覽畫面已遮罩"
        }
        let status = PreviewConfigurationStatus(
            allVerified: allVerified, verifiedCount: verifiedCount,
            totalCount: totalCount, reason: reason)
        intentLock.lock()
        previewStatusMirror = status
        for box in live {
            if let layer = box.layer {
                previewVerifiedMirror[ObjectIdentifier(layer)] =
                    box.configurationVerified
            }
        }
        intentLock.unlock()
        let gen = currentIntent().generation
        // 解除遮罩先於去重判定：allVerified 當下尚未 ready
        // 時不解除（fail-closed，首幀前不冒充即時），ready
        // 後重評估（captureOutput 首幀/格式恢復呼叫本函式）
        // 即使組態鍵未變也必須解除，去重不可擋解除。
        if allVerified, isReady {
            emitPreviewFrozen(false, reason: nil, generation: gen)
        }
        let key = "\(gen)|\(launchEpoch)|\(allVerified)|"
            + "\(verifiedCount)|\(totalCount)|\(reason ?? "")"
        guard lastEmittedPreviewKey != key else { return status }
        // 鍵一律記錄（含遮罩副作用去重）；回呼後設定者經
        // replayState 補收（該處清鍵並直接回報現況）。
        lastEmittedPreviewKey = key
        guard onPreviewConfigurationChanged != nil else {
            return status
        }
        DispatchQueue.main.async { [weak self] in
            self?.onPreviewConfigurationChanged?(status)
        }
        return status
    }

    /// 逐層重套全部已登錄預覽 connection（queue）：launch/
    /// 中斷恢復/前景背景轉場後呼叫。結果一律經
    /// publishPreviewConfigurationLocked 回報上層（回呼+
    /// 公開狀態+逐層查詢），失敗同時遮罩預覽；回傳全部
    /// 驗證通過與否（無登錄層為 false）。
    @discardableResult
    private func configureAllPreviewConnectionsLocked() -> Bool {
        prunePreviewLayersLocked()
        for box in previewLayers.values {
            guard let layer = box.layer else { continue }
            configurePreviewConnectionLocked(layer)
        }
        return publishPreviewConfigurationLocked().allVerified
    }

    /// 設定並讀回驗證單一預覽層的 connection（queue），
    /// 結果記回該層登錄項。connection 尚不存在（session
    /// 未組裝）回 false，launch 後會重套；驗證語意與舊
    /// 單層版相同（旋轉 90°/防手震關/未鏡像/scale 1.0）。
    @discardableResult
    private func configurePreviewConnectionLocked(
        _ layer: AVCaptureVideoPreviewLayer) -> Bool {
        let box = previewLayers[ObjectIdentifier(layer)]
        guard let connection = layer.connection else {
            box?.configurationVerified = false
            intentLock.lock()
            previewVerifiedMirror[ObjectIdentifier(layer)] = false
            intentLock.unlock()
            return false
        }
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        if connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
        connection.automaticallyAdjustsVideoMirroring = false
        if connection.isVideoMirroringSupported {
            connection.isVideoMirrored = false
        }
        connection.videoScaleAndCropFactor = 1.0
        let verified = abs(connection.videoRotationAngle - 90) < 0.01
            && (!connection.isVideoStabilizationSupported
                || connection.preferredVideoStabilizationMode == .off)
            && !connection.isVideoMirrored
            && abs(connection.videoScaleAndCropFactor - 1.0) < 0.001
        box?.configurationVerified = verified
        intentLock.lock()
        previewVerifiedMirror[ObjectIdentifier(layer)] = verified
        intentLock.unlock()
        return verified
    }

    // MARK: - 狀態機轉移（queue 上）

    private func startLocked(generation gen: Int) {
        guard isCurrent(gen) else { return }   // 排隊期間已被 stop/新 start 取代
        // 手動 start 是明確恢復意圖：系統中斷閂鎖、舊排程、
        // 重啟預算與首幀逾時退避一併重置（手動恢復永遠可用）。
        clearSystemInterruptedLocked(resetBackoff: true)
        restartScheduledGeneration = nil
        restartAttempts = 0
        lastRestartUptime = -.infinity
        consecutiveFirstFrameTimeouts = 0
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            launchLocked(generation: gen)
        case .notDetermined:
            requestAuthorizationLocked(generation: gen)
        default:
            let reason = "相機授權被拒絕，請到設定開啟後停止再重新啟動"
            state = .failed(reason)
            emit(interrupted: true, reason: reason, generation: gen)
        }
    }

    /// 請求授權（queue）：已在等待時不重複請求（watchdog/重啟路徑
    /// 反覆呼叫不可疊對話框）；授予回呼以 generation 把關。
    private func requestAuthorizationLocked(generation gen: Int) {
        guard isCurrent(gen) else { return }
        if case .awaitingAuthorization = state { return }
        state = .awaitingAuthorization
        emit(interrupted: true, reason: "等待相機授權", generation: gen)
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self else { return }
            self.queue.async {
                self.authorizationResolvedLocked(granted: granted, generation: gen)
            }
        }
    }

    private func authorizationResolvedLocked(granted: Bool, generation gen: Int) {
        // 對話框期間按了停止（或已重新啟動）：授予也不開相機。
        guard isCurrent(gen) else { return }
        if granted {
            // 經 launchLocked 統一閘門（授權/系統中斷 latch/背景）：
            // 對話框期間若發生系統中斷，latch 未逾期不可硬闖，
            // 等 Ended/探測/手動重啟；launch 內含 prepare，
            // 不會跑空 session。
            launchLocked(generation: gen)
        } else {
            let reason = "相機授權被拒絕，請到設定開啟後停止再重新啟動"
            state = .failed(reason)
            emit(interrupted: true, reason: reason, generation: gen)
        }
    }

    // MARK: - 系統中斷 latch（退避探測，防永不清）

    /// latch 系統中斷（queue）：記錄單調起點，連續 latch 退避
    /// 10→20→40→60 秒。已 latch 時不刷新起點（反覆通知不可
    /// 把探測時刻一直往後推、變相永不清）。
    private func latchSystemInterruptedLocked() {
        guard !systemInterrupted else { return }
        systemInterrupted = true
        systemInterruptedSinceUptime = uptimeNow()
        consecutiveSystemLatches += 1
        systemInterruptedRetryDelay = min(
            60, 10 * pow(2.0, Double(consecutiveSystemLatches - 1)))
    }

    private func clearSystemInterruptedLocked(resetBackoff: Bool) {
        systemInterrupted = false
        systemInterruptedSinceUptime = -.infinity
        if resetBackoff {
            consecutiveSystemLatches = 0
            systemInterruptedRetryDelay = 10
        }
    }

    /// latch 是否已逾期可探測（queue）：Ended 遺失/runtime
    /// error 被占用無 Ended 時，逾期後允許有預算探測一次。
    private func systemInterruptedRetryDueLocked() -> Bool {
        systemInterrupted
            && uptimeNow() - systemInterruptedSinceUptime
                >= systemInterruptedRetryDelay
    }

    /// prepare → startRunning → 等合格首幀，才清除中斷旗標。
    /// 所有恢復路徑（首次啟動、授權授予、InterruptionEnded、runtime
    /// error 重啟、prepare 重試、watchdog）共用這一個出口，旗標清除
    /// 不再依賴某一種通知是否補發。
    /// 統一閘門（第5輪 P1 launch gate 一致化）：授權、系統中斷
    /// latch（未逾期不硬闖、逾期探測）、背景/inactive（僅多工
    /// 相機已啟用且支援時放行 PiP 維持/恢復，未啟用 fail-closed
    /// 拒絕）在此一處把關，任何路徑都不可繞過。手動 start/Ended
    /// 在呼叫前已清除 latch，屬明確恢復意圖。放行不保證系統
    /// 接受（PiP 未實際保住相機時仍會中斷），中斷誠實回報。
    /// 首幀前不假 ready：進 .starting、readiness 先 false、
    /// 預覽遮罩、idle timer 持有（防啟動中鎖屏殺串流）；
    /// emit(false)/解除遮罩/isReady 都等 captureOutput 收到
    /// 本 epoch、PTS 在 launch floor 之後、FOV 已驗證的合格幀。
    private func launchLocked(generation gen: Int) {
        guard isCurrent(gen) else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            requestAuthorizationLocked(generation: gen)
            return
        default:
            let reason = "相機授權被拒絕，請到設定開啟後停止再重新啟動"
            state = .failed(reason)
            emit(interrupted: true, reason: reason, generation: gen)
            return
        }
        // 背景/inactive 閘門：意圖已啟用、裝置支援、且旗標
        // 實際值讀回 true 三者皆備才放行 PiP 維持/恢復；
        // 意圖 true 但實際旗標 false（未生效/被重置/stop
        // 已清除）同樣 fail-closed 並明示矛盾，恢復須重新
        // setMultitaskingCameraAccess(true) 套用旗標觸發
        // relaunch，或回前景啟動，不以意圖冒充生效。
        let multitaskingPermitted =
            multitaskingCameraAccessPermittedLocked()
        let flagMismatchReason: String? =
            multitaskingCameraAccessDesired
                && !session.isMultitaskingCameraAccessEnabled
            ? "多工相機旗標未實際啟用，背景相機暫停，請重新啟用多工相機"
            : nil
        if isAppInBackground(), !multitaskingPermitted {
            latchSystemInterruptedLocked()
            let reason = flagMismatchReason ?? "App 在背景，相機暫停"
            state = .interrupted(reason)
            emit(interrupted: true, reason: reason, generation: gen)
            if flagMismatchReason != nil {
                notifyMultitaskingStatusLocked(
                    makeMultitaskingStatusLocked(requested: true))
            }
            return
        }
        if appStateSnapshot() == .inactive, !multitaskingPermitted {
            // inactive 空窗不 launch（鎖屏/來電/控制中心/
            // 回前景途中）；唯一例外是授權對話框剛決定的
            // awaitingAuthorization 狀態（對話框造成的
            // inactive 尚未轉回 active，授權已同意才走到
            // 此處——上方授權閘門已擋 notDetermined/拒絕）。
            // 例外不放行 background（上方已擋），且引擎
            // suspendForInactive 在授權已決後會立即暫停。
            // 多工已啟用時 inactive 轉場（PiP 進出）放行，
            // 系統若因來電/占用中斷，誠實回報 interrupted。
            if case .awaitingAuthorization = state {
                // 放行本次 launch，續行下方流程。
            } else {
                latchSystemInterruptedLocked()
                let reason = flagMismatchReason
                    ?? "App 不在前景，相機暫停"
                state = .interrupted(reason)
                emit(interrupted: true, reason: reason, generation: gen)
                if flagMismatchReason != nil {
                    notifyMultitaskingStatusLocked(
                        makeMultitaskingStatusLocked(requested: true))
                }
                return
            }
        }
        if systemInterrupted {
            if systemInterruptedRetryDueLocked() {
                // 探測：清 latch 試一次；仍被占用會由中斷通知/
                // runtime error 重新 latch 並拉長退避。
                clearSystemInterruptedLocked(resetBackoff: false)
            } else {
                let reason = "相機中斷中，等待系統釋放"
                if case .interrupted = state {
                    // 已是中斷狀態：只確保旗標/readiness 誠實，
                    // 不重複 emit 洗版。
                    emitReadinessLocked(ready: false, reason: reason,
                                        generation: gen)
                } else {
                    state = .interrupted(reason)
                    emit(interrupted: true, reason: reason, generation: gen)
                }
                return
            }
        }
        // 重複 launch 去重：同世代已在 starting 等首幀時，
        // 不重置 epoch/floor/逾時（舊版多路徑 launch 互相
        // 覆寫，逾時閉包以 generation 辨識會誤殺新 launch）。
        if case .starting = state,
           awaitingFirstFrameGeneration == gen {
            return
        }
        launchEpoch += 1
        let epoch = launchEpoch
        intentLock.lock()
        currentLaunchEpochMirror = epoch
        intentLock.unlock()
        state = .starting
        lastLaunchUptime = uptimeNow()
        lastFramePtsSeconds = nil   // 新 launch 的 PTS 基準重新起算
        runningSinceUptime = nil
        frameFormatRejected = false
        formatInterrupted = false
        formatFloorPtsSeconds = -.infinity
        formatEpisode += 1
        invalidateFrameVerification()
        // 首幀驗證前一律 not-ready + 預覽遮罩（含已在跑的
        // re-launch：中斷期間預覽已凍結，不可因 isRunning 解除）。
        emitReadinessLocked(ready: false, reason: "相機啟動中",
                            generation: gen)
        emitPreviewFrozen(true, reason: "相機啟動中", generation: gen)
        // starting 期間持有 idle timer：慢裝置啟動中自動鎖屏
        // 會殺掉串流；中斷/失敗 emit(true) 會釋放。
        disableIdleTimer(generation: gen)
        guard prepareLocked().ok else {
            awaitingFirstFrameGeneration = nil
            return   // 已設 failed 並回報
        }
        // PTS floor 在 startRunning 前一刻定版：prepare/teardown
        // 期間舊串流擷取的幀（PTS ≤ floor）之後送達也一律丟棄，
        // 只有 launch 後新擷取的幀可當首幀（第5輪 P0）。
        launchFloorPtsSeconds = hostNowSeconds()
        // 多工相機旗標在 startRunning 前套用意圖並讀回
        // （Apple 要求），已在運行中的 re-launch 亦然：實際
        // 旗標與意圖相符才可沿用運行中串流；不符時先停
        // 串流（撤銷 ready）再套用/讀回，不在運行中直接改
        // 旗標、也不沿用矛盾旗標續跑。套用後仍不符（啟用
        // 未生效/停用後實際仍 true）一律中斷降級並通知
        // flagMismatch，不 startRunning 硬闖；前景排程有
        // 預算恢復（意圖已修正/重試關閉），背景 latch 等
        // 回前景或重新啟用。
        let wantedMultitasking = multitaskingCameraAccessDesired
        let stoppedForFlagMismatch = session.isRunning
            && session.isMultitaskingCameraAccessEnabled
                != wantedMultitasking
        if session.isRunning,
           session.isMultitaskingCameraAccessEnabled
               != wantedMultitasking {
            stopRunningExpectedLocked()
        }
        if !session.isRunning {
            let actual = applyMultitaskingFlagLocked(
                wantedMultitasking)
            if actual.enabled != wantedMultitasking {
                if wantedMultitasking {
                    setMultitaskingDesiredLocked(
                        false, backgroundContinuation: false)
                }
                let reason = wantedMultitasking
                    ? "多工相機無法啟用（實際旗標未生效），相機暫停"
                    : "多工相機無法停用（實際旗標仍啟用），相機暫停"
                state = .interrupted(reason)
                awaitingFirstFrameGeneration = nil
                emit(interrupted: true, reason: reason,
                     generation: gen)
                notifyMultitaskingStatusLocked(
                    makeMultitaskingStatusLocked(
                        requested: wantedMultitasking,
                        stoppedStream: stoppedForFlagMismatch))
                if appStateSnapshot() == .active {
                    scheduleRestartLocked(generation: gen,
                                          after: 1.0)
                } else {
                    latchSystemInterruptedLocked()
                }
                return
            }
        } else {
            refreshMultitaskingMirrorLocked()
        }
        if !session.isRunning { session.startRunning() }
        guard session.isRunning else {
            awaitingFirstFrameGeneration = nil
            let reason = "相機啟動失敗，請停止後重新啟動"
            state = .failed(reason)
            emit(interrupted: true, reason: reason, generation: gen)
            return
        }
        // startRunning 後 format/connection 才定版：逐層重套
        // 全部 preview 設定（主預覽+PiP，中斷恢復亦經此路）、
        // 重讀並回報 FOV 驗證狀態（組裝前讀值時機錯誤）。
        configureAllPreviewConnectionsLocked()
        emitFieldOfViewStatusLocked(evaluateFieldOfViewLocked(),
                                    generation: gen)
        // 維持 .starting 等首幀；旗標/遮罩/readiness 由首幀清除。
        // FOV 目前 unknown（例：防手震 active 尚未切到 off）時
        // 幀不會被判合格，首幀逾時路徑會誠實降級/有預算重啟，
        // 不假裝 FOV 相符先給 ready。
        awaitingFirstFrameGeneration = gen
        scheduleFirstFrameTimeoutLocked(generation: gen, epoch: epoch,
                                        extended: false)
    }

    /// 首幀逾時（queue 排程）：門檻隨連續逾時放寬
    /// （3→5→8→12 秒），第一次到期先延長一倍等待而不重啟
    /// （慢裝置第一幀本來就慢，重啟只會重置管線永遠等不到；
    /// 延長期間 readiness 維持 false 誠實降級），延長後仍無
    /// 合格幀才停串流經 attemptRestartLocked 有預算重啟
    /// （預算耗盡進 failed+冷卻，不無限重啟死亡循環）。
    /// 閉包以 (generation, epoch) 辨識過期，同世代新 launch
    /// 不被舊逾時誤殺。
    private func scheduleFirstFrameTimeoutLocked(generation gen: Int,
                                                 epoch: Int,
                                                 extended: Bool) {
        let base: TimeInterval
        switch consecutiveFirstFrameTimeouts {
        case 0: base = 3
        case 1: base = 5
        case 2: base = 8
        default: base = 12
        }
        let wait = extended ? base : base
        firstFrameDeadlineUptime = uptimeNow() + wait
            + (extended ? 0 : base)   // watchdog 寬限含延長段
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.isCurrent(gen),
                  self.launchEpoch == epoch,
                  self.awaitingFirstFrameGeneration == gen else { return }
            // 格式異常路徑已在處理（寬限/拆組重啟），不疊加。
            if self.formatInterrupted { return }
            // 已進系統中斷/失敗/等待授權：逾時不可硬闖 launch
            // 與系統對撞；恢復走 Ended/探測/手動 start。
            guard case .starting = self.state,
                  !self.systemInterrupted else { return }
            if !extended, self.session.isRunning {
                // 慢裝置延長：串流在跑只是首幀未到（或 FOV
                // 驗證未過），再等一倍時間，不重啟重置管線。
                self.emitReadinessLocked(
                    ready: false,
                    reason: "相機啟動較慢，等待畫面中",
                    generation: gen)
                self.emitPreviewFrozen(true, reason: "相機啟動較慢",
                                       generation: gen)
                self.scheduleFirstFrameTimeoutLocked(
                    generation: gen, epoch: epoch, extended: true)
                return
            }
            self.awaitingFirstFrameGeneration = nil
            self.firstFrameDeadlineUptime = -.infinity
            self.consecutiveFirstFrameTimeouts += 1
            let fovUnknown: Bool
            if case .unknown = self.evaluateFieldOfViewLocked() {
                fovUnknown = true
            } else {
                fovUnknown = false
            }
            let reason = fovUnknown
                ? "視野角無法驗證（防手震/變焦狀態異常），警告暫停"
                : "相機無畫面，嘗試重啟中"
            self.state = .interrupted(reason)
            self.emit(interrupted: true, reason: reason, generation: gen)
            self.stopRunningExpectedLocked()
            self.attemptRestartLocked(generation: gen)
        }
    }

    /// 組裝 session；preset/輸出/旋轉/防手震/變焦/裝置身分
    /// 逐項驗證實際生效值，全部通過才 latch configured。
    /// 任一設定失敗整組回滾、設 failed 誠實回報，不靜默接受
    /// 被忽略的設定（舊 preset/側躺緩衝/防手震裁切/變焦後
    /// 幾何全錯卻宣稱在看）。失敗只在使用者意圖運行時回報
    /// 旗標（預組裝失敗不 latch 旗標）。
    /// 回傳 rebuilt 表示本次有拆組重建（串流可能已被停掉，
    /// 呼叫端在 running/starting 時必須 relaunch）。
    private func prepareLocked() -> (ok: Bool, rebuilt: Bool) {
        var rebuilt = false
        if configured {
            // configured 不可永久 latch——裝置斷線、系統/外部
            // 重置 preset/旋轉/防手震/變焦、format 變更後舊
            // 組裝已失效，沿用會跑出錯幾何/無幀卻宣稱在看。
            // 每次 launch 前驗證完整性，任一不符拆掉重組；
            // FOV 在 launch startRunning 後才重讀回報（定版時機）。
            if configuredAssemblyIsIntactLocked() {
                return (true, false)
            }
            teardownLocked()
            rebuilt = true
        }

        session.beginConfiguration()

        // preset：canSet 為 false 時直接賦值會被靜默忽略、session 停在
        // 舊 preset。先查 canSet、賦值後再驗證實際值。
        // 寬幅原生 preset；幾何以焦距換算（Geometry.swift）。
        guard session.canSetSessionPreset(.hd1280x720) else {
            session.commitConfiguration()
            failPrepareLocked("相機不支援 1280×720 解析度，無法啟動偵測")
            return (false, rebuilt)
        }
        session.sessionPreset = .hd1280x720
        guard session.sessionPreset == .hd1280x720 else {
            session.commitConfiguration()
            failPrepareLocked("相機解析度設定失敗（實際 \(session.sessionPreset.rawValue)），請停止後重新啟動")
            return (false, rebuilt)
        }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera,
                                                   for: .video, position: .back),
              device.position == .back,
              device.deviceType == .builtInWideAngleCamera,
              device.isConnected, device.hasMediaType(.video) else {
            session.commitConfiguration()
            failPrepareLocked("找不到後鏡頭，無法啟動偵測")
            return (false, rebuilt)
        }
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            session.commitConfiguration()
            failPrepareLocked("相機輸入建立失敗：\(error.localizedDescription)")
            return (false, rebuilt)
        }
        // FOV 不在此讀：preset 尚未套用到裝置，activeFormat
        // 還是預設 format，讀到的不是 720p 的 FOV。launch
        // startRunning 後才重讀回報（commit 後重讀見下）。
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            failPrepareLocked("相機輸入無法加入，請停止後重新啟動")
            return (false, rebuilt)
        }
        session.addInput(input)

        // 回滾已加入的 input/output 並回報，不留半組裝 session：
        // 跑著卻永遠無幀/格式錯誤的 session 比明確 failed 更危險
        // （isRunning 真、旗標被清）。
        func rollbackAndFail(_ reason: String,
                             removeOutput: Bool) -> (ok: Bool, rebuilt: Bool) {
            if removeOutput { self.session.removeOutput(self.output) }
            self.session.removeInput(input)
            self.session.commitConfiguration()
            self.failPrepareLocked(reason)
            return (false, rebuilt)
        }

        // 裝置設定（第5輪 P1 防手震/變焦影響 FOV）：變焦鎖 1.0、
        // 關自動 HDR（HDR 切換可能換 format/FOV）。鎖裝置設定
        // 後逐項讀回驗證；無法驗證就整組失敗誠實降級，
        // 不以未知 FOV 繼續組裝假裝相符。
        do {
            try device.lockForConfiguration()
            if device.isRampingVideoZoom {
                device.cancelVideoZoomRamp()
            }
            if device.minAvailableVideoZoomFactor <= 1.0,
               device.maxAvailableVideoZoomFactor >= 1.0 {
                device.videoZoomFactor = 1.0
            }
            device.automaticallyAdjustsVideoHDREnabled = false
            if device.activeFormat.isVideoHDRSupported {
                device.isVideoHDREnabled = false
            }
            // 鎖 30fps：未鎖時低光自動降幀率（曝光拉長），
            // 偵測/雲端 slot 排程被拖低且抖動；Howard 目標
            // 固定 30 不降速。format 不支援 30 時不硬設。
            let supports30 = device.activeFormat
                .videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
                }
            if supports30 {
                let fd = CMTime(value: 1, timescale: 30)
                device.activeVideoMinFrameDuration = fd
                device.activeVideoMaxFrameDuration = fd
            }
            device.unlockForConfiguration()
        } catch {
            return rollbackAndFail(
                "相機裝置設定失敗，視野角無法驗證：\(error.localizedDescription)",
                removeOutput: false)
        }
        guard abs(device.videoZoomFactor - 1.0) < 0.001,
              !device.isRampingVideoZoom,
              !device.automaticallyAdjustsVideoHDREnabled,
              !device.activeFormat.isVideoHDRSupported
                || !device.isVideoHDREnabled else {
            return rollbackAndFail(
                "相機變焦/HDR 狀態無法驗證，視野角未知，警告暫停",
                removeOutput: false)
        }

        // 輸出像素格式先驗證支援再設定：不支援的格式被靜默接受後
        // 可能永遠無幀，或幀格式與偵測器假設不符。
        guard output.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_32BGRA) else {
            return rollbackAndFail("相機不支援 BGRA 幀格式，無法啟動偵測",
                                   removeOutput: false)
        }
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            return rollbackAndFail("相機輸出無法加入，請停止後重新啟動",
                                   removeOutput: false)
        }
        session.addOutput(output)

        // 設定後驗證實際生效值：像素格式、delegate 與 callback queue。
        let appliedFormat = (output.videoSettings[kCVPixelBufferPixelFormatTypeKey as String]
            as? NSNumber)?.uint32Value
        guard appliedFormat == kCVPixelFormatType_32BGRA,
              output.sampleBufferDelegate != nil,
              output.sampleBufferCallbackQueue === queue else {
            return rollbackAndFail("相機輸出設定未生效，請停止後重新啟動",
                                   removeOutput: true)
        }

        // 直立握持旋轉 90° + 防手震關閉 + 未鏡像 + scale/crop
        // 1.0：任一不符緩衝幾何（720×1280 直向、FOV）全錯，
        // 不可靜默繼續組裝。防手震裁切會縮小有效 FOV，
        // preferred 必須 off，active 在 launch/逐幀再驗。
        guard let connection = output.connection(with: .video) else {
            return rollbackAndFail("相機輸出連接不存在，請停止後重新啟動",
                                   removeOutput: true)
        }
        guard connection.isVideoRotationAngleSupported(90) else {
            return rollbackAndFail("相機不支援直立旋轉，無法啟動偵測",
                                   removeOutput: true)
        }
        connection.videoRotationAngle = 90
        if connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
        connection.automaticallyAdjustsVideoMirroring = false
        if connection.isVideoMirroringSupported {
            connection.isVideoMirrored = false
        }
        connection.videoScaleAndCropFactor = 1.0
        guard abs(connection.videoRotationAngle - 90) < 0.01,
              !connection.isVideoStabilizationSupported
                || connection.preferredVideoStabilizationMode == .off,
              !connection.isVideoMirrored,
              abs(connection.videoScaleAndCropFactor - 1.0) < 0.001 else {
            return rollbackAndFail(
                "相機旋轉/防手震/鏡像設定未生效，視野角未知，警告暫停",
                removeOutput: true)
        }
        session.commitConfiguration()

        guard session.inputs.count == 1,
              (session.inputs.first as? AVCaptureDeviceInput)?.device.uniqueID
                == device.uniqueID,
              session.outputs.contains(output),
              session.sessionPreset == .hd1280x720 else {
            teardownLocked()
            failPrepareLocked("相機組裝不完整，請停止後重新啟動")
            return (false, true)
        }
        configured = true
        configuredDeviceUniqueID = device.uniqueID
        // commit 後重讀 FOV 狀態存鏡像（activeFormat 已套用
        // preset）；回報時機由呼叫端決定：暖機 prepare 立即
        // 回報，launch 在 startRunning 後以定版狀態回報，
        // 避免 commit 前的暫時 unknown/舊值洗版上層。
        storeFieldOfViewStatusLocked(evaluateFieldOfViewLocked())
        return (true, rebuilt)
    }

    /// 已組裝 session 完整性驗證（queue）：裝置身分（uniqueID+
    /// position+type）仍連接、preset/輸出格式/旋轉/防手震
    /// preferred/鏡像/scale/變焦/HDR/delegate 仍為預期值。
    /// 任一不符回 false 由 prepareLocked 拆組重建，不沿用
    /// 失效組裝。不驗 connection.isActive：session 未跑時
    /// 本來就 inactive，舊版因此每次 launch 都拆組重建
    /// （慢裝置啟動更慢、首幀更晚）；active 改在 launch
    /// startRunning 後與逐幀 FOV 驗證把關。
    private func configuredAssemblyIsIntactLocked() -> Bool {
        guard session.sessionPreset == .hd1280x720,
              session.outputs.contains(output),
              session.inputs.count == 1,
              let input = session.inputs.first as? AVCaptureDeviceInput,
              let expectedID = configuredDeviceUniqueID,
              input.device.uniqueID == expectedID,
              input.device.isConnected,
              input.device.hasMediaType(.video),
              input.device.position == .back,
              input.device.deviceType == .builtInWideAngleCamera,
              abs(input.device.videoZoomFactor - 1.0) < 0.001,
              !input.device.isRampingVideoZoom,
              !input.device.automaticallyAdjustsVideoHDREnabled,
              output.sampleBufferDelegate != nil,
              output.sampleBufferCallbackQueue === queue,
              let connection = output.connection(with: .video),
              connection.isEnabled,
              abs(connection.videoRotationAngle - 90) < 0.01,
              !connection.isVideoStabilizationSupported
                || connection.preferredVideoStabilizationMode == .off,
              !connection.isVideoMirrored,
              abs(connection.videoScaleAndCropFactor - 1.0) < 0.001
        else { return false }
        let appliedFormat = (output.videoSettings[
            kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
        return appliedFormat == kCVPixelFormatType_32BGRA
    }

    /// FOV 驗證（queue）：裝置身分、變焦 1.0、防手震
    /// preferred+active 皆 off（不支援防手震 = 無裁切，
    /// 視為 off）、scale/crop 1.0、未鏡像、旋轉 90°、
    /// activeFormat 1280×720 與 videoFieldOfView 合理，
    /// 全部通過才 verified；任一不過回 unknown(原因)，
    /// 上層必須降級，本類別也不交付合格幀。
    private func evaluateFieldOfViewLocked() -> FieldOfViewStatus {
        guard session.inputs.count == 1,
              let input = session.inputs.first as? AVCaptureDeviceInput
        else { return .unknown("相機輸入不存在，視野角未知") }
        let device = input.device
        guard let expectedID = configuredDeviceUniqueID,
              device.uniqueID == expectedID,
              device.position == .back,
              device.deviceType == .builtInWideAngleCamera,
              device.isConnected else {
            return .unknown("鏡頭裝置身分未驗證，視野角未知")
        }
        guard abs(device.videoZoomFactor - 1.0) < 0.001,
              !device.isRampingVideoZoom else {
            return .unknown("相機變焦未驗證，視野角未知")
        }
        guard let connection = output.connection(with: .video),
              connection.isEnabled else {
            return .unknown("相機輸出連接未驗證，視野角未知")
        }
        if connection.isVideoStabilizationSupported {
            guard connection.preferredVideoStabilizationMode == .off,
                  connection.activeVideoStabilizationMode == .off else {
                return .unknown("防手震未關閉，視野角未知")
            }
        }
        guard abs(connection.videoScaleAndCropFactor - 1.0) < 0.001,
              !connection.isVideoMirrored,
              abs(connection.videoRotationAngle - 90) < 0.01 else {
            return .unknown("畫面裁切/鏡像/旋轉未驗證，視野角未知")
        }
        let dims = CMVideoFormatDescriptionGetDimensions(
            device.activeFormat.formatDescription)
        guard dims.width == 1280, dims.height == 720 else {
            return .unknown("鏡頭格式尺寸異常，視野角未知")
        }
        let fov = Double(device.activeFormat.videoFieldOfView)
        guard fov > 10, fov < 170 else {
            return .unknown("鏡頭視野角讀值異常")
        }
        return .verified(fov)
    }

    private func storeFieldOfViewStatusLocked(_ status: FieldOfViewStatus) {
        intentLock.lock()
        fieldOfViewStatusMirror = status
        intentLock.unlock()
    }

    /// FOV 狀態回報（queue 讀、主執行緒回呼）：去重鍵含
    /// generation+launchEpoch+狀態，同值換世代/epoch 重報；
    /// 兩個回呼都未設定時不記去重，之後 replayState 補收。
    /// unknown 一律回報（含從未 verified 過），上層清舊值
    /// 並降級，不可把 nil 當相符。回呼前比對 generation，
    /// 舊世代遲到回報不覆蓋新組裝。
    private func emitFieldOfViewStatusLocked(_ status: FieldOfViewStatus,
                                             generation gen: Int) {
        storeFieldOfViewStatusLocked(status)
        let key: String
        switch status {
        case .verified(let fov):
            key = "\(gen)|\(launchEpoch)|verified|\(Int((fov * 10).rounded()))"
        case .unknown(let reason):
            key = "\(gen)|\(launchEpoch)|unknown|\(reason)"
        }
        guard lastEmittedFovKey != key else { return }
        guard onFieldOfView != nil || onFieldOfViewStatus != nil else {
            return
        }
        lastEmittedFovKey = key
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentIntent().generation == gen else { return }
            self.onFieldOfViewStatus?(status)
            switch status {
            case .verified(let fov): self.onFieldOfView?(fov)
            case .unknown: self.onFieldOfView?(nil)
            }
        }
    }

    /// FOV 失效回報（queue）：拆組/組裝失敗時通知上層清舊值
    /// 並降級；不因從未 verified 過就省略（nil 未知狀態
    /// 本身就是降級訊號）。
    private func emitFieldOfViewInvalidatedLocked(reason: String) {
        emitFieldOfViewStatusLocked(.unknown(reason),
                                    generation: currentIntent().generation)
    }

    private func failPrepareLocked(_ reason: String) {
        emitFieldOfViewInvalidatedLocked(reason: reason)
        configured = false
        configuredDeviceUniqueID = nil
        state = .failed(reason)
        let intent = currentIntent()
        if intent.desired {
            emit(interrupted: true, reason: reason, generation: intent.generation)
        } else {
            emitReadinessLocked(ready: false, reason: reason,
                                generation: intent.generation)
        }
    }

    /// 拆掉組裝（media services reset / 裝置斷線後 input 可能已失效），
    /// 下次 prepareLocked 重新抓裝置組裝。拆組同時撤銷 ready
    /// 驗證、回報 FOV unknown、作廢格式 episode 與首幀等待，
    /// 舊組裝的幀/閉包不可作用到新組裝。
    private func teardownLocked() {
        stopRunningExpectedLocked()
        lastFramePtsSeconds = nil
        runningSinceUptime = nil
        awaitingFirstFrameGeneration = nil
        firstFrameDeadlineUptime = -.infinity
        frameFormatRejected = false
        formatInterrupted = false
        formatFloorPtsSeconds = -.infinity
        formatEpisode += 1
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.commitConfiguration()
        // 拆組後全部預覽 connection 失效：驗證旗標一併清掉，
        // 重組 launch 後逐層重套才恢復，不沿用舊驗證假裝
        // 主預覽/PiP 幾何仍正確。登錄本身保留（層仍掛著
        // session，重組後 connection 自動重建）。
        prunePreviewLayersLocked()
        previewLayers.values.forEach {
            $0.configurationVerified = false
        }
        publishPreviewConfigurationLocked()
        configured = false
        configuredDeviceUniqueID = nil
        emitFieldOfViewInvalidatedLocked(reason: "相機重新組裝中，視野角未知")
        invalidateFrameVerification()
    }

    // MARK: - 中斷通知（fail-closed：中斷 = 不可宣稱安全）
    //
    // 通知世代（第5輪 P1）：AVFoundation 通知不帶 launch 身分，
    // session 物件又重用，舊 launch 的通知可能在新 launch 後
    // 才送達。送達當下同步捕捉 (generation, host time, uptime)，
    // queue 處理時比對：世代已換丟棄；通知送達後已有合格幀
    // （PTS 在送達時刻之後）代表串流在通知後仍活著，屬舊
    // 通知丟棄；Ended 早於目前 latch 起點屬舊 Ended 丟棄，
    // 不可清掉新 latch。首幀前送達的舊通知無法完全辨識，
    // 靠 latch 退避探測與 Ended 恢復，不永久卡死。

    @objc private func sessionInterrupted(_ note: Notification) {
        let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int)
            .flatMap { AVCaptureSession.InterruptionReason(rawValue: $0) }
        let postedGeneration = currentIntent().generation
        let postedHostSeconds = hostNowSeconds()
        queue.async { [weak self] in
            guard let self else { return }
            let intent = self.currentIntent()
            // 已停止（含切背景 suspend）或世代已換：不 latch 旗標。
            guard intent.desired,
                  intent.generation == postedGeneration else { return }
            // 通知送達後仍有合格幀：舊 launch 的遲到通知，
            // 不可 latch 到活著的新串流。
            if case .running = self.state,
               self.lastQualifiedFramePts() > postedHostSeconds {
                return
            }
            // 多工相機已啟用仍收到中斷（來電/其他 App 占用/
            // PiP 未實際保住相機/系統壓力）：誠實回報
            // interrupted 並撤銷 ready，不因 PiP 意圖假裝
            // 續跑；恢復走 InterruptionEnded launch（背景
            // 經多工閘門放行）並重套全部 preview connection。
            let text: String
            switch reason {
            case .videoDeviceInUseByAnotherClient:
                text = "相機被其他 App 使用中"
            case .audioDeviceInUseByAnotherClient:
                text = "音訊裝置被其他 App 使用中，相機中斷"
            case .videoDeviceNotAvailableInBackground:
                text = "App 在背景，相機暫停"
            case .videoDeviceNotAvailableWithMultipleForegroundApps:
                text = "多工畫面下相機不可用"
            case .videoDeviceNotAvailableDueToSystemPressure:
                text = "系統壓力過高，相機暫停"
            default:
                text = "相機中斷（\(String(describing: reason))）"
            }
            // 已 failed/等待授權時不覆寫狀態：覆寫成 interrupted
            // 會讓 Ended 誤 launch（授權被拒也硬闖）或掩蓋真
            // 失敗原因。只 latch 系統中斷擋自動重啟，Ended 清
            // latch 後維持原狀態路徑；上層已是 notReady。
            switch self.state {
            case .failed, .awaitingAuthorization:
                self.latchSystemInterruptedLocked()
                self.invalidateFrameVerification()
                return
            case .idle, .starting, .running, .interrupted:
                break
            }
            // 系統中斷取代格式異常 episode：作廢排程中的拆組恢復，
            // 不可在系統中斷期間拆組重啟硬闖；首幀等待一併作廢，
            // 恢復 launch 會重新武裝（epoch+floor）。
            self.latchSystemInterruptedLocked()
            self.frameFormatRejected = false
            self.formatInterrupted = false
            self.formatFloorPtsSeconds = -.infinity
            self.formatEpisode += 1
            self.awaitingFirstFrameGeneration = nil
            self.firstFrameDeadlineUptime = -.infinity
            self.runningSinceUptime = nil
            self.state = .interrupted(text)
            self.emit(interrupted: true, reason: text, generation: intent.generation)
        }
    }

    @objc private func sessionInterruptionEnded(_ note: Notification) {
        let postedGeneration = currentIntent().generation
        let postedUptime = uptimeNow()
        queue.async { [weak self] in
            guard let self else { return }
            let intent = self.currentIntent()
            // 只在「仍想運行、同世代」時恢復：停止後補發或舊
            // 世代的 Ended 不得把相機自己打開/干擾新 session。
            guard intent.desired,
                  intent.generation == postedGeneration else { return }
            // Ended 送達早於目前 latch 起點：舊中斷的 Ended，
            // 不可清掉新 latch 或誤 launch。
            if self.systemInterrupted,
               postedUptime < self.systemInterruptedSinceUptime {
                return
            }
            // 系統中斷 latch 一律清除：中斷期間狀態可能已轉
            // failed/awaitingAuthorization，只在 interrupted
            // 才清會讓 latch 永久殘留。launch 只在確實
            // interrupted 時，其餘狀態維持原路徑（failed 等
            // prepare/watchdog 預算恢復、授權等回呼）。
            let wasInterrupted: Bool
            if case .interrupted = self.state {
                wasInterrupted = true
            } else {
                wasInterrupted = false
            }
            self.clearSystemInterruptedLocked(resetBackoff: true)
            guard wasInterrupted else {
                // 非 interrupted 狀態（failed/授權等）不 launch，
                // 但中斷期間系統可能已重置 preview connection，
                // 恢復時逐層重套（主預覽+PiP），不沿用漂移幾何。
                self.configureAllPreviewConnectionsLocked()
                return
            }
            // 恢復 launch 在 startRunning 後逐層重套全部
            // preview connection 並等合格首幀才清中斷旗標；
            // 背景 PiP 恢復同經 launchLocked 多工閘門。
            // 中斷快速 flap 時不緊迴圈 launch：距上次 launch
            // 不足 1 秒交有預算/節流的 attemptRestart。
            if self.uptimeNow() - self.lastLaunchUptime < 1.0 {
                self.scheduleRestartLocked(generation: intent.generation,
                                           after: 1.0)
            } else {
                self.launchLocked(generation: intent.generation)
            }
        }
    }

    /// session 非預期停止（無中斷/錯誤通知的路徑）：預覽凍結
    /// 最後一幀、偵測無新幀，立即通知上層遮罩並降級，不等
    /// watchdog 才發現。自家 stopRunning 以 pending 計數消耗
    /// 辨識；消耗時若狀態是 starting/running，0.6 秒後複查
    /// 是否真的沒跑（真停止被預期窗掩蓋的防護），仍沒跑就
    /// 誠實回報並有預算重啟。真停止直接回報+有預算重啟
    /// （系統中斷/背景由 launch 閘門擋下，不硬闖）。
    @objc private func sessionDidStopRunning(_ note: Notification) {
        let postedGeneration = currentIntent().generation
        queue.async { [weak self] in
            guard let self else { return }
            let intent = self.currentIntent()
            guard intent.desired,
                  intent.generation == postedGeneration else { return }
            if self.session.isRunning {
                // 已重新跑起來：此通知屬先前的自家停止，消耗
                // 一個 pending，避免殘留掩蓋之後的真停止。
                if self.expectedStopPendingCount > 0 {
                    self.expectedStopPendingCount -= 1
                }
                return
            }
            // 串流確實已停（靜默停止）：不論預期與否立即撤銷
            // ready 並遮罩預覽，複查/重啟完成前不留假 ready。
            self.invalidateFrameVerification()
            self.emitReadinessLocked(
                ready: false, reason: "相機串流已停止",
                generation: intent.generation)
            self.emitPreviewFrozen(
                true, reason: "相機串流已停止",
                generation: intent.generation)
            let now = self.uptimeNow()
            if self.expectedStopPendingCount > 0,
               now <= self.expectedStopDeadlineUptime {
                self.expectedStopPendingCount -= 1
                // 狀態宣稱在跑/啟動中卻沒跑：可能是真停止被
                // 預期停止掩蓋，排複查而非直接放行。
                switch self.state {
                case .running, .starting:
                    let epoch = self.launchEpoch
                    let gen = intent.generation
                    self.queue.asyncAfter(deadline: .now() + 0.6) {
                        [weak self] in
                        guard let self, self.isCurrent(gen),
                              self.launchEpoch == epoch else { return }
                        // 已以合格幀重新驗證（starting 首幀）才放行；
                        // running 但驗證已被靜默停止撤銷、或仍未跑，
                        // 都須中斷並經新 epoch 重啟重新驗證，不沿用
                        // 無驗證的 running 假狀態。
                        if self.isReady { return }
                        if case .starting = self.state,
                           self.session.isRunning { return }
                        switch self.state {
                        case .running, .starting:
                            let reason = "相機串流已停止，預覽畫面凍結，嘗試重啟中"
                            self.awaitingFirstFrameGeneration = nil
                            self.runningSinceUptime = nil
                            self.state = .interrupted(reason)
                            self.emit(interrupted: true, reason: reason,
                                      generation: gen)
                            self.stopRunningExpectedLocked()
                            self.attemptRestartLocked(generation: gen)
                        case .idle, .awaitingAuthorization,
                             .interrupted, .failed:
                            return
                        }
                    }
                case .idle, .awaitingAuthorization, .interrupted, .failed:
                    break   // 自家停止的預期狀態，不誤報
                }
                return
            }
            // pending 已過期：清掉殘留，之後的停止一律當真停止。
            self.expectedStopPendingCount = 0
            switch self.state {
            case .running, .starting:
                let reason = "相機串流已停止，預覽畫面凍結，嘗試重啟中"
                self.awaitingFirstFrameGeneration = nil
                self.firstFrameDeadlineUptime = -.infinity
                self.runningSinceUptime = nil
                self.state = .interrupted(reason)
                self.emit(interrupted: true, reason: reason,
                          generation: intent.generation)
                if !self.systemInterrupted {
                    self.attemptRestartLocked(generation: intent.generation)
                }
            case .idle, .awaitingAuthorization, .interrupted, .failed:
                return   // 已有其他路徑回報/處理，不重複 latch
            }
        }
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
        let postedGeneration = currentIntent().generation
        let postedHostSeconds = hostNowSeconds()
        queue.async { [weak self] in
            guard let self else { return }
            let intent = self.currentIntent()
            guard intent.desired,
                  intent.generation == postedGeneration
            else { return }   // 已停止/世代已換：不 latch、不重啟
            // 錯誤送達後仍有合格幀：舊 launch 的遲到錯誤，
            // 不可拆組/重啟活著的新串流。
            if case .running = self.state,
               self.lastQualifiedFramePts() > postedHostSeconds {
                return
            }
            let gen = intent.generation
            // runtime error 取代格式異常 episode，避免兩路徑疊拆組。
            self.frameFormatRejected = false
            self.formatInterrupted = false
            self.formatFloorPtsSeconds = -.infinity
            self.formatEpisode += 1
            self.awaitingFirstFrameGeneration = nil
            self.firstFrameDeadlineUptime = -.infinity
            self.runningSinceUptime = nil
            switch error?.code {
            case .applicationIsNotAuthorizedToUseDevice, .applicationIsNotAuthorized:
                // 授權問題重啟無用：failed 誠實回報，去設定開啟後
                // 停止再啟動（或 prepare 重試）即可恢復。
                let reason = "相機授權被拒絕，請到設定開啟後停止再重新啟動"
                self.clearSystemInterruptedLocked(resetBackoff: false)
                self.state = .failed(reason)
                self.emit(interrupted: true, reason: reason, generation: gen)
            case .deviceIsNotAvailableInBackground:
                // 背景相機被系統拒絕（未啟用多工，或已啟用但
                // PiP 未實際保住相機）：誠實 latch 中斷。未啟用
                // 時逾期探測被 launch 背景閘門擋下重 latch；
                // 已啟用時逾期探測/Ended 可經多工閘門恢復。
                let reason = "App 在背景，相機暫停"
                self.latchSystemInterruptedLocked()
                self.state = .interrupted(reason)
                self.emit(interrupted: true, reason: reason, generation: gen)
            case .deviceInUseByAnotherApplication, .deviceAlreadyUsedByAnotherSession,
                 .deviceLockedForConfigurationByAnotherProcess:
                // 被占用：不硬搶、不緊迴圈重試。此路徑不會補發
                // InterruptionEnded，靠 latch 退避逾期後 watchdog/
                // prepare 有預算探測，或使用者停止再啟動。
                let reason = "相機被其他 App 使用中，等待釋放或停止後重新啟動"
                self.latchSystemInterruptedLocked()
                self.state = .interrupted(reason)
                self.emit(interrupted: true, reason: reason, generation: gen)
            case .mediaServicesWereReset, .deviceWasDisconnected, .deviceNotConnected:
                // 系統媒體服務重置/裝置斷線：舊 input 可能失效，
                // 拆掉重組再重啟（Apple AVCam 對 mediaServicesWereReset
                // 的標準恢復路徑），次數有上限。
                let reason = "相機錯誤，嘗試重啟中"
                self.clearSystemInterruptedLocked(resetBackoff: false)
                self.state = .interrupted(reason)
                self.emit(interrupted: true, reason: reason, generation: gen)
                self.teardownLocked()
                self.attemptRestartLocked(generation: gen)
            default:
                // 其他/未知錯誤：先停再啟一次（有上限），失敗維持
                // not-ready 並給手動恢復路徑，不靜默假裝恢復。
                let reason = "相機錯誤，嘗試重啟中"
                self.clearSystemInterruptedLocked(resetBackoff: false)
                self.state = .interrupted(reason)
                self.emit(interrupted: true, reason: reason, generation: gen)
                self.stopRunningExpectedLocked()
                self.attemptRestartLocked(generation: gen)
            }
        }
    }

    // MARK: - 有上限自動重啟（節流/預算/冷卻）

    /// 重啟預算是否已耗盡（queue，單調時鐘）：30 秒窗內
    /// 已用滿 3 次。窗過期視為未耗盡（attemptRestart 重置計數）。
    private func restartBudgetExhaustedLocked() -> Bool {
        restartAttempts >= 3
            && uptimeNow() - lastRestartUptime <= 30
    }

    /// 預算耗盡時確保冷卻重試已排程（queue）：窗過期自動再試，
    /// 不永久卡死；latch 保證同時只排一個。不 emit、不停串流，
    /// 供 watchdog 在已降級狀態下呼叫不洗版。
    private func scheduleCooldownRestartLocked(generation gen: Int) {
        let delay = max(1, 31 - (uptimeNow() - lastRestartUptime))
        scheduleRestartLocked(generation: gen, after: delay)
    }

    /// 有上限的自動重啟：30 秒窗內最多 3 次、間隔退避
    /// 1/2/4 秒（多路徑同時觸發不瞬間燒光預算）；launch 同步
    /// 失敗排下一次。預算耗盡不永久卡死：誠實 failed 之外
    /// 排冷卻後重試，latch 保證同時只排一個。世代變更即
    /// 取消排程。成功 launch 本身不重置預算（避免「啟動→
    /// 立刻錯誤」迴圈）；合格幀穩定流動滿 15 秒才重置。
    /// 系統中斷 latch 未逾期一律擋下，逾期探測一次。
    private func attemptRestartLocked(generation gen: Int) {
        guard isCurrent(gen) else { return }
        if systemInterrupted {
            guard systemInterruptedRetryDueLocked() else { return }
            clearSystemInterruptedLocked(resetBackoff: false)
        }
        if case .awaitingAuthorization = state { return }
        if case .starting = state,
           awaitingFirstFrameGeneration == gen { return }
        // 未授權不進重啟迴圈：交 launchLocked 授權閘門誠實
        // 回報/請求授權，不排冷卻重試反覆撞被拒的授權。
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        else {
            launchLocked(generation: gen)
            return
        }
        let now = uptimeNow()
        if now - lastRestartUptime > 30 { restartAttempts = 0 }
        guard restartAttempts < 3 else {
            let reason = "相機錯誤，自動恢復等待中，請停止後重新啟動或稍候"
            if case .failed(let current) = state, current == reason {
                // 已是同一 failed：只確保冷卻排程，不重複 emit。
            } else {
                state = .failed(reason)
                emit(interrupted: true, reason: reason, generation: gen)
            }
            scheduleCooldownRestartLocked(generation: gen)
            return
        }
        // 節流退避：距上次重啟不足間隔，延遲到滿間隔再試
        // （不燒預算）。間隔隨已用次數 1→2→4 秒。
        let minInterval = pow(2.0, Double(restartAttempts))
        let sinceLast = now - lastRestartUptime
        if restartAttempts > 0, sinceLast < minInterval {
            scheduleRestartLocked(generation: gen,
                                  after: minInterval - sinceLast)
            return
        }
        restartAttempts += 1
        lastRestartUptime = now
        launchLocked(generation: gen)
        if case .failed = state {
            // launch 同步失敗：排下一次（預算/節流在入口把關；
            // 預算已耗盡時入口會轉冷卻排程，不永久放棄）。
            scheduleRestartLocked(generation: gen, after: 1.0)
        }
    }

    /// 排程一次延遲重啟（latch：同世代已排程就不疊排）。
    /// 到期時已自行恢復/啟動中/等待授權就不再重啟；系統中斷
    /// latch 未逾期不硬闖、逾期交 attemptRestart 探測；
    /// 格式 episode 處理中不疊加（其計時器擁有恢復）。
    private func scheduleRestartLocked(generation gen: Int,
                                       after delay: TimeInterval) {
        guard restartScheduledGeneration != gen else { return }
        restartScheduledGeneration = gen
        queue.asyncAfter(deadline: .now() + max(0.1, delay)) { [weak self] in
            guard let self else { return }
            if self.restartScheduledGeneration == gen {
                self.restartScheduledGeneration = nil
            }
            guard self.isCurrent(gen) else { return }
            if case .running = self.state { return }
            if case .starting = self.state { return }
            if case .awaitingAuthorization = self.state { return }
            if self.formatInterrupted || self.frameFormatRejected { return }
            if self.systemInterrupted,
               !self.systemInterruptedRetryDueLocked() { return }
            self.attemptRestartLocked(generation: gen)
        }
    }
}

extension CameraSession: AVCaptureVideoDataOutputSampleBufferDelegate {
    /// 幀合格判定（第5輪 P0，全部通過才交付/宣稱 ready）：
    /// 1. 使用者意圖仍運行，狀態為 running（本 epoch 已驗證）、
    ///    starting（等首幀）或格式中斷恢復中；其餘狀態的殘留
    ///    幀一律丟棄，不洗掉中斷/失敗旗標。
    /// 2. PTS 有效、在 launch floor 之後（launch 後新擷取；
    ///    格式恢復另須在格式異常 floor 之後）、年齡 ≤0.35 秒
    ///    且不來自未來、嚴格前進。舊/緩衝/重播幀靜默丟棄，
    ///    不觸發格式拆組（舊版以格式異常處理舊幀，每次重啟
    ///    後緩衝幀都可能再觸發拆組形成死亡循環），也不刷新
    ///    驗證時刻——到達時刻新鮮不可洗白舊畫面。
    /// 3. 尺寸/格式 720×1280 BGRA；不符且為新幀才進格式
    ///    episode（寬限恢復或拆組重組）。
    /// 4. FOV 驗證通過（裝置身分/變焦/防手震/scale/鏡像/
    ///    旋轉/format）；unknown 時不交付、不 ready，running
    ///    中漂移則中斷並有預算重組，starting 中等首幀逾時
    ///    誠實降級。
    /// 交付時帶 (generation, launchEpoch, PTS)，下游以 PTS
    /// 對齊 gyro 與計算圖齡，不用接收時刻。
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        // 停止後殘留的幀不往下送，避免舊畫面被當成即時偵測。
        let intent = currentIntent()
        guard intent.desired,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let gen = intent.generation
        let epoch = launchEpoch

        // PTS 先驗：無效/舊/未來/不前進一律靜默丟棄。
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsSeconds = CMTimeGetSeconds(pts)
        let hostSeconds = hostNowSeconds()
        guard pts.isValid, ptsSeconds.isFinite, hostSeconds.isFinite,
              ptsSeconds > launchFloorPtsSeconds,
              hostSeconds - ptsSeconds <= 0.35,
              ptsSeconds - hostSeconds <= 0.1,
              lastFramePtsSeconds.map({ ptsSeconds > $0 }) ?? true
        else { return }

        // 狀態/世代/epoch 綁定：stop→start 或同世代重啟後
        // 排隊中的舊幀，狀態與 epoch 都對不上新 launch，
        // 且 PTS floor 已擋下 launch 前擷取者，雙重把關。
        let isFirstFrameCandidate: Bool
        let isFormatRecoveryCandidate: Bool
        switch state {
        case .running:
            intentLock.lock()
            let bound = verifiedFrameGeneration == gen
                && verifiedLaunchEpoch == epoch
            intentLock.unlock()
            guard bound else { return }
            isFirstFrameCandidate = false
            isFormatRecoveryCandidate = false
        case .starting:
            guard awaitingFirstFrameGeneration == gen else { return }
            isFirstFrameCandidate = true
            isFormatRecoveryCandidate = false
        case .interrupted
            where formatInterrupted && frameFormatRejected
                && !systemInterrupted:
            // 格式恢復幀必須是異常發生後新擷取的幀，
            // 異常前的緩衝合格幀不可洗掉格式中斷。
            guard ptsSeconds > formatFloorPtsSeconds else { return }
            isFirstFrameCandidate = false
            isFormatRecoveryCandidate = true
        case .idle, .awaitingAuthorization, .interrupted, .failed:
            return
        }

        // 尺寸/格式驗證：不符幾何假設不送推論。新幀格式異常
        // 進 episode；已在格式 episode 中只更新 floor，
        // 寬限計時器照常到期拆組。
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        guard w == 720, h == 1280, fmt == kCVPixelFormatType_32BGRA else {
            if isFormatRecoveryCandidate {
                formatFloorPtsSeconds = max(formatFloorPtsSeconds,
                                            hostSeconds)
            } else {
                handleFormatRejectedLocked(width: w, height: h,
                                           generation: gen)
            }
            return
        }

        // FOV 逐幀驗證：防手震/變焦/裁切在串流中被改動
        // （外部 session 操作、系統重置）立即抓到，不以
        // 未知 FOV 的幾何給方向/假 clear。
        let fovStatus = evaluateFieldOfViewLocked()
        if case .unknown(let reason) = fovStatus {
            emitFieldOfViewStatusLocked(fovStatus, generation: gen)
            if isFirstFrameCandidate {
                // starting：等防手震 active 切換/首幀逾時誠實
                // 降級，不交付、不 ready、不立即拆組循環。
                return
            }
            // running/格式恢復中 FOV 漂移：撤銷 ready、中斷、
            // 拆組重組（有預算），不沿用錯幾何續跑。
            invalidateFrameVerification()
            runningSinceUptime = nil
            frameFormatRejected = false
            formatInterrupted = false
            formatEpisode += 1
            state = .interrupted(reason)
            emit(interrupted: true, reason: reason, generation: gen)
            teardownLocked()
            attemptRestartLocked(generation: gen)
            return
        }
        emitFieldOfViewStatusLocked(fovStatus, generation: gen)

        // 合格幀：狀態轉移與旗標清除只在此發生。
        if isFirstFrameCandidate {
            awaitingFirstFrameGeneration = nil
            firstFrameDeadlineUptime = -.infinity
            frameFormatRejected = false
            formatInterrupted = false
            consecutiveFirstFrameTimeouts = 0
            clearSystemInterruptedLocked(resetBackoff: true)
            state = .running
            runningSinceUptime = uptimeNow()
            markFrameVerified(generation: gen, epoch: epoch,
                              ptsSeconds: ptsSeconds)
            emit(interrupted: false, reason: nil, generation: gen)
            emitReadinessLocked(ready: true, reason: nil,
                                generation: gen)
            // ready 當下重評估預覽組態：allVerified 先於
            // ready 成立時解除被 fail-closed 擋下，此刻
            // 重跑發布解除遮罩（去重不擋，見該函式）。
            publishPreviewConfigurationLocked()
        } else if isFormatRecoveryCandidate {
            // 暫時性格式翻轉後新合格幀回來：取消拆組重啟、
            // 清旗標續跑，不永久卡在 interrupted 等手動重啟。
            frameFormatRejected = false
            formatInterrupted = false
            formatFloorPtsSeconds = -.infinity
            formatEpisode += 1   // 作廢排程中的拆組恢復
            awaitingFirstFrameGeneration = nil
            consecutiveFirstFrameTimeouts = 0
            state = .running
            runningSinceUptime = uptimeNow()
            markFrameVerified(generation: gen, epoch: epoch,
                              ptsSeconds: ptsSeconds)
            emit(interrupted: false, reason: nil, generation: gen)
            emitReadinessLocked(ready: true, reason: nil,
                                generation: gen)
            publishPreviewConfigurationLocked()
        }
        lastFramePtsSeconds = ptsSeconds
        markFrameVerified(generation: gen, epoch: epoch,
                          ptsSeconds: ptsSeconds)
        // 合格幀穩定流動滿 15 秒才重置重啟預算：剛重啟收到
        // 一幀不重置，避免「啟動→一幀→錯誤」無限迴圈。
        if restartAttempts > 0, let since = runningSinceUptime,
           uptimeNow() - since > 15 {
            restartAttempts = 0
        }
        let info = FrameInfo(pts: pts, ptsSeconds: ptsSeconds,
                             generation: gen, launchEpoch: epoch,
                             receivedUptime: uptimeNow())
        if let onFrameStamped {
            onFrameStamped(buffer, info)
        } else {
            onFrame?(buffer, pts)
        }
    }

    /// 格式異常處理（queue）：只從 running/starting 進入
    /// （其他 interrupted 狀態的殘留異常幀不可另 latch 格式
    /// 中斷、更不可被之後的殘留合格幀洗掉原中斷）。回報
    /// 中斷並撤銷驗證；給 0.5 秒寬限等暫時性翻轉自行恢復
    /// （異常後新擷取的合格幀到達即取消），寬限後仍異常就
    /// 拆組重組＋有上限重啟。episode 序號防過期閉包誤拆
    /// 新組裝；預算耗盡走 failed+冷卻，不永久 latch。
    private func handleFormatRejectedLocked(width w: Int, height h: Int,
                                            generation gen: Int) {
        guard !systemInterrupted else { return }
        switch state {
        case .running, .starting:
            break
        case .idle, .awaitingAuthorization, .interrupted, .failed:
            return
        }
        invalidateFrameVerification()
        guard !frameFormatRejected else { return }   // 同 episode 只處理一次
        frameFormatRejected = true
        formatInterrupted = true
        formatFloorPtsSeconds = hostNowSeconds()
        formatEpisode += 1
        let episode = formatEpisode
        let epoch = launchEpoch
        let reason = "相機畫面格式異常（\(w)×\(h)），警告暫停"
        awaitingFirstFrameGeneration = nil
        firstFrameDeadlineUptime = -.infinity
        runningSinceUptime = nil
        state = .interrupted(reason)
        emit(interrupted: true, reason: reason, generation: gen)
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.isCurrent(gen),
                  self.launchEpoch == epoch,
                  self.formatEpisode == episode,
                  self.frameFormatRejected, self.formatInterrupted,
                  !self.systemInterrupted
            else { return }
            // 寬限內無新合格幀：拆掉失效組裝重組重啟（預算/
            // 節流由 attemptRestartLocked 把關，耗盡走冷卻）。
            self.frameFormatRejected = false
            self.formatInterrupted = false
            self.formatFloorPtsSeconds = -.infinity
            self.teardownLocked()
            self.attemptRestartLocked(generation: gen)
        }
    }
}
