import Accelerate
import CoreGraphics
import CoreML
import CoreVideo
import CryptoKit
import Foundation
import os

/// YOLO26n-depth：metric 公尺深度圖（自用 AGPL）。
/// 座標定義：以下假設模型輸出為光軸 z（影像平面垂距），不是水平地面
/// 距離、也不是徑向距離。進融合/門檻前一律經 Geometry 換算
/// （expectedGroundZ / depthZToHorizontalFactor），禁止與幾何水平距離
/// 直接比較或平均。z vs 徑向尚未捲尺確認（確認法見 Geometry 註解），
/// 確認前 scale 校準與距離宣稱都只能算暫定。
/// 兩個用途：
/// 1. 已知障礙距離第二意見（與地面幾何交叉驗證，衝突取近、只升 caution）。
/// 2. 未知障礙層：走廊內深度顯著比預期地面近的連通區塊 → 柱子等
///    COCO 外障礙報「未知障礙」。細桿遠距解析度不足，介面須誠實標示。
/// 尺度未捲尺校準前公尺數可能偏 4–46%（官方自測），scale 預設 1.0；
/// 未校準只顯示區間。未知層門檻不靠固定 0.50 硬撐（低矮障礙全盲，
/// 見 unknownObstacles），改以本圖地面比值眾數自適應；但自適應只
/// 調門檻、不宣稱尺度已校準，降級狀態不因此解除。
final class DepthEstimator {
    /// 深度後端（設定切換、並存不刪舊；預設 yolo26Depth）：
    /// - yolo26Depth：metric 公尺深度（原有，含下載版成對載入）。
    /// - depthAnythingV2：Apple DepthAnythingV2SmallF16，相對
    ///   inverse depth（越大越近、逐幀正規化，非公尺）。
    /// - depthAnythingV3Small：bundled DepthAnythingV3Small，
    ///   輸入 image 504×504、輸出 multiArray depth_inv
    ///   [1,504,504]，值為相對 inverse depth（越大越近，
    ///   轉換圖內已取倒數，非公尺）。
    /// - depthPro2B：DepthPro2-B CoreML（LUT8 g64），輸入
    ///   image 512×384、輸出 inverse_depth Float32
    ///   [1,384,512]，值為 focal-normalized inverse depth
    ///   C = f_px/(512·Z)（越大越近）；公尺 z 由原生端以
    ///   擷取當下焦距換算 Z = f_fed/(512·C)，f_fed 為實際
    ///   餵入圖（letterbox 後）的焦距像素。metric 語意、
    ///   不走地面錨定；焦距/尺度未捲尺校準前永遠降級。
    ///   禁 .cpuOnly（CPU 後端靜默算錯，見 loadDetailed）。
    /// - depthPro2S：Apple 官方 DepthPro2-S w4（時間窗
    ///   4 幀、MLState 跨幀），function res_640x360、
    ///   輸入 frame fp16 [1,3,360,640] RGB [0,1]、輸出
    ///   inverse_depth [1,360,640]，C = f_fed/(640·Z)。
    ///   官方 GPU 匯出，.cpuAndGPU 釘死、不退 ANE/CPU
    ///   （v1.54 查證：Apple demo README 明言套件為 GPU
    ///   匯出、ANE 大尺寸可能 build 失敗須先驗證才可
    ///   倚賴，HF 官方 Swift 範例亦 .cpuAndGPU；模型
    ///   metadata 無 ANE 目標宣告，iPhone 上 w4 state
    ///   的 ANE 分區/速度未驗證，故不跟其他深度回 ANE，
    ///   也不靜默 fallback——ANE 化須先真機 smoke+計時
    ///   實測再改此釘死值）；
    ///   20fps 為排程目標（depthTargetFps），實際受
    ///   推論耗時封頂。與 B 並存、非預設。
    /// 相對後端進既有公尺管線前以地面幾何做仿射錨定
    /// 1/z = a·d + b（見 anchorRelativeDepth），錨定失敗
    /// 誠實回 nil；永不宣稱捲尺校準、永遠降級。相對/metric
    /// 二元判斷一律走 isRelativeAnchored，禁止在各處再寫
    /// `== .depthAnythingV2` 之類的二元假設（新增相對後端
    /// 時會漏改、把新後端當 metric 公尺讀）。
    enum Backend: String, CaseIterable {
        case yolo26Depth
        case depthAnythingV2
        case depthAnythingV3Small
        case depthPro2B
        case depthPro2S
        var displayName: String {
            switch self {
            case .yolo26Depth: return "YOLO26n-depth"
            case .depthAnythingV2: return "DepthAnythingV2"
            case .depthAnythingV3Small: return "DA3-Small"
            case .depthPro2B: return "DepthPro2-B"
            case .depthPro2S: return "DepthPro2-S"
            }
        }
        /// 分段 Picker 短標籤：5 個全名在 iPhone 寬度會
        /// 截斷、B/S 難分辨；全名仍用於狀態/橋接字串。
        var pickerShortName: String {
            switch self {
            case .yolo26Depth: return "YOLO深度"
            case .depthAnythingV2: return "DA2"
            case .depthAnythingV3Small: return "DA3"
            case .depthPro2B: return "DP2-B"
            case .depthPro2S: return "DP2-S"
            }
        }
        /// focal-normalized inverse depth（metric 語意、須焦距
        /// 換算才成公尺）；與相對錨定、直接公尺三者分流，
        /// 禁止以 isRelativeAnchored 二分猜測。
        var isMetricInverseDepth: Bool {
            self == .depthPro2B || self == .depthPro2S
        }
        /// .cpuOnly 是否允許作退路。DepthPro2-B 在 CPU
        /// 後端會靜默算錯（BNNSGraph 誤編譯 attention，
        /// smoke 抓不到），一律禁止；首選路徑不可用
        /// 誠實未就緒，不退 cpuOnly 冒充可用。
        var allowsCPUOnlyFallback: Bool { !isMetricInverseDepth }
        /// 相對 inverse depth 後端（須地面錨定、永遠降級、
        /// 不可宣稱捲尺校準）；yolo26Depth 為 metric。
        var isRelativeAnchored: Bool {
            switch self {
            case .yolo26Depth, .depthPro2B, .depthPro2S: return false
            case .depthAnythingV2, .depthAnythingV3Small:
                return true
            }
        }
        /// letterbox 目標尺寸；nil = 用模型 imageConstraint
        /// （yolo26Depth 768×768 契約，validateInterface 把關）。
        var letterboxTargetSize: (width: Int, height: Int)? {
            switch self {
            case .yolo26Depth: return nil
            case .depthAnythingV2: return (518, 392)
            case .depthAnythingV3Small: return (504, 504)
            case .depthPro2B: return (512, 384)
            case .depthPro2S: return (640, 360)
            }
        }
        /// metric inverse 輸出尺寸（B 512×384／S 640×360）；
        /// 換算分母用 width，沿用 B 的 512 會放大距離。
        var metricSize: (width: Int, height: Int)? {
            switch self {
            case .depthPro2B: return (512, 384)
            case .depthPro2S: return (640, 360)
            default: return nil
            }
        }
        /// S 為有狀態模型（w4 時間窗）：MLState 與模型
        /// 成對、串流中斷須重置；其餘後端無狀態。
        var isStateful: Bool { self == .depthPro2S }
        /// 多函數包的 functionName（S 釘 640×360）；
        /// nil = 單函數包不指定。
        var functionName: String? {
            self == .depthPro2S ? "res_640x360" : nil
        }
        /// 首選 computeUnits（per-backend，Howard
        /// 2026-12-21 v1.54 指定偵測改 GPU、深度回
        /// ANE，兩者分流不搶同一顆）：YOLO深度/DA2/
        /// DA3/DP2-B 走 .cpuAndNeuralEngine（DP2-B 為
        /// ANE 優化 LUT8，GPU 實測僅 5fps、ANE 時
        /// 10fps）；DP2-S 為 Apple 官方 GPU 匯出+w4
        /// MLState，查證後保留 .cpuAndGPU（證據見
        /// depthPro2S 註解）。不靜默退另一條路徑；
        /// cpuOnly 退路僅無舊模型且後端允許時（metric
        /// 後端禁 cpuOnly，見 allowsCPUOnlyFallback）。
        /// 注意 .cpuAndNeuralEngine 仍允許 CoreML 把
        /// 不支援 op 分區到 CPU，smoke 通過不證明
        /// 全程 ANE，實際速度看單張推論計時
        /// （lastInferenceTiming）。
        var preferredComputeUnits: MLComputeUnits {
            switch self {
            case .yolo26Depth, .depthAnythingV2,
                 .depthAnythingV3Small, .depthPro2B:
                return .cpuAndNeuralEngine
            case .depthPro2S:
                return .cpuAndGPU
            }
        }
        /// 相對後端的永遠降級文案（帶後端名）；metric 回 nil，
        /// 其降級只看尺度是否捲尺校準。DepthEstimator 與
        /// DepthMap 共用此單一來源，文案不可各寫一份。
        var relativeAnchoredDegradedReason: String? {
            guard isRelativeAnchored else { return nil }
            return "\(displayName) 相對深度經地面幾何錨定，非公尺校準，距離僅供參考"
        }
    }
    struct LoadResult {
        var success: Bool
        var computeUnits: String = "none"
        var smokeLatencyMs: Double = 0
        var backend: Backend = .yolo26Depth
        var cpuOnlyDegraded: Bool = false
        var failureReason: String?
        var generation: Int = 0
        var smokeDiagnostics: SmokeDiagnostics?
    }
    /// Depth smoke 統計（liveness 前置 + 切換軟性保護）：
    /// 近常數/負值/飽和只在舊模型可用時擋下載切換，
    /// 不做裝置端語意/方向閘（left/right 僅診斷）。
    struct SmokeDiagnostics {
        var finiteRatio: Double = 0
        var zeroRatio: Double = 0
        var negativeRatio: Double = 0
        var saturatedRatio: Double = 0
        var minValue: Double = 0
        var maxValue: Double = 0
        var meanValue: Double = 0
        var leftMean: Double?
        var rightMean: Double?
        var nearConstant: Bool {
            maxValue - minValue <= 1e-6
        }
        var isAnomalous: Bool {
            nearConstant || negativeRatio > 0.5
                || zeroRatio > 0.95 || saturatedRatio > 0.5
        }
        var summary: String {
            "finite=\(finiteRatio) zero=\(zeroRatio) neg=\(negativeRatio) sat=\(saturatedRatio) range=\(minValue)..\(maxValue)"
        }
    }
    /// Anchor 記帳診斷（不盲改門檻）：eligible 全體為
    /// shadow 分母只記錄不設閘；現行 keep 閘維持。
    struct AnchorDiagnostics {
        var eligible: Int = 0
        var rejectedD: Int = 0
        var dCapRejected: Int = 0
        var keep: Int = 0
        var shadowKeepRatioEligible: Double = 0
        var currentKeepRatio: Double = 0
        var dCap: Double = 0
        var keepDMin: Double?
        var keepDMax: Double?
        var keepInvZMin: Double?
        var keepInvZMax: Double?
        var extrapolatedInvalidCount: Int = 0
        var saturatedNearCount: Int = 0
        /// v-band（近/中/遠地面帶）中位絕對殘差診斷。
        var vBandMedianResiduals: [Double?] = [nil, nil, nil]
        var degraded: Bool = false
        var backend: Backend = .yolo26Depth
    }
    /// 單張深度推論計時（只量 prediction 本身，不含
    /// letterbox/錨定/後處理/排隊；WarningEngine 的
    /// depth fps avgMs 是 capture→完成全程且不分
    /// backend/units，判 ANE/GPU 實際速度看本值）。
    /// backend+computeUnits 隨量測成對記錄，換後端/
    /// 換路徑即重置聚合，不把舊路徑數字混進新路徑。
    struct InferenceTiming {
        var backend: Backend
        var computeUnits: String
        var lastMs: Double
        var avgMs: Double
        var maxMs: Double
        var count: Int
        var summary: String {
            "backend=\(backend.displayName) units=\(computeUnits) lastMs=\(String(format: "%.1f", lastMs)) avgMs=\(String(format: "%.1f", avgMs)) maxMs=\(String(format: "%.1f", maxMs)) n=\(count)"
        }
    }
    private var backendStorage: Backend = .yolo26Depth
    var backend: Backend {
        stateLock.lock(); defer { stateLock.unlock() }
        return backendStorage
    }
    private static let log = Logger(subsystem: "pedestrian.native", category: "DepthEstimator")

