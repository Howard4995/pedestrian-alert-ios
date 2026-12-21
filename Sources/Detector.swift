import Accelerate
import CoreML
import CoreVideo
import Foundation
import Vision
import os

/// 超類別：警告只需要「有東西、在哪、多近」，不需要細分類。
/// 細分類（機車/汽車/腳踏車）只進 debug，永遠不擋警告、不斷追蹤
/// （網頁版影片：類別互換連帶距離/方向/等級一起跳的教訓）。
enum SuperClass: String {
    case vehicle   // car / motorcycle / bicycle / bus / truck / train
    case person
    /// 靜態或低速障礙：家具、行李、動物、未來 ROD 的三角錐、路障等。
    /// 動物會動但警告語意與靜態障礙相同（有東西、在哪、多近），
    /// 不另開 case——下游 label(of:) 是 exhaustive switch。
    case `static`
    /// 非障礙 COCO 類別（Detector 不發出）；深度未知障礙層
    /// （柱子等 COCO 外物體，見 DepthEstimator）也用這個值。
    case unknown
}

/// 標籤 canonicalization 單一函式：trim
/// whitespacesAndNewlines + Unicode 正規化（NFC）+
/// lowercase（en_US_POSIX）。ClassLabels 驗證、聚合
/// key、superClass、bicycle/person 判定共用；非
/// canonical 標籤表載入時正規化後驗證一致，執行期
/// 一律 canonical，不靜默全變 unknown 失明。
enum LabelCanonicalization {
    static func canonical(_ label: String) -> String {
        label.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct Detection {
    var superClass: SuperClass
    var fineLabel: String        // debug 用
    var score: Float
    /// 正規化座標（0–1），原點左上。bbox 底邊是地面幾何的輸入。
    var bbox: CGRect
    /// 物體貼臉、框已飽和裁切：底邊被畫面下緣裁切且框夠大
    /// （見 Detector.detect 的判定，含低障礙門檻）。距離只知
    /// 「在盲區內」，寬度/高度不再帶距離資訊，警告層應直接
    /// 拉高等級，不可用幾何假裝量得到。單是框寬飽和不算
    /// tooClose：寬車身/長椅在數公尺外也能橫跨窄 hfov 畫面，
    /// 底邊可見時幾何距離有效，誤標會把數公尺外的物體壓進
    /// 盲區造假 danger。
    var tooClose: Bool = false
    /// 框貼齊/超出畫面邊緣（裁切前座標判定，含伸進 letterbox
    /// pad 區）：該邊真實位置在畫面外或恰在邊緣，bbox 已被
    /// 夾進單位框。橫向裁切時 bbox 中心被往畫面內拉，lateral
    /// 只是界（bound）不是中心真值：呼叫端須以此加寬半寬、
    /// 把走廊區間往裁切側延伸，不可把夾後中心當物體中心
    /// （第5輪 P1-6；目前 WarningEngine 以 bbox 貼邊 ≤0.01/
    /// ≥0.99 自行推 widthTruncated，與此旗標語意相同但較粗，
    /// 整合時應改讀此旗標，見報告跨檔整合需求）。
    var clippedLeft: Bool = false
    var clippedRight: Bool = false
    var clippedTop: Bool = false
    var clippedBottom: Bool = false
    /// 本框證據被飽和裁切/抑制合併：距離/寬度不可當
    /// 精確值，警告層須降級（貼臉大框、dedup 合併）。
    var saturated: Bool = false
    /// 產出此框的模型 generation 與分數路徑（Vision/
    /// direct）：切換後舊 generation 結果不得進追蹤。
    var generation: Int = 0
    var scorePath: String = "unknown"
    /// 擷取時間（呼叫端傳入；nil = 未提供，不冒充）。
    var captureT: TimeInterval?
    /// 寬度被畫面左右緣截斷（半寬低估）。
    var widthTruncated: Bool { clippedLeft || clippedRight }

    /// bicycle 進場門檻（固定例外，不隨熱更新車輛門檻）：
    /// 車架細、停放/半遮時信心系統性偏低，套車輛門檻等於
    /// 人行道上最常見的停放腳踏車永遠建不了 track。
    /// 單一來源在此，Detector 標籤挑選與 WarningEngine
    /// 進場判定共用，不各寫一份字面值。
    static let bicycleEnterThreshold: Float = 0.40

    /// 新 track 進場信心門檻（續命門檻在追蹤層，低於此值）。
    /// 車輛/行人（含靜物與未知超類別）門檻來自熱更新參數
    /// （vehicleNightThreshold/personThreshold，殼預設見
    /// HotUpdater.parameterDefaults，單一來源）；呼叫端須傳
    /// 當下生效值，Detector 標籤挑選與 WarningEngine 進場
    /// 判定同源，調參不再被內建門檻繞過。無參版本只供
    /// 未接熱參數的相容路徑，值同殼預設。
    var enterThreshold: Float {
        Self.enterThreshold(fineLabel: fineLabel,
                            superClass: superClass)
    }

    static func enterThreshold(
        fineLabel: String, superClass: SuperClass,
        vehicleThreshold: Double =
            HotUpdater.defaultParameters.vehicleNightThreshold,
        personThreshold: Double =
            HotUpdater.defaultParameters.personThreshold
    ) -> Float {
        if Detector.canonicalLabel(fineLabel) == "bicycle" {
            return bicycleEnterThreshold
        }
        return Float(superClass == .vehicle
            ? vehicleThreshold : personThreshold)
    }
}

/// YOLO26n 偵測器（自用 AGPL；上架須換 Apache-2.0 模型）。
/// CoreML 轉換：ci/convert_models.py 以 nms=True 烘入 NMS，
/// Vision 直接回 VNRecognizedObjectObservation，免自訂解碼。
/// 模型檔可由熱更新包替換（HotUpdate.swift 驗證後才載入，
/// 目前停用），bundle 內建一份保底；任何載入/驗證/smoke
/// 失敗都保留舊模型，絕不以未驗證模型取代（第5輪條件 P0：
/// 熱更新模型介面驗證不足可致沉默失明，啟用前在此擋下）。
/// COCO 80 類無柱子/樓梯/三角錐——未知障礙由 DepthEstimator 補。
///
/// 前處理契約（與訓練一致）：自做 letterbox——保長寬比縮放、
/// 置中、pad 灰 114、依模型 imageConstraint 通道序輸出
/// （RGB 模型為 32ARGB 等，BGRA 來源逐像素重排，不可 R/B
/// 互換）；/255 正規化烘在模型內（ultralytics 匯出的
/// image scaler），公開 API 無法驗證其係數，只能靠介面
/// 契約＋smoke 有限值把關，屬殘留（見報告）。
/// 舊版用 Vision .scaleFit：pad 色不可控（非訓練的 114），
/// 且 bbox 映射黑箱；改自做後映射以 validRect 反解，確定性。
///
/// 已知限制（有效解析度）：串流直向 720×1280 letterbox 進
/// 640×640（定案 imgsz），內容 360×640（左右各 pad 140px，
/// validRect x=140/640、寬 360/640、高 1）。橫向有效解析度
/// 360px：7m 外行人寬約 35px、低障礙更小，遠距/小物漏檢
/// 仍是結構上限，未校準永不給綠的誠實降級須涵蓋此點。
/// 正規化座標/FOV 幾何不因 imgsz 改變（validRect 反解同式），
/// 但框底量化與小物可見性改變，捲尺校準須對 640 重做。
/// 改 imgsz 須連同 ci/convert_models.py 與 CI 契約一起改。
final class Detector {
    static func canonicalLabel(_ label: String) -> String {
        LabelCanonicalization.canonical(label)
    }
    /// load() 詳細結果：每元件 compute units + smoke
    /// latency + 分數路徑，供 ModelStore 判斷 cpuOnly
    /// 不得換掉 ANE incumbent。
    struct LoadResult {
        var success: Bool
        var computeUnits: String = "none"
        var smokeLatencyMs: Double = 0
        var scorePath: String = "unknown"
        var cpuOnlyDegraded: Bool = false
        var failureReason: String?
        var generation: Int = 0
        /// v1.54 雙槽揭露：前景槽（GPU 優先）/背景槽
        /// （ANE 優先，PiP 用）實際 units；"none" = 該
        /// 情境無可用槽。cpuOnlyDegraded 只在 cpuOnly
        /// 為唯一槽時 true（ModelStore 降級記錄語意不變）。
        var foregroundUnits: String = "none"
        var backgroundUnits: String = "none"
        var foregroundGPUAvailable: Bool = false
        /// false = PiP 背景偵測不可用（GPU-only），呼叫端
        /// 必須降級呈現，不可宣稱 PiP 警告續跑。
        var backgroundDetectionAvailable: Bool = false
    }
    /// Vision/direct 分數分佈診斷（不猜語意、不改乘法）：
    /// observation/label/product 分開記錄供真機配對。
    struct ScoreDiagnostics {
        var path: String = "unknown"
        var generation: Int = 0
        var observationCount: Int = 0
        var labelCount: Int = 0
        var observationMin: Double?
        var observationMax: Double?
        var observationMean: Double?
        var labelMin: Double?
        var labelMax: Double?
        var labelMean: Double?
        var productMin: Double?
        var productMax: Double?
        var productMean: Double?
        /// Vision 分數語意未真機配對證實（可能已含
        /// observation 分數、相乘或平方），僅診斷。
        var semanticsUnknown: Bool = true
    }
    private static let log = Logger(subsystem: "pedestrian.native", category: "Detector")
    /// 模型輸入邊長契約（ci/convert_models.py 鎖 detect imgsz 640；
    /// 舊 416 偵測模型 validateInterface 尺寸不符即拒載、保留舊模型）。
    private static let inputSide = 640
    /// COCO 80 類順序契約：confidence 第 i 欄與 classLabels[i]
    /// 必須恰為此序，否則標籤語意全錯位（person 被讀成別類）
    /// 而形狀檢查全過——沉默失明的典型形狀，載入時逐一比對。
    private static let expectedClassLabels: [String] = [
        "person", "bicycle", "car", "motorcycle", "airplane", "bus",
        "train", "truck", "boat", "traffic light", "fire hydrant",
        "stop sign", "parking meter", "bench", "bird", "cat", "dog",
        "horse", "sheep", "cow", "elephant", "bear", "zebra",
        "giraffe", "backpack", "umbrella", "handbag", "tie",
        "suitcase", "frisbee", "skis", "snowboard", "sports ball",
        "kite", "baseball bat", "baseball glove", "skateboard",
        "surfboard", "tennis racket", "bottle", "wine glass", "cup",
        "fork", "knife", "spoon", "bowl", "banana", "apple",
        "sandwich", "orange", "broccoli", "carrot", "hot dog",
        "pizza", "donut", "cake", "chair", "couch", "potted plant",
        "bed", "dining table", "toilet", "tv", "laptop", "mouse",
        "remote", "keyboard", "cell phone", "microwave", "oven",
        "toaster", "sink", "refrigerator", "book", "clock", "vase",
        "scissors", "teddy bear", "hair drier", "toothbrush",
    ]
    private static let supportedPixelFormats: [OSType] = [
        kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB,
        kCVPixelFormatType_32RGBA, kCVPixelFormatType_32ABGR,
    ]
    /// NMS 契約固定門檻（ci/convert_models.py、
    /// hotupdate/model_pack.py、ci/verify_models.py 解析
    /// pipeline nonMaximumSuppression 精確斷言烘入預設
    /// 值與 feature 名稱；bundled 實檔查證 iou=0.5/
    /// conf=0.25、兩路輸入 double+optional，2026-12-21）。
    /// direct 路徑依 modelDescription 明填此二值；Vision
    /// 路徑無法明填，靠打包 proto 證據（殘留，見
    /// validateInterface 註解）。
    static let nmsIoUThreshold = 0.5
    static let nmsConfidenceThreshold = 0.25

    // load（主執行緒/熱更新）與 detect（相機 queue）跨執行緒：
    // model/version/pixelFormat 以 lock 成對快照，不可讀到
    // 新 version 配舊 model。load 本身以 loadLock 串行化，
    // 兩次熱更新競速不可後完成者覆蓋先完成的新版。
    private let stateLock = NSLock()
    private let loadLock = NSLock()
    /// 執行情境（v1.54）：foreground 才可用 GPU 槽；
    /// backgroundSafe 涵蓋 inactive/background/未知——
    /// iOS 背景 GPU 可用性未真機驗證（Metal 背景提交
    /// 可能 throw/楔死），偵測是警告主線，背景絕不
    /// 提交 GPU 推論，改走預載的 ANE 槽。初始值
    /// backgroundSafe（fail-safe）：整合者未接線前
    /// 前景也走 ANE（= v1.53 行為），不盲、不冒險，
    /// 只是吃不到 GPU 幀率；log 明示狀態切換。
    /// 切換由 WarningEngine 生命週期通知呼叫
    /// setExecutionState（willResignActive/didEnter-
    /// Background → backgroundSafe，didBecomeActive →
    /// foreground；willEnterForeground 仍 inactive，
    /// 不可提早切 GPU）。Detector 本身不 import UIKit、
    /// 不讀 UIApplication（ModelStore staging 亦建
    /// Detector，非 MainActor 情境）。
    enum ExecutionState: String {
        case foreground
        case backgroundSafe
    }
    /// 單一 computeUnits 槽：同一模型檔以不同 units
    /// 各建一份 MLModel。YOLO26n .mlpackage 約 4.9MB，
    /// 雙槽權重/編譯圖各一份，量級 ~10MB（相對深度
    /// 模型 48–105MB 可忽略）；推論在相機 serial queue
    /// 上只跑一槽，activation 峰值不疊加。切換只是
    /// lock 內挑槽，零重載成本；兩槽在 load 時都跑
    /// smoke 暖機（interfaceOnly 除外，首幀各付一次
    /// 暖機，見 load 文件）。
    private struct Slot {
        var units: MLComputeUnits
        var mlModel: MLModel
        var vnModel: VNCoreMLModel?
        /// true = Vision smoke 失敗、改走直接 prediction
        /// 解碼 coordinates/confidence（標籤以
        /// expectedClassLabels 索引 confidence 欄位）。
        /// 雙槽強制同值（joint，見 loadDetailed）：
        /// scorePath 不因 PiP 切換改變，WarningEngine
        /// 不會因 scorePath 變更清 tracks。
        var useDirect: Bool
        var label: String { "\(units)" }
    }
    /// 背景載入時 GPU 槽延後建立的待辦（背景不建/
    /// 不 smoke GPU，見 loadDetailed）；回前景由
    /// setExecutionState 觸發背景佇列補建，generation/
    /// version 核對防卸載/換版後誤裝。
    private struct PendingGPUBuild {
        var compiledURL: URL
        var version: String
        var pixelFormat: OSType
        var forceDirect: Bool
        var generation: Int
    }
    private struct RawObservation {
        var box: CGRect
        var labels: [(identifier: String, confidence: Float)]
        var observationConfidence: Float?
        var rawLabelConfidences: [Float] = []
    }
    private var gpuSlot: Slot?
    private var aneSlot: Slot?
    /// cpuOnly 只在 GPU+ANE 皆失敗且允許 fallback 時
    /// 作為唯一槽存在（慢但不盲，雙情境皆可用）。
    private var cpuSlot: Slot?
    private var executionStateStorage: ExecutionState =
        .backgroundSafe
    /// GPU 推論失敗後黏住停用（前景改走 ANE），下次
    /// backgroundSafe→foreground 轉換或重新 load 才
    /// 再試：轉場競態（前景起跑、背景完成）的一次
    /// 失敗不永久殺 GPU，但也不逐幀重試楔死的 GPU。
    private var gpuFailedSticky = false
    private var pendingGPUBuild: PendingGPUBuild?
    private var scorePathStorage = "unknown"
    private var lastBackgroundUnavailableLogUptime:
        TimeInterval = -.infinity
    /// stateLock 持有中呼叫。
    private var hasAnySlotLocked: Bool {
        gpuSlot != nil || aneSlot != nil || cpuSlot != nil
    }
    /// 最近一次載入失敗原因（短字串，供 UI 明示診斷；
    /// 成功載入後清除）。真機「模型未載入」不可只有結論
    /// 沒有原因，否則無法分辨契約拒載與檔案缺失。
    private var lastLoadFailureStorage: String?
    private var versionStorage: String = "none"
    private var pixelFormatStorage: OSType = kCVPixelFormatType_32BGRA
    /// compileModel 產生的暫存 .mlmodelc（目前模型在用者）；
    /// 換模型後刪舊的、載入失敗刪當次的，不在暫存區累積
    /// （第5輪 P1-8）。bundle 內建 .mlmodelc 不是暫存，不刪。
    private var compiledTempStorage: URL?
    /// 目前模型是否退 .cpuOnly 唯一槽服役（GPU+ANE 皆
    /// 失敗且無舊模型時，降級記錄供呈現）。
    private var cpuOnlyDegradedStorage = false
    private var generationStorage = 0
    private var scoreDiagnosticsStorage = ScoreDiagnostics()
    var loadGeneration: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return generationStorage
    }
    var lastScoreDiagnostics: ScoreDiagnostics {
        stateLock.lock(); defer { stateLock.unlock() }
        return scoreDiagnosticsStorage
    }
    /// 已驗證模型服役中才 ready（smoke 通過才換上；
    /// unload/失敗保留舊模型語意見 load）。
    var verifiedServingVersion: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return hasAnySlotLocked ? versionStorage : nil
    }
    var isCPUOnlyDegraded: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return hasAnySlotLocked && cpuOnlyDegradedStorage
    }
    // letterbox 目標緩衝池（640×640）：逐幀 alloc IOSurface
    // 成本高，池化重用；格式隨模型，變更時重建。池本身
    // thread-safe，pool 變數以 poolLock 保護。
    private let poolLock = NSLock()
    private var bufferPool: CVPixelBufferPool?
    private var bufferPoolFormat: OSType = 0

    var modelVersion: String {
        stateLock.lock(); defer { stateLock.unlock() }
        return versionStorage
    }

    var isReady: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return hasAnySlotLocked
    }

    /// PiP 背景偵測是否可用（ANE 或 cpuOnly 槽存在）。
    /// false 而 isReady true = GPU-only：前景可偵測、
    /// 背景 detectBatch 誠實回 nil，呼叫端須降級呈現。
    var isBackgroundDetectionAvailable: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return aneSlot != nil || cpuSlot != nil
    }
    var isForegroundGPUAvailable: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return gpuSlot != nil && !gpuFailedSticky
    }
    var executionState: ExecutionState {
        stateLock.lock(); defer { stateLock.unlock() }
        return executionStateStorage
    }
    /// 當下情境實際會用的槽 units（診斷/UI/log 用，
    /// 不以意圖冒充：GPU 黏住停用時回 ANE）。
    var activeComputeUnitsDescription: String {
        stateLock.lock(); defer { stateLock.unlock() }
        let slot: Slot? = executionStateStorage == .foreground
            ? ((gpuFailedSticky ? nil : gpuSlot) ?? aneSlot
                ?? cpuSlot)
            : (aneSlot ?? cpuSlot)
        return slot?.label ?? "none"
    }

    /// 生命週期切換（WarningEngine 通知接線，見
    /// ExecutionState 文件）。切換不 bump generation、
    /// 不清 score history：同模型同 scorePath，tracks
    /// 續命；在途幀持舊槽快照跑完（GPU 幀若跨進背景
    /// 失敗，detectBatch 同幀以 ANE 重試，不丟幀）。
    func setExecutionState(_ newState: ExecutionState) {
        var pending: PendingGPUBuild?
        stateLock.lock()
        let oldState = executionStateStorage
        executionStateStorage = newState
        if newState == .foreground, oldState != .foreground {
            gpuFailedSticky = false
            if gpuSlot == nil { pending = pendingGPUBuild }
        }
        stateLock.unlock()
        if oldState != newState {
            Self.log.info("detector execution state \(oldState.rawValue, privacy: .public) -> \(newState.rawValue, privacy: .public) activeUnits=\(self.activeComputeUnitsDescription, privacy: .public) backgroundAvailable=\(self.isBackgroundDetectionAvailable)")
        }
        if let pending {
            scheduleDeferredGPUBuild(pending)
        }
    }

    /// 回前景補建背景載入時延後的 GPU 槽：背景佇列
    /// 跑完整 smoke（不堵主執行緒/相機 queue，ANE 槽
    /// 同期照常服役），loadLock 串行化防與 load/unload
    /// 交錯，安裝前核對 generation/version/仍前景。
    private func scheduleDeferredGPUBuild(
        _ pending: PendingGPUBuild) {
        DispatchQueue.global(qos: .utility).async {
            [weak self] in
            guard let self else { return }
            self.loadLock.lock()
            defer { self.loadLock.unlock() }
            self.stateLock.lock()
            let stillValid = self.gpuSlot == nil
                && self.pendingGPUBuild?.generation
                    == pending.generation
                && self.generationStorage == pending.generation
                && self.versionStorage == pending.version
                && self.executionStateStorage == .foreground
            self.stateLock.unlock()
            guard stillValid else { return }
            let build = Self.buildSlot(
                compiledURL: pending.compiledURL,
                units: .cpuAndGPU, interfaceOnly: false)
            guard var slot = build.slot else {
                Self.log.error("detector deferred GPU build failed: \(build.failure ?? "unknown", privacy: .public); foreground stays ANE")
                self.stateLock.lock()
                if self.pendingGPUBuild?.generation
                    == pending.generation {
                    self.pendingGPUBuild = nil
                }
                self.stateLock.unlock()
                return
            }
            self.stateLock.lock()
            if self.gpuSlot == nil,
               self.generationStorage == pending.generation,
               self.versionStorage == pending.version {
                // joint useDirect：與 ANE 槽同 scorePath。
                // ANE 已 direct → GPU 跟隨，不變 path；
                // GPU 須 direct 而 ANE 在 vision → 雙槽
                // 翻 direct 屬 scorePath 切換，bump
                // generation 清 history/tracks（同 load）。
                if self.aneSlot?.useDirect == true {
                    slot.useDirect = true
                } else if slot.useDirect,
                          self.aneSlot != nil {
                    self.aneSlot?.useDirect = true
                    self.scorePathStorage = "direct"
                    self.generationStorage += 1
                    self.scoreDiagnosticsStorage =
                        ScoreDiagnostics(
                            path: "direct",
                            generation:
                                self.generationStorage)
                    self.lastSaturatedStorage = true
                }
                self.gpuSlot = slot
                self.gpuFailedSticky = false
                self.pendingGPUBuild = nil
                self.stateLock.unlock()
                Self.log.info("detector deferred GPU slot installed version=\(pending.version, privacy: .public)")
            } else {
                self.stateLock.unlock()
                Self.log.error("detector deferred GPU build discarded (model changed during build)")
            }
        }
    }

    var lastLoadFailureReason: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastLoadFailureStorage
    }

    /// 卸載目前模型（成對載入任一顆失敗時由 WarningEngine
    /// 雙顆一起呼叫，禁止成功的那顆留著與退回版混搭）：
    /// 清模型參照與版本，isReady 立即 false；lastLoadFailure
    /// 保留供 UI 診斷。在途 detect 持舊模型快照跑完該幀，
    /// 新幀因雙槽皆 nil 誠實回 nil（fail-closed）。
    /// loadLock 串行化避免與並行 load 交錯成卸載後被舊
    /// load 覆寫回來。
    func unload() {
        loadLock.lock()
        defer { loadLock.unlock() }
        stateLock.lock()
        let oldTemp = compiledTempStorage
        gpuSlot = nil
        aneSlot = nil
        cpuSlot = nil
        gpuFailedSticky = false
        pendingGPUBuild = nil
        scorePathStorage = "unknown"
        versionStorage = "none"
        pixelFormatStorage = kCVPixelFormatType_32BGRA
        compiledTempStorage = nil
        cpuOnlyDegradedStorage = false
        lastSaturatedStorage = true
        generationStorage += 1
        scoreDiagnosticsStorage = ScoreDiagnostics(
            generation: generationStorage)
        stateLock.unlock()
        Self.removeCompiledTemp(oldTemp)
    }

    private func recordLoadFailure(_ reason: String) {
        stateLock.lock()
        lastLoadFailureStorage = String(reason.prefix(120))
        stateLock.unlock()
        Self.log.error("detector load failure: \(reason, privacy: .public)")
    }

    /// 載入模型。完整介面驗證（名稱/形狀/型別/類別數與順序）
    /// ＋合成輸入 smoke 推論（直接 CoreML 與 Vision 兩路）
    /// 全過才換上新模型；任一步失敗回 false、保留舊模型
    /// 繼續運作並 log 原因（熱更新壞包不可把能用的偵測器
    /// 打掉）。無舊模型時失敗維持 not-ready，不可用「沒有
    /// 偵測到」假裝「前方安全」。
    ///
    /// computeUnits（v1.54 雙槽）：同一模型檔建兩份
    /// MLModel——前景 .cpuAndGPU（Howard 指示偵測改
    /// GPU、深度回 ANE，兩者不搶同一加速器）、背景/
    /// inactive/未知 .cpuAndNeuralEngine（PiP 背景 GPU
    /// 可用性未驗，背景絕不提交 GPU）。兩槽都在 load
    /// 當下建好＋smoke（interfaceOnly 除外），切背景
    /// 不需臨時載入（背景載入失敗即失明，正是要避開
    /// 的形狀）；唯一例外是 load 本身在 backgroundSafe
    /// 發生（PiP 背景 heal）：當下不建/不 smoke GPU
    /// （連載入都不碰 GPU），ANE 槽先服役，GPU 槽回
    /// 前景補建（scheduleDeferredGPUBuild）。
    /// 降級階梯（皆 log＋LoadResult 欄位揭露，不靜默）：
    /// 雙槽 > ANE-only（前景慢、PiP 安全）> GPU-only
    /// （前景快、背景誠實 nil）/ cpuOnly 唯一槽（雙
    /// 情境皆慢但不盲）。cpuOnly 只在 GPU+ANE 皆失敗、
    /// 允許 fallback 時才建，永不掩蓋單槽失敗去取代
    /// 可用的 GPU/ANE 槽。舊模型有背景槽（ANE/cpu）
    /// 而新模型只有 GPU 槽時拒載保留舊模型——PiP
    /// 背景偵測是硬要求，新版不可把背景打掉（類比
    /// 第5輪 P1-1 cpuOnly 不取代 ANE incumbent）。
    /// GPU 槽單獨失敗（ANE 可用）接受 ANE-only 並揭露
    /// foregroundGPUAvailable=false，不 quarantine 整版。
    /// 注意 cpuAndGPU/cpuAndNeuralEngine 對不支援 op
    /// 都可能靜默部分落 CPU，smoke 通過不證明全程在
    /// 指定加速器，幀率仍須真機觀察。
    /// interfaceOnly（F1）：僅供已在此殼確認的下載版與
    /// bundled——跳過 smoke 推論只做介面驗證降冷啟動
    /// 成本；staging/pending/殼試用未確認版呼叫端必傳
    /// false 跑完整 smoke。載入本身（含 cpuOnly 重試）
    /// 呼叫端須在背景執行緒，主執行緒不堵。
    @discardableResult
    func load(modelURL: URL, version: String,
              allowCPUOnlyFallback: Bool = true,
              interfaceOnly: Bool = false) -> Bool {
        loadDetailed(modelURL: modelURL, version: version,
                     allowCPUOnlyFallback: allowCPUOnlyFallback,
                     interfaceOnly: interfaceOnly)
            .success
    }

    @discardableResult
    func loadDetailed(modelURL: URL, version: String,
                      allowCPUOnlyFallback: Bool = true,
                      interfaceOnly: Bool = false)
        -> LoadResult {
        let loadStart = ProcessInfo.processInfo.systemUptime
        func result(_ success: Bool, units: String = "none",
                    path: String = "unknown",
                    cpuOnly: Bool = false,
                    failure: String? = nil,
                    foregroundUnits: String = "none",
                    backgroundUnits: String = "none",
                    foregroundGPU: Bool = false,
                    backgroundAvailable: Bool = false)
            -> LoadResult {
            LoadResult(
                success: success, computeUnits: units,
                smokeLatencyMs: (ProcessInfo.processInfo
                    .systemUptime - loadStart) * 1000,
                scorePath: path, cpuOnlyDegraded: cpuOnly,
                failureReason: failure,
                generation: loadGeneration,
                foregroundUnits: foregroundUnits,
                backgroundUnits: backgroundUnits,
                foregroundGPUAvailable: foregroundGPU,
                backgroundDetectionAvailable:
                    backgroundAvailable)
        }
        loadLock.lock()
        defer { loadLock.unlock() }
        guard !version.isEmpty, version != "none" else {
            recordLoadFailure("empty/reserved version")
            return result(false, failure: "empty/reserved version")
        }
        // 副檔名大小寫不敏感（熱更新包可能 .MLPACKAGE）；
        // 未知副檔名直接拒，不猜格式硬載。
        let ext = modelURL.pathExtension.lowercased()
        guard ["mlpackage", "mlmodel", "mlmodelc"].contains(ext) else {
            recordLoadFailure("unsupported extension .\(ext)")
            return result(false,
                          failure: "unsupported extension .\(ext)")
        }
        var compiledTemp: URL?
        do {
            let compiledURL: URL
            if ext == "mlmodelc" {
                compiledURL = modelURL
            } else {
                compiledURL = try MLModel.compileModel(at: modelURL)
                compiledTemp = compiledURL
            }
            stateLock.lock()
            let incumbentHasBackground =
                aneSlot != nil || cpuSlot != nil
            let loadState = executionStateStorage
            stateLock.unlock()
            // 背景槽先建（PiP 硬要求）；介面不符與 units
            // 無關，任一槽驗出即拒載、不再試其他槽。
            let aneBuild = Self.buildSlot(
                compiledURL: compiledURL,
                units: .cpuAndNeuralEngine,
                interfaceOnly: interfaceOnly)
            if aneBuild.interfaceFailure {
                recordLoadFailure(
                    aneBuild.failure ?? "interface")
                Self.removeCompiledTemp(compiledTemp)
                return result(false,
                              failure: aneBuild.failure)
            }
            // load 在 backgroundSafe：不建 GPU 槽（連
            // MLModel init/smoke 都不碰 GPU），回前景補建。
            let gpuBuild: (slot: Slot?, failure: String?,
                           pixelFormat: OSType?,
                           forceDirect: Bool,
                           interfaceFailure: Bool)
            if loadState == .foreground {
                gpuBuild = Self.buildSlot(
                    compiledURL: compiledURL,
                    units: .cpuAndGPU,
                    interfaceOnly: interfaceOnly)
                if gpuBuild.interfaceFailure {
                    recordLoadFailure(
                        gpuBuild.failure ?? "interface")
                    Self.removeCompiledTemp(compiledTemp)
                    return result(false,
                                  failure: gpuBuild.failure)
                }
            } else {
                gpuBuild = (nil,
                            "deferred: load in backgroundSafe",
                            nil, false, false)
            }
            var ane = aneBuild.slot
            var gpu = gpuBuild.slot
            var cpu: Slot?
            var cpuPixelFormat: OSType?
            var cpuForceDirect = false
            if ane == nil, gpu == nil, allowCPUOnlyFallback {
                // cpuOnly 只作最後唯一槽，不掩蓋單槽失敗：
                // GPU 或 ANE 任一可用就不建 CPU 槽。
                let cpuBuild = Self.buildSlot(
                    compiledURL: compiledURL,
                    units: .cpuOnly,
                    interfaceOnly: interfaceOnly)
                if cpuBuild.interfaceFailure {
                    recordLoadFailure(
                        cpuBuild.failure ?? "interface")
                    Self.removeCompiledTemp(compiledTemp)
                    return result(false,
                                  failure: cpuBuild.failure)
                }
                cpu = cpuBuild.slot
                cpuPixelFormat = cpuBuild.pixelFormat
                cpuForceDirect = cpuBuild.forceDirect
            }
            guard ane != nil || gpu != nil || cpu != nil else {
                let reason = "all slots failed ane=[\(aneBuild.failure ?? "?")] gpu=[\(gpuBuild.failure ?? "?")]"
                recordLoadFailure(reason)
                Self.removeCompiledTemp(compiledTemp)
                return result(false, failure: reason)
            }
            // PiP 回歸把關：舊模型背景可偵測、新模型只剩
            // GPU 槽 → 拒載保留舊模型，不以前景幀率換
            // 背景失明。
            if incumbentHasBackground, ane == nil, cpu == nil {
                let reason = "background slot unavailable (ANE: \(aneBuild.failure ?? "?")); keeping incumbent for PiP"
                recordLoadFailure(reason)
                Self.removeCompiledTemp(compiledTemp)
                return result(false, failure: reason)
            }
            guard let pixelFormat = aneBuild.pixelFormat
                    ?? gpuBuild.pixelFormat ?? cpuPixelFormat
            else {
                recordLoadFailure("interface: no pixel format")
                Self.removeCompiledTemp(compiledTemp)
                return result(false,
                              failure: "interface: no pixel format")
            }
            // joint useDirect：任一槽 Vision 不可用，全部
            // 改直接解碼，scorePath 跨情境切換不變。
            let jointDirect = [gpu, ane, cpu]
                .compactMap { $0 }.contains { $0.useDirect }
            if jointDirect {
                gpu?.useDirect = true
                ane?.useDirect = true
                cpu?.useDirect = true
            }
            let path = jointDirect ? "direct" : "vision"
            let cpuOnlySole = cpu != nil && gpu == nil
                && ane == nil
            stateLock.lock()
            if versionStorage != version
                || !hasAnySlotLocked
                || scorePathStorage != path {
                // generation/backend/score-path 切換：
                // 清 score history、飽和 latch 回未知，
                // 舊 generation 在途結果由 detect 丟棄。
                // 純情境切換（GPU↔ANE）不走此路。
                generationStorage += 1
                scoreDiagnosticsStorage = ScoreDiagnostics(
                    path: path, generation: generationStorage)
                lastSaturatedStorage = true
            }
            let oldTemp = compiledTempStorage
            gpuSlot = gpu
            aneSlot = ane
            cpuSlot = cpu
            scorePathStorage = path
            gpuFailedSticky = false
            // 背景載入且 GPU 延後：登記補建待辦（前景
            // 載入 GPU 真失敗不登記，不逐次回前景重試
            // 已證壞的 GPU 路徑）。
            pendingGPUBuild =
                (gpu == nil && ane != nil
                    && loadState != .foreground)
                ? PendingGPUBuild(
                    compiledURL: compiledURL,
                    version: version,
                    pixelFormat: pixelFormat,
                    forceDirect: aneBuild.forceDirect
                        || gpuBuild.forceDirect
                        || cpuForceDirect,
                    generation: generationStorage)
                : nil
            lastLoadFailureStorage = nil
            versionStorage = version
            pixelFormatStorage = pixelFormat
            compiledTempStorage = compiledTemp
            cpuOnlyDegradedStorage = cpuOnlySole
            stateLock.unlock()
            // 舊模型暫存此時才刪：換上前舊模型仍在服役。
            // 在途 detect 持舊槽快照，POSIX unlink 後已
            // mmap/open 的檔案仍可讀；舊模型已跑過
            // smoke＋實際推論，lazy load 已完成。
            if oldTemp != compiledTemp {
                Self.removeCompiledTemp(oldTemp)
            }
            let foregroundUnits = gpu?.label ?? ane?.label
                ?? cpu?.label ?? "none"
            let backgroundUnits = ane?.label ?? cpu?.label
                ?? "none"
            if gpu == nil, ane != nil {
                Self.log.error("detector model (\(version, privacy: .public)) ANE-only foreground (GPU: \(gpuBuild.failure ?? "?", privacy: .public)); PiP background OK, foreground fps = ANE")
            }
            if ane == nil, cpu == nil, gpu != nil {
                Self.log.error("detector model (\(version, privacy: .public)) GPU-only (ANE: \(aneBuild.failure ?? "?", privacy: .public)); PiP background detection UNAVAILABLE, background frames fail-closed nil")
            }
            if cpuOnlySole {
                Self.log.error("detector model (\(version, privacy: .public)) running CPU-only sole slot (GPU+ANE failed, no incumbent); expect low fps")
            }
            Self.log.info("detector loaded version=\(version, privacy: .public) fgUnits=\(foregroundUnits, privacy: .public) bgUnits=\(backgroundUnits, privacy: .public) path=\(path, privacy: .public) interfaceOnly=\(interfaceOnly) loadState=\(loadState.rawValue, privacy: .public)")
            return result(
                true,
                units: "fg=\(foregroundUnits) bg=\(backgroundUnits)",
                path: path, cpuOnly: cpuOnlySole,
                foregroundUnits: foregroundUnits,
                backgroundUnits: backgroundUnits,
                foregroundGPU: gpu != nil,
                backgroundAvailable: ane != nil || cpu != nil)
        } catch {
            recordLoadFailure(
                "compile: \(error.localizedDescription)")
            Self.removeCompiledTemp(compiledTemp)
            return result(false, failure: lastLoadFailureReason)
        }
    }

    /// 建單一 units 槽：MLModel init＋介面驗證＋
    /// （非 interfaceOnly）direct smoke＋Vision smoke
    /// 決定 useDirect。interfaceFailure=true 表示介面
    /// 契約不符（與 units 無關，呼叫端整體拒載）；
    /// 其餘失敗只廢此槽，另一槽照常服役並揭露。
    /// Vision 不可用不廢槽，改直接解碼（mlProgram
    /// NMS 相容性/標籤管線，見 smokeVision）。
    private static func buildSlot(
        compiledURL: URL, units: MLComputeUnits,
        interfaceOnly: Bool)
        -> (slot: Slot?, failure: String?,
            pixelFormat: OSType?, forceDirect: Bool,
            interfaceFailure: Bool) {
        let config = MLModelConfiguration()
        config.computeUnits = units
        let mlModel: MLModel
        do {
            mlModel = try MLModel(contentsOf: compiledURL,
                                  configuration: config)
        } catch {
            return (nil,
                    "load (\(units)): \(error.localizedDescription)",
                    nil, false, false)
        }
        let (pixelFormatOpt, interfaceReason, forceDirect) =
            validateInterface(mlModel)
        guard let pixelFormat = pixelFormatOpt else {
            return (nil,
                    "interface: \(interfaceReason ?? "invalid")",
                    nil, forceDirect, true)
        }
        if !interfaceOnly,
           let smokeReason = smokeDirect(
            mlModel, pixelFormat: pixelFormat) {
            return (nil, "smoke (\(units)): \(smokeReason)",
                    pixelFormat, forceDirect, false)
        }
        var vnModel: VNCoreMLModel?
        var useDirect = forceDirect
        if forceDirect {
            log.error("detector classLabels absent, metadata names verified; using direct CoreML decode (\(String(describing: units), privacy: .public))")
        } else if !interfaceOnly,
                  let visionReason = smokeVision(
                    mlModel, pixelFormat: pixelFormat) {
            useDirect = true
            log.error("detector Vision path unavailable (\(visionReason, privacy: .public), \(String(describing: units), privacy: .public)); using direct CoreML decode")
        } else {
            // interfaceOnly 跳過雙路 smoke（已確認/
            // bundled），Vision 模型建立失敗仍退直接
            // 解碼，不假裝 Vision 可用；首幀推論失敗
            // 由 detectBatch 同幀換槽重試把關。
            vnModel = try? VNCoreMLModel(for: mlModel)
            if vnModel == nil { useDirect = true }
        }
        return (Slot(units: units, mlModel: mlModel,
                     vnModel: vnModel, useDirect: useDirect),
                nil, pixelFormat, forceDirect, false)
    }

    private static func removeCompiledTemp(_ url: URL?) {
        guard let url else { return }
        // 只刪系統暫存目錄內的 compileModel 產物，防誤刪
        // bundle/使用者路徑（compiledTemp 只來自 compileModel，
        // 此為第二道把關）。
        let tmp = FileManager.default.temporaryDirectory.path
        guard url.path.hasPrefix(tmp) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 模型介面完整驗證（第5輪條件 P0）：須恰為烘入 NMS 的
    /// COCO 物件偵測模型——
    /// - 輸入：恰三路——image（名 "image"，640×640，像素
    ///   格式為可做通道重排的 32-bit 四通道，必填）＋
    ///   iouThreshold/confidenceThreshold（兩路皆須存在、
    ///   optional、型別 .double；bundled/dist 實檔查證
    ///   皆 double+optional，嚴格化不誤 quarantine 舊
    ///   模型）。NMS 烘入預設值 iou=0.5/conf=0.25 由
    ///   打包端 proto 斷言（convert/model_pack/verify），
    ///   runtime 無法讀 pipeline 預設值：direct 路徑明填
    ///   0.5/0.25，Vision 路徑無法明填靠打包證據（殘留，
    ///   不強制 direct，幀率未驗）。
    /// - 輸出：恰 coordinates＋confidence 兩路 multiArray，
    ///   浮點型別，形狀 [N,4]/[N,80]。NMS 彈性列數在 spec
    ///   是 shapeRange (0,-1)；constraint.shape 在不同
    ///   OS/編譯路徑可能呈現 -1、0（range 下界）或空陣列，
    ///   三者皆視為彈性、由 smoke 實際形狀把關——舊版只
    ///   接受 -1，真機 bundled 模型因此被拒載失明。末維
    ///   同理可為 0/-1 彈性，smoke 須實測恰 4/80。
    /// - 類別：classLabels 恰為 COCO 80 順序；mlProgram
    ///   模型 classLabels 可能為 nil，此時改驗 creator
    ///   metadata 的 names 表（ultralytics 匯出），兩者
    ///   皆缺/不符才拒。
    /// 深度/分類模型誤載、imgsz 轉錯、nms 未烘入、標籤錯位
    /// 都在此擋下且不換掉舊模型。未來 ROD 模型若類別表
    /// 不同，須連同此契約與 ci/verify_model_io.swift 一起改，
    /// 不可放寬為「有標籤就好」。
    /// 回傳 (像素格式, nil, 是否強制直接解碼) 或
    /// (nil, 拒載原因供 UI 明示, false)。classLabels 缺失
    /// 靠 metadata names 放行時強制直接解碼：Vision 標籤
    /// 管線未被證明，合成圖零框 smoke 也驗不到。
    private static func validateInterface(_ mlModel: MLModel)
        -> (OSType?, String?, Bool) {
        let desc = mlModel.modelDescription
        func reject(_ reason: String) -> (OSType?, String?, Bool) {
            log.error("detector interface rejected: \(reason, privacy: .public)")
            return (nil, reason, false)
        }
        let inputs = desc.inputDescriptionsByName
        let allowedInputs: Set<String> = ["image", "iouThreshold",
                                          "confidenceThreshold"]
        guard Set(inputs.keys) == allowedInputs else {
            return reject("inputs \(inputs.keys.sorted()), expected exactly [confidenceThreshold, image, iouThreshold]")
        }
        guard let image = inputs["image"], image.type == .image,
              !image.isOptional else {
            return reject("required image input 'image' missing/optional")
        }
        for name in ["iouThreshold", "confidenceThreshold"] {
            guard let input = inputs[name] else {
                return reject("NMS input '\(name)' missing")
            }
            guard input.isOptional else {
                return reject("input '\(name)' must be optional")
            }
            guard input.type == .double else {
                return reject("input '\(name)' type \(input.type.rawValue), expected double")
            }
        }
        guard let constraint = image.imageConstraint else {
            return reject("image input has no imageConstraint")
        }
        guard constraint.pixelsWide == inputSide,
              constraint.pixelsHigh == inputSide else {
            return reject("image input \(constraint.pixelsWide)x\(constraint.pixelsHigh), expected \(inputSide)x\(inputSide)")
        }
        // pixelFormatType 0 = 未指定（與 DepthEstimator 同
        // 規則，沿用 BGRA）；其餘須為可通道重排的四通道。
        guard constraint.pixelFormatType == 0
                || supportedPixelFormats.contains(
                    constraint.pixelFormatType)
        else {
            return reject("unsupported image pixel format \(constraint.pixelFormatType)")
        }
        let outputs = desc.outputDescriptionsByName
        guard Set(outputs.keys) == ["coordinates", "confidence"] else {
            return reject("outputs \(outputs.keys.sorted()), expected exactly [confidence, coordinates]")
        }
        var fixedRows: [Int] = []
        for (name, lastDim) in [("coordinates", 4), ("confidence", 80)] {
            guard let out = outputs[name], out.type == .multiArray,
                  let array = out.multiArrayConstraint else {
                return reject("output '\(name)' is not a constrained multiArray")
            }
            guard [.float16, .float32, .double].contains(array.dataType)
            else {
                return reject("output '\(name)' dataType is not float")
            }
            let shape = array.shape.map { $0.intValue }
            // shape 空陣列 = 形狀只由 shapeRange 描述，smoke
            // 實際形狀把關；非空須恰 rank 2。
            guard shape.isEmpty || shape.count == 2 else {
                return reject("output '\(name)' rank \(shape.count), expected 2")
            }
            if shape.count == 2 {
                // 0/-1 = 彈性列數（shapeRange 下界/未定），
                // 固定列數須在合理範圍；實際列數 smoke 再驗。
                guard shape[0] == -1 || shape[0] == 0
                        || (1...4096).contains(shape[0]) else {
                    return reject("output '\(name)' rows \(shape[0]) out of range")
                }
                guard shape[1] == -1 || shape[1] == 0
                        || shape[1] == lastDim else {
                    return reject("output '\(name)' last dim \(shape[1]), expected \(lastDim)")
                }
                if shape[0] > 0 { fixedRows.append(shape[0]) }
            }
            // 0 維/空 shape 須以 shapeRange 證明彈性：
            // NSRange location=下界、length=上界-下界。
            // 無界上界的哨兵呈現不只一種：真機 row range
            // 為 {0, Int.min}（length=Int.min），亦可能
            // length<0（如 -1）或 length=Int.max，三者皆
            // 視為無界（上界 Int.max）——舊版只認 Int.max，
            // {0, Int.min} 被誤拒、真機失明。location 為
            // 負值（含 Int.min/-1）是下界未定哨兵，有效
            // 下界以 0 計（維度不可為負）；但 length 有限
            // 時上界仍以原始 location+length 計，不因下界
            // 正規化憑空放大（{-1, 1} 上界仍為 0）。列數
            // range 上界須 >0（能產出列，固定 0 列壞模型
            // 拒載）；末維 range 須涵蓋 lastDim。shape 明示
            // -1 彈性者不需 range 證明。此處只放寬哨兵
            // 判讀，smoke 實際形狀把關（[N,4]/[N,80]、
            // N≤4096、有限值）不變。
            let needsRangeProof = shape.isEmpty
                || shape.contains(0)
            if needsRangeProof {
                guard array.shapeConstraint.type == .range else {
                    return reject("output '\(name)' shape \(shape) without range constraint")
                }
                let ranges = array.shapeConstraint
                    .sizeRangeForDimension.map { $0.rangeValue }
                guard ranges.count == 2 else {
                    return reject("output '\(name)' range count \(ranges.count)")
                }
                func rangeLower(_ r: NSRange) -> Int {
                    // 負 location = 下界未定哨兵，有效下界 0。
                    max(r.location, 0)
                }
                func rangeUpper(_ r: NSRange) -> Int? {
                    // length<0（含 Int.min）/Int.max = 無界哨兵。
                    if r.length < 0 || r.length == Int.max {
                        return Int.max
                    }
                    let (sum, overflow) = r.location
                        .addingReportingOverflow(r.length)
                    // length 已非負，overflow 只可能來自正
                    // location+正 length，真上界超過 Int.max，
                    // 以 Int.max 封頂；負哨兵 location 配有限
                    // length 不 overflow，sum 為負、由下方
                    // 上界門檻拒載，不憑空證明能產出。
                    return overflow ? Int.max : sum
                }
                let rowRange = ranges[0]
                guard let rowUpper = rangeUpper(rowRange),
                      rowUpper > 0, rangeLower(rowRange) <= 4096
                else {
                    return reject("output '\(name)' row range \(rowRange) cannot produce rows")
                }
                let lastRange = ranges[1]
                guard let lastUpper = rangeUpper(lastRange),
                      rangeLower(lastRange) <= lastDim,
                      lastUpper >= lastDim else {
                    return reject("output '\(name)' last range \(lastRange) excludes \(lastDim)")
                }
            }
        }
        guard Set(fixedRows).count <= 1 else {
            return reject("coordinates/confidence row counts differ \(fixedRows)")
        }
        let (labelsOK, forceDirect) = Self.classLabelsMatch(desc)
        guard labelsOK else {
            return reject("classLabels/names not COCO-80 in order (count \(desc.classLabels?.count ?? -1))")
        }
        return (constraint.pixelFormatType == 0
                ? kCVPixelFormatType_32BGRA
                : constraint.pixelFormatType, nil, forceDirect)
    }

    /// 類別表驗證：優先 desc.classLabels；為 nil/空時
    /// （mlProgram NMS 模型常見）改驗 creator metadata
    /// names 表 "{0: 'person', 1: 'bicycle', ...}" 的
    /// 順序。兩者有一恰為 COCO-80 順序才通過；classLabels
    /// 存在但不符時不退 metadata（矛盾即拒，防標籤錯位）。
    /// 回傳 (是否相符, 是否強制直接解碼)。
    private static func classLabelsMatch(
        _ desc: MLModelDescription) -> (Bool, Bool) {
        func matches(_ labels: [String]) -> Bool {
            let canonical = labels.map(canonicalLabel)
            // canonical 後重複標籤 = 欄位語意碰撞，拒載。
            return labels.count == expectedClassLabels.count
                && Set(canonical).count == canonical.count
                && zip(canonical, expectedClassLabels)
                    .allSatisfy { $0 == $1 }
        }
        if let raw = desc.classLabels, !raw.isEmpty {
            guard let labels = raw as? [String] else {
                return (false, false)
            }
            return (matches(labels), false)
        }
        guard let creator = desc.metadata[.creatorDefinedKey]
                as? [String: String],
              let names = creator["names"] else {
            return (false, false)
        }
        // 解析 "{0: 'person', 1: 'bicycle', ...}"：索引
        // 須恰 0...79 依序，字串順序恰 COCO-80，欄位
        // 對應關係才成立。靠此放行者強制直接解碼。
        var labels: [String] = []
        var rest = Substring(names)
        while let colon = rest.firstIndex(of: ":") {
            let keyText = rest[..<colon]
                .filter { $0.isNumber }
            guard let key = Int(keyText), key == labels.count
            else { return (false, false) }
            let afterColon = rest[rest.index(after: colon)...]
            guard let open = afterColon.firstIndex(of: "'")
            else { return (false, false) }
            let after = afterColon[
                afterColon.index(after: open)...]
            guard let close = after.firstIndex(of: "'") else {
                return (false, false)
            }
            labels.append(String(after[..<close]))
            rest = after[after.index(after: close)...]
        }
        return (matches(labels), true)
    }

    /// 合成輸入 smoke 推論（第5輪 P1-1）：介面形狀對不代表
    /// 推得動——ANE 編譯失敗、權重損壞、輸出 NaN 都可能在
    /// 首幀才爆，屆時已換掉舊模型。載入時以灰 114＋條紋
    /// 合成圖跑兩路：
    /// 1. 直接 CoreML prediction：coordinates/confidence 實際
    ///    形狀 [N,4]/[N,80]、N 相等且 ≤4096、全部有限值、
    ///    confidence ∈ [0,1]（容 ±0.01 浮點誤差）、座標
    ///    ∈ [-1,2] 且 w/h ≥ -0.01（相對座標健全性）。
    /// 2. Vision VNCoreMLRequest（實際服役路徑）：結果型別
    ///    須為 [VNRecognizedObjectObservation]，標籤信心
    ///    ∈ [0,1] 有限、bbox 有限（合成圖可零偵測，不要求
    ///    有框——要求有框會把正常模型誤殺）。
    /// 直接路徑失敗回原因字串（nil = 通過），呼叫端保留
    /// 舊模型；Vision 路徑失敗只改走直接解碼（smokeVision）。
    /// direct 路徑 feature provider：image＋依
    /// modelDescription 條件式明填 NMS 門檻（有該輸入
    /// 才填 iou=0.5/conf=0.25 契約值，不靠烘入預設值
    /// 猜測）。Vision 路徑無此能力，靠打包 proto 證據。
    private static func directProvider(
        _ mlModel: MLModel, buffer: CVPixelBuffer)
        throws -> MLDictionaryFeatureProvider {
        var dictionary: [String: MLFeatureValue] = [
            "image": MLFeatureValue(pixelBuffer: buffer),
        ]
        let inputs = mlModel.modelDescription
            .inputDescriptionsByName
        if inputs["iouThreshold"] != nil {
            dictionary["iouThreshold"] =
                MLFeatureValue(double: nmsIoUThreshold)
        }
        if inputs["confidenceThreshold"] != nil {
            dictionary["confidenceThreshold"] =
                MLFeatureValue(double: nmsConfidenceThreshold)
        }
        return try MLDictionaryFeatureProvider(
            dictionary: dictionary)
    }

    /// 單槽單幀推論（direct 解碼或 Vision），失敗回
    /// nil 由 detectBatch 同幀換下一槽重試；全部槽
    /// 失敗才整幀 nil（fail-closed）。原始觀測統一
    /// 形狀（Vision 框原點左下＋標籤清單）；直接解碼
    /// 把 coordinates 的 xywh（中心、正規化、左上
    /// 原點）換成同一形狀，後處理共用一份。
    private static func runInference(
        slot: Slot, buffer: CVPixelBuffer)
        -> [RawObservation]? {
        if slot.useDirect || slot.vnModel == nil {
            let mlModel = slot.mlModel
            do {
                // direct 路徑每次 prediction 明填 NMS 契約
                // 門檻（依 modelDescription 有輸入才填）。
                let provider = try directProvider(
                    mlModel, buffer: buffer)
                let result = try mlModel.prediction(from: provider)
                guard let coords = result.featureValue(
                        for: "coordinates")?.multiArrayValue,
                      let conf = result.featureValue(
                        for: "confidence")?.multiArrayValue,
                      coords.shape.count == 2,
                      conf.shape.count == 2,
                      coords.shape[1].intValue == 4,
                      conf.shape[1].intValue == 80,
                      coords.shape[0].intValue
                        == conf.shape[0].intValue else {
                    log.error("detector direct decode: bad output shapes units=\(slot.label, privacy: .public)")
                    return nil
                }
                let rows = coords.shape[0].intValue
                guard (0...4096).contains(rows) else {
                    log.error("detector direct decode: rows \(rows) out of range")
                    return nil
                }
                var decoded: [RawObservation] = []
                decoded.reserveCapacity(rows)
                for row in 0..<rows {
                    let cx = coords[[NSNumber(value: row), NSNumber(value: 0)]]
                        .doubleValue
                    let cy = coords[[NSNumber(value: row), NSNumber(value: 1)]]
                        .doubleValue
                    let w = coords[[NSNumber(value: row), NSNumber(value: 2)]]
                        .doubleValue
                    let h = coords[[NSNumber(value: row), NSNumber(value: 3)]]
                        .doubleValue
                    var labels: [(identifier: String,
                                  confidence: Float)] = []
                    for col in 0..<80 {
                        let v = conf[[NSNumber(value: row),
                                      NSNumber(value: col)]]
                            .floatValue
                        guard v.isFinite else {
                            log.error("detector direct decode: non-finite confidence")
                            return nil
                        }
                        if v >= 0.15 {
                            labels.append((
                                expectedClassLabels[col], v))
                        }
                    }
                    // 全信心 <0.15 的 padding 列在解碼層跳過，
                    // 不進下游被靜默丟棄（空標籤框在下游視為
                    // 損壞標籤標 saturated，兩者須區分）。
                    if labels.isEmpty { continue }
                    guard cx.isFinite, cy.isFinite,
                          w.isFinite, h.isFinite else {
                        log.error("detector direct decode: non-finite coordinates")
                        return nil
                    }
                    // xywh 中心（左上原點）→ Vision 框
                    // （左下原點 minX/minY）。
                    decoded.append(RawObservation(
                        box: CGRect(x: cx - w / 2,
                                     y: 1 - (cy + h / 2),
                                     width: w, height: h),
                        labels: labels))
                }
                return decoded
            } catch {
                log.error("detector direct prediction failed units=\(slot.label, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        guard let vnModel = slot.vnModel else { return nil }
        let request = VNCoreMLRequest(model: vnModel)
        // 輸入已是 640×640 letterbox 成品，scaleFill 直通，
        // 不讓 Vision 再裁切/縮放/pad（前處理契約見類別註解）。
        request.imageCropAndScaleOption = .scaleFill
        let handler = VNImageRequestHandler(
            cvPixelBuffer: buffer, options: [:])
        do {
            try handler.perform([request])
        } catch {
            log.error("detector perform failed units=\(slot.label, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
        // results nil = request 失敗，fail-closed 回 nil；
        // 零偵測是空陣列，才代表真無障礙。型別不符亦 nil。
        guard let rawResults = request.results,
              let observations = rawResults
                as? [VNRecognizedObjectObservation] else {
            log.error("detector Vision results nil/wrong type units=\(slot.label, privacy: .public); fail-closed")
            return nil
        }
        return observations.map { obs in
            RawObservation(
                box: obs.boundingBox,
                // NMS pipeline 的 label confidence 是相對
                // 正規化值（首位約 1.0），絕對分數在
                // observation confidence；相乘還原絕對
                // 信心，進場門檻才有意義。直接解碼路徑
                // confidence 欄位本身即絕對值，不乘。
                labels: obs.labels.map {
                    (identifier: canonicalLabel($0.identifier),
                     confidence: $0.confidence
                         * obs.confidence)
                },
                observationConfidence: obs.confidence,
                rawLabelConfidences: obs.labels.map(
                    \.confidence))
        }
    }

    private static func smokeDirect(_ mlModel: MLModel,
                                    pixelFormat: OSType) -> String? {
        guard let buffer = syntheticBuffer(pixelFormat: pixelFormat)
        else {
            return "cannot create synthetic buffer"
        }
        do {
            let provider = try directProvider(
                mlModel, buffer: buffer)
            let result = try mlModel.prediction(from: provider)
            guard let coords = result.featureValue(for: "coordinates")?
                    .multiArrayValue,
                  let conf = result.featureValue(for: "confidence")?
                    .multiArrayValue else {
                return "outputs missing/not multiArray"
            }
            let cShape = coords.shape.map { $0.intValue }
            let fShape = conf.shape.map { $0.intValue }
            guard cShape.count == 2, fShape.count == 2,
                  cShape[1] == 4, fShape[1] == 80,
                  cShape[0] == fShape[0],
                  (0...4096).contains(cShape[0]),
                  coords.count == cShape[0] * 4,
                  conf.count == fShape[0] * 80 else {
                return "actual shapes coordinates \(cShape) confidence \(fShape)"
            }
            for row in 0..<cShape[0] {
                for col in 0..<4 {
                    let v = coords[[NSNumber(value: row),
                                    NSNumber(value: col)]].doubleValue
                    guard v.isFinite, (-1...2).contains(v),
                          col < 2 || v >= -0.01 else {
                        return "coordinates[\(row),\(col)]=\(v) insane"
                    }
                }
                for col in 0..<80 {
                    let v = conf[[NSNumber(value: row),
                                  NSNumber(value: col)]].doubleValue
                    guard v.isFinite, (-0.01...1.01).contains(v) else {
                        return "confidence[\(row),\(col)]=\(v) insane"
                    }
                }
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Vision 路徑 smoke：失敗回原因（呼叫端改走直接
    /// 解碼，不拒載）。零偵測時 results 可能為 nil，
    /// 視為空陣列通過（直接路徑已驗輸出健全性）。
    /// 有框但標籤全空 = Vision 標籤管線不通（mlProgram
    /// classLabels 缺失時），亦改直接解碼以欄位索引標籤。
    private static func smokeVision(_ mlModel: MLModel,
                                    pixelFormat: OSType) -> String? {
        guard let buffer = syntheticBuffer(pixelFormat: pixelFormat)
        else { return "cannot create synthetic buffer" }
        do {
            let vnModel = try VNCoreMLModel(for: mlModel)
            let request = VNCoreMLRequest(model: vnModel)
            request.imageCropAndScaleOption = .scaleFill
            try VNImageRequestHandler(cvPixelBuffer: buffer,
                                      options: [:]).perform([request])
            // results nil = request 失敗（零偵測是空陣列），
            // 不可當零偵測通過，否則 Vision 壞掉反而被選用。
            guard let rawResults = request.results else {
                return "Vision results nil (request failed)"
            }
            guard let observations = rawResults
                    as? [VNRecognizedObjectObservation] else {
                return "Vision results wrong type"
            }
            for obs in observations {
                let b = obs.boundingBox
                guard b.minX.isFinite, b.minY.isFinite,
                      b.width.isFinite, b.height.isFinite,
                      obs.confidence.isFinite,
                      (0...1.01).contains(obs.confidence),
                      !obs.labels.isEmpty,
                      obs.labels.allSatisfy({
                          $0.confidence.isFinite
                              && (0...1).contains($0.confidence)
                      }) else {
                    return "Vision observation insane/empty labels"
                }
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// 合成測試圖：pad 灰 114 底＋週期條紋（非常數圖，逼
    /// 卷積/NMS 路徑真的跑；全常數圖可能被最佳化短路）。
    private static func syntheticBuffer(pixelFormat: OSType)
        -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, inputSide, inputSide,
                                  pixelFormat, attrs as CFDictionary,
                                  &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            return nil
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<inputSide {
            var p = ptr + y * rowBytes
            for x in 0..<inputSide {
                let v: UInt8 = (x / 32 + y / 32) % 2 == 0 ? 114 : 200
                p[0] = v; p[1] = v; p[2] = v; p[3] = 255
                p += 4
            }
        }
        return buffer
    }

    /// 載入 bundle 保底模型 Models/YOLO26n.mlpackage。
    /// 找不到/載入失敗保留既有模型（若有），不清空。
    @discardableResult
    func loadBundled(interfaceOnly: Bool = false,
                     allowCPUOnlyFallback: Bool = true) -> Bool {
        // Xcode 會把 .mlpackage 編成 .mlmodelc 放進 bundle，優先找編譯版
        guard let url = Bundle.main.url(forResource: "YOLO26n", withExtension: "mlmodelc")
                ?? Bundle.main.url(forResource: "YOLO26n", withExtension: "mlpackage")
        else {
            recordLoadFailure("bundled YOLO26n.mlmodelc not in bundle")
            return false
        }
        return load(modelURL: url, version: "bundled-yolo26n",
                    allowCPUOnlyFallback: allowCPUOnlyFallback,
                    interfaceOnly: interfaceOnly)
    }

    /// 單幀偵測結果＋飽和旗標（P0 截斷/丟棄不可沉默）：
    /// saturated = 非重複候選因 prefix(96)/kept 48 上限被
    /// 截斷，或近距候選因低信心/壓制/框異常被丟棄。此時
    /// detections 不是完整場景，呼叫端（WarningEngine）
    /// 必須降級＋擋方向，不可把車道當淨空。接線點：
    /// WarningEngine.processFrame 改呼叫 detectBatch，
    /// 以 batch.saturated 初始化 obstacleSaturated；
    /// 或維持 detect 後同 queue 讀 lastDetectSaturated。
    struct DetectionBatch {
        var detections: [Detection]
        var saturated: Bool
        var generation: Int = 0
        var scorePath: String = "unknown"
        var captureT: TimeInterval?
        var scoreDiagnostics: ScoreDiagnostics?
        /// nil batch = 推論失敗/unevaluable；[] = 真無偵測；
        /// saturated = 清單不完整須降級。三者分明。
        var evaluable: Bool = true
        /// 本幀實際服役槽 units（GPU 同幀失敗退 ANE 時
        /// 為 ANE，不以意圖冒充）；診斷/log 用。
        var computeUnits: String = "none"
    }
    private var lastSaturatedStorage = false
    /// 最近一次 detect/detectBatch 的飽和旗標（stateLock
    /// 保護；推論失敗視為飽和，fail-closed）。
    var lastDetectSaturated: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastSaturatedStorage
    }

    /// 候選保留粗篩下限（非進場門檻）：低於續命門檻與
    /// 一切進場門檻下限，只濾噪點，把進場判斷留給追蹤層。
    private static let candidateFloor: Float = 0.25
    /// 非白名單首位壓制的強證據下限（非進場門檻）：候選
    /// 信心達此值或達其熱更新進場門檻（取低者）即不被
    /// 非白名單首位壓掉——調低進場門檻的候選不被舊下限
    /// 吃掉，調高門檻時續命候選仍保留給追蹤層。
    private static let suppressionEvidenceFloor: Float = 0.50
    /// 穿戴/攜帶物首位時 person 候選保留下限（非進場
    /// 門檻，理由同上：取與 person 熱門檻的低者）。
    private static let wornPersonFloor: Float = 0.35

    /// 相容舊介面：旗標同步進 lastDetectSaturated，
    /// 新呼叫端應改用 detectBatch 原子取得旗標。
    func detect(
        pixelBuffer: CVPixelBuffer,
        captureT: TimeInterval? = nil,
        vehicleThreshold: Double =
            HotUpdater.defaultParameters.vehicleNightThreshold,
        personThreshold: Double =
            HotUpdater.defaultParameters.personThreshold
    ) -> [Detection]? {
        let batch = detectBatch(
            pixelBuffer: pixelBuffer, captureT: captureT,
            vehicleThreshold: vehicleThreshold,
            personThreshold: personThreshold)
        stateLock.lock()
        lastSaturatedStorage = batch?.saturated ?? true
        stateLock.unlock()
        return batch?.detections
    }

    /// 同步推論（在相機 queue 上呼叫，呼叫端節流）。
    /// 信心雙門檻在追蹤層處理：新 track 進場見
    /// Detection.enterThreshold（車輛/行人讀熱更新參數、
    /// bicycle 固定例外）、續命門檻在追蹤層；這裡只做
    /// candidateFloor 粗篩，標籤挑選的進場比較與呼叫端
    /// 傳入的當下生效門檻同源。
    /// 只發出障礙相關類別（superClass != .unknown），白名單單一
    /// 來源在 superClass(of:)；下游不應再維護第二份類別清單。
    /// nil = 推論失敗（模型未載入/前處理失敗/perform throw/
    /// 結果型別異常），呼叫端必須 fail-closed 顯示未就緒；
    /// [] 才代表真的沒偵測到。舊版失敗回 [] 與「前方無障礙」
    /// 無法區分，是假安全來源。
    ///
    /// 後處理成本：每框標籤聚合 O(標籤數)、dedup O(n²)，
    /// n 先以優先序封頂 96、保留封頂 48（追蹤層 maxTracks
    /// 32），單幀後處理為微秒級；主要成本是 letterbox
    /// vImage 縮放 720×1280→360×640（池化緩衝、無逐幀
    /// alloc）與模型推論本身。截斷/丟棄近距候選時
    /// DetectionBatch.saturated = true 回報，不沉默。
    func detectBatch(
        pixelBuffer: CVPixelBuffer,
        captureT: TimeInterval? = nil,
        vehicleThreshold: Double =
            HotUpdater.defaultParameters.vehicleNightThreshold,
        personThreshold: Double =
            HotUpdater.defaultParameters.personThreshold
    ) -> DetectionBatch? {
        // 失敗（nil）預設飽和，成功才以實際旗標覆寫。
        var batchSaturated = true
        defer {
            stateLock.lock()
            lastSaturatedStorage = batchSaturated
            stateLock.unlock()
        }
        stateLock.lock()
        let execState = executionStateStorage
        let gpu = gpuFailedSticky ? nil : gpuSlot
        let ane = aneSlot
        let cpu = cpuSlot
        let pixelFormat = pixelFormatStorage
        let generationSnapshot = generationStorage
        stateLock.unlock()
        // 情境挑槽：foreground GPU→ANE→cpu 依序同幀
        // 重試；backgroundSafe 只准 ANE/cpu，GPU 槽
        // 存在也不碰（背景 GPU 未驗，見 ExecutionState）。
        let attempts: [Slot] = execState == .foreground
            ? [gpu, ane, cpu].compactMap { $0 }
            : [ane, cpu].compactMap { $0 }
        guard !attempts.isEmpty else {
            stateLock.lock()
            let now = ProcessInfo.processInfo.systemUptime
            let shouldLog =
                now - lastBackgroundUnavailableLogUptime > 5
            if shouldLog {
                lastBackgroundUnavailableLogUptime = now
            }
            stateLock.unlock()
            if shouldLog {
                Self.log.error("detector no usable slot state=\(execState.rawValue, privacy: .public) gpuSlotPresentButForbidden=\(gpu != nil); fail-closed nil")
            }
            return nil
        }
        guard let prepared = letterbox(pixelBuffer,
                                       destFormat: pixelFormat) else {
            Self.log.error("detector letterbox failed; fail-closed")
            return nil
        }
        var results: [RawObservation]?
        var usedSlot: Slot?
        for (index, slot) in attempts.enumerated() {
            if let inferred = Self.runInference(
                slot: slot, buffer: prepared.buffer) {
                results = inferred
                usedSlot = slot
                break
            }
            let hasFallback = index + 1 < attempts.count
            Self.log.error("detector inference failed units=\(slot.label, privacy: .public) state=\(execState.rawValue, privacy: .public) sameFrameFallback=\(hasFallback)")
            if slot.units == .cpuAndGPU {
                // GPU 失敗黏住停用至下次回前景/load，
                // 本幀已由下一槽重試，不丟幀、不沉默。
                stateLock.lock()
                if generationStorage == generationSnapshot {
                    gpuFailedSticky = true
                }
                stateLock.unlock()
            }
        }
        guard let results, let usedSlot else { return nil }
        let useDirect = usedSlot.useDirect
        // 分數分佈診斷（不改乘法、不猜語意）：Vision
        // observation/label/product 分開，direct 只有
        // label 絕對值。path 切換已在 load 清 history。
        func stats(_ values: [Double])
            -> (Double?, Double?, Double?) {
            guard !values.isEmpty else { return (nil, nil, nil) }
            return (values.min(), values.max(),
                    values.reduce(0, +) / Double(values.count))
        }
        let obsScores = results.compactMap(
            \.observationConfidence).map(Double.init)
        let rawLabelScores = results.flatMap(
            \.rawLabelConfidences).map(Double.init)
        let productScores = results.flatMap(\.labels)
            .map { Double($0.confidence) }
        let (oMin, oMax, oMean) = stats(obsScores)
        let (lMin, lMax, lMean) = stats(
            useDirect ? productScores
                : rawLabelScores)
        let (pMin, pMax, pMean) = stats(productScores)
        let scoreDiagnostics = ScoreDiagnostics(
            path: useDirect ? "direct" : "vision",
            generation: generationSnapshot,
            observationCount: obsScores.count,
            labelCount: productScores.count,
            observationMin: oMin, observationMax: oMax,
            observationMean: oMean, labelMin: lMin,
            labelMax: lMax, labelMean: lMean,
            productMin: pMin, productMax: pMax,
            productMean: pMean, semanticsUnknown: true)
        stateLock.lock()
        if generationStorage == generationSnapshot {
            scoreDiagnosticsStorage = scoreDiagnostics
        }
        stateLock.unlock()
        Self.log.debug("detector scores units=\(usedSlot.label, privacy: .public) state=\(execState.rawValue, privacy: .public) path=\(scoreDiagnostics.path, privacy: .public) gen=\(generationSnapshot) obsMean=\(oMean ?? -1) labelMean=\(lMean ?? -1) productMean=\(pMean ?? -1) semanticsUnknown=true")
        let valid = prepared.validRect
        // 丟棄飽和旗標（P0）：低信心（0.15–0.25）/非白名單
        // 壓制/框異常而丟棄「近距」候選時不可沉默，否則
        // 車道看似淨空。近距以 Vision 框（原點左下）粗判：
        // 底邊進畫面下 30% 或寬/高 ≥0.35；Detector 無幾何
        // 距離，此為 fail-safe 粗篩，只多降級不多放行。
        var droppedNearCandidate = false
        func noteDroppedNear(box b: CGRect, confidence: Float?,
                             corruptedLabels: Bool = false) {
            // 無白名單候選且標籤未損壞＝非障礙類別，不標。
            guard corruptedLabels
                || (confidence ?? 0) >= 0.15 else { return }
            let near = b.minY.isFinite && b.width.isFinite
                && b.height.isFinite
                && (b.minY <= 0.30 || b.width >= 0.35
                    || b.height >= 0.35)
            // 框本身非有限＝輸出損壞，無從判遠近，fail-safe 標。
            if near || !b.minY.isFinite || !b.width.isFinite
                || !b.height.isFinite {
                droppedNearCandidate = true
            }
        }
        let raw: [Detection] = results.compactMap { obs in
            // 標籤聚合（第5輪 P1-3/7）：先依 identifier 聚合
            // （同名重複取最高信心），信心須有限且 ∈ [0,1]，
            // NaN/超界標籤直接丟棄（不夾值冒充——超界代表
            // 輸出已損壞，該標籤不可信）。
            var bestByLabel: [String: (identifier: String, confidence: Float)] = [:]
            for label in obs.labels
            where label.confidence.isFinite
                && (0...1).contains(label.confidence) {
                let key = Self.canonicalLabel(label.identifier)
                if let prev = bestByLabel[key], prev.confidence >= label.confidence {
                    continue
                }
                bestByLabel[key] = (key, label.confidence)
            }
            let whitelist = bestByLabel.values
                .filter { Self.superClass(of: $0.identifier) != .unknown }
                .sorted { $0.confidence > $1.confidence }
            guard let best = whitelist.first,
                  best.confidence >= Self.candidateFloor
            else {
                // 低信心近距候選丟棄須回報飽和（見上）；
                // 標籤全損壞（有標籤但無一有效）亦同。
                noteDroppedNear(
                    box: obs.box,
                    confidence: whitelist.first?.confidence,
                    corruptedLabels: whitelist.isEmpty
                        && bestByLabel.isEmpty)
                return nil
            }
            // 白名單標籤選擇：最高信心者若未過其進場門檻、而
            // 另一白名單標籤信心接近（差 ≤0.15）且過其門檻
            // （典型 bicycle 過其固定門檻、motorcycle 未過
            // 車輛門檻：選後者永遠建不了 track），選過門檻者。
            // 進場門檻讀呼叫端傳入的熱更新生效值，與
            // WarningEngine 進場判定同源，不用內建值繞過調參。
            // score 一律是所選標籤的信心，不借首位分數。
            func enterThreshold(
                _ identifier: String) -> Float {
                Detection.enterThreshold(
                    fineLabel: identifier,
                    superClass: Self.superClass(of: identifier),
                    vehicleThreshold: vehicleThreshold,
                    personThreshold: personThreshold)
            }
            let label: (identifier: String, confidence: Float)
            if best.confidence >= enterThreshold(best.identifier) {
                label = best
            } else if let passing = whitelist.first(where: {
                $0.confidence >= best.confidence - 0.15
                    && $0.confidence
                        >= enterThreshold($0.identifier)
            }) {
                label = passing
            } else {
                label = best
            }
            // 非白名單首位壓制規則（P1-3 修正）：舊版白名單
            // 須與整體最高差 ≤0.20，umbrella 0.95/person 0.74
            // 的高信心行人被擋下。新規則任一成立即放行：
            // (a) 白名單信心達強證據下限或其熱更新進場門檻
            //     （取低者，見 suppressionEvidenceFloor）——
            //     本身已是強證據，非白名單首位多半是同物體的
            //     另一解讀（背包/雨傘/車體局部），不可壓掉；
            // (b) 與整體最高差 ≤0.20（原漏檢修正保留）；
            // (c) 首位是穿戴/攜帶物（backpack/handbag/umbrella/
            //     tie）且 person 達保留下限或 person 熱門檻
            //     （取低者）——攜帶物暗示有人，框底雖是攜帶物
            //     下緣，person 標籤才是障礙語意。
            // 反例仍擋：boat 0.95/car 0.40 三條皆不成立 → 擋
            // （多半是船體誤讀）；放行者仍由進場門檻把關新
            // track、續命門檻只延續已確認者，屬 fail-safe。
            let top = bestByLabel.values.max { $0.confidence < $1.confidence }
            let wornCarried: Set<String> = ["backpack", "handbag",
                                            "umbrella", "tie"]
            let accepted = label.confidence >= min(
                    Self.suppressionEvidenceFloor,
                    enterThreshold(label.identifier))
                || label.confidence >= (top?.confidence ?? 0) - 0.20
                || (Self.canonicalLabel(label.identifier) == "person"
                    && label.confidence >= min(
                        Self.wornPersonFloor,
                        Float(personThreshold))
                    && top.map { wornCarried.contains(
                        Self.canonicalLabel($0.identifier)) } == true)
            guard accepted else {
                noteDroppedNear(box: obs.box,
                                confidence: label.confidence)
                return nil
            }
            let superClass = Self.superClass(of: label.identifier)
            // Vision bbox（letterbox 圖、原點左下）→ 左上 →
            // 以 validRect 反解回原圖正規化座標。框伸進 pad
            // 區即超出原圖邊界，反解後自然 >1/<0，由裁切
            // 旗標記錄後夾進單位框；全在 pad 區的框夾後為
            // 空，直接丟棄。非有限/退化/離譜出界（任一邊
            // 超出 [-0.25, 1.25]）丟棄：單框異常不拖垮整幀，
            // 但也不讓 NaN/假飽和框進追蹤層。
            let b = obs.box
            guard b.minX.isFinite, b.minY.isFinite,
                  b.width.isFinite, b.height.isFinite,
                  b.width > 0, b.height > 0 else {
                noteDroppedNear(box: b,
                                confidence: label.confidence)
                return nil
            }
            let unclipped = CGRect(
                x: (b.minX - valid.minX) / valid.width,
                y: ((1 - b.maxY) - valid.minY) / valid.height,
                width: b.width / valid.width,
                height: b.height / valid.height)
            // 貼臉大框不整框丟棄：框超出範圍/過大但與
            // 畫面交集足夠者裁切發 tooClose+clipped+
            // saturated；交集空/極小才拒（並標 droppedNear
            // 飽和，不沉默）。非有限/退化已在上方拒。
            let clippedLeft = unclipped.minX <= 0.002
            let clippedRight = unclipped.maxX >= 0.998
            let clippedTop = unclipped.minY <= 0.002
            let clippedBottom = unclipped.maxY >= 0.98
            let bbox = unclipped.intersection(
                CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !bbox.isNull, bbox.width >= 0.01,
                  bbox.height >= 0.01,
                  bbox.width * bbox.height >= 0.0004 else {
                noteDroppedNear(box: b,
                                confidence: label.confidence)
                return nil
            }
            let oversized = unclipped.width > 1.5
                || unclipped.height > 1.5
                || unclipped.minX < -0.25
                || unclipped.minY < -0.25
                || unclipped.maxX > 1.25
                || unclipped.maxY > 1.25
            // tooClose 判定（P1-5 低障礙敏感度）：底邊被畫面
            // 下緣裁切（接觸點在畫面外，距離 ≤ 盲區）且框夠大：
            // - 寬或高飽和（≥0.98）——原規則；
            // - 或寬 ≥0.60 / 高 ≥0.60 / 面積 ≥0.35；
            // - 或寬 ≥0.40 且高 ≥0.25——低障礙（行李箱、狗、
            //   椅面、倒地物）在盲區邊緣寬高都不飽和，舊版
            //   漏標，警告層只能以盲區上限推估、形狀 guard
            //   還可能把寬扁低框丟棄。
            // 單寬/單高飽和而底邊可見不算：2.5m 寬車身在 4m
            // 外可橫跨 hfov≈36° 畫面、底邊可見時幾何有效，
            // 誤標會把數公尺外物體壓進盲區造假 danger。
            // 底邊裁切本身已是近距離證據（地面接觸點出畫面），
            // 尺寸門檻只防遠處懸空物/遮擋框底貼邊誤標；
            // 門檻未經實機影片驗證，待調。
            let area = bbox.width * bbox.height
            let bigEnough = bbox.width >= 0.60 || bbox.height >= 0.60
                || area >= 0.35
                || (bbox.width >= 0.40 && bbox.height >= 0.25)
            let tooClose = oversized
                || (clippedBottom && bigEnough)
            return Detection(
                superClass: superClass,
                fineLabel: Self.canonicalLabel(label.identifier),
                score: label.confidence,
                bbox: bbox,
                tooClose: tooClose,
                clippedLeft: clippedLeft || oversized,
                clippedRight: clippedRight || oversized,
                clippedTop: clippedTop,
                clippedBottom: clippedBottom || oversized,
                saturated: oversized,
                generation: generationSnapshot,
                scorePath: scoreDiagnostics.path,
                captureT: captureT)
        }
        // 類別無關 dedup（第5輪 P1-2）：模型烘入 NMS 多為逐
        // 類別，同一物體跨類別重複框（person+bicycle 幾乎同框）
        // 會建兩個 track 互相污染，故仍跨類別去重；但抑制
        // 條件分級，避免真障礙被壓掉：
        // - 同超類別：IoU>0.65 且面積比 ≥0.55 且中心距 ≤0.10
        //   （尺寸懸殊的高 IoU 是真實共存：騎車者嵌在機車框
        //   內、孩童站成人前、近行人遮遠行人——保留兩者，
        //   警告層以最近者為準，fail-safe 重複）。
        // - 異超類別：僅近乎同框才抑制（IoU>0.85、面積比
        //   ≥0.80、中心距 ≤0.05）；person 騎 bicycle 兩框
        //   IoU 常 0.7 上下，舊版一律只留高信心者，可能把
        //   人或車其中之一整幀抹掉。
        // - 永不抑制 tooClose 者被非 tooClose 者壓掉、永不
        //   抑制底邊明顯更低（更近，maxY 大 0.08 以上）者。
        // 保留優先序：tooClose > 底邊低（近，0.04 分桶）>
        // 信心 > 面積。舊版只比信心（tooClose 例外），近處
        // 大框信心略低時被遠處小框抑制、距離報遠。
        func iou(_ a: CGRect, _ b: CGRect) -> Double {
            let inter = a.intersection(b)
            guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
            let ia = Double(inter.width * inter.height)
            return ia / (Double(a.width * a.height + b.width * b.height) - ia)
        }
        func isDuplicate(_ kept: Detection, _ det: Detection) -> Bool {
            if det.tooClose && !kept.tooClose { return false }
            if det.bbox.maxY > kept.bbox.maxY + 0.08 { return false }
            let sameClass = kept.superClass == det.superClass
            let areaKept = Double(kept.bbox.width * kept.bbox.height)
            let areaDet = Double(det.bbox.width * det.bbox.height)
            let areaRatio = min(areaKept, areaDet) / max(areaKept, areaDet)
            let centerDist = hypot(Double(kept.bbox.midX - det.bbox.midX),
                                   Double(kept.bbox.midY - det.bbox.midY))
            // 已發出框抑制只同類別近重複；同 superclass
            // 異 fine label（car/bicycle 共存）與跨類別
            // 須近乎同框才抑制，不靠 containment 搶證據。
            let sameFine = Self.canonicalLabel(kept.fineLabel)
                == Self.canonicalLabel(det.fineLabel)
            if sameFine {
                return iou(kept.bbox, det.bbox) > 0.65
                    && areaRatio >= 0.55 && centerDist <= 0.10
            }
            if sameClass {
                return iou(kept.bbox, det.bbox) > 0.85
                    && areaRatio >= 0.80 && centerDist <= 0.05
            }
            return iou(kept.bbox, det.bbox) > 0.90
                && areaRatio >= 0.85 && centerDist <= 0.03
        }
        let prioritized = raw.sorted { a, b in
            if a.tooClose != b.tooClose { return a.tooClose }
            let bucketA = Int(a.bbox.maxY / 0.04)
            let bucketB = Int(b.bbox.maxY / 0.04)
            if bucketA != bucketB { return bucketA > bucketB }
            if a.score != b.score { return a.score > b.score }
            return a.bbox.width * a.bbox.height
                > b.bbox.width * b.bbox.height
        }
        var kept: [Detection] = []
        // 截斷飽和（P0）：prefix(96)/kept 48 上限外若有
        // 非重複候選被截斷，清單不完整，標 saturated
        // 回報降級＋擋方向；純重複框被 dedup 抑制不標
        // （同一物已在清單內）。上限內非重複者必入 kept，
        // 故只需在觸頂後檢查其餘候選是否非重複。
        var truncated = false
        func mergeEvidence(into kept: inout Detection,
                           from det: Detection) {
            // 抑制時合併 tooClose/近距/裁切證據並標
            // saturated；身分取高分者，框取底邊較低
            // （較近）者，不讓被抑制框的近距證據消失。
            if det.score > kept.score {
                kept.fineLabel = det.fineLabel
                kept.superClass = det.superClass
                kept.score = det.score
            }
            if det.bbox.maxY > kept.bbox.maxY {
                kept.bbox = det.bbox
            }
            kept.tooClose = kept.tooClose || det.tooClose
            kept.clippedLeft = kept.clippedLeft || det.clippedLeft
            kept.clippedRight = kept.clippedRight
                || det.clippedRight
            kept.clippedTop = kept.clippedTop || det.clippedTop
            kept.clippedBottom = kept.clippedBottom
                || det.clippedBottom
            kept.saturated = true
        }
        for (idx, det) in prioritized.enumerated() {
            if idx < 96 && kept.count < 48 {
                if let dupIndex = kept.firstIndex(where: {
                    isDuplicate($0, det)
                }) {
                    mergeEvidence(into: &kept[dupIndex], from: det)
                } else {
                    kept.append(det)
                }
            } else if !kept.contains(where: {
                isDuplicate($0, det)
            }) {
                truncated = true
                break
            }
        }
        batchSaturated = truncated || droppedNearCandidate
            || kept.contains(where: \.saturated)
        // late result generation 把關：推論中模型/path
        // 已切換，舊 generation 結果整批丟棄回 nil
        // （unevaluable），不進追蹤污染新模型狀態。
        stateLock.lock()
        let generationCurrent =
            generationStorage == generationSnapshot
        stateLock.unlock()
        guard generationCurrent else {
            batchSaturated = true
            Self.log.error("detector late result generation stale; discarding batch")
            return nil
        }
        return DetectionBatch(
            detections: kept, saturated: batchSaturated,
            generation: generationSnapshot,
            scorePath: scoreDiagnostics.path,
            captureT: captureT,
            scoreDiagnostics: scoreDiagnostics,
            evaluable: true,
            computeUnits: usedSlot.label)
    }

    // MARK: - Letterbox 前處理

    /// 相機緩衝（BGRA 720×1280 契約）letterbox 到 640×640
    /// 模型格式：保長寬比、置中、pad 灰 114（訓練前處理）。
    /// 回傳緩衝與內容區 validRect（letterbox 圖正規化、左上
    /// 原點），bbox 反解靠它。來源格式非 BGRA 或尺寸異常
    /// 回 nil，呼叫端 fail-closed，不可退回直接塞原緩衝
    /// （尺寸/通道序錯位是沉默失明）。
    private func letterbox(_ src: CVPixelBuffer, destFormat: OSType)
        -> (buffer: CVPixelBuffer, validRect: CGRect)? {
        let sw = CVPixelBufferGetWidth(src)
        let sh = CVPixelBufferGetHeight(src)
        guard sw > 0, sh > 0 else { return nil }
        let srcFormat = CVPixelBufferGetPixelFormatType(src)
        if sw == Self.inputSide, sh == Self.inputSide,
           srcFormat == destFormat {
            return (src, CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        guard srcFormat == kCVPixelFormatType_32BGRA else {
            Self.log.error("detector letterbox: source format \(srcFormat) is not BGRA")
            return nil
        }
        let side = Self.inputSide
        let scale = min(Double(side) / Double(sw),
                        Double(side) / Double(sh))
        let contentW = max(1, Int((Double(sw) * scale).rounded()))
        let contentH = max(1, Int((Double(sh) * scale).rounded()))
        let padX = (side - contentW) / 2
        let padY = (side - contentH) / 2
        let validRect = CGRect(x: Double(padX) / Double(side),
                               y: Double(padY) / Double(side),
                               width: Double(contentW) / Double(side),
                               height: Double(contentH) / Double(side))
        guard let dest = pooledBuffer(format: destFormat) else {
            Self.log.error("detector letterbox: cannot allocate \(side)x\(side) buffer")
            return nil
        }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dest, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dest, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(src),
              let destBase = CVPixelBufferGetBaseAddress(dest) else {
            return nil
        }
        let destRowBytes = CVPixelBufferGetBytesPerRow(dest)
        // 全幅填 pad 灰 114（alpha 255），依目標通道序。
        let pad = Self.padPixel(format: destFormat)
        let destPtr = destBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<side {
            var p = destPtr + y * destRowBytes
            for _ in 0..<side {
                p[0] = pad.0; p[1] = pad.1; p[2] = pad.2; p[3] = pad.3
                p += 4
            }
        }
        // vImage 逐通道縮放、不理通道序：目標 BGRA 直接寫入
        // pad 偏移處；其餘先縮到暫存 BGRA 再逐像素重排，
        // 避免 R/B 互換餵給 RGB 模型。
        var srcBuf = vImage_Buffer(
            data: srcBase, height: vImagePixelCount(sh),
            width: vImagePixelCount(sw),
            rowBytes: CVPixelBufferGetBytesPerRow(src))
        if destFormat == kCVPixelFormatType_32BGRA {
            var destBuf = vImage_Buffer(
                data: destBase + padY * destRowBytes + padX * 4,
                height: vImagePixelCount(contentH),
                width: vImagePixelCount(contentW),
                rowBytes: destRowBytes)
            guard vImageScale_ARGB8888(&srcBuf, &destBuf, nil,
                                       vImage_Flags(kvImageNoFlags))
                    == kvImageNoError else { return nil }
        } else {
            var tmp = [UInt8](repeating: 0, count: contentW * contentH * 4)
            let scaled = tmp.withUnsafeMutableBytes { raw -> Bool in
                var tmpBuf = vImage_Buffer(
                    data: raw.baseAddress,
                    height: vImagePixelCount(contentH),
                    width: vImagePixelCount(contentW),
                    rowBytes: contentW * 4)
                return vImageScale_ARGB8888(&srcBuf, &tmpBuf, nil,
                                            vImage_Flags(kvImageNoFlags))
                    == kvImageNoError
            }
            guard scaled else { return nil }
            // 來源 BGRA → 目標通道序（perm[i] = 來源通道索引）
            let perm: [Int]
            switch destFormat {
            case kCVPixelFormatType_32ARGB: perm = [3, 2, 1, 0]  // A,R,G,B
            case kCVPixelFormatType_32RGBA: perm = [2, 1, 0, 3]  // R,G,B,A
            default: perm = [3, 0, 1, 2]                          // ABGR
            }
            for y in 0..<contentH {
                var d = destPtr + (padY + y) * destRowBytes + padX * 4
                var sIdx = y * contentW * 4
                for _ in 0..<contentW {
                    d[0] = tmp[sIdx + perm[0]]
                    d[1] = tmp[sIdx + perm[1]]
                    d[2] = tmp[sIdx + perm[2]]
                    d[3] = tmp[sIdx + perm[3]]
                    d += 4; sIdx += 4
                }
            }
        }
        return (dest, validRect)
    }

    /// 640×640 緩衝池取一張（格式變更時重建池）；池建立
    /// 失敗退回單次 alloc，alloc 再失敗回 nil。
    private func pooledBuffer(format: OSType) -> CVPixelBuffer? {
        poolLock.lock()
        if bufferPool == nil || bufferPoolFormat != format {
            var pool: CVPixelBufferPool?
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 2,
            ]
            let bufferAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: Self.inputSide,
                kCVPixelBufferHeightKey as String: Self.inputSide,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            if CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                       poolAttrs as CFDictionary,
                                       bufferAttrs as CFDictionary,
                                       &pool) == kCVReturnSuccess {
                bufferPool = pool
                bufferPoolFormat = format
            } else {
                bufferPool = nil
                bufferPoolFormat = 0
            }
        }
        let pool = bufferPool
        poolLock.unlock()
        var buffer: CVPixelBuffer?
        if let pool,
           CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool,
                                              &buffer) == kCVReturnSuccess,
           let buffer {
            return buffer
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, Self.inputSide,
                                  Self.inputSide, format,
                                  attrs as CFDictionary,
                                  &buffer) == kCVReturnSuccess else {
            return nil
        }
        return buffer
    }

    /// pad 灰 114 在各 32-bit 格式的位元組序（alpha 255）。
    private static func padPixel(format: OSType)
        -> (UInt8, UInt8, UInt8, UInt8) {
        switch format {
        case kCVPixelFormatType_32ARGB, kCVPixelFormatType_32ABGR:
            return (255, 114, 114, 114)
        default:   // BGRA / RGBA
            return (114, 114, 114, 255)
        }
    }

    /// 障礙相關類別白名單（單一來源）＋超類別分組。
    /// 收錄原則（第5輪 P1-4 與接地判定對齊）：人行道/路面/
    /// 室內地面可能出現，且 bbox 底邊 ≈ 地面接觸點（地面
    /// 幾何的前提，警告層以框底算距離並套接觸折減）。
    /// - stop sign 已移除：框是標誌牌面，底邊在約 2m 高空，
    ///   幾何會算出假遠距離（危險方向）；桿身由深度未知
    ///   障礙層補。parking meter 框含桿至地面、fire hydrant
    ///   落地，保留。
    /// - 室內落地家具納入：bed / toilet / refrigerator
    ///   （底邊即落地接觸）；chair/couch/dining table 桌椅腳
    ///   落地，原已在內。
    /// - 明確排除（底邊非地面接觸）：tv（多壁掛/置於櫃上，
    ///   落地電視櫃由深度層補）、sink / microwave / oven /
    ///   toaster（檯面/壁掛，底邊在空中）、backpack /
    ///   handbag / umbrella（攜帶物底邊在空中，僅在標籤
    ///   聚合時作 person 佐證，不獨立發出）、airplane /
    ///   boat / bird / traffic light（不在路面）、其餘室內
    ///   小物（cup、cell phone 等）。
    /// - sports ball / skateboard / suitcase 底邊通常貼地，
    ///   保留；球騰空時框底偏高、幾何報遠，深度融合與
    ///   接觸折減部分補償，屬已知殘留。
    static func superClass(of fineLabel: String) -> SuperClass {
        switch canonicalLabel(fineLabel) {
        case "car", "motorcycle", "bicycle", "bus", "truck", "train":
            return .vehicle
        case "person":
            return .person
        case "chair", "bench", "couch", "dining table", "potted plant",
             "bed", "toilet", "refrigerator",
             "fire hydrant", "parking meter",
             // traffic cone/barrier 非 COCO 類別（死條目）已移除；
             // 未來 ROD 模型加入時再連同模型一起加回。
             "suitcase", "skateboard", "sports ball",
             "dog", "cat", "horse", "sheep", "cow",
             "elephant", "bear", "zebra", "giraffe":
            return .static
        default: return .unknown
        }
    }
}