    // 跨執行緒狀態（load 在主執行緒/熱更新、estimate 在 depth
    // queue、unknownObstacles 在推論 queue、setScale 在設定寫入
    // 路徑）：model/version/輸入輸出名/scale/校準宣稱/掃描閘門
    // 全以同一把 lock 成對快照，不可讀到新舊混雜的半套狀態。
    private let stateLock = NSLock()
    private var model: MLModel?
    private var versionStorage: String = "none"
    private var inputName: String?
    private var outputName: String?
    /// DepthPro2-B outputBackings 重用緩衝（Float32
    /// [1,384,512]）：與 model/outputName 成對快照；
    /// estimate 串行（physical in-flight=1）且拷出後才
    /// 回傳，不與快照共用同一緩衝。其他後端為 nil。
    private var outputBackingStorage: MLMultiArray?
    /// DepthPro2-S MLState（w4 時間窗）與上次擷取時間：
    /// 與 model 成對快照；estimate 串行（in-flight=1）
    /// 才可共用同一 state，間隔 >0.5s 重置新串流。
    private var stateStorage: MLState?
    private var lastStateCaptureT: TimeInterval = -.infinity
    private var scaleStorage: Double = 1.0
    private var calibratedStorage: Bool = false
    // 未知障礙掃描閘門：已接受掃描的最後 captureT 與 session。
    // 同一張圖（或更舊的圖）重掃回空，不讓呼叫端把單張圖的多次
    // 呼叫灌成「多張確認」；確認必須來自時間戳嚴格遞增的不同圖。
    private var lastUnknownScanCaptureT: TimeInterval = -.infinity
    private var lastUnknownScanSession: Int?
    // P0-3：校準宣稱綁 (模型內容 identity, 校準當下 scale) 成對
    // 記錄。versionStorage 存 identity（版本字串#sha256:內容
    // 雜湊），同名常數字串換了權重也視為換模型、撤銷宣稱。
    private var plainVersionStorage: String = "none"
    private var calibratedScaleStorage: Double?
    private var calibratedIdentityStorage: String?
    // load 序列化（P1）：compile+驗證+換模型整段互斥，兩個
    // 並行 load 不可交錯成「A 模型配 B 版本」。estimate 只在
    // stateLock 下快照，不被 loadLock 長時間擋住。
    private let loadLock = NSLock()
    // 未知掃描 scratch buffer 重用（P1 全圖配置成本）：掃描
    // 串行化後重用 horizontal/lat/ratio/candidate/visited/core
    // 六個全圖陣列，不再每掃描在推論 queue 配置 ~6×w×h。
    private let scanLock = NSLock()
    private var scratchHorizontal: [Double] = []
    private var scratchLat: [Double] = []
    private var scratchRatio: [Double] = []
    private var scratchCandidate: [Bool] = []
    private var scratchVisited: [Bool] = []
    private var scratchCore: [Bool] = []
    // 凍結深度圖偵測（P1）：上一張成功圖的 captureT 與抽樣
    // 指紋。同一 captureT 重送、或新 captureT 卻逐值全同
    // （凍結緩衝被重新蓋章成熟成 fresh）一律拒絕。
    private var lastEstimateCaptureT: TimeInterval = -.infinity
    private var lastEstimateFingerprint: UInt64?
    /// 目前模型是否因首選路徑 smoke 失敗退 .cpuOnly
    /// 服役（無舊模型時才允許，降級須記錄/呈現，
    /// 不假裝走首選 ANE/GPU 路徑）。
    private var cpuOnlyDegradedStorage = false
    /// 實際服役 computeUnits（load 成功當下記下，與
    /// model/backend 成對；unload 清除）。計時標籤與
    /// 校準 identity 的 units 段都以此為準，不由
    /// preferredComputeUnits 反推（cpuOnly 退路服役
    /// 時兩者不同）。
    private var computeUnitsStorage: MLComputeUnits?
    private var inferenceTimingStorage: InferenceTiming?
    private var inferenceMsSumStorage: Double = 0
    /// 最近一次 load smoke 抽樣統計（finite/zero 比例、
    /// min/max/mean、units），供真機基準判讀。
    private var lastSmokeStatsStorage: String?
    private var lastSmokeDiagnosticsStorage: SmokeDiagnostics?
    private var lastAnchorDiagnosticsStorage: AnchorDiagnostics?
    private var generationStorage = 0
    var loadGeneration: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return generationStorage
    }
    var lastSmokeDiagnostics: SmokeDiagnostics? {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastSmokeDiagnosticsStorage
    }
    var lastAnchorDiagnostics: AnchorDiagnostics? {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastAnchorDiagnosticsStorage
    }
    var verifiedServingVersion: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return model != nil ? versionStorage : nil
    }
    /// compileModel 暫存 .mlmodelc（目前模型在用者）；
    /// 換模型後刪舊的、載入失敗刪當次的，不累積暫存。
    private var compiledTempStorage: URL?
    var isCPUOnlyDegraded: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return model != nil && cpuOnlyDegradedStorage
    }
    var lastSmokeStats: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastSmokeStatsStorage
    }
    /// 實際服役 computeUnits 字串（未載入回 nil）。
    var servingComputeUnits: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return model != nil
            ? computeUnitsStorage.map { "\($0)" } : nil
    }
    /// 最近單張推論計時聚合（分 backend/units；
    /// 尚未推論或已卸載回 nil）。
    var lastInferenceTiming: InferenceTiming? {
        stateLock.lock(); defer { stateLock.unlock() }
        return model != nil ? inferenceTimingStorage : nil
    }
    /// 記錄一張成功推論耗時（estimate 串行呼叫；
    /// generation 已換版的晚完成不污染新模型聚合）。
    private func recordInferenceTiming(
        backend: Backend, units: MLComputeUnits?,
        ms: Double, generation: Int) {
        guard ms.isFinite, ms >= 0 else { return }
        stateLock.lock(); defer { stateLock.unlock() }
        guard generationStorage == generation, model != nil
        else { return }
        let unitsLabel = units.map { "\($0)" } ?? "unknown"
        if var timing = inferenceTimingStorage,
           timing.backend == backend,
           timing.computeUnits == unitsLabel {
            timing.lastMs = ms
            timing.maxMs = max(timing.maxMs, ms)
            timing.count += 1
            inferenceMsSumStorage += ms
            timing.avgMs = inferenceMsSumStorage
                / Double(timing.count)
            inferenceTimingStorage = timing
        } else {
            inferenceMsSumStorage = ms
            inferenceTimingStorage = InferenceTiming(
                backend: backend, computeUnits: unitsLabel,
                lastMs: ms, avgMs: ms, maxMs: ms, count: 1)
        }
        // 每 100 張一筆聚合 log（20fps 約 5 秒一筆，
        // 與 WarningEngine depth fps stats 同節奏對照；
        // 不逐幀 log 淹沒診斷）。
        if let timing = inferenceTimingStorage,
           timing.count % 100 == 0 {
            Self.log.info("depth inference timing \(timing.summary, privacy: .public)")
        }
    }
    // letterbox 目標緩衝池（P1）：同尺寸/格式重用，不逐幀配置。
    private var letterboxPool: CVPixelBufferPool?
    private var letterboxPoolKey: String = ""

    /// 目前模型內容 identity（版本#sha256:雜湊）。校準持久化
    /// 須存此值（modelVersion 亦回此值，相容舊呼叫端）；只存
    /// "bundled-…" 常數字串的舊宣稱會因不符而 fail-closed。
    var modelIdentity: String { modelVersion }
    /// 載入時給的版本字串（不含內容雜湊，僅供顯示/日誌；
    /// 校準綁定一律用 modelIdentity，不可用此值）。
    var plainModelVersion: String {
        stateLock.lock(); defer { stateLock.unlock() }
        return plainVersionStorage
    }
    /// 已記錄的校準綁定 identity（nil = 無宣稱）。
    var calibratedModelIdentity: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return calibratedStorage ? calibratedIdentityStorage : nil
    }

    private(set) var modelVersion: String {
        get {
            stateLock.lock(); defer { stateLock.unlock() }
            return versionStorage
        }
        set {
            stateLock.lock(); defer { stateLock.unlock() }
            versionStorage = newValue
        }
    }

    /// 深度模型輸入邊長契約（ci/convert_models.py 鎖 depth
    /// imgsz 768（Ultralytics 官方訓練/建議尺寸）：720×1280 內容 432×768，
    /// 細柱/落差邊緣與深度取樣解析度優先；像素量為 416 的
    /// 約 3.41 倍（768²/416²），排程因此降頻，見 WarningEngine
    /// scheduleDepthIfDue）。舊 416 模型與新殼不相容：
    /// validateInterface 尺寸不符即拒載（保留舊模型/誠實
    /// 降級），不得默默以錯尺寸推論或錯位還原座標。
    static let inputSide = 768
    /// 深度圖最大可用年齡（秒），以擷取時間 captureT 判定、不用
    /// 推論完成/入庫時間。舊版 2.5s→1.2s：步行 1.4m/s 已移動
    /// 3.5m/1.7m，舊圖距離進融合/TTC 會系統性高估剩餘距離。
    /// 深度目標 20fps（depthTargetFps 熱更新可調）後正常
    /// 圖齡約「50ms 間隔＋推論耗時」，遠低於 1.2s 窗；窗
    /// 不放寬，慢成功退避空窗誠實降級，故定 1.2s
    /// （步行移動約 1.68m，靠圖齡步速補償與偏近融合吸收；
    /// 再放寬會讓舊圖距離系統性高估）。serious/critical
    /// 降載出現空窗屬誠實降級，不可以放寬新鮮度掩蓋。
    /// median/未知掃描入口一律以此把關，即使呼叫端快取
    /// 判定較寬，過期圖也進不了融合與確認。WebUI bridge
    /// 鏡像值 1200ms 須同步。
    static let maxDepthAgeSeconds: TimeInterval = 1.2
    /// 未校準尺度誤差上界（官方自測 4–46%）：顯示區間/降級判斷
    /// 的單一來源，禁止在別處另寫一個百分比。
    static let uncalibratedScaleErrorUpperBound: Double = 0.46

    /// 深度尺度校準倍率（捲尺校準後填，範圍 0.5–2.0）。
    /// 數值被改動即撤銷校準宣稱：改了倍率就不是捲尺驗過的那個
    /// 值，不可沿用舊校準狀態（同值重寫不撤銷）。非有限值退回
    /// 1.0 且未校準，不讓 NaN 進深度圖。
    /// 注意：警告層排深度前不可再用 `depth.scale = 設定值` 寫入
    /// ——那條路徑帶不了校準宣稱，校準過的倍率會被當一般設定
    /// 處理（同值不撤銷、但宣稱永遠進不來，0.75 門檻永遠用不
    /// 到）。設定快照須連同校準旗標一起經 setScale(_:calibrated:)
    /// 寫入（介面接線見第 2 輪修復回報）。
    var scale: Double {
        get {
            stateLock.lock(); defer { stateLock.unlock() }
            return scaleStorage
        }
        set {
            stateLock.lock(); defer { stateLock.unlock() }
            guard newValue.isFinite else {
                scaleStorage = 1.0
                calibratedStorage = false
                calibratedScaleStorage = nil
                calibratedIdentityStorage = nil
                return
            }
            let clamped = min(max(newValue, 0.5), 2.0)
            if clamped != scaleStorage {
                // 尺度變更撤銷校準宣稱（P0-3）：改了倍率就不是
                // 捲尺驗過的那個值，成對記錄一併清除。
                calibratedStorage = false
                calibratedScaleStorage = nil
                calibratedIdentityStorage = nil
            }
            scaleStorage = clamped
        }
    }
    /// 尺度是否經捲尺校準（預設否）。scale≠1 不代表校準過、
    /// scale=1 也不代表沒校準，禁止由數值反推；只能由校準流程
    /// 經 setScale(_:calibrated:) 明確宣稱。
    private(set) var isScaleCalibrated: Bool {
        get {
            stateLock.lock(); defer { stateLock.unlock() }
            // 防禦性成對核對：旗標、校準 scale、模型 identity
            // 三者須同時吻合，任一被改動宣稱即不成立。相對
            // 後端（V2/DA3-Small）永不成立：相對深度錨定
            // 不是捲尺校準，殘留旗標不可洗成已校準。
            return !backendStorage.isRelativeAnchored
                && calibratedStorage
                && calibratedScaleStorage == scaleStorage
                && calibratedIdentityStorage == versionStorage
                && versionStorage != "none" && model != nil
        }
        set {
            stateLock.lock(); defer { stateLock.unlock() }
            calibratedStorage = newValue
        }
    }

    /// 設定尺度與校準宣稱的唯一入口（校準流程＋警告層設定快照
    /// 寫入都走這裡）。原子完成：estimate 在 depth queue 讀到的
    /// 必是成對的 (scale, calibrated)，不會讀到「新倍率配舊
    /// 宣稱」或中途被撤銷的狀態。非有限/超範圍值退回或夾限，
    /// 實際生效值不是校準量到的值，此時不得宣稱校準。
    /// calibrated: true 只准來自已驗證擬合/holdout 證據的
    /// 流程（WarningEngine.markDepthScaleCalibrated 證據版，
    /// 證據＋模型 identity 成對持久化）；本層再綁目前模型
    /// 內容 identity，換模型宣稱自動失效。無證據呼叫端
    /// 一律傳 false。
    func setScale(_ newScale: Double, calibrated: Bool) {
        stateLock.lock(); defer { stateLock.unlock() }
        guard newScale.isFinite else {
            scaleStorage = 1.0
            calibratedStorage = false
            calibratedScaleStorage = nil
            calibratedIdentityStorage = nil
            return
        }
        scaleStorage = min(max(newScale, 0.5), 2.0)
        // 宣稱綁目前載入模型的內容 identity（P1 setScale 未綁
        // 模型）：無模型不可宣稱；宣稱成立時成對記錄 scale，
        // 之後 scale 被改動即撤銷（見 scale setter/apply）。
        // 相對後端不可宣稱（錨定非捲尺校準）。
        let claim = calibrated && (0.5...2.0).contains(newScale)
            && !backendStorage.isRelativeAnchored
            && model != nil && versionStorage != "none"
        calibratedStorage = claim
        calibratedScaleStorage = claim ? scaleStorage : nil
        calibratedIdentityStorage = claim ? versionStorage : nil
    }

    /// 警告層設定快照寫入入口（每張深度圖排程前呼叫）：與
    /// setScale 的差別在校準宣稱綁模型版本——宣稱只在
    /// modelVersion 與目前載入模型相同時成立。換模型（熱更新）
    /// 後排程若照舊快照重寫 calibrated=true，舊模型的捲尺
    /// 宣稱不可在新模型上復活；須重新校準、由校準流程以
    /// setScale 宣稱並更新持久化的校準版本後才成立。
    func applyScaleSetting(_ newScale: Double, calibrated: Bool,
                           calibratedModelVersion: String?) {
        stateLock.lock(); defer { stateLock.unlock() }
        guard newScale.isFinite else {
            scaleStorage = 1.0
            calibratedStorage = false
            calibratedScaleStorage = nil
            calibratedIdentityStorage = nil
            return
        }
        let clamped = min(max(newScale, 0.5), 2.0)
        // 宣稱成立條件（P0-3/P1 死碼修復）：持久化的校準
        // identity 須等於目前模型內容 identity（呼叫端須存
        // depth.modelVersion/modelIdentity，不是常數字串）；
        // 且若本機已有成對記錄，scale 須等於校準當下值——
        // 尺度被改過就撤銷，不可拿舊宣稱配新倍率。尚無成對
        // 記錄時（重啟後首次排程）接受持久化宣稱並建立記錄，
        // 否則校準路徑永遠進不來（死碼）。
        var claim = calibrated
            && (0.5...2.0).contains(newScale)
            && !backendStorage.isRelativeAnchored
            && calibratedModelVersion != nil
            && calibratedModelVersion == versionStorage
            && versionStorage != "none" && model != nil
        if claim, let recordedScale = calibratedScaleStorage,
           let recordedIdentity = calibratedIdentityStorage,
           recordedScale != clamped || recordedIdentity != versionStorage {
            claim = false
        }
        scaleStorage = clamped
        calibratedStorage = claim
        if claim {
            calibratedScaleStorage = clamped
            calibratedIdentityStorage = versionStorage
        } else {
            calibratedScaleStorage = nil
            calibratedIdentityStorage = nil
        }
    }

    /// 實際載入的後端；未載入（model == nil，含 unload
    /// 後 backendStorage 退回預設 yolo26Depth）回 nil，
    /// 不可拿預設值冒充實際後端。backend 屬性僅供已確認
    /// isReady 的路徑（estimate 快照等）使用；呈現/降級
    /// 文案一律走本屬性，未載入誠實標 none/未載入。
    var loadedBackend: Backend? {
        stateLock.lock(); defer { stateLock.unlock() }
        return model != nil ? backendStorage : nil
    }

    /// 未校準時的降級原因（nil = 已校準）。供 WarningEngine
    /// publish 併入 degraded 清單：未校準深度不可支撐 clear，
    /// 距離只能當區間/第二意見。未載入時誠實回未載入，
    /// 不以 unload 後的預設後端寫相對/metric 文案。
    var degradedReason: String? {
        guard let loaded = loadedBackend else {
            return "深度模型未載入，未知障礙層停用"
        }
        if let reason = loaded.relativeAnchoredDegradedReason {
            return reason
        }
        if loaded.isMetricInverseDepth {
            // DepthPro2-B 未實測偏差不可沿用 YOLO 46% 假精確。
            return isScaleCalibrated ? nil
                : "\(loaded.displayName) 焦距/尺度未捲尺校準，距離僅供參考"
        }
        return isScaleCalibrated ? nil
            : "深度尺度未捲尺校準，深度距離可能偏差達 \(Int(Self.uncalibratedScaleErrorUpperBound * 100))%"
    }
    var isDegraded: Bool { degradedReason != nil }

    /// 重置未知掃描閘門（session 重啟/換模型時呼叫；load 成功
    /// 換版亦重置）。警告層另可把 generation 以 session 參數傳
    /// 入 unknownObstacles，session 變更自動重置，不必記得呼叫
    /// 本函式；兩者擇一接線即可，建議傳 session（不會漏）。
    func resetUnknownObstacleScanGate() {
        stateLock.lock(); defer { stateLock.unlock() }
        lastUnknownScanCaptureT = -.infinity
        lastUnknownScanSession = nil
    }

    /// 載入模型。介面驗證＋合成圖 smoke 推論全過才換上
    /// 新模型；失敗回 false 並保留舊模型/舊校準/舊閘門
    /// 繼續運作（熱更新壞包不可把能用的深度層打掉）。
    /// 換到不同 version 才作廢尺度與校準（新模型尺度
    /// 特性不同，舊倍率本身也不再適用，退回 1.0 未
    /// 校準）；同 version 重載保留。
    ///
    /// computeUnits：先 backend.preferredComputeUnits
    /// （YOLO深度/DA2/DA3/DP2-B 走 ANE、DP2-S 走
    /// GPU，見 Backend）；有舊模型時只試首選路徑
    /// （以慢速 cpuOnly 新模型換掉舊模型是降級不是
    /// 修復）；無舊模型且 smoke/載入失敗才退
    /// .cpuOnly 並記錄降級（isCPUOnlyDegraded，慢但不盲）。
    /// 介面不符與 computeUnits 無關，不退 cpuOnly 重試。
    /// interfaceOnly（F1）：僅供已在此殼確認的下載版與
    /// bundled——跳過 smoke 真推論（768×768）只做介面
    /// 驗證；staging/pending/殼試用未確認版必傳 false
    /// 跑完整 smoke。載入含 cpuOnly 重試呼叫端須背景。
    @discardableResult
    func load(modelURL: URL, version: String,
              backend: Backend = .yolo26Depth,
              allowCPUOnlyFallback: Bool = true,
              interfaceOnly: Bool = false) -> Bool {
        loadDetailed(modelURL: modelURL, version: version,
                     backend: backend,
                     allowCPUOnlyFallback: allowCPUOnlyFallback,
                     interfaceOnly: interfaceOnly)
            .success
    }

    @discardableResult
    func loadDetailed(modelURL: URL, version: String,
                      backend: Backend = .yolo26Depth,
                      allowCPUOnlyFallback: Bool = true,
                      interfaceOnly: Bool = false)
        -> LoadResult {
        let loadStart = ProcessInfo.processInfo.systemUptime
        func result(_ success: Bool, units: String = "none",
                    cpuOnly: Bool = false,
                    failure: String? = nil,
                    diag: SmokeDiagnostics? = nil) -> LoadResult {
            LoadResult(
                success: success, computeUnits: units,
                smokeLatencyMs: (ProcessInfo.processInfo
                    .systemUptime - loadStart) * 1000,
                backend: backend, cpuOnlyDegraded: cpuOnly,
                failureReason: failure,
                generation: loadGeneration,
                smokeDiagnostics: diag)
        }
        // 序列化（P1）：並行 load（主執行緒 prepare＋watchdog
        // 背景重載＋熱更新）整段互斥，避免新舊模型/版本交錯。
        loadLock.lock(); defer { loadLock.unlock() }
        // 模型內容雜湊（P0-3）：identity 綁檔案內容而非常數
        // 版本字串；雜湊失敗 fail-closed 保留舊模型。
        guard let contentHash = Self.modelContentHash(at: modelURL) else {
            Self.log.error("depth model content hash failed (\(version, privacy: .public)), keeping previous model \(self.modelVersion, privacy: .public)")
            return result(false, failure: "contentHash")
        }
        // calibration 綁 identity+backend+imgsz：換後端/
        // imgsz 即換 identity，幾何/尺度校準自動失效。
        let imgsz = backend.letterboxTargetSize.map {
            "\($0.width)x\($0.height)"
        } ?? "\(Self.inputSide)x\(Self.inputSide)"
        // computeUnits 亦綁 identity：ANE↔GPU 數值路徑
        // 不同（v1.54 深度 GPU→ANE 即換 identity），
        // 舊校準宣稱不得無條件繼承（見迴圈內）。
        let identityBase = "\(version)#sha256:\(contentHash)"
            + "#backend=\(backend.rawValue);imgsz=\(imgsz)"
        var compiledTemp: URL?
        let compiledURL: URL
        do {
            // 熱更新下載的 .mlpackage/.mlmodel 需先 compileModel
            if ["mlpackage", "mlmodel"].contains(
                modelURL.pathExtension.lowercased()) {
                compiledURL = try MLModel.compileModel(at: modelURL)
                compiledTemp = compiledURL
            } else {
                compiledURL = modelURL
            }
        } catch {
            Self.log.error("depth model compile failed (\(version, privacy: .public)): \(error.localizedDescription, privacy: .public); keeping previous model \(self.modelVersion, privacy: .public)")
            return result(false, failure: "compile")
        }
        stateLock.lock()
        let hasPrevious = model != nil
        stateLock.unlock()
        // DepthPro2-B 禁 .cpuOnly（靜默算錯，見 Backend）：
        // 後端層強制，不靠呼叫端傳 allowCPUOnlyFallback。
        let unitAttempts: [MLComputeUnits] =
            hasPrevious || !allowCPUOnlyFallback
                || !backend.allowsCPUOnlyFallback
            ? [backend.preferredComputeUnits]
            : [backend.preferredComputeUnits, .cpuOnly]
        for units in unitAttempts {
            let identity = identityBase
                + ";units=\(units.rawValue)"
            let config = MLModelConfiguration()
            config.computeUnits = units
            if let functionName = backend.functionName {
                config.functionName = functionName
            }
            if backend.isMetricInverseDepth {
                config.optimizationHints.reshapeFrequency
                    = .infrequent
            }
            let newModel: MLModel
            do {
                newModel = try MLModel(
                    contentsOf: compiledURL, configuration: config)
            } catch {
                Self.log.error("depth model load failed (\(version, privacy: .public), \(String(describing: units), privacy: .public)): \(error.localizedDescription, privacy: .public); keeping previous model \(self.modelVersion, privacy: .public)")
                continue
            }
            guard let names = Self.validateInterface(
                    newModel, backend: backend) else {
                Self.log.error("depth model interface invalid (\(version, privacy: .public)), keeping previous model \(self.modelVersion, privacy: .public)")
                Self.removeCompiledTemp(compiledTemp)
                return result(false, units: "\(units)",
                              failure: "interface")
            }
            // DepthPro2-B outputBackings 緩衝在 load 期建立
            // （形狀/型別錯誤在此爆，不拖到第一次 estimate）；
            // smoke 用同一顆驗相容，成功後與模型成對存入。
            var newBacking: MLMultiArray?
            if backend == .depthPro2B {
                newBacking = try? MLMultiArray(
                    shape: [1, 384, 512], dataType: .float32)
                guard newBacking != nil else {
                    Self.log.error("depth output backing allocation failed (\(version, privacy: .public)), keeping previous model")
                    Self.removeCompiledTemp(compiledTemp)
                    return result(false, units: "\(units)",
                                  failure: "backing")
                }
            }
            // 換模型前 smoke（只證 liveness 不證語意，見
            // smoke）：失敗保留舊模型；無舊模型才退 cpuOnly。
            // interfaceOnly（已確認/bundled）跳過真推論，
            // stats 明示未 smoke，不冒充 liveness 證據。
            let smoke: (ok: Bool, stats: String,
                        diagnostics: SmokeDiagnostics?) =
                interfaceOnly
                ? (ok: true,
                   stats: "interfaceOnly backend=\(backend.displayName) version=\(version) units=\(units) smokeSkipped=confirmedOrBundled",
                   diagnostics: nil)
                : Self.smoke(
                    newModel, backend: backend,
                    inputName: names.input,
                    outputName: names.output, version: version,
                    units: units, outputBacking: newBacking)
            guard smoke.ok else {
                Self.log.error("depth model smoke failed (\(version, privacy: .public), \(String(describing: units), privacy: .public)): \(smoke.stats, privacy: .public); keeping previous model \(self.modelVersion, privacy: .public)")
                continue
            }
            stateLock.lock()
            // 同版本字串但內容不同（熱更新換權重）亦視為換
            // 模型：舊尺度/校準宣稱/掃描閘門/凍結指紋全作廢。
            let versionChanged = identity != versionStorage
            let backendChanged = backendStorage != backend
            let oldTemp = compiledTempStorage
            model = newModel
            backendStorage = backend
            versionStorage = identity
            plainVersionStorage = version
            inputName = names.input
            outputName = names.output
            outputBackingStorage = newBacking
            stateStorage = backend.isStateful
                ? newModel.makeState() : nil
            lastStateCaptureT = -.infinity
            cpuOnlyDegradedStorage = units == .cpuOnly
            if computeUnitsStorage != units
                || backendChanged || versionChanged {
                inferenceTimingStorage = nil
                inferenceMsSumStorage = 0
            }
            computeUnitsStorage = units
            lastSmokeStatsStorage = smoke.stats
            lastSmokeDiagnosticsStorage = smoke.diagnostics
            if versionChanged || backendChanged {
                generationStorage += 1
                lastAnchorDiagnosticsStorage = nil
            }
            compiledTempStorage = compiledTemp
            if versionChanged {
                scaleStorage = 1.0
                calibratedStorage = false
                calibratedScaleStorage = nil
                calibratedIdentityStorage = nil
                lastUnknownScanCaptureT = -.infinity
                lastUnknownScanSession = nil
                lastEstimateCaptureT = -.infinity
                lastEstimateFingerprint = nil
            }
            stateLock.unlock()
            if oldTemp != compiledTemp {
                Self.removeCompiledTemp(oldTemp)
            }
            if units == .cpuOnly {
                Self.log.error("depth model (\(version, privacy: .public), \(backend.displayName, privacy: .public)) running CPU-only (preferred \(String(describing: backend.preferredComputeUnits), privacy: .public) smoke failed, no previous model); degraded, expect low fps")
            }
            Self.log.info("depth load ok interfaceOnly=\(interfaceOnly) \(smoke.stats, privacy: .public) backend=\(backend.rawValue, privacy: .public) semanticsUnknown=\(!backend.isRelativeAnchored)")
            return result(true, units: "\(units)",
                          cpuOnly: units == .cpuOnly,
                          diag: smoke.diagnostics)
        }
        Self.removeCompiledTemp(compiledTemp)
        return result(false, failure: "smokeOrLoad")
    }

    private static func removeCompiledTemp(_ url: URL?) {
        guard let url else { return }
        // 只刪系統暫存目錄內的 compileModel 產物，防誤刪
        // bundle/使用者路徑（與 Detector 同規則）。
        let tmp = FileManager.default.temporaryDirectory.path
        guard url.path.hasPrefix(tmp) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 換模型前 smoke：只證 liveness，不證語意。以非
    /// 對稱合成圖案在契約尺寸推論（YOLO-depth 768×768、
    /// DA3 504×504、V2 518×392）。硬失敗僅：prediction
    /// throw、輸出缺失/型別錯誤、實際形狀錯誤、stride
    /// 不合法、抽樣有限值比例極低（<50%）、全零。
    /// 允許近常數輸出、相對深度不錨定；不套
    /// isDepthMapSane 的公尺/median/變化量門檻（合成圖
    /// 無地面幾何，套了會誤殺相對後端與正常模型）。
    /// 回傳抽樣統計字串供真機基準記錄。
    private static func smoke(
        _ mlModel: MLModel, backend: Backend,
        inputName: String, outputName: String,
        version: String, units: MLComputeUnits,
        outputBacking: MLMultiArray? = nil)
        -> (ok: Bool, stats: String,
            diagnostics: SmokeDiagnostics?) {
        let size: (width: Int, height: Int)
        switch backend {
        case .yolo26Depth: size = (inputSide, inputSide)
        case .depthAnythingV3Small: size = (504, 504)
        case .depthAnythingV2: size = (518, 392)
        case .depthPro2B: size = (512, 384)
        case .depthPro2S: size = (640, 360)
        }
        func fail(_ reason: String)
            -> (Bool, String, SmokeDiagnostics?) {
            (false, "backend=\(backend.displayName) version=\(version) units=\(units) fail=\(reason)", nil)
        }
        let desc = mlModel.modelDescription
        if backend == .depthPro2S {
            // S 輸入為 fp16 multiArray frame：合成 BGRA
            // 圖轉 planar RGB [0,1]，拋棄式 state smoke，
            // 不污染服役 state 的時間窗。
            guard let buffer = syntheticBuffer(
                    width: size.width, height: size.height,
                    pixelFormat: kCVPixelFormatType_32BGRA),
                  let frame = planarRGBFrame(from: buffer)
            else { return fail("synthetic-buffer") }
            do {
                let provider = try MLDictionaryFeatureProvider(
                    dictionary: [inputName:
                        MLFeatureValue(multiArray: frame)])
                let result = try mlModel.prediction(
                    from: provider, using: mlModel.makeState())
                return smokeSample(
                    result, backend: backend,
                    outputName: outputName, size: size,
                    version: version, units: units)
            } catch {
                return fail(
                    "prediction:\(error.localizedDescription)")
            }
        }
        guard let input = desc.inputDescriptionsByName[inputName],
              input.type == .image,
              let constraint = input.imageConstraint
        else { return fail("input-description") }
        let supported: [OSType] = [
            kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB,
            kCVPixelFormatType_32RGBA, kCVPixelFormatType_32ABGR]
        let format = supported.contains(constraint.pixelFormatType)
            ? constraint.pixelFormatType
            : kCVPixelFormatType_32BGRA
        guard let buffer = syntheticBuffer(
                width: size.width, height: size.height,
                pixelFormat: format)
        else { return fail("synthetic-buffer") }
        let result: MLFeatureProvider
        do {
            let provider = try MLDictionaryFeatureProvider(
                dictionary: [
                    inputName: MLFeatureValue(pixelBuffer: buffer),
                ])
            if let outputBacking {
                let options = MLPredictionOptions()
                options.outputBackings = [outputName: outputBacking]
                result = try mlModel.prediction(
                    from: provider, options: options)
            } else {
                result = try mlModel.prediction(from: provider)
            }
        } catch {
            return fail("prediction:\(error.localizedDescription)")
        }
        return smokeSample(
            result, backend: backend, outputName: outputName,
            size: size, version: version, units: units)
    }

    /// smoke 輸出抽樣（image/multiArray 共用）。
    private static func smokeSample(
        _ result: MLFeatureProvider, backend: Backend,
        outputName: String, size: (width: Int, height: Int),
        version: String, units: MLComputeUnits)
        -> (ok: Bool, stats: String,
            diagnostics: SmokeDiagnostics?) {
        func fail(_ reason: String)
            -> (Bool, String, SmokeDiagnostics?) {
            (false, "backend=\(backend.displayName) version=\(version) units=\(units) fail=\(reason)", nil)
        }
        guard let output = result.featureValue(for: outputName)
        else { return fail("output-missing") }
        // 抽樣統計：finite/zero 比例 + min/max/mean。
        var sampled = 0, finite = 0, zero = 0
        var negative = 0, saturated = 0
        var minValue = Double.greatestFiniteMagnitude
        var maxValue = -Double.greatestFiniteMagnitude
        var sum = 0.0
        func sample(_ v: Double) {
            sampled += 1
            guard v.isFinite else { return }
            finite += 1
            if v == 0 { zero += 1 }
            if v < 0 { negative += 1 }
            if v >= 100 || (backend == .yolo26Depth && v >= 30) {
                saturated += 1
            }
            minValue = min(minValue, v)
            maxValue = max(maxValue, v)
            sum += v
        }
        if backend == .depthAnythingV2 {
            guard output.type == .image,
                  let buf = output.imageBufferValue
            else { return fail("output-not-image") }
            let w = CVPixelBufferGetWidth(buf)
            let h = CVPixelBufferGetHeight(buf)
            guard w == 518, h == 392 else {
                return fail("output-shape:\(w)x\(h)")
            }
            let outFormat = CVPixelBufferGetPixelFormatType(buf)
            let bytesPerPixel: Int
            switch outFormat {
            case kCVPixelFormatType_OneComponent8:
                bytesPerPixel = 1
            case kCVPixelFormatType_OneComponent16Half:
                bytesPerPixel = 2
            case kCVPixelFormatType_OneComponent32Float:
                bytesPerPixel = 4
            default:
                return fail("output-format:\(outFormat)")
            }
            let rowBytes = CVPixelBufferGetBytesPerRow(buf)
            guard rowBytes >= w * bytesPerPixel,
                  rowBytes <= w * bytesPerPixel + 8192
            else { return fail("output-stride:\(rowBytes)") }
            guard CVPixelBufferLockBaseAddress(buf, .readOnly)
                    == kCVReturnSuccess,
                  let base = CVPixelBufferGetBaseAddress(buf)
            else { return fail("output-lock") }
            defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
            for y in stride(from: 0, to: h, by: 4) {
                let row = base.advanced(by: y * rowBytes)
                for x in stride(from: 0, to: w, by: 4) {
                    switch outFormat {
                    case kCVPixelFormatType_OneComponent16Half:
                        sample(Double(Float(Float16(bitPattern:
                            row.assumingMemoryBound(
                                to: UInt16.self)[x]))))
                    case kCVPixelFormatType_OneComponent32Float:
                        sample(Double(row.assumingMemoryBound(
                            to: Float.self)[x]))
                    default:
                        sample(Double(row.assumingMemoryBound(
                            to: UInt8.self)[x]) / 255)
                    }
                }
            }
        } else {
            guard output.type == .multiArray,
                  let arr = output.multiArrayValue
            else { return fail("output-not-multiArray") }
            let shape = arr.shape.map { $0.intValue }
            if backend == .depthAnythingV3Small {
                guard shape == [1, 504, 504] else {
                    return fail("output-shape:\(shape)")
                }
            } else if backend.isMetricInverseDepth {
                guard shape == [1, size.height, size.width],
                      backend == .depthPro2S
                        ? [.float16, .float32, .double]
                            .contains(arr.dataType)
                        : arr.dataType == .float32 else {
                    return fail("output-shape:\(shape)")
                }
            } else {
                guard (2...4).contains(shape.count),
                      shape.dropLast(2).allSatisfy({ $0 == 1 }),
                      shape.suffix(2).allSatisfy({ $0 == inputSide })
                else { return fail("output-shape:\(shape)") }
            }
            // strides/型別合法性與讀取走共用 multiArrayValues
            // （stride 上限把關在內）；回 nil 即 stride/型別
            // 不合法硬失敗。
            guard let values = multiArrayValues(
                    arr, expectedWidth: size.width,
                    expectedHeight: size.height, multiplier: 1)
            else { return fail("output-stride-or-type") }
            for index in stride(from: 0, to: values.count, by: 16) {
                sample(Double(values[index]))
            }
        }
        guard sampled > 0 else { return fail("no-samples") }
        let finiteRatio = Double(finite) / Double(sampled)
        let zeroRatio = Double(zero) / Double(sampled)
        let mean = finite > 0 ? sum / Double(finite) : 0
        let stats = "backend=\(backend.displayName) version=\(version) units=\(units) sampled=\(sampled) finiteRatio=\(String(format: "%.4f", finiteRatio)) zeroRatio=\(String(format: "%.4f", zeroRatio)) min=\(finite > 0 ? minValue : 0) max=\(finite > 0 ? maxValue : 0) mean=\(mean)"
        // 硬失敗門檻：有限值比例極低、全零。近常數允許
        // （min≈max 不判失敗），語意正確性靠服役錨定/
        // isDepthMapSane 與真機基準，不在此冒充證明。
        let diagnostics = SmokeDiagnostics(
            finiteRatio: finiteRatio, zeroRatio: zeroRatio,
            negativeRatio: Double(negative) / Double(sampled),
            saturatedRatio: Double(saturated) / Double(sampled),
            minValue: finite > 0 ? minValue : 0,
            maxValue: finite > 0 ? maxValue : 0,
            meanValue: mean)
        guard finiteRatio >= 0.5 else {
            return (false, stats + " fail=finite-ratio",
                    diagnostics)
        }
        guard zeroRatio < 1 else {
            return (false, stats + " fail=all-zero", diagnostics)
        }
        return (true, stats, diagnostics)
    }

    /// BGRA 640×360 → fp16 planar RGB [1,3,360,640]
    /// 值域 [0,1]（DepthPro2-S frame 輸入契約）。
    /// 尺寸/格式不符回 nil fail-closed，不猜通道序。
    private static func planarRGBFrame(
        from buffer: CVPixelBuffer) -> MLMultiArray? {
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        guard w == 640, h == 360,
              CVPixelBufferGetPixelFormatType(buffer)
                == kCVPixelFormatType_32BGRA
        else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly)
                == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)
        else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard rowBytes >= w * 4 else { return nil }
        guard let frame = try? MLMultiArray(
                shape: [1, 3, 360, 640], dataType: .float16)
        else { return nil }
        let src = base.assumingMemoryBound(to: UInt8.self)
        let dst = frame.dataPointer.bindMemory(
            to: UInt16.self, capacity: 3 * w * h)
        // MLMultiArray 新配置 strides 為連續 NCHW；
        // 以宣告 strides 寫入，不假設（padding 亦正確）。
        let strides = frame.strides.map { $0.intValue }
        guard strides.count == 4 else { return nil }
        let cStride = strides[1], yStride = strides[2]
        let xStride = strides[3]
        guard cStride > 0, yStride > 0, xStride > 0,
              2 * cStride + (h - 1) * yStride
                + (w - 1) * xStride < 3 * w * h
        else { return nil }
        for y in 0..<h {
            let row = src + y * rowBytes
            for x in 0..<w {
                let px = row + x * 4  // B,G,R,A
                let baseIdx = y * yStride + x * xStride
                dst[baseIdx] = Float16(
                    Float(px[2]) / 255).bitPattern
                dst[cStride + baseIdx] = Float16(
                    Float(px[1]) / 255).bitPattern
                dst[2 * cStride + baseIdx] = Float16(
                    Float(px[0]) / 255).bitPattern
            }
        }
        return frame
    }

    /// 非對稱合成圖案（左右/上下梯度+亮暗塊，非常數圖
    /// 逼卷積路徑真的跑）；依目標 pixel format 通道序
    /// 寫入，alpha=255。
    private static func syntheticBuffer(
        width: Int, height: Int, pixelFormat: OSType)
        -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String:
                [String: Any](),
        ]
        guard CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, pixelFormat,
                attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, [])
                == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(buffer)
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            var p = ptr + y * rowBytes
            let ny = Double(y) / Double(max(height - 1, 1))
            for x in 0..<width {
                let nx = Double(x) / Double(max(width - 1, 1))
                var r = 40 + 140 * (1 - nx) + 50 * ny
                var g = 30 + 90 * nx + 70 * (1 - ny)
                var b = 200 - 120 * nx - 40 * ny
                if nx >= 0.12, nx < 0.38, ny >= 0.18, ny < 0.55 {
                    r = 245; g = 230; b = 210
                }
                if nx >= 0.62, nx < 0.88, ny >= 0.55, ny < 0.88 {
                    r = 15; g = 20; b = 35
                }
                func clamp(_ v: Double) -> UInt8 {
                    UInt8(min(max(v.rounded(), 0), 255))
                }
                let (rb, gb, bb) = (clamp(r), clamp(g), clamp(b))
                switch pixelFormat {
                case kCVPixelFormatType_32ARGB:
                    p[0] = 255; p[1] = rb; p[2] = gb; p[3] = bb
                case kCVPixelFormatType_32RGBA:
                    p[0] = rb; p[1] = gb; p[2] = bb; p[3] = 255
                case kCVPixelFormatType_32ABGR:
                    p[0] = 255; p[1] = bb; p[2] = gb; p[3] = rb
                default:   // BGRA
                    p[0] = bb; p[1] = gb; p[2] = rb; p[3] = 255
                }
                p += 4
            }
        }
        return buffer
    }

    /// 模型內容 SHA-256（P0-3）：檔案直接串流雜湊；目錄
    /// （.mlpackage/.mlmodelc）遞迴所有檔案依相對路徑排序，
    /// 路徑＋大小＋內容一併入雜湊。只在 load 時算（權重約
    /// 10MB，串流 1MB chunk），不進推論路徑。任一檔讀取
    /// 失敗回 nil（fail-closed，不以版本字串冒充內容綁定）。
    private static func modelContentHash(at url: URL) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir)
        else { return nil }
        var files: [(relative: String, url: URL)] = []
        if isDir.boolValue {
            guard let enumerator = fm.enumerator(
                at: url, includingPropertiesForKeys: [.isRegularFileKey])
            else { return nil }
            for case let fileURL as URL in enumerator {
                let values = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                let relative = String(
                    fileURL.path.dropFirst(url.path.count))
                files.append((relative, fileURL))
            }
            files.sort { $0.relative < $1.relative }
            guard !files.isEmpty else { return nil }
        } else {
            files = [(url.lastPathComponent, url)]
        }
        var hasher = SHA256()
        for file in files {
            guard let handle = try? FileHandle(forReadingFrom: file.url)
            else { return nil }
            defer { try? handle.close() }
            let attrs = try? fm.attributesOfItem(atPath: file.url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
            hasher.update(data: Data("\(file.relative):\(size):".utf8))
            while true {
                let chunk: Data
                do {
                    guard let data = try handle.read(upToCount: 1 << 20),
                          !data.isEmpty else { break }
                    chunk = data
                } catch { return nil }
                hasher.update(data: chunk)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 模型介面驗證（P1-6）：恰一路 image 輸入、恰一路
    /// multiArray 輸出、無必填的非 image 輸入，輸出型別為浮點、
    /// 形狀（已知維度）合理。舊版在 estimate 以 dictionary
    /// first(where:) 猜輸入/輸出，多路時順序不定、可能餵錯路或
    /// 讀錯輸出還宣稱 isReady；改為載入時驗證並記下名稱。
    /// 偵測模型（coordinates+confidence 兩路輸出）誤載進來會
    /// 在此被擋，且不換掉舊深度模型。
    private static func validateInterface(_ mlModel: MLModel,
                                          backend: Backend)
        -> (input: String, output: String)? {
        let desc = mlModel.modelDescription
        // letterbox 只支援四種 32-bit 四通道格式做通道重排；
        // 0 = 未指定，沿用 BGRA（YOLO/DA3 分支共用）。
        let supportedFormats: [OSType] = [
            0, kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB,
            kCVPixelFormatType_32RGBA, kCVPixelFormatType_32ABGR]
        if backend == .depthAnythingV2 {
            // Apple 轉換版契約（與 CI 對齊收緊）：輸入恰
            // 一路名 image、必填、constraint 恰 518×392、
            // pixel format 為 0（未指定）或四種 32-bit
            // 四通道；輸出恰一路名 depth、image、
            // constraint 恰 518×392、pixel format 為
            // OneComponent8/16Half/32Float。彈性尺寸/
            // 改名/多路/其他格式一律拒載，不猜幾何。
            // Bundled DepthAnythingV2SmallF16 spec 佐證：
            // image 518×392 colorSpace RGB、depth
            // 518×392 colorSpace GRAYSCALE_FLOAT16
            // （proto 原始解析，2026-12-21 查證）。
            guard desc.inputDescriptionsByName.count == 1,
                  let input = desc.inputDescriptionsByName["image"],
                  input.type == .image, !input.isOptional,
                  let inC = input.imageConstraint,
                  inC.pixelsWide == 518, inC.pixelsHigh == 392,
                  supportedFormats.contains(inC.pixelFormatType)
            else { return nil }
            guard desc.outputDescriptionsByName.count == 1,
                  let output = desc.outputDescriptionsByName["depth"],
                  output.type == .image,
                  let outC = output.imageConstraint,
                  outC.pixelsWide == 518, outC.pixelsHigh == 392,
                  [kCVPixelFormatType_OneComponent8,
                   kCVPixelFormatType_OneComponent16Half,
                   kCVPixelFormatType_OneComponent32Float]
                    .contains(outC.pixelFormatType)
            else { return nil }
            return ("image", "depth")
        }
        if backend == .depthPro2S {
            // DepthPro2-S 契約（官方 w4 res_640x360）：
            // 恰一路輸入名 frame、multiArray fp16 恰
            // [1,3,360,640]；恰一路輸出 inverse_depth、
            // multiArray 浮點恰 [1,360,640]。state 不在
            // inputDescriptions（MLState 另傳）。不符
            // fail-closed，不把別尺寸 function 當 640 讀。
            guard desc.inputDescriptionsByName.count == 1,
                  let input = desc.inputDescriptionsByName["frame"],
                  input.type == .multiArray, !input.isOptional,
                  let inC = input.multiArrayConstraint,
                  inC.dataType == .float16,
                  inC.shape.map({ $0.intValue })
                    == [1, 3, 360, 640]
            else { return nil }
            guard !desc.stateDescriptionsByName.isEmpty
            else { return nil }
            guard desc.outputDescriptionsByName.count == 1,
                  let output = desc.outputDescriptionsByName[
                    "inverse_depth"],
                  output.type == .multiArray,
                  let outC = output.multiArrayConstraint,
                  [.float16, .float32, .double]
                    .contains(outC.dataType),
                  outC.shape.map({ $0.intValue })
                    == [1, 360, 640]
            else { return nil }
            return ("frame", "inverse_depth")
        }
        if backend.isMetricInverseDepth {
            // DepthPro2-B 契約：恰一路輸入名 image、必填、
            // 恰 512×384、pixel format 0 或 32-bit 四通道；
            // 恰一路輸出名 inverse_depth、multiArray、
            // Float32、宣告形狀恰 [1,384,512]（不容彈性
            // 維）。任一不符 fail-closed 拒載，不把
            // focal-normalized inverse depth 當公尺/相對讀。
            guard desc.inputDescriptionsByName.count == 1,
                  let input = desc.inputDescriptionsByName["image"],
                  input.type == .image, !input.isOptional,
                  let inC = input.imageConstraint,
                  inC.pixelsWide == 512, inC.pixelsHigh == 384,
                  supportedFormats.contains(inC.pixelFormatType)
            else { return nil }
            guard desc.outputDescriptionsByName.count == 1,
                  let output = desc.outputDescriptionsByName[
                    "inverse_depth"],
                  output.type == .multiArray,
                  let outC = output.multiArrayConstraint,
                  outC.dataType == .float32,
                  outC.shape.map({ $0.intValue }) == [1, 384, 512]
            else { return nil }
            return ("image", "inverse_depth")
        }
        if backend == .depthAnythingV3Small {
            // DA3-Small 契約（bundled DepthAnythingV3Small）：
            // 恰一路 image 輸入恰 504×504、恰一路輸出且為
            // multiArray（depth_inv [1,504,504] 相對 inverse
            // depth）、浮點、宣告形狀末兩維恰 504、前導維度
            // 全為 1（或彈性 -1，實際形狀 estimate 再驗）、
            // 無必填非 image 輸入。任一不符 fail-closed 拒載，
            // 不以錯尺寸/錯型別推論或把相對值當公尺讀；load
            // 保留舊模型，WarningEngine 成對卸載誠實未就緒。
            let imageInputs = desc.inputDescriptionsByName
                .filter { $0.value.type == .image }
            guard imageInputs.count == 1,
                  let input = imageInputs.first,
                  !desc.inputDescriptionsByName.values.contains(
                    where: { $0.type != .image && !$0.isOptional }),
                  let inC = input.value.imageConstraint,
                  inC.pixelsWide == 504, inC.pixelsHigh == 504,
                  supportedFormats.contains(inC.pixelFormatType)
            else { return nil }
            let arrayOutputs = desc.outputDescriptionsByName
                .filter { $0.value.type == .multiArray }
            guard arrayOutputs.count == 1,
                  let output = arrayOutputs.first,
                  desc.outputDescriptionsByName.count == 1,
                  let outC = output.value.multiArrayConstraint,
                  [.float16, .float32, .double]
                    .contains(outC.dataType)
            else { return nil }
            let shape = outC.shape.map { $0.intValue }
            guard (2...4).contains(shape.count),
                  shape.suffix(2).allSatisfy({ $0 == 504 }),
                  shape.dropLast(2)
                    .allSatisfy({ $0 == 1 || $0 == -1 })
            else { return nil }
            return (input.key, output.key)
        }
        let imageInputs = desc.inputDescriptionsByName.filter { $0.value.type == .image }
        guard imageInputs.count == 1, let input = imageInputs.first else { return nil }
        let requiredNonImage = desc.inputDescriptionsByName.values
            .contains { $0.type != .image && !$0.isOptional }
        guard !requiredNonImage else { return nil }
        if let constraint = input.value.imageConstraint {
            // 尺寸契約 fail-closed：須恰為 inputSide×inputSide。
            // 舊 416 模型、彈性尺寸（0，letterbox 會沿用來源
            // 720×1280 全幅推論、節奏與幾何皆非契約）一律拒載，
            // 不默默錯位/降級成未知幾何；load 保留舊模型續行。
            guard constraint.pixelsWide == inputSide,
                  constraint.pixelsHigh == inputSide else { return nil }
            // 像素格式對應驗證（P1）：不支援的格式（如
            // 單通道/YCbCr）在此擋下，不可靜默退回 BGRA 餵錯
            // 通道序還宣稱 isReady。
            guard supportedFormats.contains(constraint.pixelFormatType)
            else { return nil }
        } else {
            return nil   // 無 imageConstraint 無法驗尺寸契約，拒載
        }
        let arrayOutputs = desc.outputDescriptionsByName.filter { $0.value.type == .multiArray }
        guard arrayOutputs.count == 1, let output = arrayOutputs.first else { return nil }
        if let constraint = output.value.multiArrayConstraint {
            guard [.float16, .float32, .double].contains(constraint.dataType)
            else { return nil }
            let shape = constraint.shape.map { $0.intValue }
            // 形狀 [H,W]/[1,H,W]/[1,1,H,W]；-1 為彈性維度。
            guard (2...4).contains(shape.count) else { return nil }
            for dim in shape.dropLast(2) where dim != -1 && dim != 1 { return nil }
            // 已知末兩維須恰為 inputSide（舊 416 輸出拒載）；
            // -1 彈性維度由 estimate 以實際形狀再驗恰為 inputSide。
            for dim in shape.suffix(2) where dim != -1 && dim != inputSide {
                return nil
            }
            // 形狀對應驗證（P1）：輸入/輸出皆固定尺寸時，輸出
            // 長寬比須與輸入相符（±12%）——validRect 座標還原
            // 假設輸出圖與輸入畫面同幾何；長寬比不符的輸出
            // （如誤載分類/偵測頭）索引還原全錯，載入時擋下。
            if let inC = input.value.imageConstraint,
               inC.pixelsWide > 0, inC.pixelsHigh > 0,
               shape.count >= 2 {
                let outH = shape[shape.count - 2]
                let outW = shape[shape.count - 1]
                if outW > 0, outH > 0 {
                    let inAspect = Double(inC.pixelsWide)
                        / Double(inC.pixelsHigh)
                    let outAspect = Double(outW) / Double(outH)
                    guard abs(outAspect / inAspect - 1) <= 0.12
                    else { return nil }
                }
            }
        }
        return (input.key, output.key)
    }

    @discardableResult
    func loadBundled(backend: Backend = .yolo26Depth,
                     interfaceOnly: Bool = false,
                     allowCPUOnlyFallback: Bool = true) -> Bool {
        // resource/version 三路成對 switch：新增後端漏加
        // 分支會編譯失敗，不可落入 else 冒充 YOLO 載入。
        let resource: String
        let version: String
        switch backend {
        case .yolo26Depth:
            resource = "YOLO26nDepth"
            version = "bundled-yolo26n-depth"
        case .depthAnythingV2:
            resource = "DepthAnythingV2SmallF16"
            version = "bundled-depth-anything-v2-small-f16"
        case .depthAnythingV3Small:
            resource = "DepthAnythingV3Small"
            version = "bundled-depth-anything-v3-small"
        case .depthPro2B:
            resource = "DepthPro2B"
            version = "bundled-depthpro2-b-lut8-g64"
        case .depthPro2S:
            resource = "DepthPro2S"
            version = "bundled-depthpro2-s-w4-640x360"
        }
        // Xcode 會把 .mlpackage 編成 .mlmodelc 放進 bundle，優先找編譯版
        guard let url = Bundle.main.url(forResource: resource, withExtension: "mlmodelc")
                ?? Bundle.main.url(forResource: resource, withExtension: "mlpackage")
        else {
            Self.log.error("bundled depth model \(resource, privacy: .public) not found in bundle; keeping previous model \(self.modelVersion, privacy: .public)")
            return false
        }
        return load(modelURL: url, version: version,
                    backend: backend,
                    allowCPUOnlyFallback: allowCPUOnlyFallback,
                    interfaceOnly: interfaceOnly)
    }

    var isReady: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return model != nil
    }

    /// 卸載目前模型（成對載入任一顆失敗時由 WarningEngine
    /// 雙顆一起呼叫，禁止成功的那顆留著與退回版混搭）：
    /// 清模型/版本/輸入輸出名，isReady 立即 false，尺度與
    /// 校準宣稱、掃描閘門、凍結指紋一併作廢（退回版重載
    /// 時由 load 重新建立，不沿用被卸版的狀態）。在途
    /// estimate 持舊模型快照跑完該張，新圖誠實回 nil。
    /// loadLock 串行化避免與並行 load 交錯。
    func unload() {
        loadLock.lock()
        defer { loadLock.unlock() }
        stateLock.lock()
        model = nil
        backendStorage = .yolo26Depth
        versionStorage = "none"
        plainVersionStorage = "none"
        inputName = nil
        outputName = nil
        outputBackingStorage = nil
        stateStorage = nil
        lastStateCaptureT = -.infinity
        scaleStorage = 1.0
        calibratedStorage = false
        calibratedScaleStorage = nil
        calibratedIdentityStorage = nil
        lastUnknownScanCaptureT = -.infinity
        lastUnknownScanSession = nil
        lastEstimateCaptureT = -.infinity
        lastEstimateFingerprint = nil
        cpuOnlyDegradedStorage = false
        computeUnitsStorage = nil
        inferenceTimingStorage = nil
        inferenceMsSumStorage = 0
        generationStorage += 1
        lastAnchorDiagnosticsStorage = nil
        let oldTemp = compiledTempStorage
        compiledTempStorage = nil
        stateLock.unlock()
        Self.removeCompiledTemp(oldTemp)
    }

    /// 深度圖：row-major 公尺值（已乘 scale），附寬高與擷取時間。
    /// validRect：letterbox 後原圖內容在深度圖中的正規化區域
    /// （原點左上，0–1）。720×1280 → 768×768 時內容為中央
    /// 432×768，validRect = x 168/768、寬 432/768、高 1；
    /// pad 區深度值無意義，座標換算必須經 validRect 還原，
    /// 不可把相機正規化座標直接索引深度圖（舊版橫向壓縮錯位）。
    struct DepthMap {
        var values: [Float]
        var width: Int
        var height: Int
        /// 擷取時間（epoch 秒，與呼叫端 frame now 同鐘）。新鮮度
        /// 一律以此判定，禁止以推論完成/快取入庫時間代替——
        /// 推論越慢，圖的內容越舊，不可因剛算完就當新圖。
        var captureT: TimeInterval
        var validRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        /// 產圖當下的尺度快照：融合/降級判斷看這張圖實際用的
        /// 尺度，不看事後被改掉的設定值。預設未校準（誠實預設，
        /// 手工組圖/測試圖不可冒充已校準）。
        var scaleUsed: Double = 1.0
        var scaleCalibrated: Bool = false
        /// 產圖模型內容 identity（版本#sha256:雜湊，P0-3）。
        /// 校準宣稱只對此 identity 成立；手工組圖預設 "none"，
        /// 不可冒充已校準（isStructurallySane 把關）。
        var modelVersion: String = "none"
        /// 擷取當下姿態（P1 pose snapshot 配對）：estimate 由
        /// 呼叫端傳入並隨圖保存，掃描/median 的幾何 closure
        /// 必須以此姿態計算；unknownObstaclesDetailed 可傳
        /// expectedTiltDeg/RollDeg 核對配對，不符回 unevaluable。
        var poseTiltDeg: Double?
        var poseRollDeg: Double?
        /// 相對深度（DepthAnythingV2/DA3-Small）經地面錨定
        /// 轉公尺的圖：永遠降級、不可宣稱校準
        /// （isStructurallySane 把關）。
        var isRelativeAnchored: Bool = false
        /// 產圖後端出處：降級文案依此帶正確後端名
        /// （DA3 圖不可寫成 DepthAnythingV2，反之亦然）。
        /// 手工組圖預設 metric，與 isRelativeAnchored=false
        /// 成對；兩者不一致視為不健全（fail-closed）。
        var backend: Backend = .yolo26Depth
        var generation: Int = 0
        /// 飽和平台/外推像素（相對深度 d>dCap 或超出
        /// keep 觀測範圍）：該像素 invalid，近距飽和
        /// 供降級/tooClose 證據，不 clamp 假距離。
        var saturatedNear: Bool = false
        var saturatedNearCount: Int = 0
        var anchorDiagnostics: AnchorDiagnostics?
        /// DepthPro2-B 產圖焦距快照：fPx512 為長邊 512
        /// 座標系焦距（主鏡頭預期約 370–385px，供檢查），
        /// fPxFed 為實際餵入圖焦距（換算分母用）。其他
        /// 後端為 nil。校準宣稱綁模型 identity，焦距來源
        /// 變化由未校準降級把關，不冒充已驗證。
        var focalPx512: Double?
        var focalPxFed: Double?
        /// YOLO depth z/radial 語意未真機證實：calibrated
        /// 維持 false，未校準距離不宣稱精確。
        var semanticsUnknown: Bool = true
        /// 產圖單張推論耗時（ms，只量 prediction）與
        /// 實際服役 computeUnits：分 backend/units 判
        /// ANE/GPU 速度，不與 capture→完成全程耗時混。
        /// 手工組圖為 nil，不冒充量測。
        var inferenceMs: Double?
        var computeUnits: String?
        /// validRect 侵蝕一像素後的取樣邊界（pad 鄰接
        /// 像素不取樣）；座標換算仍用 validRect。
        var erodedValidRect: CGRect {
            let dx = 1.0 / Double(max(width, 1))
            let dy = 1.0 / Double(max(height, 1))
            return CGRect(
                x: validRect.minX + dx, y: validRect.minY + dy,
                width: max(0, validRect.width - 2 * dx),
                height: max(0, validRect.height - 2 * dy))
        }

        /// 圖齡（秒）：now 與 captureT 須同鐘（epoch 秒）。
        func ageSeconds(now: TimeInterval) -> TimeInterval { now - captureT }
        /// 是否新鮮：圖齡在 [−0.25, maxDepthAgeSeconds]。
        /// captureT 明顯在未來（時鐘跳變/傳錯鐘）視為不可信，
        /// 不可讓負圖齡永遠通過新鮮度檢查；0.25s 容忍同鐘抖動。
        func isFresh(now: TimeInterval,
                     maxAge: TimeInterval = DepthEstimator.maxDepthAgeSeconds) -> Bool {
            let age = ageSeconds(now: now)
            return age >= -0.25 && age <= maxAge
        }
        /// 這張圖的降級原因（尺度未校準時非 nil），供
        /// WarningEngine 以實際使用的圖判定 degraded。
        var degradedReason: String? {
            if isRelativeAnchored {
                // 帶產圖後端名（DA3-Small/DepthAnythingV2）；
                // 出處不一致的圖 isStructurallySane 已擋，
                // 此處仍以 backend 命名、不寫死任一後端。
                return backend.relativeAnchoredDegradedReason
                    ?? "相對深度經地面幾何錨定，非公尺校準，距離僅供參考"
            }
            if backend.isMetricInverseDepth {
                return (scaleCalibrated && modelVersion != "none")
                    ? nil
                    : "\(backend.displayName) 焦距/尺度未捲尺校準，距離僅供參考"
            }
            return (scaleCalibrated && modelVersion != "none") ? nil
                : "深度尺度未捲尺校準，深度距離可能偏差達 \(Int(DepthEstimator.uncalibratedScaleErrorUpperBound * 100))%"
        }
        /// 結構健全性（P1-6）：尺寸/元素數/validRect/captureT/
        /// 尺度快照皆合理才可進融合與掃描。values.count 必須
        /// 恰等於 width×height（舊版 ≥ 放行錯位圖，索引全偏）。
        var isStructurallySane: Bool {
            guard (8...2048).contains(width), (8...2048).contains(height),
                  values.count == width * height,
                  captureT.isFinite,
                  scaleUsed.isFinite, (0.5...2.0).contains(scaleUsed),
                  validRect.minX.isFinite, validRect.minY.isFinite,
                  validRect.width.isFinite, validRect.height.isFinite,
                  validRect.minX >= 0, validRect.minY >= 0,
                  validRect.maxX <= 1, validRect.maxY <= 1,
                  validRect.width >= 0.1, validRect.height >= 0.1,
                  // 宣稱已校準卻無模型 identity = 宣稱無所綁，
                  // fail-closed 視為不健全（P0-3）。
                  !scaleCalibrated || modelVersion != "none",
                  !isRelativeAnchored || !scaleCalibrated,
                  // 後端出處與相對旗標須成對：相對圖冒充
                  // metric（或 metric 圖掛相對旗標）皆不健全。
                  backend.isRelativeAnchored == isRelativeAnchored,
                  poseTiltDeg?.isFinite ?? true,
                  poseRollDeg?.isFinite ?? true
            else { return false }
            return true
        }

        /// 相機正規化座標（u,v）→ 深度圖正規化座標。
        func mapPoint(u: Double, v: Double) -> (x: Double, y: Double) {
            (Double(validRect.minX) + u * Double(validRect.width),
             Double(validRect.minY) + v * Double(validRect.height))
        }
        /// 深度圖像素座標 → 相機正規化座標（u,v）。
        func cameraPoint(px: Int, py: Int) -> (u: Double, v: Double) {
            let nx = (Double(px) + 0.5) / Double(max(width, 1))
            let ny = (Double(py) + 0.5) / Double(max(height, 1))
            return ((nx - Double(validRect.minX)) / max(Double(validRect.width), 0.0001),
                    (ny - Double(validRect.minY)) / max(Double(validRect.height), 0.0001))
        }
    }

    /// 同步推論（呼叫端降頻＋退避，跑在獨立 depth queue，見 WarningEngine）。
    /// 輸入/輸出名稱為 load 時驗證記下的那一路，不再逐幀猜。
    /// P0：相機緩衝 720×1280 不可直接塞固定 768×768 輸入——CoreML
    /// 對尺寸不符會 throw（或未驗證地拉伸），深度永遠失敗。先依
    /// imageConstraint 的目標尺寸 letterbox（保長寬比、灰 pad 114，
    /// 對齊 YOLO 訓練前處理），並把變換記進 DepthMap.validRect。
    /// 輸出圖須過健全性檢查（形狀/strides/值域分布）才回傳：
    /// 全零/全 NaN/log 深度誤讀/常數圖若照樣入庫，depthFresh
    /// 會宣稱深度在線、未知層卻全盲，是假安全；不合格回 nil
    /// 走呼叫端退避＋誠實降級。
    private func isGenerationCurrent(_ generation: Int) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return generationStorage == generation && model != nil
    }

    /// pad 區輸出 invalid（0）：letterbox pad 深度無
    /// 意義，不得被取樣成障礙/地面。
    private static func invalidatePad(
        _ values: inout [Float], width w: Int, height h: Int,
        validRect: CGRect) {
        guard values.count == w * h else { return }
        let xLo = max(0, Int(Double(validRect.minX) * Double(w)))
        let xHi = min(w, Int((Double(validRect.maxX)
            * Double(w)).rounded(.up)))
        let yLo = max(0, Int(Double(validRect.minY) * Double(h)))
        let yHi = min(h, Int((Double(validRect.maxY)
            * Double(h)).rounded(.up)))
        for y in 0..<h {
            for x in 0..<w where x < xLo || x >= xHi
                || y < yLo || y >= yHi {
                values[y * w + x] = 0
            }
        }
    }

    /// focalPxStream：擷取當下串流焦距（像素，長邊基準，
    /// 由呼叫端以擷取姿態快照的硬體 FOV 換算；未知傳
    /// nil）。DepthPro2-B 無焦距誠實回 nil，不寫死焦距
    /// 冒充量測；其他後端不使用。
    /// w4 state 作廢：prediction throw／輸出不健全／
    /// 凍結拒絕的幀已就地改過 MLState，下一幀不得
    /// 沿用狀態不明的時間窗；換新 state 重新暖機。
    private func invalidateState(generation: Int) {
        stateLock.lock()
        if generationStorage == generation,
           backendStorage.isStateful {
            stateStorage = model?.makeState()
            lastStateCaptureT = -.infinity
        }
        stateLock.unlock()
    }

    func estimate(pixelBuffer: CVPixelBuffer, captureT: TimeInterval,
                  poseTiltDeg: Double? = nil,
                  poseRollDeg: Double? = nil,
                  focalPxStream: Double? = nil,
                  groundZ: ((Double, Double) -> Double?)? = nil)
        -> DepthMap? {
        stateLock.lock()
        let model = self.model
        let inputName = self.inputName
        let outputName = self.outputName
        let outputBacking = outputBackingStorage
        var stateSnapshot = stateStorage
        let lastStateT = lastStateCaptureT
        let scaleSnapshot = scaleStorage
        let backendSnapshot = backendStorage
        // 校準快照成對核對（旗標+scale+identity），不讀半套。
        // 相對深度（V2/DA3-Small）永不宣稱校準。
        let calibratedSnapshot = !backendSnapshot.isRelativeAnchored
            && calibratedStorage
            && calibratedScaleStorage == scaleStorage
            && calibratedIdentityStorage == versionStorage
            && versionStorage != "none"
        let identitySnapshot = versionStorage
        let generationSnapshot = generationStorage
        let computeUnitsSnapshot = computeUnitsStorage
        stateLock.unlock()
        guard let model, let inputName, let outputName else {
            Self.log.error("depth estimate called with no validated model loaded")
            return nil
        }
        guard captureT.isFinite else {
            Self.log.error("depth estimate called with non-finite captureT")
            return nil
        }
        // 未來時間戳（P1）：captureT 明顯在牆鐘未來代表傳錯鐘
        // 或時鐘跳變；若照單全收，圖齡為負、要等到真實時間
        // 追上才開始變舊，等於把舊圖成熟成 fresh。直接拒絕。
        guard captureT <= Date().timeIntervalSince1970 + 0.25 else {
            Self.log.error("depth estimate captureT in future, rejecting")
            return nil
        }
        // DepthPro2-B 焦距未知時推論前就誠實回 nil，
        // 不白跑一張重推論再吃退避。
        if backendSnapshot.isMetricInverseDepth,
           !(focalPxStream?.isFinite == true
             && (focalPxStream ?? 0) > 0) {
            Self.log.error("\(backendSnapshot.displayName) focal length unknown; honest no-depth (pre-inference)")
            return nil
        }
        let desc = model.modelDescription
        // 輸出型別依格式契約：V2 灰階 image，YOLO/DA3-Small
        // multiArray（此為格式差異，非相對/metric 判斷）。
        guard let input = desc.inputDescriptionsByName[inputName],
              input.type == (backendSnapshot == .depthPro2S
                    ? .multiArray : .image),
              desc.outputDescriptionsByName[outputName]?.type
                == (backendSnapshot == .depthAnythingV2
                    ? .image : .multiArray)
        else {
            Self.log.error("depth model description no longer matches validated interface")
            return nil
        }
        // letterbox 目標依後端契約：YOLO 用 constraint
        // 768×768、V2 518×392、DA3-Small 504×504。
        guard let prepared = letterbox(
            pixelBuffer, constraint: input.imageConstraint,
            targetSize: backendSnapshot.letterboxTargetSize
                .map { ($0.width, $0.height) }) else {
            return nil   // letterbox 已 os_log 原因
        }
        var inferenceStartUptime: TimeInterval?
        var inferenceMsSnapshot: Double?
        do {
            let provider: MLDictionaryFeatureProvider
            if backendSnapshot == .depthPro2S {
                // BGRA letterbox → fp16 planar RGB [0,1]。
                guard let frame = Self.planarRGBFrame(
                        from: prepared.buffer) else {
                    Self.log.error("DepthPro2-S planar frame conversion failed")
                    return nil
                }
                provider = try MLDictionaryFeatureProvider(
                    dictionary: [inputName:
                        MLFeatureValue(multiArray: frame)])
            } else {
                provider = try MLDictionaryFeatureProvider(
                    dictionary: [inputName:
                        MLFeatureValue(
                            pixelBuffer: prepared.buffer)])
            }
            let out: MLFeatureProvider
            inferenceStartUptime =
                ProcessInfo.processInfo.systemUptime
            if backendSnapshot.isStateful {
                // w4 時間窗：間隔 >0.5s（中斷/背景/切換）
                // 或無 state 時重置新串流，不拿舊場景幀
                // 污染新場景；estimate 串行才可共用 state。
                if stateSnapshot == nil
                    || captureT - lastStateT > 0.5
                    || captureT <= lastStateT {
                    stateSnapshot = model.makeState()
                }
                guard let state = stateSnapshot else {
                    return nil
                }
                out = try model.prediction(
                    from: provider, using: state)
                stateLock.lock()
                if generationStorage == generationSnapshot,
                   self.model === model {
                    stateStorage = state
                    lastStateCaptureT = captureT
                }
                stateLock.unlock()
            } else if backendSnapshot == .depthPro2B,
               let outputBacking {
                let options = MLPredictionOptions()
                options.outputBackings = [
                    outputName: outputBacking]
                out = try model.prediction(
                    from: provider, options: options)
            } else {
                out = try model.prediction(from: provider)
            }
            if let inferenceStartUptime {
                let ms = (ProcessInfo.processInfo
                    .systemUptime - inferenceStartUptime)
                    * 1000
                inferenceMsSnapshot = ms
                recordInferenceTiming(
                    backend: backendSnapshot,
                    units: computeUnitsSnapshot, ms: ms,
                    generation: generationSnapshot)
            }
            if backendSnapshot.isRelativeAnchored {
                // 相對 inverse depth（越大越近、非公尺）：
                // V2 為灰階 image 輸出，DA3-Small 為
                // multiArray depth_inv [1,504,504]（讀取走
                // strides，ANE padding 下不可假設連續）。
                // 兩者值一律當 inverse depth 走既有地面錨定，
                // 不疊 YOLO 尺度倍率、不宣稱校準；groundZ
                // 缺失/錨定失敗誠實回 nil（無深度），不用
                // 假設尺度硬湊公尺冒充 DA3-Small/V2 在線。
                let rel: (values: [Float], width: Int,
                          height: Int)?
                switch backendSnapshot {
                case .depthAnythingV2:
                    // 實際輸出恰 518×392 才錨定（宣告契約
                    // 之外再驗實際形狀，錯尺寸圖以契約幾何
                    // 錨定會全圖錯位）。
                    if let values = Self.relativeDepthValues(
                        from: out.featureValue(for: outputName)?
                            .imageBufferValue),
                       values.width == 518, values.height == 392 {
                        rel = values
                    } else {
                        rel = nil
                    }
                case .depthAnythingV3Small:
                    if let arr = out.featureValue(
                        for: outputName)?.multiArrayValue,
                       let values = Self.multiArrayValues(
                        arr, expectedSide: 504, multiplier: 1) {
                        rel = (values, 504, 504)
                    } else {
                        rel = nil
                    }
                case .yolo26Depth, .depthPro2B, .depthPro2S:
                    rel = nil   // isRelativeAnchored 已擋，防禦性
                }
                guard let groundZ, let rel,
                      let anchorResult = Self.anchorRelativeDepth(
                        rel.values, width: rel.width,
                        height: rel.height,
                        validRect: prepared.validRect,
                        backend: backendSnapshot,
                        groundZ: groundZ)
                else {
                    Self.log.error("relative depth anchoring failed (\(backendSnapshot.displayName, privacy: .public)); honest no-depth")
                    return nil
                }
                // 錨定已是公尺：不疊 YOLO 尺度倍率。
                var anchoredValues = anchorResult.values
                Self.invalidatePad(
                    &anchoredValues, width: rel.width,
                    height: rel.height,
                    validRect: prepared.validRect)
                let map = DepthMap(
                    values: anchoredValues,
                    width: rel.width, height: rel.height,
                    captureT: captureT,
                    validRect: prepared.validRect,
                    scaleUsed: 1.0,
                    scaleCalibrated: false,
                    modelVersion: identitySnapshot,
                    poseTiltDeg: poseTiltDeg,
                    poseRollDeg: poseRollDeg,
                    isRelativeAnchored: true,
                    backend: backendSnapshot,
                    generation: generationSnapshot,
                    saturatedNear: anchorResult.diagnostics
                        .saturatedNearCount > 0,
                    saturatedNearCount: anchorResult.diagnostics
                        .saturatedNearCount,
                    anchorDiagnostics: anchorResult.diagnostics,
                    semanticsUnknown: false,
                    inferenceMs: inferenceMsSnapshot,
                    computeUnits: computeUnitsSnapshot.map { "\($0)" })
                guard isGenerationCurrent(generationSnapshot)
                else {
                    Self.log.error("depth late result generation stale; discarding")
                    return nil
                }
                stateLock.lock()
                lastAnchorDiagnosticsStorage =
                    anchorResult.diagnostics
                stateLock.unlock()
                guard Self.isDepthMapSane(map) else { return nil }
                guard acceptIfNotFrozen(map) else { return nil }
                return map
            }
            if backendSnapshot.isMetricInverseDepth {
                // DepthPro2-B：C = f_fed/(512·Z) ⇒
                // Z = scale·f_fed/(512·C)。f_fed = 擷取當下
                // 串流焦距 × letterbox 縮放率 s（直向
                // 720×1280→512×384 時 s=0.3、內容 216×384）；
                // 誤用「512 寬全幅」焦距會系統性放大 2.37 倍。
                // 無焦距快照誠實回 nil，不寫死焦距。
                let sw = Double(CVPixelBufferGetWidth(pixelBuffer))
                let sh = Double(CVPixelBufferGetHeight(pixelBuffer))
                guard let focalPxStream,
                      focalPxStream.isFinite, focalPxStream > 0,
                      sw > 0, sh > 0 else {
                    Self.log.error("\(backendSnapshot.displayName) focal length unknown; honest no-depth")
                    return nil
                }
                guard let metricSize =
                        backendSnapshot.metricSize else {
                    return nil
                }
                let mw = Double(metricSize.width)
                let mh = Double(metricSize.height)
                let letterboxScale = min(mw / sw, mh / sh)
                let fFed = focalPxStream * letterboxScale
                // 長邊 512 座標系焦距（供檢查：主鏡頭約
                // 370–385px）；串流長邊 = max(sw, sh)。
                let f512 = focalPxStream * 512.0 / max(sw, sh)
                guard let arr = out.featureValue(for: outputName)?
                        .multiArrayValue,
                      arr.shape.map({ $0.intValue })
                        == [1, metricSize.height, metricSize.width],
                      backendSnapshot == .depthPro2S
                        ? [.float16, .float32, .double]
                            .contains(arr.dataType)
                        : arr.dataType == .float32,
                      let inverse = Self.multiArrayValues(
                        arr, expectedWidth: metricSize.width,
                        expectedHeight: metricSize.height,
                        multiplier: 1)
                else {
                    Self.log.error("\(backendSnapshot.displayName) output shape/type invalid")
                    if backendSnapshot.isStateful {
                        invalidateState(
                            generation: generationSnapshot)
                    }
                    return nil
                }
                // 逐像素換算 z（光軸垂距，與既有 DepthMap
                // 同定義；水平距離由下游逐像素換算）。
                // C≤0/非有限/換算超出 (0.1, 30)m 一律
                // invalid 0，不 clamp 造假近物/遠物。
                var metricValues = [Float](
                    repeating: 0, count: inverse.count)
                let numerator = scaleSnapshot * fFed / mw
                for i in inverse.indices {
                    let c = Double(inverse[i])
                    guard c.isFinite, c > 1e-6 else { continue }
                    let z = numerator / c
                    if z > 0.1, z < 30 {
                        metricValues[i] = Float(z)
                    }
                }
                Self.invalidatePad(
                    &metricValues, width: metricSize.width,
                    height: metricSize.height,
                    validRect: prepared.validRect)
                let map = DepthMap(
                    values: metricValues,
                    width: metricSize.width,
                    height: metricSize.height,
                    captureT: captureT,
                    validRect: prepared.validRect,
                    scaleUsed: scaleSnapshot,
                    scaleCalibrated: calibratedSnapshot,
                    modelVersion: identitySnapshot,
                    poseTiltDeg: poseTiltDeg,
                    poseRollDeg: poseRollDeg,
                    backend: backendSnapshot,
                    generation: generationSnapshot,
                    focalPx512: f512,
                    focalPxFed: fFed,
                    semanticsUnknown: true,
                    inferenceMs: inferenceMsSnapshot,
                    computeUnits: computeUnitsSnapshot.map { "\($0)" })
                guard isGenerationCurrent(generationSnapshot)
                else {
                    Self.log.error("depth late result generation stale; discarding")
                    return nil
                }
                Self.logFocalPx512(f512, fFed: fFed,
                                   scale: letterboxScale)
                guard Self.isDepthMapSane(map) else {
                    if backendSnapshot.isStateful {
                        invalidateState(
                            generation: generationSnapshot)
                    }
                    return nil
                }
                guard acceptIfNotFrozen(map) else {
                    if backendSnapshot.isStateful {
                        invalidateState(
                            generation: generationSnapshot)
                    }
                    return nil
                }
                return map
            }
            // metric 公尺 multiArray（768×768）：走共用
            // strides 讀取器並乘尺度倍率（相對後端 multiplier
            // 為 1、值不當公尺，見上方相對分支）。
            guard let arr = out.featureValue(for: outputName)?
                    .multiArrayValue,
                  let values = Self.multiArrayValues(
                    arr, expectedSide: Self.inputSide,
                    multiplier: Float(scaleSnapshot))
            else {
                Self.log.error("depth output \(outputName, privacy: .public) is not a valid multiArray")
                return nil
            }
            var metricValues = values
            Self.invalidatePad(
                &metricValues, width: Self.inputSide,
                height: Self.inputSide,
                validRect: prepared.validRect)
            let map = DepthMap(values: metricValues,
                               width: Self.inputSide,
                               height: Self.inputSide,
                               captureT: captureT,
                               validRect: prepared.validRect,
                               scaleUsed: scaleSnapshot,
                               scaleCalibrated: calibratedSnapshot,
                               modelVersion: identitySnapshot,
                               poseTiltDeg: poseTiltDeg,
                               poseRollDeg: poseRollDeg,
                               backend: backendSnapshot,
                               generation: generationSnapshot,
                               semanticsUnknown: true,
                               inferenceMs: inferenceMsSnapshot,
                               computeUnits: computeUnitsSnapshot.map { "\($0)" })
            guard isGenerationCurrent(generationSnapshot)
            else {
                Self.log.error("depth late result generation stale; discarding")
                return nil
            }
            guard Self.isDepthMapSane(map) else { return nil }   // 已 os_log
            guard acceptIfNotFrozen(map) else { return nil }
            return map
        } catch {
            let failedMs = inferenceStartUptime.map {
                (ProcessInfo.processInfo.systemUptime - $0)
                    * 1000
            }
            Self.log.error("depth prediction failed backend=\(backendSnapshot.displayName, privacy: .public) units=\(computeUnitsSnapshot.map { "\($0)" } ?? "unknown", privacy: .public) ms=\(failedMs.map { String(format: "%.1f", $0) } ?? "n/a", privacy: .public): \(error.localizedDescription, privacy: .public)")
            if backendSnapshot.isStateful {
                invalidateState(generation: generationSnapshot)
            }
            return nil
        }
    }

    /// multiArray 深度輸出 → row-major [Float]（YOLO metric
    /// 與 DA3-Small 相對 inverse depth 共用）。
    /// 形狀 [H,W]/[1,H,W]/[1,1,H,W]，取最後兩維且須恰為
    /// expectedSide×expectedSide；前導維度必須全為 1
    /// （[1,3,H,W] 之類取第一通道是猜，不是深度圖）。
    /// 讀取必須走 strides：ANE 執行時輸出可能帶 padding
    /// （rowStride > W），假設連續 W×H 線性讀 dataPointer
    /// 會逐列錯位、把 pad 值當深度。依 dataType 分支
    /// （Float16 匯出不可假設 Float32），索引先驗證不越界；
    /// 型別/形狀/strides 任一不合回 nil 誠實無深度。
    private static func multiArrayValues(
        _ arr: MLMultiArray, expectedSide: Int,
        multiplier: Float) -> [Float]? {
        multiArrayValues(
            arr, expectedWidth: expectedSide,
            expectedHeight: expectedSide, multiplier: multiplier)
    }

    /// 非方形版（DepthPro2-B 512×384）：契約同上，
    /// 末兩維須恰為 expectedHeight×expectedWidth。
    private static func multiArrayValues(
        _ arr: MLMultiArray, expectedWidth: Int,
        expectedHeight: Int,
        multiplier: Float) -> [Float]? {
        let shape = arr.shape.map { $0.intValue }
        let strides = arr.strides.map { $0.intValue }
        guard (2...4).contains(shape.count),
              strides.count == shape.count,
              shape.dropLast(2).allSatisfy({ $0 == 1 })
        else {
            log.error("depth output shape invalid: \(shape.description, privacy: .public)")
            return nil
        }
        let h = shape[shape.count - 2], w = shape[shape.count - 1]
        // 實際輸出須恰為契約尺寸（宣告彈性維度在此把關；
        // 舊尺寸圖不得入庫以契約幾何還原座標）。
        guard w == expectedWidth, h == expectedHeight else {
            log.error("depth output dimensions invalid: \(w)x\(h), expected \(expectedWidth)x\(expectedHeight)")
            return nil
        }
        let rowStride = strides[strides.count - 2]
        let colStride = strides[strides.count - 1]
        // arr.count 是邏輯元素數（shape 乘積），不是實體
        // 配置大小：ANE padding 時 rowStride > w、最大索引
        // (h-1)*rowStride+(w-1)*colStride 本就 > count，
        // 以 count 為界會把合法 padding 輸出全拒（DA3
        // 504 列對齊 512 即中）。改以 stride 正值＋合理
        // 上限把關：CoreML 保證 dataPointer 對其宣告的
        // strides 有效，上限只擋離譜 stride 的野讀——
        // colStride 正常 1（交錯通道亦遠小於 64），
        // rowStride 正常 w 至對齊後的數倍，4 倍寬裕；
        // 最大索引另設絕對上限並查溢位。
        let (rowSpan, rowOverflow) = (h - 1)
            .multipliedReportingOverflow(by: rowStride)
        let (colSpan, colOverflow) = (w - 1)
            .multipliedReportingOverflow(by: colStride)
        let (maxIndex, indexOverflow) = rowSpan
            .addingReportingOverflow(colSpan)
        guard rowStride > 0, colStride > 0,
              colStride <= 64,
              rowStride <= max(w * 4, w + 4096),
              !rowOverflow, !colOverflow, !indexOverflow,
              maxIndex <= 64_000_000
        else {
            log.error("depth output strides invalid: \(strides.description, privacy: .public) count \(arr.count)")
            return nil
        }
        // 實體跨度（含 padding），bindMemory capacity 用
        // 此值，不用邏輯 count 謊報配置大小。
        let physicalCount = maxIndex + 1
        var values = [Float](repeating: 0, count: w * h)
        switch arr.dataType {
        case .float32:
            let ptr = arr.dataPointer.bindMemory(
                to: Float.self, capacity: physicalCount)
            for y in 0..<h {
                for x in 0..<w {
                    values[y * w + x] =
                        ptr[y * rowStride + x * colStride]
                        * multiplier
                }
            }
        case .float16:
            let ptr = arr.dataPointer.bindMemory(
                to: UInt16.self, capacity: physicalCount)
            for y in 0..<h {
                for x in 0..<w {
                    values[y * w + x] =
                        Float(Float16(bitPattern:
                            ptr[y * rowStride + x * colStride]))
                        * multiplier
                }
            }
        case .double:
            let ptr = arr.dataPointer.bindMemory(
                to: Double.self, capacity: physicalCount)
            for y in 0..<h {
                for x in 0..<w {
                    values[y * w + x] =
                        Float(ptr[y * rowStride + x * colStride])
                        * multiplier
                }
            }
        default:
            log.error("depth output dataType unsupported: \(arr.dataType.rawValue)")
            return nil   // int32 等非深度型別：誠實回 nil，不猜
        }
        return values
    }

    /// 凍結圖偵測（P1）：captureT 未嚴格遞增（同圖重送
    /// 重新蓋章）或內容指紋與上一張逐值全同（凍結緩衝配
    /// 新時間戳）皆拒絕，不讓舊內容成熟成 fresh。真實
    /// 靜止場景相機噪聲使深度值逐幀微變，指紋全同只會
    /// 發生在緩衝凍結。拒絕走呼叫端退避＋誠實降級。
    /// 通過才更新閘門狀態（拒絕的圖不佔閘門）。
    private func acceptIfNotFrozen(_ map: DepthMap) -> Bool {
        let fingerprint = Self.fingerprint(of: map)
        stateLock.lock()
        let frozen = map.captureT <= lastEstimateCaptureT
            || (lastEstimateFingerprint != nil
                && fingerprint == lastEstimateFingerprint)
        if !frozen {
            lastEstimateCaptureT = map.captureT
            lastEstimateFingerprint = fingerprint
        }
        stateLock.unlock()
        if frozen {
            Self.log.error("depth map frozen/duplicate captureT, rejecting")
        }
        return !frozen
    }

    /// DepthAnythingV2 灰階輸出 → 相對 inverse depth 陣列
    /// （越大越近）。實際尺寸恰 518×392、格式恰
    /// OneComponent16Half/32Float/8、row stride 合法
    /// 才讀，其餘回 nil 不猜通道/幾何。
    private static func relativeDepthValues(
        from buffer: CVPixelBuffer?)
        -> (values: [Float], width: Int, height: Int)? {
        guard let buffer else { return nil }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        guard w == 518, h == 392 else {
            log.error("depth-anything output \(w)x\(h), expected exactly 518x392; rejecting")
            return nil
        }
        let bytesPerPixel: Int
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_OneComponent8:
            bytesPerPixel = 1
        case kCVPixelFormatType_OneComponent16Half:
            bytesPerPixel = 2
        case kCVPixelFormatType_OneComponent32Float:
            bytesPerPixel = 4
        default:
            log.error("depth-anything output pixel format unsupported")
            return nil
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard rowBytes >= w * bytesPerPixel,
              rowBytes <= w * bytesPerPixel + 8192
        else {
            log.error("depth-anything output stride \(rowBytes) illegal for 518x392")
            return nil
        }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly)
                == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)
        else { return nil }
        var values = [Float](repeating: 0, count: w * h)
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_OneComponent16Half:
            for y in 0..<h {
                let row = base.advanced(by: y * rowBytes)
                    .assumingMemoryBound(to: UInt16.self)
                for x in 0..<w {
                    values[y * w + x] =
                        Float(Float16(bitPattern: row[x]))
                }
            }
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0..<h {
                let row = base.advanced(by: y * rowBytes)
                    .assumingMemoryBound(to: Float.self)
                for x in 0..<w { values[y * w + x] = row[x] }
            }
        case kCVPixelFormatType_OneComponent8:
            for y in 0..<h {
                let row = base.advanced(by: y * rowBytes)
                    .assumingMemoryBound(to: UInt8.self)
                for x in 0..<w {
                    values[y * w + x] = Float(row[x]) / 255
                }
            }
        default:
            log.error("depth-anything output pixel format unsupported")
            return nil
        }
        return (values, w, h)
    }

    /// DepthPro2-B 焦距 log：值變化（>0.5px）才印，
    /// Howard 可在診斷 log 檢查 f_px512 是否落在主鏡頭
    /// 預期帶約 370–385px；f_fed 為實際換算焦距。
    private static let focalLogLock = NSLock()
    nonisolated(unsafe) private static var lastLoggedFocalPx512:
        Double = -.infinity
    private static func logFocalPx512(
        _ f512: Double, fFed: Double, scale: Double) {
        focalLogLock.lock()
        let changed = abs(f512 - lastLoggedFocalPx512) > 0.5
        if changed { lastLoggedFocalPx512 = f512 }
        focalLogLock.unlock()
        guard changed else { return }
        let line = String(
            format: "depthpro2b focal f_px512=%.1f f_fed=%.1f letterboxScale=%.4f band370_385=%@",
            f512, fFed, scale,
            (370...385).contains(f512) ? "in" : "out")
        log.info("\(line, privacy: .public)")
        // 同步進 App 診斷 log，Howard 複製 log 即可檢查。
        Task { @MainActor in
            WebDiagnostics.shared.log(line)
        }
    }

    /// 錨定診斷 log 節流（成功/失敗皆記 a/b/keep/殘差，
    /// 5 秒至多一行，真機可判錨定是死在值域/覆蓋/殘差
    /// 哪一關，不逐幀洗版）。
    private static let anchorLogLock = NSLock()
    nonisolated(unsafe) private static var lastAnchorLogUptime:
        TimeInterval = -.infinity
    private static func logAnchorDiagnostic(
        backend: Backend, ok: Bool, reason: String,
        a: Double, b: Double, keep: Int, total: Int,
        rejectedD: Int, eligible: Int = 0,
        dCapRejected: Int = 0,
        medianResidual: Double,
        p90Residual: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        anchorLogLock.lock()
        guard now - lastAnchorLogUptime >= 5 else {
            anchorLogLock.unlock(); return
        }
        lastAnchorLogUptime = now
        anchorLogLock.unlock()
        let line = "anchor \(backend.displayName) ok=\(ok)"
            + " reason=\(reason)"
            + String(format: " a=%.5g b=%.5g", a, b)
            + " eligible=\(eligible) rejectedD=\(rejectedD)"
            + " dCapRejected=\(dCapRejected)"
            + " keep=\(keep)/\(total)"
            + " shadowKeepEligible=\(eligible > 0 ? Double(keep) / Double(eligible) : 0)"
            + String(format: " medRes=%.4f p90Res=%.4f",
                     medianResidual, p90Residual)
        if ok { log.info("\(line, privacy: .public)") }
        else { log.error("\(line, privacy: .public)") }
    }

    /// 相對 inverse depth → 公尺 z：以走廊地面像素的預期
    /// 地面 z 仿射錨定 1/z = a·d + b（disparity 空間仿射
    /// 是相對深度對齊的標準做法）。穩健擬合：迭代最小
    /// 平方＋正殘差（障礙比地面近、d 偏大）剔除，最後
    /// 對保留集重擬合（剔除後 a/b 不沿用舊集的值）。
    /// 值域把關：d 須 >0 且 ≤ 絕對上限 100——DA3
    /// depth_inv 的飽和平台（如 10000）或負值/零進擬合
    /// 會把 a 壓到近零、整圖錨成假近/假遠；平台像素在
    /// 轉換時亦回 0（無效），不可 clamp 成 0.1m 假近物。
    /// a/b 合理範圍、keep 比例、殘差、z 覆蓋分位任一
    /// 不合一律回 nil（誠實無深度），不用假設尺度硬湊。
    private static func anchorRelativeDepth(
        _ rel: [Float], width w: Int, height h: Int,
        validRect: CGRect, backend: Backend,
        groundZ: (Double, Double) -> Double?)
        -> (values: [Float], diagnostics: AnchorDiagnostics)? {
        // d 絕對上限：V2 正規化 d∈[0,1]、DA3 depth_inv
        // 合理量級遠小於此；100 只擋飽和平台/野值。
        let dMax = 100.0
        var samples: [(d: Double, invZ: Double, v: Double)] = []
        var eligible = 0
        var rejectedD = 0
        var dCapRejected = 0
        var dCapValue = dMax
        let xLo = Int(Double(validRect.minX) * Double(w)) + 1
        let xHi = Int(Double(validRect.maxX) * Double(w)) - 1
        let yLo = Int(Double(validRect.minY) * Double(h)) + 1
        let yHi = Int(Double(validRect.maxY) * Double(h)) - 1
        guard xHi > xLo, yHi > yLo else { return nil }
        for y in stride(from: yLo, to: yHi, by: 2) {
            for x in stride(from: xLo, to: xHi, by: 2) {
                let u = (Double(x) + 0.5) / Double(w)
                let v = (Double(y) + 0.5) / Double(h)
                let cu = (u - Double(validRect.minX))
                    / Double(validRect.width)
                let cv = (v - Double(validRect.minY))
                    / Double(validRect.height)
                guard (0.32...0.68).contains(cu),
                      (0.52...0.98).contains(cv),
                      let z = groundZ(cu, cv),
                      z.isFinite, (0.5...8).contains(z)
                else { continue }
                eligible += 1
                let d = Double(rel[y * w + x])
                guard d.isFinite, d > 0, d <= dMax else {
                    rejectedD += 1
                    continue
                }
                samples.append((d, 1 / z, cv))
            }
        }
        // 失敗出口統一記診斷（節流）；a/b 未擬合時記 0。
        func fail(_ reason: String, a: Double = 0,
                  b: Double = 0, keep: Int = 0,
                  medRes: Double = -1,
                  p90Res: Double = -1)
            -> (values: [Float],
                diagnostics: AnchorDiagnostics)? {
            logAnchorDiagnostic(
                backend: backend, ok: false, reason: reason,
                a: a, b: b, keep: keep, total: samples.count,
                rejectedD: rejectedD, eligible: eligible,
                dCapRejected: dCapRejected,
                medianResidual: medRes,
                p90Residual: p90Res)
            return nil
        }
        guard samples.count >= 200 else {
            return fail("samples<200")
        }
        // d 分位上限（第二道，擋未達絕對上限的平台）：
        // 地面 d 隨列平滑變化，p99 以上且超過 p90 三倍
        // 者屬飽和/野值尾巴，剔除後再擬合；剔除量計入
        // rejectedD 診斷。p90 本身已是平台時本道不擋，
        // 由絕對上限與下方 a/b/keep 把關。
        let sortedD = samples.map(\.d).sorted()
        func quantile(_ sorted: [Double], _ q: Double) -> Double {
            sorted[min(sorted.count - 1,
                       max(0, Int(Double(sorted.count - 1) * q)))]
        }
        let dCap = min(dMax, max(quantile(sortedD, 0.99),
                                 quantile(sortedD, 0.90) * 3))
        dCapValue = dCap
        if dCap < dMax {
            let before = samples.count
            samples.removeAll { $0.d > dCap }
            dCapRejected = before - samples.count
            guard samples.count >= 200 else {
                return fail("samples<200-after-dcap")
            }
        }
        let invRange = (samples.map(\.invZ).max() ?? 0)
            - (samples.map(\.invZ).min() ?? 0)
        guard invRange > 0.15 else { return fail("invRange") }
        // 最小平方法擬合（keep 集）；sdd 過小（d 近常數，
        // 如整片平台）回 nil。
        func fit(_ keep: [(d: Double, invZ: Double, v: Double)])
            -> (a: Double, b: Double)? {
            let n = Double(keep.count)
            guard keep.count >= 120 else { return nil }
            let md = keep.reduce(0) { $0 + $1.d } / n
            let mi = keep.reduce(0) { $0 + $1.invZ } / n
            var sdd = 0.0, sdi = 0.0
            for s in keep {
                sdd += (s.d - md) * (s.d - md)
                sdi += (s.d - md) * (s.invZ - mi)
            }
            guard sdd > 1e-9 else { return nil }
            let a = sdi / sdd
            let b = mi - a * md
            guard a.isFinite, b.isFinite else { return nil }
            return (a, b)
        }
        // a/b 合理範圍：a>0（越大越近的方向契約）且量級
        // 合理（d 已限 ≤100，a 過大/過小皆屬平台壓扁或
        // 尺度野值）；b 為 d=0（無限遠）的 invZ，須在
        // [-1, 0.5]，超出代表仿射外推已失真。另以 keep
        // 的 d 分位預測 invZ 查尺度無關的合理性：p10/p90
        // 預測須落在 [-0.5, 2.5]（z 約 0.4m 至無限遠）。
        func coefficientsSane(
            _ a: Double, _ b: Double,
            keep: [(d: Double, invZ: Double, v: Double)])
            -> Bool {
            guard a > 0, (0.0005...50).contains(a),
                  (-1.0...0.5).contains(b) else { return false }
            let kd = keep.map(\.d).sorted()
            let predLo = a * quantile(kd, 0.10) + b
            let predHi = a * quantile(kd, 0.90) + b
            return predLo >= -0.5 && predHi <= 2.5
                && predHi - predLo >= 0.05
        }
        var keep = samples
        var a = 0.0, b = 0.0
        for _ in 0..<6 {
            guard let fitted = fit(keep) else {
                return fail("fit", a: a, b: b, keep: keep.count)
            }
            a = fitted.a; b = fitted.b
            guard coefficientsSane(a, b, keep: keep) else {
                return fail("ab-range", a: a, b: b,
                            keep: keep.count)
            }
            let residuals = keep.map { $0.invZ - (a * $0.d + b) }
            let sorted = residuals.map(abs).sorted()
            let mad = sorted[sorted.count / 2]
            // tol 上限 0.08：障礙污染使 mad 膨脹時 tol
            // 不跟著放大把障礙全留住；剔除後下一輪以
            // 新 a/b 從全樣本重新篩選（被誤剔的地面點
            // 可回來），不只在 keep 子集內越剔越少。
            let tol = min(max(0.03, mad * 3.5), 0.08)
            // 障礙比地面近 → d 偏大 → residual 為負，
            // 負側剔得更嚴。
            let next = samples.filter {
                let r = $0.invZ - (a * $0.d + b)
                return r > -tol * 0.7 && r < tol
            }
            if next.count == keep.count { keep = next; break }
            keep = next
        }
        // 最後重擬合：剔除迴圈結束時 a/b 是上一輪 keep
        // 的值，須對最終 keep 重算，殘差/覆蓋亦以此為準。
        guard let refit = fit(keep) else {
            return fail("refit", a: a, b: b, keep: keep.count)
        }
        a = refit.a; b = refit.b
        guard coefficientsSane(a, b, keep: keep) else {
            return fail("ab-range-refit", a: a, b: b,
                        keep: keep.count)
        }
        // keep 比例：地面樣本過半須與仿射一致，否則場景
        // 多為障礙/牆面、錨定不可信（舊 0.35 太鬆，
        // 少數地面點可把整圖錨偏）。
        guard keep.count >= 120,
              Double(keep.count) >= Double(samples.count) * 0.5
        else {
            return fail("keep-ratio", a: a, b: b,
                        keep: keep.count)
        }
        // z 覆蓋分位：keep 的地面 z 須跨近/遠兩段，
        // 只錨在窄 z 帶時外推到走廊遠端全是猜測。
        // q10（近段）≤3m、q90（遠段）≥3m 且跨度比 ≥2。
        let keepZ = keep.map { 1 / $0.invZ }.sorted()
        let zQ10 = quantile(keepZ, 0.10)
        let zQ90 = quantile(keepZ, 0.90)
        guard zQ10 <= 3.0, zQ90 >= 3.0, zQ90 >= zQ10 * 2
        else {
            return fail("z-coverage", a: a, b: b,
                        keep: keep.count)
        }
        let finalRes = keep.map { abs($0.invZ - (a * $0.d + b)) }
            .sorted()
        let medRes = finalRes[finalRes.count / 2]
        let p90Res = quantile(finalRes, 0.90)
        guard medRes < 0.05, p90Res < 0.12 else {
            return fail("residual", a: a, b: b,
                        keep: keep.count, medRes: medRes,
                        p90Res: p90Res)
        }
        logAnchorDiagnostic(
            backend: backend, ok: true, reason: "ok",
            a: a, b: b, keep: keep.count, total: samples.count,
            rejectedD: rejectedD, eligible: eligible,
            dCapRejected: dCapRejected, medianResidual: medRes,
            p90Residual: p90Res)
        // v-band 殘差診斷（近/中/遠地面帶）。
        var vBands: [Double?] = [nil, nil, nil]
        for band in 0..<3 {
            let lo = 0.52 + Double(band) * 0.1533
            let hi = band == 2 ? 0.99 : lo + 0.1533
            let res = keep.filter { $0.v >= lo && $0.v < hi }
                .map { abs($0.invZ - (a * $0.d + b)) }.sorted()
            if !res.isEmpty { vBands[band] = res[res.count / 2] }
        }
        let keepDMin = keep.map(\.d).min() ?? 0
        let keepDMax = keep.map(\.d).max() ?? 0
        let keepInvMin = keep.map(\.invZ).min() ?? 0
        let keepInvMax = keep.map(\.invZ).max() ?? 0
        var extrapolated = 0
        var saturatedNear = 0
        // dCap 同時作用擬合與全圖轉換；keep 觀測 d/invZ
        // 範圍外標 invalid/degraded，不 clamp 0.1/30
        // 假距離；飽和平台像素 invalid + saturatedNear。
        let values: [Float] = rel.map { raw in
            let d = Double(raw)
            guard d.isFinite, d > 0 else { return 0 }
            if d > dCapValue || d > dMax {
                saturatedNear += 1
                extrapolated += 1
                return 0
            }
            let inv = a * d + b
            guard inv.isFinite,
                  d >= keepDMin, d <= keepDMax,
                  inv >= keepInvMin, inv <= keepInvMax
            else {
                extrapolated += 1
                if d > keepDMax { saturatedNear += 1 }
                return 0
            }
            let z = 1 / inv
            guard z.isFinite, (0.1...30).contains(z) else {
                extrapolated += 1
                return 0
            }
            return Float(z)
        }
        let diagnostics = AnchorDiagnostics(
            eligible: eligible, rejectedD: rejectedD,
            dCapRejected: dCapRejected, keep: keep.count,
            shadowKeepRatioEligible: eligible > 0
                ? Double(keep.count) / Double(eligible) : 0,
            currentKeepRatio: samples.isEmpty ? 0
                : Double(keep.count) / Double(samples.count),
            dCap: dCapValue, keepDMin: keepDMin,
            keepDMax: keepDMax, keepInvZMin: keepInvMin,
            keepInvZMax: keepInvMax,
            extrapolatedInvalidCount: extrapolated,
            saturatedNearCount: saturatedNear,
            vBandMedianResiduals: vBands,
            degraded: extrapolated > 0, backend: backend)
        return (values, diagnostics)
    }

    /// 深度圖抽樣指紋：約 512 個等距樣本的 bitPattern 混雜。
    /// 只供凍結偵測比對全同，不作內容身分。
    private static func fingerprint(of map: DepthMap) -> UInt64 {
        var hash: UInt64 = 1469598103934665603
        let step = max(1, map.values.count / 512)
        var i = 0
        while i < map.values.count {
            hash ^= UInt64(map.values[i].bitPattern)
            hash &*= 1099511628211
            i += step
        }
        hash ^= UInt64(map.width) &* 31 &+ UInt64(map.height)
        return hash
    }

    /// 深度圖值域健全性（P1-6）：在 validRect 內容區抽樣，
    /// 有限值比例、合理公尺值（0.1–30m）比例、中位數範圍、
    /// 非全圖常數，四者皆須合理。log 深度輸出被當公尺讀時
    /// 大量值 ≤0.1/為負，合理比例會崩；全零/全 NaN/常數圖
    /// 同理。貼臉平面牆的真深度圖值域窄但非逐像素全等，
    /// 常數門檻只擋 p95−p5 < 0.1mm 的假圖，不擋真牆。
    private static func isDepthMapSane(_ map: DepthMap) -> Bool {
        guard map.isStructurallySane else {
            log.error("depth map structurally insane: \(map.width)x\(map.height) count \(map.values.count)")
            return false
        }
        let xLo = max(0, min(map.width, Int(Double(map.validRect.minX) * Double(map.width))))
        let xHi = max(0, min(map.width, Int(Double(map.validRect.maxX) * Double(map.width))))
        let yLo = max(0, min(map.height, Int(Double(map.validRect.minY) * Double(map.height))))
        let yHi = max(0, min(map.height, Int(Double(map.validRect.maxY) * Double(map.height))))
        guard xLo < xHi, yLo < yHi else {
            log.error("depth map validRect empty in pixels")
            return false
        }
        // 抽樣上限約 160×160，健全性檢查不拖慢推論節奏。
        let stepX = max(1, (xHi - xLo) / 160)
        let stepY = max(1, (yHi - yLo) / 160)
        var total = 0, finite = 0
        // 四象限有限比例（P1 sanity）：半幅損壞（左半全 NaN）
        // 全圖比例仍可能過 90% 門檻附近，逐象限把關。
        var quadrantTotal = [Int](repeating: 0, count: 4)
        var quadrantFinite = [Int](repeating: 0, count: 4)
        let midX = (xLo + xHi) / 2, midY = (yLo + yHi) / 2
        var plausible: [Double] = []
        plausible.reserveCapacity(160 * 160)
        var y = yLo
        while y < yHi {
            var x = xLo
            while x < xHi {
                let v = map.values[y * map.width + x]
                total += 1
                let quadrant = (y >= midY ? 2 : 0) + (x >= midX ? 1 : 0)
                quadrantTotal[quadrant] += 1
                if v.isFinite {
                    finite += 1
                    quadrantFinite[quadrant] += 1
                    if v > 0.1, v < 30 { plausible.append(Double(v)) }
                }
                x += stepX
            }
            y += stepY
        }
        guard total > 0 else { return false }
        let finiteFraction = Double(finite) / Double(total)
        let plausibleFraction = Double(plausible.count) / Double(total)
        let quadrantOK = (0..<4).allSatisfy {
            quadrantTotal[$0] == 0
                || Double(quadrantFinite[$0])
                    >= Double(quadrantTotal[$0]) * 0.60
        }
        guard finiteFraction >= 0.90, plausibleFraction >= 0.55,
              quadrantOK else {
            log.error("depth map value sanity failed: finite \(finiteFraction, privacy: .public) plausible \(plausibleFraction, privacy: .public)")
            return false
        }
        plausible.sort()
        let median = plausible[plausible.count / 2]
        let p5 = plausible[Int(Double(plausible.count - 1) * 0.05)]
        let p95 = plausible[Int(Double(plausible.count - 1) * 0.95)]
        guard (0.2...25).contains(median), p95 - p5 >= 0.0001 else {
            log.error("depth map distribution sanity failed: median \(median, privacy: .public) p5 \(p5, privacy: .public) p95 \(p95, privacy: .public)")
            return false
        }
        return true
    }

    // MARK: - Letterbox 前處理

    /// 把相機緩衝（BGRA）letterbox 到模型 imageConstraint 尺寸/格式。
    /// 回傳緩衝與內容區 validRect（正規化）；來源已符合尺寸與格式
    /// 時直接沿用、validRect 為全幅。失敗回 nil 並 os_log，
    /// 呼叫端退避，不可退回直接塞原緩衝。
    private func letterbox(_ src: CVPixelBuffer,
                                  constraint: MLImageConstraint?,
                                  targetSize: (Int, Int)? = nil)
        -> (buffer: CVPixelBuffer, validRect: CGRect)? {
        let sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src)
        guard sw > 0, sh > 0 else {
            Self.log.error("letterbox: source buffer has zero dimension \(sw)x\(sh)")
            return nil
        }
        // 固定尺寸模型（bundled 768×768，validateInterface 已
        // 把關）取 constraint；彈性尺寸分支僅防禦性保留，
        // 契約模型不會走到（載入時已拒彈性尺寸）。
        let tw = targetSize?.0
            ?? ((constraint?.pixelsWide ?? 0) > 0
                ? constraint!.pixelsWide : sw)
        let th = targetSize?.1
            ?? ((constraint?.pixelsHigh ?? 0) > 0
                ? constraint!.pixelsHigh : sh)
        // 目標格式取 constraint（RGB 模型通常 32ARGB）；只支援
        // 32-bit 四通道格式做通道重排，其餘退回 BGRA 交 CoreML 轉換。
        let wanted = constraint?.pixelFormatType ?? kCVPixelFormatType_32BGRA
        let supported: [OSType] = [kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB,
                                   kCVPixelFormatType_32RGBA, kCVPixelFormatType_32ABGR]
        let destFormat = supported.contains(wanted) ? wanted : kCVPixelFormatType_32BGRA
        if destFormat != wanted {
            Self.log.error("letterbox: unsupported constraint pixel format \(wanted), falling back to BGRA")
        }
        let srcFormat = CVPixelBufferGetPixelFormatType(src)
        if sw == tw, sh == th, srcFormat == destFormat {
            return (src, CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        guard srcFormat == kCVPixelFormatType_32BGRA else {
            Self.log.error("letterbox: source format \(srcFormat) is not BGRA, cannot preprocess")
            return nil
        }

        let scaleF = min(Double(tw) / Double(sw), Double(th) / Double(sh))
        let contentW = max(1, Int((Double(sw) * scaleF).rounded()))
        let contentH = max(1, Int((Double(sh) * scaleF).rounded()))
        let padX = (tw - contentW) / 2
        let padY = (th - contentH) / 2
        let validRect = CGRect(x: Double(padX) / Double(tw),
                               y: Double(padY) / Double(th),
                               width: Double(contentW) / Double(tw),
                               height: Double(contentH) / Double(th))

        // 目標緩衝池重用（P1）：同尺寸/格式沿用 pool，逐幀
        // 只取還緩衝不新配置；尺寸/格式變了才重建 pool。
        let poolKey = "\(tw)x\(th):\(destFormat)"
        stateLock.lock()
        if letterboxPoolKey != poolKey || letterboxPool == nil {
            var newPool: CVPixelBufferPool?
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 2]
            let bufferAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: destFormat,
                kCVPixelBufferWidthKey as String: tw,
                kCVPixelBufferHeightKey as String: th,
                kCVPixelBufferIOSurfacePropertiesKey as String:
                    [String: Any](),
            ]
            if CVPixelBufferPoolCreate(
                kCFAllocatorDefault, poolAttrs as CFDictionary,
                bufferAttrs as CFDictionary, &newPool)
                == kCVReturnSuccess {
                letterboxPool = newPool
                letterboxPoolKey = poolKey
            } else {
                letterboxPool = nil
                letterboxPoolKey = ""
            }
        }
        let pool = letterboxPool
        stateLock.unlock()
        var dest: CVPixelBuffer?
        if let pool {
            _ = CVPixelBufferPoolCreatePixelBuffer(
                kCFAllocatorDefault, pool, &dest)
        }
        if dest == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: destFormat,
                kCVPixelBufferIOSurfacePropertiesKey as String:
                    [String: Any](),
            ]
            _ = CVPixelBufferCreate(kCFAllocatorDefault, tw, th,
                                    destFormat, attrs as CFDictionary,
                                    &dest)
        }
        guard let dest else {
            Self.log.error("letterbox: pixel buffer allocation failed for \(tw)x\(th) format \(destFormat)")
            return nil
        }

        // lock 回傳不可忽略（P1）：鎖定失敗還讀 base address
        // 是未定義行為；只解鎖成功鎖定的那一邊。
        guard CVPixelBufferLockBaseAddress(src, .readOnly)
                == kCVReturnSuccess else {
            Self.log.error("letterbox: failed to lock source buffer")
            return nil
        }
        guard CVPixelBufferLockBaseAddress(dest, [])
                == kCVReturnSuccess else {
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
            Self.log.error("letterbox: failed to lock dest buffer")
            return nil
        }
        defer {
            CVPixelBufferUnlockBaseAddress(dest, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(src),
              let destBase = CVPixelBufferGetBaseAddress(dest) else {
            Self.log.error("letterbox: failed to lock pixel buffer base address")
            return nil
        }
        let destRowBytes = CVPixelBufferGetBytesPerRow(dest)

        // 全幅填 YOLO pad 灰 114（alpha 255），依目標通道序寫入。
        let pad = Self.padPixel(format: destFormat)
        let destPtr = destBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<th {
            var p = destPtr + y * destRowBytes
            for _ in 0..<tw {
                p[0] = pad.0; p[1] = pad.1; p[2] = pad.2; p[3] = pad.3
                p += 4
            }
        }

        // vImage 縮放來源到內容區。vImage 逐通道縮放、不理通道序：
        // 目標同為 BGRA 時直接寫入 pad 偏移處；通道序不同時先縮到
        // 暫存 BGRA 再逐像素重排，避免 R/B 互換餵給 RGB 模型。
        var srcBuf = vImage_Buffer(data: srcBase,
                                   height: vImagePixelCount(sh),
                                   width: vImagePixelCount(sw),
                                   rowBytes: CVPixelBufferGetBytesPerRow(src))
        if destFormat == kCVPixelFormatType_32BGRA {
            var destBuf = vImage_Buffer(
                data: destBase + padY * destRowBytes + padX * 4,
                height: vImagePixelCount(contentH),
                width: vImagePixelCount(contentW),
                rowBytes: destRowBytes)
            let err = vImageScale_ARGB8888(&srcBuf, &destBuf, nil,
                                           vImage_Flags(kvImageNoFlags))
            guard err == kvImageNoError else {
                Self.log.error("letterbox: vImageScale failed (\(err))")
                return nil
            }
        } else {
            var tmp = [UInt8](repeating: 0, count: contentW * contentH * 4)
            let scaled = tmp.withUnsafeMutableBytes { raw -> Bool in
                var tmpBuf = vImage_Buffer(data: raw.baseAddress,
                                           height: vImagePixelCount(contentH),
                                           width: vImagePixelCount(contentW),
                                           rowBytes: contentW * 4)
                return vImageScale_ARGB8888(&srcBuf, &tmpBuf, nil,
                                            vImage_Flags(kvImageNoFlags)) == kvImageNoError
            }
            guard scaled else {
                Self.log.error("letterbox: vImageScale to temp buffer failed")
                return nil
            }
            // 來源 BGRA 暫存 → 目標通道序（perm[i] = 來源通道索引）
            let perm: [Int]
            switch destFormat {
            case kCVPixelFormatType_32ARGB: perm = [3, 2, 1, 0]  // A,R,G,B
            case kCVPixelFormatType_32RGBA: perm = [2, 1, 0, 3]  // R,G,B,A
            default: perm = [3, 0, 1, 2]                          // ABGR: A,B,G,R
            }
            for y in 0..<contentH {
                var d = destPtr + (padY + y) * destRowBytes + padX * 4
                var sIdx = y * contentW * 4
                for _ in 0..<contentW {
                    d[0] = tmp[sIdx + perm[0]]; d[1] = tmp[sIdx + perm[1]]
                    d[2] = tmp[sIdx + perm[2]]; d[3] = tmp[sIdx + perm[3]]
                    d += 4; sIdx += 4
                }
            }
        }
        return (dest, validRect)
    }

    /// pad 灰 114 在各 32-bit 格式的位元組序（alpha 255）。
    private static func padPixel(format: OSType) -> (UInt8, UInt8, UInt8, UInt8) {
        switch format {
        case kCVPixelFormatType_32ARGB, kCVPixelFormatType_32ABGR:
            return (255, 114, 114, 114)
        case kCVPixelFormatType_32RGBA:
            return (114, 114, 114, 255)
        default:   // BGRA
            return (114, 114, 114, 255)
        }
    }

    /// bbox 中央區域 → 水平地面距離（公尺，p35 近端分位），與
    /// 幾何 distance() 同定義，可直接比較/融合。bbox 為相機
    /// 正規化左上原點，經 validRect 還原到深度圖座標後取樣
    /// （pad 區不取樣）。
    /// 每個樣本先依其自身相機座標 (u,v) 的 z→水平倍率換算再取
    /// 分位：原始 z 與幾何水平距離平均是座標系混用（tilt=60°
    /// 近處差 1.7 倍）；倍率只給 v 不給 u 時 roll 補償在框左右
    /// 緣系統性錯誤（P0-3：ray 的 mix 含 a·sinφ，u 偏離中央
    /// 欄越多差越多），故 closure 簽名為 (u, v)。
    ///
    /// 取樣窗只取 bbox 中央：橫向中央 50%（左右各裁 25%，框邊
    /// 多為背景/鄰物，舊版全寬取樣時窄物體分位被背景拉遠、
    /// 融合距離高估、TTC 變長），縱向 40–85%（避開頭頂上方
    /// 背景與框底 15% 的地面/影子，仍貼近下半身/物體下部）。
    /// 中央窗太小湊不滿最少樣本時回 nil（誠實無深度意見），
    /// 不可為了湊樣本把窗放大回背景。
    /// 過期圖（captureT 圖齡 > maxDepthAgeSeconds）直接回 nil：
    /// 舊圖距離進融合會把已接近的障礙報遠。now 須與
    /// captureT 同鐘（epoch 秒），預設取當下時間。
    struct MedianDistanceResult {
        var distance: Double?
        var captureT: TimeInterval
        var detectionCaptureT: TimeInterval?
        var timestampDelta: Double?
        /// 框與深度圖時間差過大：不做時間 warp，標不確定
        /// 且 detailed 路徑不給距離（舊入口維持原語意）。
        var uncertainTimestamp: Bool = false
        var saturatedNear: Bool = false
        var generation: Int = 0
    }

    func medianHorizontalDistanceDetailed(
        in map: DepthMap, bbox: CGRect,
        detectionCaptureT: TimeInterval?,
        now: TimeInterval = Date().timeIntervalSince1970,
        zToHorizontalFactor: (Double, Double) -> Double?)
        -> MedianDistanceResult {
        let delta = detectionCaptureT.map {
            abs($0 - map.captureT)
        }
        let uncertain = delta.map { $0 > 0.5 } ?? false
        return MedianDistanceResult(
            distance: uncertain ? nil
                : medianHorizontalDistance(
                    in: map, bbox: bbox, now: now,
                    zToHorizontalFactor: zToHorizontalFactor),
            captureT: map.captureT,
            detectionCaptureT: detectionCaptureT,
            timestampDelta: delta,
            uncertainTimestamp: uncertain,
            saturatedNear: map.saturatedNear,
            generation: map.generation)
    }

    func medianHorizontalDistance(in map: DepthMap, bbox: CGRect,
                                  now: TimeInterval = Date().timeIntervalSince1970,
                                  zToHorizontalFactor: (Double, Double) -> Double?) -> Double? {
        guard map.isFresh(now: now), map.isStructurallySane,
              bbox.minX.isFinite, bbox.minY.isFinite,
              bbox.width.isFinite, bbox.height.isFinite,
              bbox.width > 0, bbox.height > 0 else { return nil }
        let tl = map.mapPoint(u: Double(bbox.minX + bbox.width * 0.25),
                              v: Double(bbox.minY + bbox.height * 0.40))
        let br = map.mapPoint(u: Double(bbox.minX + bbox.width * 0.75),
                              v: Double(bbox.minY + bbox.height * 0.85))
        let x0 = Int(tl.x * Double(map.width)), x1 = Int(br.x * Double(map.width))
        let y0 = Int(tl.y * Double(map.height)), y1 = Int(br.y * Double(map.height))
        var samples: [Double] = []
        samples.reserveCapacity(4096)
        // 覆蓋分母（P1）：分母是取樣窗內全部格點（含 factor
        // 不可評估、pad、無效深度），不可只算 factor 有效者
        // ——舊版 eligible 只計 closure 成功像素，窗大半不可
        // 評估時 8 個噪聲像素也能湊滿 25% 造假近物。
        // 逐像素 closure 成本（P1）：步寬使取樣格點 ≤64×64，
        // closure 最多呼叫約 4096 次，不隨框面積線性膨脹；
        // p35 分位在此樣本量下穩定。
        let yLo = max(0, min(map.height, y0)), yHi = max(0, min(map.height, y1))
        let xLo = max(0, min(map.width, x0)), xHi = max(0, min(map.width, x1))
        guard yLo < yHi, xLo < xHi else { return nil }
        let stepX = max(1, (xHi - xLo + 63) / 64)
        let stepY = max(1, (yHi - yLo + 63) / 64)
        var windowTotal = 0
        var eligible = 0
        var y = yLo
        while y < yHi {
            var x = xLo
            while x < xHi {
                windowTotal += 1
                // bbox 部分出框時中央窗仍可能落入 letterbox pad
                // 區（u/v 超出 0–1），pad 深度無意義，不取樣，
                // 但計入分母（覆蓋不足誠實回 nil）。
                let cam = map.cameraPoint(px: x, py: y)
                if cam.u >= 0, cam.u <= 1, cam.v >= 0, cam.v <= 1,
                   let factor = zToHorizontalFactor(cam.u, cam.v),
                   factor.isFinite, factor > 0 {
                    eligible += 1
                    let v = map.values[y * map.width + x]
                    if v.isFinite, v > 0.1, v < 30 {
                        samples.append(Double(v) * factor)
                    }
                }
                x += stepX
            }
            y += stepY
        }
        // 覆蓋率把關：有效樣本 ≥8 且占全窗格點 25%，且幾何
        // 可評估格點占全窗 ≥50%，否則誠實回 nil 只用幾何。
        guard windowTotal > 0, samples.count >= 8,
              Double(samples.count) >= Double(windowTotal) * 0.25,
              Double(eligible) >= Double(windowTotal) * 0.50
        else { return nil }
        samples.sort()
        // 框內深度中位數（前景子集）：全框中位數含背景/較遠
        // 身體時系統性報遠（P0-9），先以 p35 錨點切前景
        // 近端表面，再取前景子集中位數——
        // 是中位數的抗噪性、不是單點/低分位噪聲，背景不拉遠。
        // 之後由 WarningEngine 距離移動平均做時間平滑。
        // p35 錨點切前景（前景佔比 <50% 時全框中位數已是
        // 背景、切不出前景，舊 p35 至少還在前景）：子集 =
        // ≤ max(p35×1.25, p35+0.4m)，取子集中位數。
        let anchor = samples[Int(Double(samples.count - 1) * 0.35)]
        let foreground = samples.filter {
            $0 <= max(anchor * 1.25, anchor + 0.4)
        }
        guard !foreground.isEmpty else { return anchor }
        return foreground[foreground.count / 2]
    }

    /// 未知障礙區塊：distance 為區塊近面水平距離（p10），latM
    /// 與 halfWidthM 由同一近面子集（距離 ≤ max(p10×1.25,
    /// p10+0.4m) 的像素）統計，bearingDeg 由兩者反推，與警告層
    /// lat/dist 同定義。舊版 distance 取 p10、lat 取全區塊中位
    /// 數、半寬取全區塊 p10–p90，三者來自不同像素集合，方向與
    /// 距離互相矛盾（P1-9）。
    struct UnknownObstacle {
        var distance: Double
        var latM: Double
        /// 區塊橫向半寬：近面子集 lat (p90−p10)/2 再除以 0.8
        /// （均勻分布時 p10–p90 只涵蓋全寬 80%），下限 0.35，
        /// 另加距離不確定性項（未校準 0.10+0.03×距離、已校準
        /// 0.05+0.015×距離）與截斷餘裕 0.4。未知物寬度不可
        /// 假設為點，走廊/閃避判定須看區間（P0-5）。
        var halfWidthM: Double = 0.35
        var bearingDeg: Double
        var pixelCount: Int
        /// 產出此區塊的深度圖擷取時間。確認計數必須核對此值
        /// 嚴格遞增，同一 captureT 的區塊不可重複計確認。
        var captureT: TimeInterval = 0
        /// 區塊寬度被掃描範圍或畫面邊緣截斷，halfWidthM 已含
        /// 餘裕但真實寬度仍未知，閃避方向不可貼著區間邊緣導。
        var widthTruncated: Bool = false
        /// 雙門檻強度（P1）：core = ratio<0.75k 且與預期地面
        /// 水平差 >0.30m 的像素構成區塊主體，2 圖確認；
        /// weak = 只過 ratio<0.85k 且差 >0.20m 的窄高形狀
        /// （貼牆柱/騎樓柱），須 3 圖確認且等級上限 caution。
        /// 警告層必須依 requiredConfirmations/maxCautionOnly
        /// 計確認與封頂等級，不可把 weak 當 core 用。
        enum Strength: String { case core, weak }
        var strength: Strength = .core
        var requiredConfirmations: Int = 2
        var maxCautionOnly: Bool = false
        /// 寬塊（物理寬 >1.2m）前方牆面/車頭阻擋走廊：不因
        /// 寬度被拒，閃避須視為整段阻擋、優先停下。
        var blocksAhead: Bool = false
        /// 本次掃描結果被 maxCount 截斷（尚有車道相關區塊
        /// 未回傳），呼叫端不可把回傳清單當完整場景。
        var resultTruncated: Bool = false
        /// 區塊內 core 像素數（統計一致性核對用）。
        var corePixelCount: Int = 0
        /// 產出模型 identity（與 DepthMap.modelVersion 相同）。
        var modelVersion: String = "none"
        /// 負障礙（落差/下樓梯/坑洞）候選：地面深度突遠，
        /// distance 為落差邊緣的預期地面水平距離（非遠處
        /// 實測面距離）。該方向不可閃避；警告層須依此旗標
        /// 擋該側方向並降級，不可當一般近障礙只報距離。
        /// maxCautionOnly=true（下坡/開口亦可能觸發，不單獨
        /// 升 danger），但存在即令結果 truncated 飽和。
        var isDropOffCandidate: Bool = false
        /// 騎樓柱窄條抽取時丟棄了同區塊其餘寬部（貼牆牆面
        /// 等）：回報的窄柱不代表該側淨空，widthTruncated
        /// 同步為 true、結果 truncated 飽和，不可往丟棄側閃。
        var stripRemainderDiscarded: Bool = false
        /// 實測橫向跨度（公尺，加安全餘裕前）：近面/全區塊
        /// lat p5–p95 跨度。雷達寬度只准用此值，禁止以
        /// halfWidthM×2（安全直徑）冒充實測寬度畫大方塊
        /// （右牆維修 B）。nil = 無實測跨度，顯示層退最小
        /// 可見尺寸，不假造體積。
        var measuredWidthM: Double? = nil
        /// 決策橫向區間（公尺，含距離不確定性 pad；
        /// touchesScanEdge 的 +0.4 只加截斷側）：走廊判定
        /// 看此區間與 [-0.6, 0.6] 是否重疊，不再以
        /// latM±halfWidthM 對稱外擴把右側牆面假裝侵入
        /// 走廊（右牆維修 C-lite）。nil = 退舊對稱判定
        /// （fail-closed）。latM 本身不改為區間中點。
        var latLoM: Double? = nil
        var latHiM: Double? = nil
    }

    /// 深度覆蓋分帶結果（Q5 記帳先行）：車道
    /// （left/center/right，±0.6m 切分同 laneCoverage）
    /// × 距離帶（0–1.2/1.2–3/3–6m）。分母 =
    /// 應有地面足跡像素（預期地面落在該帶者）；
    /// 幾何不可評估的地面不進像素分母、由
    /// WarningEngine CoverageAssessment 幾何平面
    /// 另計未覆蓋（maxEvaluableGroundM<6 即擋綠），
    /// 兩者合併才是完整分母。footprint 太小判
    /// evaluable=false（不可評估），不以 0/0 通過。
    /// valid 只計合理深度（z/預期地面比值
    /// 0.12–1.6：天空/飽和遠值與落差遠值不計
    /// 覆蓋，廉價合理性子集；整體 60% 閘門定義
    /// 不變，本分帶供結構性破洞判定與 shadow 記帳）。
    struct DepthCoverageBand: Equatable {
        var lane: String = "center"
        var nearM: Double = 0
        var farM: Double = 0
        var footprint: Int = 0
        var valid: Int = 0
        var evaluable: Bool = false
        var coverage: Double? {
            guard evaluable, footprint > 0 else { return nil }
            return Double(valid) / Double(footprint)
        }
        /// 結構性破洞：不可評估或覆蓋 <60%（現行
        /// 閘門值不盲改；整帶無效是空間結構問題，
        /// 不是門檻值調整）。
        var isStructuralHole: Bool {
            !evaluable || (coverage ?? 0) < 0.60
        }
    }

    /// 未知掃描詳細結果（P0-1）：區分「掃了、沒看到」
    /// （evaluable=true, obstacles=[]）與「看不見/不可評估」
    /// （evaluable=false，reason 說明）——舊版兩者都回 []，
    /// 呼叫端把盲區當淨空清確認軌跡。coverage 為走廊地面
    /// 足跡內有效深度覆蓋率（0–1）；truncated 表示 maxCount
    /// 截斷掉車道相關區塊。舊 unknownObstacles 保留相容，
    /// 但警告層應改用本型別（整合簽名見修復回報）。
    struct UnknownScanResult {
        var obstacles: [UnknownObstacle] = []
        var evaluable: Bool = false
        var coverage: Double = 0
        var truncated: Bool = false
        var reason: String?
        var captureT: TimeInterval = 0
        /// 分車道覆蓋率（P0：全域平均會掩蓋單側全盲——左
        /// 車道深度全無效、右＋中央湊滿 60% 仍 evaluable
        /// 並給左閃）。車道以預期地面 lat 切分：左
        /// [-laneHalf,-corridor)、中 [-corridor,corridor]、
        /// 右 (corridor,laneHalf]，覆蓋率為該車道地面足跡
        /// 內有效深度比例。laneEvaluable* 另要求足跡像素
        /// 達下限且該側影像三分區幾何可評估比例達標；
        /// 任一側車道不可評估時該車道不可判淨空、不可往
        /// 該側閃，結果同步 truncated 飽和（既有警告層路徑
        /// 降級＋擋方向）；中央車道不可評估則整體
        /// evaluable=false。
        var laneCoverageLeft: Double = 0
        var laneCoverageCenter: Double = 0
        var laneCoverageRight: Double = 0
        var laneEvaluableLeft: Bool = false
        var laneEvaluableCenter: Bool = false
        var laneEvaluableRight: Bool = false
        /// 本次掃描含落差候選（obstacles 內
        /// isDropOffCandidate 者）；存在即 truncated。
        var hasDropOffCandidate: Bool = false
        /// 落差層是否可評估：需地面比值 k（已校準 k=1 或
        /// 眾數估計成功）；k 估不出時不硬湊候選，此值
        /// false，警告層應降級（落差可能漏檢）。
        var dropOffEvaluable: Bool = false
        /// 有區塊經窄條抽取丟棄寬部餘部（見
        /// UnknownObstacle.stripRemainderDiscarded）；
        /// 為 true 時 truncated 同步為 true。
        var stripRemainderDiscarded: Bool = false
        /// 縱向側平面（側牆）旗標（右牆維修 A）：
        /// TierA（內緣離走廊 >0.75m）不發障礙物，改以
        /// 此旗標擋該側閃避車道；TierB（innerEdge
        /// ≤0.75m，含貼進走廊中央者）除發整形障礙外
        /// 亦依 latMed 符號設此旗標——中央 TierB 障礙
        /// 本身只占其區間，閃避評分可能導向牆側車道
        /// 穿牆，旗標封死該側。兩者皆只擋該側方向，
        /// 不進等級、不擋綠、不設 truncated、不進
        /// degraded。警告層只 OR 進 avoidDirection 的
        /// laneBlockedLeft/Right。
        var sidePlaneBlockedLeft: Bool = false
        var sidePlaneBlockedRight: Bool = false
        /// 被拒寬車道阻擋旗標曝光（欄位先備）：存在即
        /// truncated，警告層不可把該側當淨空。
        var rejectedWideLaneBlock: Bool = false
        /// Q5 分帶覆蓋記帳（9 帶，unevaluable 亦攜帶
        /// 已算出的分帶；空 = 掃描未達覆蓋統計段）。
        var coverageBands: [DepthCoverageBand] = []
        /// 最大連續 unknown 縱深（公尺，0.3m 橫格×
        /// 0.6m 縱格、格覆蓋 <60% 為 unknown）與其
        /// 車道（left/center/right，nil = 無）。
        var maxContinuousUnknownM: Double = 0
        var maxContinuousUnknownLane: String? = nil
        var saturatedNear: Bool = false
        var saturatedNearCount: Int = 0
        var generation: Int = 0
        var backend: Backend = .yolo26Depth
        /// unevaluable 與 [] 分明：evaluable=false 即
        /// 看不見，不可清確認/給綠。
        var isUnevaluable: Bool { !evaluable }
        var saturated: Bool {
            truncated || rejectedWideLaneBlock || saturatedNear
        }
    }

    /// 未知障礙掃描（相容入口）：只回區塊清單。不可評估與
    /// 淨空同為 []，新呼叫端請用 unknownObstaclesDetailed。
    func unknownObstacles(in map: DepthMap,
                          corridorHalfM: Double = GroundGeometry.corridorHalfWidthM,
                          maxCount: Int = 3,
                          session: Int? = nil,
                          now: TimeInterval = Date().timeIntervalSince1970,
                          expectedGroundZ: (Double, Double) -> Double?,
                          zToHorizontalFactor: (Double, Double) -> Double?,
                          lateralFactor: (Double, Double) -> Double?)
        -> [UnknownObstacle] {
        unknownObstaclesDetailed(
            in: map, corridorHalfM: corridorHalfM, maxCount: maxCount,
            session: session, now: now,
            expectedGroundZ: expectedGroundZ,
            zToHorizontalFactor: zToHorizontalFactor,
            lateralFactor: lateralFactor).obstacles
    }

    /// 未知障礙掃描詳細版。候選像素以雙門檻判定（k = 本圖
    /// 地面比值眾數，已校準 k=1）：
    /// core：ratio < 0.75k 且預期地面水平距離 − 實測水平
    /// 距離 > 0.30m；weak：ratio < 0.85k 且差 > 0.20m，只
    /// 接受窄高形狀（物理寬 ≤0.85m、高 ≥2×minHeight 且
    /// ≥3×寬）或前方牆面，3 圖確認、等級上限 caution。
    /// 舊版未校準 clamp(0.75k, 0.50, 0.85) 地板 0.50 使低於
    /// 半身高障礙全盲；新版 core 下限放寬至 0.40k 方向
    /// （clamp 0.40–0.82）並以 diff 條件＋地面簽名擋地面
    /// 薄片，weak 再補貼牆柱。估不出地面眾數時 core 退回
    /// 0.50、weak 0.60（形狀+diff 把關）。
    ///
    /// 覆蓋率 gate（P0-1）：幾何可評估像素占 valid 區 <8%
    /// 或走廊足跡（預期地面水平 ≤6.5m 且 |lat|≤2.2m）有效
    /// 深度覆蓋 <60% → unevaluable，不消耗掃描閘門時間戳。
    /// 閘門只在覆蓋通過後才登記（P1：無效掃描不消耗）。
    /// 覆蓋率另分左/中/右車道評估（P0）：中央不足整體
    /// unevaluable；側車道不足該側不可判淨空，結果
    /// truncated 飽和＋laneEvaluable* 標記。窄條抽取丟棄
    /// 寬部餘部、落差候選（ratio 突遠）存在時同樣
    /// truncated，閃避方向不可往該側導。
    ///
    /// 橫向範圍（P0-4）：掃描至 |lat|≤2.8m、接受 lat 區間
    /// 與 ±2.2m 車道相關範圍重疊的區塊（閃避車道上的柱子
    /// 不再被丟）；FOV 在近距本就看不到 ±2.2m 全寬，超出
    /// 畫面者以 widthTruncated 標記。maxCount 截斷在全部
    /// 合併後依「走廊重疊→阻擋牆面→距離」優先保留，
    /// 被截斷時 result.truncated 與每塊 resultTruncated 標記。
    ///
    /// 地面簽名（P0-2）：拒絕「貼齊可評估底列（非畫面底列，
    /// 低 tilt 時畫面底列預期地面 ≤0.5m 本就不可評估、舊
    /// 條件永不可達）＋寬幅（lat 跨 >1.8m 且寬 >45% valid
    /// 寬）＋距離強梯度＋比值近恆定＋填充率高」的整片地面。
    /// 窄柱貼底不殺、垂直牆面梯度低不殺、坡道地面寬片仍
    /// 殺（可通行面），坡道上窄障礙因寬幅條件不符而保留。
    ///
    /// 三個 closure 皆 (u, v)（roll 補償 ray 同時依賴 u/v）。
    /// expectedTiltDeg/RollDeg 提供時與 map 擷取姿態核對
    /// （±1°），不符回 unevaluable（pose 配對，P1）。
    /// session 變更自動重置閘門；session=nil 時以時鐘倒跳
    /// 自癒＋resetUnknownObstacleScanGate() 手動重置。
    func unknownObstaclesDetailed(
        in map: DepthMap,
        corridorHalfM: Double = GroundGeometry.corridorHalfWidthM,
        maxCount: Int = 3,
        session: Int? = nil,
        now: TimeInterval = Date().timeIntervalSince1970,
        expectedTiltDeg: Double? = nil,
        expectedRollDeg: Double? = nil,
        expectedGroundZ: (Double, Double) -> Double?,
        zToHorizontalFactor: (Double, Double) -> Double?,
        lateralFactor: (Double, Double) -> Double?)
        -> UnknownScanResult {
        // 分車道覆蓋（P0）：掃描途中填入，unevaluable 與
        // 正常結果都攜帶，呼叫端可知是哪一側不可判淨空。
        var laneCoverage = [Double](repeating: 0, count: 3)
        var laneEvaluable = [Bool](repeating: false, count: 3)
        // Q5 分帶記帳（覆蓋統計段填入，unevaluable
        // closure 以引用捕捉、回傳當下值）。
        var coverageBands: [DepthCoverageBand] = []
        var maxContinuousUnknownM: Double = 0
        var maxContinuousUnknownLane: String? = nil
        func unevaluable(_ reason: String,
                         coverage: Double = 0) -> UnknownScanResult {
            UnknownScanResult(
                obstacles: [], evaluable: false,
                coverage: coverage, truncated: false,
                reason: reason, captureT: map.captureT,
                laneCoverageLeft: laneCoverage[0],
                laneCoverageCenter: laneCoverage[1],
                laneCoverageRight: laneCoverage[2],
                laneEvaluableLeft: laneEvaluable[0],
                laneEvaluableCenter: laneEvaluable[1],
                laneEvaluableRight: laneEvaluable[2],
                coverageBands: coverageBands,
                maxContinuousUnknownM: maxContinuousUnknownM,
                maxContinuousUnknownLane:
                    maxContinuousUnknownLane,
                saturatedNear: map.saturatedNear,
                saturatedNearCount: map.saturatedNearCount,
                generation: map.generation,
                backend: map.backend)
        }
        let w = map.width, h = map.height
        guard map.isStructurallySane,
              corridorHalfM.isFinite, corridorHalfM > 0, maxCount > 0,
              now.isFinite else { return unevaluable("invalidInput") }
        guard map.isFresh(now: now) else {
            return unevaluable(map.captureT > now + 0.25
                               ? "futureCaptureT" : "staleDepthMap")
        }
        if let expectedTiltDeg, let poseTilt = map.poseTiltDeg,
           abs(expectedTiltDeg - poseTilt) > 1 {
            return unevaluable("poseMismatch")
        }
        if let expectedRollDeg, let poseRoll = map.poseRollDeg,
           abs(expectedRollDeg - poseRoll) > 1 {
            return unevaluable("poseMismatch")
        }
        let xLo = max(0, min(w, Int(Double(map.validRect.minX) * Double(w))))
        let xHi = max(0, min(w, Int(Double(map.validRect.maxX) * Double(w))))
        let yLo = max(0, min(h, Int(Double(map.validRect.minY) * Double(h))))
        let yHi = max(0, min(h, Int(Double(map.validRect.maxY) * Double(h))))
        guard xLo < xHi, yLo < yHi else {
            return unevaluable("emptyValidRect")
        }

        // 掃描串行化＋scratch 重用（P1 全圖配置）：取走緩衝
        // 避免 COW 複製，結束時歸還。valid 區每掃描重置，
        // 區外殘值不被讀取（BFS/候選只在 valid 區內）。
        scanLock.lock()
        defer { scanLock.unlock() }
        var horizontalOf = scratchHorizontal; scratchHorizontal = []
        var latOf = scratchLat; scratchLat = []
        var ratioOf = scratchRatio; scratchRatio = []
        var candidate = scratchCandidate; scratchCandidate = []
        var visited = scratchVisited; scratchVisited = []
        var coreMask = scratchCore; scratchCore = []
        defer {
            scratchHorizontal = horizontalOf
            scratchLat = latOf
            scratchRatio = ratioOf
            scratchCandidate = candidate
            scratchVisited = visited
            scratchCore = coreMask
        }
        if horizontalOf.count < w * h {
            horizontalOf = [Double](repeating: 0, count: w * h)
            latOf = [Double](repeating: 0, count: w * h)
            ratioOf = [Double](repeating: .nan, count: w * h)
            candidate = [Bool](repeating: false, count: w * h)
            visited = [Bool](repeating: false, count: w * h)
            coreMask = [Bool](repeating: false, count: w * h)
        }

        // 閘門預檢（不登記）：session 變更/時鐘倒跳先重置，
        // 同圖重掃直接 unevaluable；登記延後到覆蓋通過後，
        // 無效掃描不消耗時間戳（P1）。
        stateLock.lock()
        if let session, session != lastUnknownScanSession {
            lastUnknownScanSession = session
            lastUnknownScanCaptureT = -.infinity
        }
        if lastUnknownScanCaptureT > now + 0.25 {
            lastUnknownScanCaptureT = -.infinity
        }
        let gateBlocked = map.captureT <= lastUnknownScanCaptureT
        stateLock.unlock()
        guard !gateBlocked else { return unevaluable("duplicateCaptureT") }

        // 幾何格點插值：expected/factor 以倒數插值、lateral 以
        // atan 插值再 tan 還原（P1 邊緣誤差：tan 在畫面邊緣
        // 非線性強，線性插值 lateralFactor 系統性偏；倒數
        // 插值對 1/v 型地面距離近乎精確）。格距 x4/y8 與舊版
        // closure 呼叫量同級。NaN 格點只污染權重 >0 的像素
        // （P1：舊版 0×NaN 使格點正上方像素也變 NaN）。
        var nodeXs: [Int] = []
        var nx = xLo
        while nx < xHi - 1 { nodeXs.append(nx); nx += 4 }
        nodeXs.append(xHi - 1)
        var nodeYs: [Int] = []
        var ny = yLo
        while ny < yHi - 1 { nodeYs.append(ny); ny += 8 }
        nodeYs.append(yHi - 1)
        let gridW = nodeXs.count, gridH = nodeYs.count
        var gridExpectedInv = [Double](repeating: .nan, count: gridW * gridH)
        var gridFactorInv = [Double](repeating: .nan, count: gridW * gridH)
        var gridLateralAngle = [Double](repeating: .nan, count: gridW * gridH)
        for (gy, py) in nodeYs.enumerated() {
            for (gx, px) in nodeXs.enumerated() {
                let cam = map.cameraPoint(px: px, py: py)
                guard cam.u >= 0, cam.u <= 1, cam.v >= 0, cam.v <= 1,
                      let expected = expectedGroundZ(cam.u, cam.v),
                      let factor = zToHorizontalFactor(cam.u, cam.v),
                      let lateral = lateralFactor(cam.u, cam.v),
                      expected.isFinite, expected > 0,
                      factor.isFinite, factor > 0,
                      lateral.isFinite,
                      expected * factor > 0.5 else { continue }
                let gi = gy * gridW + gx
                gridExpectedInv[gi] = 1 / expected
                gridFactorInv[gi] = 1 / factor
                gridLateralAngle[gi] = atan(lateral)
            }
        }
        var colSeg = [Int](repeating: 0, count: w)
        var colTx = [Double](repeating: 0, count: w)
        for x in xLo..<xHi {
            var gx = 0
            while gx < gridW - 2, nodeXs[gx + 1] < x { gx += 1 }
            colSeg[x] = gx
            let x0 = nodeXs[gx], x1 = nodeXs[min(gx + 1, gridW - 1)]
            colTx[x] = x1 > x0
                ? min(max(Double(x - x0) / Double(x1 - x0), 0), 1) : 0
        }
        var rowSeg = [Int](repeating: 0, count: h)
        var rowTy = [Double](repeating: 0, count: h)
        for y in yLo..<yHi {
            var gy = 0
            while gy < gridH - 2, nodeYs[gy + 1] < y { gy += 1 }
            rowSeg[y] = gy
            let y0 = nodeYs[gy], y1 = nodeYs[min(gy + 1, gridH - 1)]
            rowTy[y] = y1 > y0
                ? min(max(Double(y - y0) / Double(y1 - y0), 0), 1) : 0
        }
        func sampleGrid(_ grid: [Double], x: Int, y: Int) -> Double {
            let gx = colSeg[x], gy = rowSeg[y]
            let tx = colTx[x], ty = rowTy[y]
            let gx1 = min(gx + 1, gridW - 1), gy1 = min(gy + 1, gridH - 1)
            let corners: [(Double, Double)] = [
                (grid[gy * gridW + gx], (1 - tx) * (1 - ty)),
                (grid[gy * gridW + gx1], tx * (1 - ty)),
                (grid[gy1 * gridW + gx], (1 - tx) * ty),
                (grid[gy1 * gridW + gx1], tx * ty),
            ]
            var sum = 0.0
            for (value, weight) in corners where weight > 0 {
                guard value.isFinite else { return .nan }
                sum += value * weight
            }
            return sum
        }

        // 逐像素幾何量、比值與覆蓋統計。laneHalfM 為車道
        // 相關接受半寬（P0-4 至少 ±2.2m），scanHalfM 再外擴
        // 0.6m 讓區塊完整成形測寬。
        let laneHalfM = max(corridorHalfM + 1.6, 2.2)
        let scanHalfM = laneHalfM + 0.6
        var evaluatedPixels = 0
        var corridorFootprint = 0
        var corridorValid = 0
        // 分車道足跡/有效深度（P0）＋影像三分區幾何可評估
        // 像素：足跡分母只含幾何可評估像素，幾何單側全死
        // 時該側足跡為零、覆蓋率無定義，須由三分區幾何
        // 比例另行把關，不可 0/0 當通過。
        var laneFootprint = [Int](repeating: 0, count: 3)
        var laneValid = [Int](repeating: 0, count: 3)
        var thirdEvaluated = [Int](repeating: 0, count: 3)
        // Q5 分帶累計：[lane][band] 足跡/合理有效；
        // 連續 unknown 格：橫格 16（lat -2.4..2.4
        // 步進 0.3）× 縱格 10（0..6 步進 0.6）。
        var bandFootprint = [[Int]](
            repeating: [Int](repeating: 0, count: 3),
            count: 3)
        var bandValid = [[Int]](
            repeating: [Int](repeating: 0, count: 3),
            count: 3)
        var cellFootprint = [[Int]](
            repeating: [Int](repeating: 0, count: 10),
            count: 16)
        var cellValid = [[Int]](
            repeating: [Int](repeating: 0, count: 10),
            count: 16)
        var bottomEvaluableY = [Int](repeating: -1, count: w)
        for y in yLo..<yHi {
            for x in xLo..<xHi {
                let idx = y * w + x
                ratioOf[idx] = .nan
                horizontalOf[idx] = 0
                latOf[idx] = 0
                candidate[idx] = false
                visited[idx] = false
                coreMask[idx] = false
                let expectedInv = sampleGrid(gridExpectedInv, x: x, y: y)
                let factorInv = sampleGrid(gridFactorInv, x: x, y: y)
                let lateralAngle = sampleGrid(gridLateralAngle, x: x, y: y)
                guard expectedInv.isFinite, expectedInv > 0,
                      factorInv.isFinite, factorInv > 0,
                      lateralAngle.isFinite else { continue }
                let expected = 1 / expectedInv
                let factor = 1 / factorInv
                let lateral = tan(lateralAngle)
                evaluatedPixels += 1
                let third = min(2, max(0, (x - xLo) * 3
                                       / max(xHi - xLo, 1)))
                thirdEvaluated[third] += 1
                if y > bottomEvaluableY[x] { bottomEvaluableY[x] = y }
                let expectedHorizontal = expected * factor
                let expectedLat = expectedHorizontal * lateral
                let inFootprint = expectedHorizontal <= 6.5
                    && abs(expectedLat) <= laneHalfM
                // 車道索引：0 左 / 1 中 / 2 右（預期地面 lat）。
                // 覆蓋切分用身體覆蓋半寬 ±0.6，不隨提示走廊
                // 60cm 縮窄放寬中央車道 evaluable 閘門。
                let coverageHalfM = max(
                    corridorHalfM, GroundGeometry.coverageHalfWidthM)
                let lane = expectedLat < -coverageHalfM ? 0
                    : (expectedLat > coverageHalfM ? 2 : 1)
                if inFootprint {
                    corridorFootprint += 1
                    laneFootprint[lane] += 1
                }
                // Q5 分帶足跡（3–6m 遠帶只計至宣稱
                // 上限 6m，6.5m 掃描餘裕不進覆蓋宣稱）。
                let band = expectedHorizontal <= 1.2 ? 0
                    : expectedHorizontal <= 3.0 ? 1 : 2
                let inBandFootprint = inFootprint
                    && expectedHorizontal <= 6.0
                if inBandFootprint {
                    bandFootprint[lane][band] += 1
                    let latBin = min(15, max(0, Int(
                        (expectedLat + 2.4) / 0.3)))
                    let distBin = min(9, max(0, Int(
                        expectedHorizontal / 0.6)))
                    cellFootprint[latBin][distBin] += 1
                }
                let z = Double(map.values[idx])
                if z.isFinite, z > 0.1, z < 30 {
                    ratioOf[idx] = z / expected
                    horizontalOf[idx] = z * factor
                    latOf[idx] = horizontalOf[idx] * lateral
                    if inFootprint {
                        corridorValid += 1
                        laneValid[lane] += 1
                    }
                    // 合理性子集：天空/飽和遠值（比值
                    // 遠大於地面）與落差遠值不計分帶
                    // 覆蓋；近障礙（比值小）是已看見，
                    // 計覆蓋。整體 60% 閘門不因此改變。
                    if inBandFootprint,
                       ratioOf[idx] >= 0.12,
                       ratioOf[idx] <= 1.6 {
                        bandValid[lane][band] += 1
                        let latBin = min(15, max(0, Int(
                            (expectedLat + 2.4) / 0.3)))
                        let distBin = min(9, max(0, Int(
                            expectedHorizontal / 0.6)))
                        cellValid[latBin][distBin] += 1
                    }
                }
            }
        }
        let validArea = Double((xHi - xLo) * (yHi - yLo))
        let geometryCoverage = Double(evaluatedPixels) / validArea
        let coverage = corridorFootprint > 0
            ? Double(corridorValid) / Double(corridorFootprint) : 0
        // 分車道覆蓋率 gate（P0）：每車道足跡須達下限
        // （太小＝該車道幾乎不在視野/幾何內，不可判淨空）、
        // 有效深度覆蓋 ≥60%、且該側影像三分區幾何可評估
        // 比例 ≥4%（全域門檻 8% 的一半，擋單側幾何全死
        // 而足跡分母同步消失的假通過）。
        let minLaneFootprint = max(64, Int(validArea * 0.003))
        for lane in 0..<3 {
            laneCoverage[lane] = laneFootprint[lane] > 0
                ? Double(laneValid[lane])
                    / Double(laneFootprint[lane]) : 0
            let thirdArea = validArea / 3
            let thirdGeometry = thirdArea > 0
                ? Double(thirdEvaluated[lane]) / thirdArea : 0
            laneEvaluable[lane] = laneFootprint[lane]
                >= minLaneFootprint
                && laneCoverage[lane] >= 0.60
                && thirdGeometry >= 0.04
        }
        // Q5 分帶結果組裝：足跡下限防遠帶像素太少
        // 0/0 假通過（不可評估即結構性破洞候選，
        // 由 WarningEngine 依車道/距離分級擋綠/擋側）。
        let minBandFootprint = max(24, Int(validArea * 0.0003))
        let laneNames = ["left", "center", "right"]
        let bandEdges: [(Double, Double)] = [
            (0, 1.2), (1.2, 3.0), (3.0, 6.0)]
        coverageBands = (0..<3).flatMap { lane in
            (0..<3).map { band in
                DepthCoverageBand(
                    lane: laneNames[lane],
                    nearM: bandEdges[band].0,
                    farM: bandEdges[band].1,
                    footprint: bandFootprint[lane][band],
                    valid: bandValid[lane][band],
                    evaluable: bandFootprint[lane][band]
                        >= minBandFootprint)
            }
        }
        // 最大連續 unknown：逐橫格沿縱深找連續
        // unknown 格（足跡 ≥8 且覆蓋 <60%）最長跑。
        for latBin in 0..<16 {
            var run = 0
            for distBin in 0..<10 {
                let fp = cellFootprint[latBin][distBin]
                let unknown = fp >= 8
                    && Double(cellValid[latBin][distBin])
                        < Double(fp) * 0.60
                run = unknown ? run + 1 : 0
                if Double(run) * 0.6
                    > maxContinuousUnknownM {
                    maxContinuousUnknownM = Double(run) * 0.6
                    let latCenter = -2.4
                        + (Double(latBin) + 0.5) * 0.3
                    maxContinuousUnknownLane =
                        latCenter < -0.6 ? "left"
                        : latCenter > 0.6 ? "right" : "center"
                }
            }
        }
        let sideLaneInsufficient = !laneEvaluable[0]
            || !laneEvaluable[2]
        // 覆蓋率 gate（P0-1）：分不清盲或空時誠實 unevaluable，
        // 且不登記閘門，姿態/深度恢復後同圖可重掃。中央
        // 車道不可評估即整體 unevaluable；側車道不足不
        // 丟棄中央/另一側的障礙資訊，但該側不可判淨空，
        // 結果以 truncated 飽和＋laneEvaluable* 標記，
        // 警告層不可往不足側給閃避方向。
        guard geometryCoverage >= 0.08,
              corridorFootprint >= Int(validArea * 0.01),
              coverage >= 0.60,
              laneEvaluable[1] else {
            return unevaluable("insufficientCoverage",
                               coverage: coverage)
        }
        // 覆蓋通過才登記閘門（原子複查，擋並行同圖雙掃）。
        stateLock.lock()
        guard map.captureT > lastUnknownScanCaptureT else {
            stateLock.unlock()
            return unevaluable("duplicateCaptureT", coverage: coverage)
        }
        lastUnknownScanCaptureT = map.captureT
        stateLock.unlock()

        // 雙門檻 k（地面比值眾數）。已校準 k=1；未校準估計
        // 眾數；估不出退回保守固定值且 weak 形狀把關。
        let coreLimit: Double
        let weakLimit: Double
        // 地面比值 k 保留供落差偵測（ratio 突遠於 k）；
        // 估不出時 nil，落差層誠實標不可評估，不硬湊。
        let groundK: Double?
        if map.scaleCalibrated {
            groundK = 1
            coreLimit = 0.75
            weakLimit = 0.85
        } else if let groundRatio = Self.estimateGroundRatio(
            map: map, xLo: xLo, xHi: xHi, yLo: yLo, yHi: yHi,
            ratioOf: ratioOf, horizontalOf: horizontalOf) {
            groundK = groundRatio
            coreLimit = min(max(0.75 * groundRatio, 0.40), 0.82)
            weakLimit = min(max(0.85 * groundRatio, 0.45), 0.92)
        } else {
            groundK = nil
            coreLimit = 0.50
            weakLimit = 0.60
        }

        // 候選遮罩（weak 門檻）＋ core 子遮罩。diff = 預期
        // 地面水平距離 − 實測水平距離（由 ratio 反推預期值）。
        for y in yLo..<yHi {
            for x in xLo..<xHi {
                let idx = y * w + x
                let z = Double(map.values[idx])
                guard z.isFinite, z > 0.2,
                      ratioOf[idx].isFinite, ratioOf[idx] > 0,
                      ratioOf[idx] < weakLimit,
                      horizontalOf[idx] > 0, horizontalOf[idx] <= 6,
                      abs(latOf[idx]) <= scanHalfM else { continue }
                let expectedHorizontal = horizontalOf[idx] / ratioOf[idx]
                let diff = expectedHorizontal - horizontalOf[idx]
                guard diff > 0.20 else { continue }
                candidate[idx] = true
                if ratioOf[idx] < coreLimit, diff > 0.30 {
                    coreMask[idx] = true
                }
            }
        }

        let validW = xHi - xLo, validH = yHi - yLo
        let minArea = max(24, validW * validH / 3000)
        let minWidth = max(3, validW / 72)
        let minHeight = max(8, validH / 64)

        // 8-連通 BFS 逐區塊統計。found 保留 lat 區間與優先級
        // 資訊，合併/截斷在全部區塊成形後才做（P1 merge 在
        // maxCount 截斷：舊版邊收邊截，後到碎片永遠合不進來）。
        var found: [(obstacle: UnknownObstacle, latLo: Double,
                     latHi: Double, corridorOverlap: Bool)] = []
        // 車道相關寬塊被整塊拒絕（非前方牆面）時標記：
        // 該處實際有東西但未進清單，結果須標 truncated
        // 讓警告層飽和降級＋擋方向，車道不可因此看似淨空。
        var rejectedWideLaneBlock = false
        // 縱向側平面 TierA/TierB 側擋累積（右牆維修 A）。
        var sidePlaneBlockedLeft = false
        var sidePlaneBlockedRight = false
        // 窄條抽取丟棄寬部餘部（P0）：柱貼牆只報柱、牆面
        // 被丟棄時，該側實際仍有東西，結果須 truncated
        // 飽和，不可往丟棄側閃。
        var stripRemainderDiscarded = false
        for startY in yLo..<yHi {
            for startX in xLo..<xHi {
                let start = startY * w + startX
                guard candidate[start], !visited[start] else { continue }
                var stack = [start]
                visited[start] = true
                var depths: [Double] = []
                var lats: [Double] = []
                var ratios: [Double] = []
                var pixelXs: [Int] = []
                var pixelCore: [Bool] = []
                var coreCount = 0
                var minX = startX, maxX = startX
                var minY = startY, maxY = startY
                var touchesScanEdge = false
                var touchesEvaluableBottom = false
                var blockStripDiscarded = false
                while let idx = stack.popLast() {
                    depths.append(horizontalOf[idx])
                    lats.append(latOf[idx])
                    ratios.append(ratioOf[idx])
                    let x = idx % w, y = idx / w
                    pixelXs.append(x)
                    pixelCore.append(coreMask[idx])
                    if coreMask[idx] { coreCount += 1 }
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                    if abs(latOf[idx]) >= scanHalfM - 0.05
                        || x <= xLo + 1 || x >= xHi - 2 {
                        touchesScanEdge = true
                    }
                    if bottomEvaluableY[x] >= 0,
                       y >= bottomEvaluableY[x] - 2 {
                        touchesEvaluableBottom = true
                    }
                    for dy in -1...1 {
                        let ny2 = y + dy
                        guard ny2 >= yLo, ny2 < yHi else { continue }
                        for dx in -1...1 {
                            let nx2 = x + dx
                            guard nx2 >= xLo, nx2 < xHi else { continue }
                            let nIdx = ny2 * w + nx2
                            if candidate[nIdx], !visited[nIdx] {
                                visited[nIdx] = true
                                stack.append(nIdx)
                            }
                        }
                    }
                }
                var widthPx = maxX - minX + 1
                var heightPx = maxY - minY + 1
                // 最小面積/高度/寬度（P1）：先以弱下限放行進
                // 分類，core/weak 各自再驗形狀，窄柱不被寬度
                // 下限誤殺、噪聲串過不了面積/高度。
                guard depths.count >= max(16, minArea * 3 / 5),
                      widthPx >= 3,
                      heightPx >= minHeight else { continue }
                var sortedDepths = depths.sorted()
                var sortedRatios = ratios.sorted()
                var sortedLats = lats.sorted()
                func pct(_ sorted: [Double], _ q: Double) -> Double {
                    sorted[Int(Double(sorted.count - 1) * q)]
                }
                var depthP10 = pct(sortedDepths, 0.10)
                var depthP90 = pct(sortedDepths, 0.90)
                var ratioP10 = pct(sortedRatios, 0.10)
                var ratioP90 = pct(sortedRatios, 0.90)
                var fullLatLo = pct(sortedLats, 0.05)
                var fullLatHi = pct(sortedLats, 0.95)
                var physicalWidth = fullLatHi - fullLatLo
                // 騎樓柱貼牆垂直條掃描（P1）：柱與牆面/地面
                // 連成寬塊時，寬塊拒絕會把柱一起丟掉。先在
                // 寬塊內找 core 像素密集的窄欄群（柱身比牆面
                // 近、core 占比高），抽出窄高條改以該條統計
                // 分類；找不到才走寬塊/牆面判定。
                if physicalWidth > 1.2 {
                    var columnCore: [Int: Int] = [:]
                    for i in pixelXs.indices where pixelCore[i] {
                        columnCore[pixelXs[i], default: 0] += 1
                    }
                    let stripColumns = columnCore
                        .filter { $0.value >= minHeight * 2 }
                        .map(\.key).sorted()
                    var bestGroup: [Int] = []
                    var group: [Int] = []
                    for col in stripColumns {
                        if let last = group.last, col - last > 2 {
                            if group.count > bestGroup.count {
                                bestGroup = group
                            }
                            group = []
                        }
                        group.append(col)
                    }
                    if group.count > bestGroup.count {
                        bestGroup = group
                    }
                    if bestGroup.count >= 3,
                       bestGroup.count <= max(minWidth * 3, 12) {
                        let columnSet = Set(bestGroup)
                        var stripDepths: [Double] = []
                        var stripLats: [Double] = []
                        var stripRatios: [Double] = []
                        var stripCore = 0
                        for i in pixelXs.indices
                        where columnSet.contains(pixelXs[i]) {
                            stripDepths.append(depths[i])
                            stripLats.append(lats[i])
                            stripRatios.append(ratios[i])
                            if pixelCore[i] { stripCore += 1 }
                        }
                        let stripSortedLats = stripLats.sorted()
                        let stripWidth = stripLats.isEmpty ? 9
                            : pct(stripSortedLats, 0.95)
                                - pct(stripSortedLats, 0.05)
                        if stripDepths.count
                            >= max(16, minArea * 3 / 5),
                           stripWidth <= 0.85 {
                            // 丟棄餘部標記（P0）：原寬塊與車道
                            // 相關、且被丟棄像素達實質規模時，
                            // 餘部（牆面等）不可默默消失——
                            // 標飽和，閃避不可往餘部側導。
                            let discardedCount = depths.count
                                - stripDepths.count
                            if discardedCount
                                >= max(16, minArea * 3 / 5),
                               fullLatHi >= -laneHalfM,
                               fullLatLo <= laneHalfM {
                                blockStripDiscarded = true
                                stripRemainderDiscarded = true
                            }
                            depths = stripDepths
                            lats = stripLats
                            ratios = stripRatios
                            coreCount = stripCore
                            widthPx = bestGroup.count
                            heightPx = max(heightPx, minHeight * 2)
                            sortedDepths = depths.sorted()
                            sortedRatios = ratios.sorted()
                            sortedLats = stripSortedLats
                            depthP10 = pct(sortedDepths, 0.10)
                            depthP90 = pct(sortedDepths, 0.90)
                            ratioP10 = pct(sortedRatios, 0.10)
                            ratioP90 = pct(sortedRatios, 0.90)
                            fullLatLo = pct(sortedLats, 0.05)
                            fullLatHi = pct(sortedLats, 0.95)
                            physicalWidth = fullLatHi - fullLatLo
                        }
                    }
                }
                // 地面簽名（P0-2）：寬幅＋貼可評估底列＋強梯度
                // ＋比值恆定＋高填充 = 整片地面（平地/坡道面）。
                // 窄障礙（柱/箱）寬幅不符不殺；牆面梯度低不殺。
                let fillRatio = Double(depths.count)
                    / Double(widthPx * heightPx)
                if touchesEvaluableBottom,
                   physicalWidth > 1.8,
                   widthPx > validW * 45 / 100,
                   depthP90 > depthP10 * 1.9,
                   ratioP90 - ratioP10 < 0.18,
                   fillRatio > 0.55 {
                    continue
                }
                // 近面子集統計（distance/lat/半寬同源，P1-9）；
                // L 形障礙遠臂 lat 區間另以全區塊區間併入接受
                // 與半寬（P1 near-face lat 區間：近面窄、遠臂
                // 侵入車道者不可只看近面放行閃避）。
                let nearBand = max(depthP10 * 1.25, depthP10 + 0.4)
                var nearLats: [Double] = []
                nearLats.reserveCapacity(depths.count)
                for i in depths.indices where depths[i] <= nearBand {
                    nearLats.append(lats[i])
                }
                guard nearLats.count >= 8 else { continue }
                nearLats.sort()
                let latM = nearLats[nearLats.count / 2]
                let nearLatLo = pct(nearLats, 0.05)
                let nearLatHi = pct(nearLats, 0.95)
                let latLo = min(nearLatLo, fullLatLo)
                let latHi = max(nearLatHi, fullLatHi)
                // 車道相關接受（P0-4）：區間與 ±laneHalfM 重疊。
                guard latHi >= -laneHalfM, latLo <= laneHalfM
                else { continue }
                let corridorOverlap = latHi >= -corridorHalfM
                    && latLo <= corridorHalfM
                // 形狀分類（雙門檻，P1）。
                let standardSize = depths.count >= minArea
                    && widthPx >= minWidth && heightPx >= minHeight
                let narrowTall = physicalWidth <= 0.85
                    && heightPx >= max(minHeight * 2, widthPx * 3)
                    && depths.count >= max(16, minArea * 3 / 5)
                let isCore = coreCount >= max(16, depths.count / 4)
                // 寬塊（>1.2m）：只保留走廊內低梯度前方牆面/
                // 車頭阻擋；車道旁寬車身與寬扁地面殘片不進
                // 清單（P1 tooClose 寬車輛/寬塊），但此處已
                // 通過車道相關接受（區間與 ±laneHalfM 重疊），
                // 整塊拒絕必須標飽和：舊版默默丟棄使閃避
                // 車道看似淨空、給出假方向。標記後結果
                // truncated，警告層降級＋擋方向（stop）。
                let isWall = physicalWidth > 1.2 && corridorOverlap
                    && depthP90 <= depthP10 * 1.35
                    && heightPx >= minHeight * 2
                    && depths.count >= minArea
                // 縱向側平面分類（右牆維修 A）：沿行進方向
                // 延伸、lat 穩定的側牆面。判準（全區塊像素，
                // forward = horizontalOf 水平距離）：
                // - forward 延伸 depthP95−depthP05 ≥ 1.2m
                // - lat 穩定：lat p90−p10 ≤ min(0.35,
                //   0.18+0.03×depthP50)，且近/遠三分位
                //   bin 中位斜率 |dlat/dforward| ≤ 0.12
                //   （穩健斜率，不用逐像素回歸吃噪聲）
                // - 同側：lat p10/p90 同號（不跨走廊中心）
                // - 非貼臉大量像素：近面 ≥0.35m 且區塊
                //   ≤ valid 面積 35%（貼臉大片是近物/遮擋，
                //   不可當側牆抑制）
                // - 殘差突出物：朝走廊殘差 >0.22m 的像素
                //   在 0.5m forward bin 內成簇（牆上突出柱/
                //   掛物）→ 整塊不抑制，保留一般未知障礙
                //   （殘差抽取的保守版：不切分，只放棄抑制）
                // 永不抑制：前方牆面 blocksAhead（isWall）、
                // weak 窄柱（strength 判定在下，weak 只走
                // narrowTall/isWall，兩者皆在此排除）、窄條
                // 抽取丟棄餘部者（抽出的就是柱）、落差候選
                // （獨立路徑不經此處）、已知 YOLO（不在此層）。
                // 相對錨定圖（V2/DA3-Small）不抑制（安全
                // 選擇）：相對深度經地面錨定，延伸/斜率的
                // 公尺判準不可信，誤抑制會把真障礙洗掉；
                // 相對模式右牆仍發障礙，但 B/C 的實測寬度
                // 薄盒＋不對稱區間已修大方塊與假侵入走廊，
                // 殘留只是該側車道保守阻擋，不假淨空。
                let depthP05 = pct(sortedDepths, 0.05)
                let depthP50 = pct(sortedDepths, 0.50)
                let depthP95 = pct(sortedDepths, 0.95)
                let latP10 = pct(sortedLats, 0.10)
                let latP90 = pct(sortedLats, 0.90)
                let latMed = sortedLats[sortedLats.count / 2]
                let latSpread90 = latP90 - latP10
                var sidePlaneInnerEdge: Double? = nil
                if isCore, !isWall, !blockStripDiscarded,
                   !map.isRelativeAnchored,
                   depths.count >= minArea,
                   heightPx >= minHeight,
                   depthP95 - depthP05 >= 1.2,
                   depthP10 >= 0.35,
                   Double(depths.count) <= validArea * 0.35,
                   (latP10 > 0 && latP90 > 0)
                       || (latP10 < 0 && latP90 < 0),
                   latSpread90
                       <= min(0.35, 0.18 + 0.03 * depthP50) {
                    // 近/遠三分位 bin 中位斜率（穩健）。
                    let paired = zip(depths, lats)
                        .sorted { $0.0 < $1.0 }
                    let third = max(1, paired.count / 3)
                    let nearBin = Array(paired.prefix(third))
                    let farBin = Array(paired.suffix(third))
                    func medianOf(_ xs: [Double]) -> Double {
                        let s = xs.sorted()
                        return s[s.count / 2]
                    }
                    let dNear = medianOf(nearBin.map { $0.0 })
                    let dFar = medianOf(farBin.map { $0.0 })
                    let slope = dFar > dNear + 0.3
                        ? abs(medianOf(farBin.map { $0.1 })
                              - medianOf(nearBin.map { $0.1 }))
                            / (dFar - dNear)
                        : Double.infinity
                    // 殘差突出簇：朝走廊殘差 >0.22m 者依
                    // 0.5m forward bin 計數，任一 bin 達簇
                    // 門檻即有突出物，整塊不抑制。
                    var protrusionBins: [Int: Int] = [:]
                    for i in depths.indices {
                        let residual = latMed > 0
                            ? latMed - lats[i] : lats[i] - latMed
                        if residual > 0.22 {
                            protrusionBins[Int(depths[i] / 0.5),
                                           default: 0] += 1
                        }
                    }
                    let clusterThreshold = max(24, minArea / 2)
                    let hasProtrusion = protrusionBins.values
                        .contains { $0 >= clusterThreshold }
                    if slope <= 0.12, !hasProtrusion {
                        sidePlaneInnerEdge = abs(latMed)
                            - latSpread90 / 2 - 0.10
                    }
                }
                if let innerEdge = sidePlaneInnerEdge,
                   innerEdge > 0.75 {
                    // TierA：內緣離走廊 >0.75m，不發障礙，
                    // 只擋該側閃避車道；不設 truncated、
                    // 不進等級/不擋綠（警告層語意）。
                    if latMed < 0 {
                        sidePlaneBlockedLeft = true
                    } else {
                        sidePlaneBlockedRight = true
                    }
                    continue
                }
                if physicalWidth > 1.2, !isWall,
                   sidePlaneInnerEdge == nil {
                    rejectedWideLaneBlock = true
                    continue
                }
                let strength: UnknownObstacle.Strength
                if isCore {
                    guard standardSize || narrowTall || isWall
                        || sidePlaneInnerEdge != nil
                    else { continue }
                    strength = .core
                } else {
                    // weak 只給窄高形狀或前方牆面，防地面/背景
                    // 大片弱訊號灌成障礙。
                    guard narrowTall || isWall else { continue }
                    strength = .weak
                }
                // 距離不確定性 pad（P1）：距離越遠/未校準，
                // lat 換算誤差越大，不可假裝精確。halfWidth
                // 安全公式與決策區間共用同一 pad。
                let uncertaintyPad = map.scaleCalibrated
                    ? 0.05 + depthP10 * 0.015
                    : 0.10 + depthP10 * 0.03
                // 實測跨度（右牆維修 B）：全區塊 lat
                // p5–p95 跨度（latLo/latHi 已併近面子集），
                // 加餘裕前的值；雷達寬度只准用此值。
                let measuredWidthM = min(
                    max(latHi - latLo, 0.05), 12.0)
                var halfWidth: Double
                var decisionLo: Double
                var decisionHi: Double
                var obstacleLatM = latM
                var cautionOnly = strength == .weak
                if let innerEdge = sidePlaneInnerEdge {
                    // TierB（innerEdge ≤ 0.75）：側牆侵入
                    // 閃避車道/走廊邊，發整形障礙。halfWidth
                    // 只反映平面 lat 散布＋0.10，不加 0.35
                    // 下限、不加 touchesScanEdge 0.4（截斷
                    // 的是 forward 延伸、非 lat 寬度）；
                    // blocksAhead=false；innerEdge ≥ 0.35
                    // 等級封頂 caution，< 0.35（貼進走廊）
                    // 恢復 core 全等級。latM 用平面中位。
                    // 亦依 latMed 符號設側擋旗標（與 TierA
                    // 同語意）：中央 TierB 只發區間障礙時
                    // 閃避可能導向牆側穿牆，旗標封死該側；
                    // 只影響 avoidDirection OR，不影響
                    // 警告等級/綠燈/degraded。
                    if latMed < 0 {
                        sidePlaneBlockedLeft = true
                    } else {
                        sidePlaneBlockedRight = true
                    }
                    halfWidth = min(
                        max(latSpread90 / 2 + 0.10, 0.15), 0.35)
                    obstacleLatM = latMed
                    decisionLo = latP10 - 0.10
                    decisionHi = latP90 + 0.10
                    cautionOnly = innerEdge >= 0.35
                } else {
                    halfWidth = max(
                        0.35, (pct(nearLats, 0.90)
                               - pct(nearLats, 0.10)) / 2 / 0.8)
                    // 涵蓋 L 形遠臂區間（以 latM 為中心的最遠端）。
                    halfWidth = max(halfWidth, latM - latLo,
                                    latHi - latM)
                    halfWidth += uncertaintyPad
                    if touchesScanEdge { halfWidth += 0.4 }
                    halfWidth = min(halfWidth, 6.0)
                    // 決策區間（C-lite）：實測區間＋pad；
                    // touchesScanEdge 的 +0.4 只加截斷側
                    // （區塊所在側的外側），非截斷側不對稱
                    // 外擴。跨中心又截斷者兩側皆加（fail-
                    // closed）。窄條抽取丟棄餘部者餘部側
                    // 未知，兩側皆加 0.4。
                    decisionLo = latLo - uncertaintyPad
                    decisionHi = latHi + uncertaintyPad
                    if touchesScanEdge {
                        if latLo < 0, latHi > 0 {
                            decisionLo -= 0.4
                            decisionHi += 0.4
                        } else if latM >= 0 {
                            decisionHi += 0.4
                        } else {
                            decisionLo -= 0.4
                        }
                    }
                    if blockStripDiscarded {
                        decisionLo -= 0.4
                        decisionHi += 0.4
                    }
                }
                // 決策區間必須涵蓋 latM 本身（統計子集
                // 不一致時 fail-closed 擴到涵蓋）。
                decisionLo = min(decisionLo, obstacleLatM)
                decisionHi = max(decisionHi, obstacleLatM)
                let obstacle = UnknownObstacle(
                    distance: depthP10, latM: obstacleLatM,
                    halfWidthM: halfWidth,
                    bearingDeg: atan2(obstacleLatM, depthP10)
                        * 180 / .pi,
                    pixelCount: depths.count, captureT: map.captureT,
                    widthTruncated: touchesScanEdge
                        || blockStripDiscarded,
                    strength: strength,
                    requiredConfirmations: strength == .core ? 2 : 3,
                    maxCautionOnly: cautionOnly,
                    blocksAhead: isWall
                        && sidePlaneInnerEdge == nil,
                    resultTruncated: false,
                    corePixelCount: coreCount,
                    modelVersion: map.modelVersion,
                    isDropOffCandidate: false,
                    stripRemainderDiscarded: blockStripDiscarded,
                    measuredWidthM: sidePlaneInnerEdge != nil
                        ? min(max(latSpread90, 0.05), 12.0)
                        : measuredWidthM,
                    latLoM: decisionLo, latHiM: decisionHi)
                // found 存真決策區間（C-lite），corridorOverlap
                // 以區間與走廊重疊重算（貼邊算進）。
                found.append((obstacle, decisionLo, decisionHi,
                              decisionHi >= -corridorHalfM
                                  && decisionLo <= corridorHalfM))
            }
        }

        // 落差/負障礙候選（P0）：舊版只收比地面近者，路緣
        // 落差/下樓梯/坑洞永不候選，閃避可能導向落差。
        // 偵測地面深度突遠：ratio > 1.18k 且實測水平比
        // 預期地面遠 >0.35m、預期地面在 0.7–4.5m 內。
        // 路緣 0.15m 落差在手機高 ~1.2m 時 ratio 約 1.125、
        // 邊緣處差約 0.3m 起，門檻再低會被深度噪聲/下坡
        // 灌爆；故本層定位為「候選＋降級」：以車道×0.5m
        // 距離 bin 聚合（像素達 minArea 才成立，擋噪聲），
        // distance 取 bin 內預期地面距離平均（落差邊緣），
        // lat 取邊緣 lat（實測 lat/ratio）。下坡/開口/遠牆
        // 亦可能觸發，故 maxCautionOnly、不單獨升 danger，
        // 但存在即 truncated 飽和擋方向。殘留：淺落差
        // （<~0.15m 且近距）、深度無效的坑面（靠分車道
        // 覆蓋率擋）、k 估不出時整層不可評估
        // （dropOffEvaluable=false）仍可能漏檢。
        var hasDropOffCandidate = false
        if let groundK {
            struct DropBin {
                var count = 0
                var latSum = 0.0
                var latSqSum = 0.0
                var distSum = 0.0
                // bin 內實測 edgeLat 跨度（measuredWidthM
                // 唯一來源，禁止以安全 halfWidth 直徑
                // 冒充實測寬度）。
                var minLat = Double.infinity
                var maxLat = -Double.infinity
            }
            var dropBins: [Int: DropBin] = [:]
            for y in yLo..<yHi {
                for x in xLo..<xHi {
                    let idx = y * w + x
                    let ratio = ratioOf[idx]
                    guard ratio.isFinite,
                          ratio > 1.18 * groundK,
                          ratio <= 3.0 * groundK,
                          horizontalOf[idx] > 0 else { continue }
                    let expectedHorizontal = horizontalOf[idx] / ratio
                    guard (0.7...4.5).contains(expectedHorizontal),
                          horizontalOf[idx] - expectedHorizontal
                            > 0.35 else { continue }
                    let edgeLat = latOf[idx] / ratio
                    guard abs(edgeLat) <= laneHalfM else { continue }
                    let lane = edgeLat < -corridorHalfM ? 0
                        : (edgeLat > corridorHalfM ? 2 : 1)
                    let key = lane * 100
                        + Int(expectedHorizontal / 0.5)
                    var bin = dropBins[key] ?? DropBin()
                    bin.count += 1
                    bin.latSum += edgeLat
                    bin.latSqSum += edgeLat * edgeLat
                    bin.distSum += expectedHorizontal
                    bin.minLat = min(bin.minLat, edgeLat)
                    bin.maxLat = max(bin.maxLat, edgeLat)
                    dropBins[key] = bin
                }
            }
            for key in dropBins.keys.sorted() {
                guard let bin = dropBins[key],
                      bin.count >= max(48, minArea) else { continue }
                let latM = bin.latSum / Double(bin.count)
                let variance = max(0, bin.latSqSum
                    / Double(bin.count) - latM * latM)
                let halfWidth = min(
                    max(0.35, 2 * variance.squareRoot()), laneHalfM)
                let distance = bin.distSum / Double(bin.count)
                // 實測寬度 = bin 內 edgeLat 真跨度；
                // min/max 非有限（理論上 count 達標時
                // 不發生）誠實回 nil，不假造體積。
                let measuredSpan = bin.maxLat - bin.minLat
                let dropMeasuredWidthM: Double? =
                    measuredSpan.isFinite
                    ? min(max(measuredSpan, 0.05), 12.0)
                    : nil
                let obstacle = UnknownObstacle(
                    distance: distance, latM: latM,
                    halfWidthM: halfWidth,
                    bearingDeg: atan2(latM, distance) * 180 / .pi,
                    pixelCount: bin.count, captureT: map.captureT,
                    widthTruncated: false,
                    strength: .core,
                    requiredConfirmations: 2,
                    maxCautionOnly: true,
                    blocksAhead: false,
                    resultTruncated: false,
                    corePixelCount: 0,
                    modelVersion: map.modelVersion,
                    isDropOffCandidate: true,
                    stripRemainderDiscarded: false,
                    measuredWidthM: dropMeasuredWidthM,
                    latLoM: latM - halfWidth,
                    latHiM: latM + halfWidth)
                found.append((
                    obstacle, latM - halfWidth, latM + halfWidth,
                    latM + halfWidth >= -corridorHalfM
                        && latM - halfWidth <= corridorHalfM))
                hasDropOffCandidate = true
            }
        }

        // 全部合併後才截斷（P1）：同物碎片先合併統計，合併
        // 強度取弱者（任一碎片 weak 則整體 weak，確認/封頂
        // 從嚴）、blocksAhead 任一成立即成立。
        var merged: [(obstacle: UnknownObstacle, latLo: Double,
                      latHi: Double, corridorOverlap: Bool)] = []
        for item in found.sorted(by: {
            $0.obstacle.distance < $1.obstacle.distance
        }) {
            if let i = merged.firstIndex(where: {
                abs($0.obstacle.distance - item.obstacle.distance) < 0.5
                    && item.latLo <= $0.latHi + 0.15
                    && $0.latLo <= item.latHi + 0.15
                    // 落差候選不與近障礙合併：合併會遺失
                    // isDropOffCandidate 或把 caution 上限
                    // 傳染給真障礙（P0）。
                    && $0.obstacle.isDropOffCandidate
                        == item.obstacle.isDropOffCandidate
            }) {
                var m = merged[i]
                m.latLo = min(m.latLo, item.latLo)
                m.latHi = max(m.latHi, item.latHi)
                m.corridorOverlap = m.corridorOverlap
                    || item.corridorOverlap
                // C-lite：latM 不改區間中點（保留最近碎片
                // 的近面 lat，合併不把中心假裝移到聯集
                // 中央）；決策區間存真聯集；halfWidth 維持
                // 對稱保守——須涵蓋聯集兩端與兩碎片原
                // halfWidth，閃避判定不因合併變窄。
                m.obstacle.latLoM = m.latLo
                m.obstacle.latHiM = m.latHi
                m.obstacle.halfWidthM = min(max(
                    m.obstacle.halfWidthM,
                    item.obstacle.halfWidthM,
                    m.obstacle.latM - m.latLo,
                    m.latHi - m.obstacle.latM), 6.0)
                // 實測寬度聯集：取兩碎片實測與聯集真寬
                // 的大者（聯集含 pad，略高估顯示寬度，
                // 不低估；優先 measuredWidthM 語意不變）。
                m.obstacle.measuredWidthM = min(max(
                    m.obstacle.measuredWidthM ?? 0,
                    item.obstacle.measuredWidthM ?? 0,
                    (m.latHi - m.latLo) * 0.9), 12.0)
                if item.obstacle.maxCautionOnly {
                    m.obstacle.maxCautionOnly = true
                }
                m.obstacle.distance = min(m.obstacle.distance,
                                          item.obstacle.distance)
                m.obstacle.pixelCount += item.obstacle.pixelCount
                m.obstacle.corePixelCount += item.obstacle.corePixelCount
                m.obstacle.widthTruncated = m.obstacle.widthTruncated
                    || item.obstacle.widthTruncated
                m.obstacle.blocksAhead = m.obstacle.blocksAhead
                    || item.obstacle.blocksAhead
                m.obstacle.stripRemainderDiscarded = m.obstacle
                    .stripRemainderDiscarded
                    || item.obstacle.stripRemainderDiscarded
                if item.obstacle.strength == .weak {
                    m.obstacle.strength = .weak
                    m.obstacle.requiredConfirmations = 3
                    m.obstacle.maxCautionOnly = true
                }
                m.obstacle.bearingDeg = atan2(
                    m.obstacle.latM, m.obstacle.distance) * 180 / .pi
                merged[i] = m
                continue
            }
            merged.append(item)
        }
        // 截斷優先級（P0-4）：走廊重疊者先、阻擋牆面次之、
        // 再依距離；車道相關但較遠者不擠掉走廊近物，近的
        // 車道柱也不被遠的走廊外噪聲擠掉。
        let prioritized = merged.sorted { a, b in
            if a.corridorOverlap != b.corridorOverlap {
                return a.corridorOverlap
            }
            if a.obstacle.blocksAhead != b.obstacle.blocksAhead {
                return a.obstacle.blocksAhead
            }
            // 落差候選優先保留：被 maxCount 擠掉等於閃避
            // 方向重新開放（P0）。
            if a.obstacle.isDropOffCandidate
                != b.obstacle.isDropOffCandidate {
                return a.obstacle.isDropOffCandidate
            }
            return a.obstacle.distance < b.obstacle.distance
        }
        // truncated 語意：清單不完整或場景不可判淨空
        // （maxCount 截斷、車道寬塊被拒、窄條抽取丟棄
        // 餘部、側車道覆蓋不足、落差候選存在），呼叫端
        // 不可當完整場景、不可給閃避方向。
        let truncated = prioritized.count > maxCount
            || rejectedWideLaneBlock
            || stripRemainderDiscarded
            || sideLaneInsufficient
            || hasDropOffCandidate
        var obstacles = Array(prioritized.prefix(maxCount))
            .map(\.obstacle)
        if truncated {
            for i in obstacles.indices {
                obstacles[i].resultTruncated = true
            }
        }
        // reason 在 evaluable=true 時亦可非 nil：說明
        // truncated 的飽和原因（側車道不足/落差/丟棄餘部），
        // 供日誌與警告層降級訊息；不可只看 evaluable 放行。
        var reasons: [String] = []
        if !laneEvaluable[0] {
            reasons.append("laneCoverageInsufficient:left")
        }
        if !laneEvaluable[2] {
            reasons.append("laneCoverageInsufficient:right")
        }
        if hasDropOffCandidate {
            reasons.append("dropOffCandidate")
        }
        if groundK == nil {
            reasons.append("dropOffUnevaluable")
        }
        if stripRemainderDiscarded {
            reasons.append("stripRemainderDiscarded")
        }
        return UnknownScanResult(
            obstacles: obstacles, evaluable: true, coverage: coverage,
            truncated: truncated,
            reason: reasons.isEmpty ? nil
                : reasons.joined(separator: ","),
            captureT: map.captureT,
            laneCoverageLeft: laneCoverage[0],
            laneCoverageCenter: laneCoverage[1],
            laneCoverageRight: laneCoverage[2],
            laneEvaluableLeft: laneEvaluable[0],
            laneEvaluableCenter: laneEvaluable[1],
            laneEvaluableRight: laneEvaluable[2],
            hasDropOffCandidate: hasDropOffCandidate,
            dropOffEvaluable: groundK != nil,
            stripRemainderDiscarded: stripRemainderDiscarded,
            sidePlaneBlockedLeft: sidePlaneBlockedLeft,
            sidePlaneBlockedRight: sidePlaneBlockedRight,
            rejectedWideLaneBlock: rejectedWideLaneBlock,
            coverageBands: coverageBands,
            maxContinuousUnknownM: maxContinuousUnknownM,
            maxContinuousUnknownLane: maxContinuousUnknownLane,
            saturatedNear: map.saturatedNear,
            saturatedNearCount: map.saturatedNearCount,
            generation: map.generation, backend: map.backend)
    }

    /// 地面比值眾數估計：z/expectedGroundZ 的直方圖峰。地面是
    /// 比值恆定的大平面，峰銳利；障礙比值隨列變化而分散。
    /// 污染防護（P1 ground-mode 污染/極端尺度）：峰像素須
    /// 橫跨 >40% valid 寬、縱跨 >15% valid 高、且 ≥60% 在
    /// 下半畫面（牆面/車身的恆定比值峰縱跨全高、下半占比
    /// 約半、橫跨窄，過不了）；峰須顯著（占比 ≥12% 且 ≥
    /// 次高非相鄰 bin 的 1.3 倍）；中位數超出未校準誤差
    /// 上界 [0.54, 1.46] 直接回 nil（極端尺度不以夾限值
    /// 冒充估計，呼叫端退回保守固定門檻）。
    private static func estimateGroundRatio(
        map: DepthMap, xLo: Int, xHi: Int, yLo: Int, yHi: Int,
        ratioOf: [Double],
        horizontalOf: [Double]) -> Double? {
        let w = map.width
        let binWidth = 0.05
        let binLo = 0.25, binHi = 2.0
        let binCount = Int((binHi - binLo) / binWidth)
        var bins = [Int](repeating: 0, count: binCount)
        var samples: [(ratio: Double, x: Int, y: Int)] = []
        var y = yLo
        while y < yHi {
            var x = xLo
            while x < xHi {
                let idx = y * w + x
                let ratio = ratioOf[idx]
                if ratio.isFinite, ratio >= binLo, ratio < binHi,
                   horizontalOf[idx] > 0 {
                    let expectedHorizontal = horizontalOf[idx] / ratio
                    if (0.7...4.0).contains(expectedHorizontal) {
                        bins[Int((ratio - binLo) / binWidth)] += 1
                        samples.append((ratio, x, y))
                    }
                }
                x += 2
            }
            y += 2
        }
        guard samples.count >= 200,
              let peak = bins.indices.max(by: { bins[$0] < bins[$1] }),
              peak > 0, peak < binCount - 1,
              Double(bins[peak]) >= Double(samples.count) * 0.12
        else { return nil }
        // 峰顯著性：與非相鄰次高 bin 比較，相鄰 bin 是同一
        // 地面峰的裙邊不算競爭者。
        let runnerUp = bins.indices
            .filter { abs($0 - peak) > 1 }
            .map { bins[$0] }.max() ?? 0
        guard Double(bins[peak]) >= Double(runnerUp) * 1.3
        else { return nil }
        let peakCentre = binLo + (Double(peak) + 0.5) * binWidth
        let inPeak = samples.filter {
            abs($0.ratio - peakCentre) <= 0.075
        }
        guard inPeak.count >= 40 else { return nil }
        let xs = inPeak.map(\.x), ys = inPeak.map(\.y)
        let validW = max(xHi - xLo, 1), validH = max(yHi - yLo, 1)
        guard let xMin = xs.min(), let xMax = xs.max(),
              let yMin = ys.min(), let yMax = ys.max(),
              Double(xMax - xMin) >= Double(validW) * 0.40,
              Double(yMax - yMin) >= Double(validH) * 0.15
        else { return nil }
        let lowerHalf = inPeak.filter {
            $0.y >= yLo + validH / 2
        }.count
        guard Double(lowerHalf) >= Double(inPeak.count) * 0.60
        else { return nil }
        let sortedRatios = inPeak.map(\.ratio).sorted()
        let median = sortedRatios[sortedRatios.count / 2]
        guard (1 - uncalibratedScaleErrorUpperBound
               ... 1 + uncalibratedScaleErrorUpperBound)
            .contains(median) else { return nil }
        return median
    }

}
